import UIKit

private enum BackspacePhase {
    case charRepeat
    case wordRepeat
}

/// Fully-resolved retroactive candidate captured on main: the ring record plus
/// its live document offset and per-candidate spell-check state. The background
/// scan consumes ONLY this snapshot — it never touches the ring buffer or the
/// document off-main.
private struct RetroactiveCandidateSnapshot {
    let typedWord: String
    let lookupWord: String
    let wordBody: String
    let offsetFromCursorEnd: Int
    let isLearned: Bool
    let isMisspelled: Bool
    let origin: WordOrigin
    let commitContextSuffix: String
}

private final class DeferredKeystrokeWorkGate: @unchecked Sendable {
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var hasScheduledWork = false
    private var hasStartedWork = false

    /// Identifies work canceled before the serial queue begins evaluating it.
    func scheduleNext() -> (generation: UInt64, previousWasUnstarted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        let previousWasUnstarted = hasScheduledWork && !hasStartedWork
        generation &+= 1
        hasScheduledWork = true
        hasStartedWork = false
        return (generation, previousWasUnstarted)
    }

    func begin(generation requestedGeneration: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard hasScheduledWork, generation == requestedGeneration else { return false }
        hasStartedWork = true
        return true
    }
}

class KeyboardViewController: UIInputViewController {

    // MARK: - State

    private var state: KeyboardState = .idle {
        didSet {
            keyboardView.configure(for: state)
            errorResetWorkItem?.cancel()
            if case .error = state {
                scheduleErrorReset()
            }
            FileLogger.shared.debug(.keyboard, "state: \(String(describing: state))",
                                   payload: ["pendingRequestId": pendingRequestId?.uuidString ?? "nil"])
            // Lean tag — avoids large strings under Jetsam cap
            FileLogger.shared.info(.keyboard, "state →", payload: ["state": KeyboardState.shortTag(state), "pendingId": String(pendingRequestId?.uuidString.prefix(8) ?? "nil")])
        }
    }

    private var shiftState: ShiftState = .lower {
        didSet {
            keyboardView.apply(shift: displayedShiftState, layoutMode: layoutMode)
        }
    }

    private var layoutMode: KeyboardLayoutMode = .letters {
        didSet {
            keyboardView.apply(shift: displayedShiftState, layoutMode: layoutMode)
        }
    }

    // MARK: - Auto-Capitalization (derived state — never mutates shiftState)

    private var autoCapActive = false
    private var userOverrodeAutoCap = false
    private var lastAtSentenceStart = false
    private var lastRecomputedContext: String?

    /// Top-level keyboard surface shown to the user (`.letters` | `.emoji` panel |
    /// `.emojiSearch` overlay). Independent of `KeyboardLayoutMode` (letters/numbers/
    /// symbols), which only governs the key grid inside the `.letters` surface.
    ///
    /// Intentionally NOT reset across hide→show cycles: the user returns to the
    /// surface they left (e.g. the emoji panel). Emoji-recents recording no longer
    /// reads `uiMode` — it is performed at the picker tap handlers in EmojiPanelView
    /// and EmojiSearchOverlay — so the async-search-field focus race cannot corrupt
    /// recents regardless of the value here.
    private var uiMode: UIMode = .letters {
        didSet {
            keyboardView.apply(mode: uiMode)
            updateKeyboardHeight(for: uiMode)
        }
    }

    // MARK: - Input Target (keystroke routing)

    enum InputTarget { case hostApp, emojiSearch }
    private var inputTarget: InputTarget = .hostApp {
        didSet {
            // Any input-target switch invalidates a pending deferred autocorrect.
            keystrokeEpoch &+= 1
            captureTraceState(action: .epochBump, detail: "input-target-changed")
            keyboardView?.noteSuggestionContextChange()
            recentWordBuffer.clear()
            captureTraceState(action: .ringCleared, reasonCode: .hostRingCleared)
        }
    }

    /// Read-through shims: the prediction stack is process-global and persists
    /// across show/hide cycles (see SharedPredictionStack). Downstream call
    /// sites keep working unchanged while the real storage lives in the stack.
    private var predictionEngine: PredictionEngine? { SharedPredictionStack.shared.engineIfReady() }
    private var isPredictionEngineReady: Bool { SharedPredictionStack.shared.isReady }

    private var traceInputIsSecure: Bool {
        isTraceInputSecure(for: inputTarget)
    }

    private func isTraceInputSecure(for target: InputTarget) -> Bool {
        guard view.window != nil else {
            lastTraceInputWasSecure = true
            return true
        }

        let isSecure: Bool
        switch target {
        case .hostApp:
            isSecure = textDocumentProxy.isSecureTextEntry ?? false
        case .emojiSearch:
            guard let keyboardView else {
                lastTraceInputWasSecure = true
                return true
            }
            isSecure = keyboardView.emojiSearchOverlay.searchField.isSecureTextEntry
        }
        lastTraceInputWasSecure = isSecure
        return isSecure
    }

    private final class TraceCaptureGeneration {}

    private struct TraceAttribution {
        let generation: TraceCaptureGeneration?
        let dictationID: UUID?

        static let unscoped = Self(generation: nil, dictationID: nil)
    }

    private var traceAttribution: TraceAttribution {
        .init(generation: traceCaptureGeneration, dictationID: tracePendingDictationID)
    }

    private func appendTrace(
        _ event: KeystrokeTraceEvent,
        attribution: TraceAttribution? = nil,
        flushAt boundary: KeystrokeTraceFlushBoundary? = nil
    ) {
        let captured = attribution ?? traceAttribution
        // Delayed work must not outlive its capture generation or inherit a new request.
        let current = captured.generation === traceCaptureGeneration
            && captured.dictationID == tracePendingDictationID
        let wireAttribution = KeystrokeTraceAttribution(dictationID: current ? captured.dictationID : nil)
        let traceStart = DispatchTime.now().uptimeNanoseconds
        keystrokeTrace.append(event, attribution: wireAttribution, flushAt: boundary)
        keystrokeCostProfiler.recordTraceAppend(
            DispatchTime.now().uptimeNanoseconds - traceStart
        )
    }

    private func startKeystrokeTraceCapture() {
        if keystrokeTrace.startCapture() {
            traceRecordedPredictionStackLoaded = false
            traceRecordedTrigramLoaded = false
        }
        recordPredictionStackLoadedForTraceIfNeeded(attribution: traceAttribution)
        recordTrigramLoadedForTraceIfNeeded(attribution: traceAttribution)
    }

    private func recordPredictionStackLoadedForTraceIfNeeded(
        attribution: TraceAttribution = .unscoped
    ) {
        guard !traceRecordedPredictionStackLoaded,
              SharedPredictionStack.shared.isReady,
              keystrokeTrace.isCapturing else { return }
        guard !traceInputIsSecure else {
            appendTraceRedactionMarker(attribution: attribution)
            return
        }
        appendTrace(.state(KeystrokeTraceStateEvent(
            action: .modelLoaded,
            model: "prediction-stack"
        )), attribution: attribution)
        traceRecordedPredictionStackLoaded = true
    }

    private func recordTrigramLoadedForTraceIfNeeded(attribution: TraceAttribution) {
        guard !traceRecordedTrigramLoaded,
              SharedPredictionStack.shared.isTrigramReady,
              keystrokeTrace.isCapturing else { return }
        guard !traceInputIsSecure else {
            appendTraceRedactionMarker(attribution: attribution)
            return
        }
        appendTrace(.state(KeystrokeTraceStateEvent(
            action: .modelLoaded,
            model: "trigram"
        )), attribution: attribution)
        traceRecordedTrigramLoaded = true
    }

    private func captureTraceState(
        action: KeystrokeTraceStateAction,
        reasonCode: KeystrokeTraceReasonCode? = nil,
        model: String? = nil,
        detail: String? = nil
    ) {
        guard !traceInputIsSecure else {
            appendTraceRedactionMarker()
            return
        }
        appendTrace(.state(KeystrokeTraceStateEvent(
            action: action,
            epoch: keystrokeEpoch,
            reasonCode: reasonCode,
            model: model,
            detail: detail
        )))
    }

    private func captureTraceSkip(
        _ skip: KeystrokeTraceDecisionSkip,
        secureInputAvailable: Bool = true,
        attribution: TraceAttribution? = nil
    ) {
        let isSecure = secureInputAvailable ? traceInputIsSecure : lastTraceInputWasSecure
        if isSecure {
            appendTraceRedactionMarker(attribution: attribution)
            return
        }
        appendTrace(.decision(.skip(skip)), attribution: attribution)
    }

    private func captureTraceSkip(
        _ reasonCode: KeystrokeTraceReasonCode,
        secureInputAvailable: Bool = true,
        candidate: String? = nil,
        fusedScore: Double? = nil,
        rawLMLogProb: Double? = nil,
        typedLiteralRawLMLogProb: Double? = nil,
        typedLiteralLogProbMargin: Double? = nil,
        absoluteLogProbFloor: Double? = nil,
        checkedWord: String? = nil,
        attribution: TraceAttribution? = nil
    ) {
        captureTraceSkip(
            KeystrokeTraceDecisionSkip(
                reasonCode: reasonCode,
                candidate: candidate,
                fusedScore: fusedScore,
                rawLMLogProb: rawLMLogProb,
                typedLiteralRawLMLogProb: typedLiteralRawLMLogProb,
                typedLiteralLogProbMargin: typedLiteralLogProbMargin,
                absoluteLogProbFloor: absoluteLogProbFloor,
                checkedWord: checkedWord
            ),
            secureInputAvailable: secureInputAvailable,
            attribution: attribution
        )
    }

    private func captureTraceQueuedCorrection(
        _ queued: KeystrokeTraceDecisionQueued,
        attribution: TraceAttribution
    ) {
        guard !traceInputIsSecure else {
            appendTraceRedactionMarker(attribution: attribution)
            return
        }
        appendTrace(.decision(.queued(queued)), attribution: attribution)
    }

    private func appendTraceRedactionMarker(
        attribution: TraceAttribution? = nil,
        flushAt boundary: KeystrokeTraceFlushBoundary? = nil
    ) {
        appendTrace(
            .key(KeystrokeTraceKeyEvent(action: .redacted, epoch: keystrokeEpoch)),
            attribution: attribution,
            flushAt: boundary
        )
    }

    private func captureKeyTrace(
        action: KeystrokeTraceKeyAction,
        keyValue: String? = nil,
        deleteCount: Int? = nil,
        liveContextSuffix: String? = nil,
        contextTarget: InputTarget? = nil,
        flushAt boundary: KeystrokeTraceFlushBoundary? = nil
    ) {
        // Times the whole call, including the secure-input redaction marker, so
        // the reported cost is what a keystroke actually pays for trace capture.
        let captureStart = DispatchTime.now().uptimeNanoseconds
        defer {
            keystrokeCostProfiler.recordTraceKeyCapture(
                DispatchTime.now().uptimeNanoseconds - captureStart
            )
        }

        let captureTarget = contextTarget ?? inputTarget
        guard !isTraceInputSecure(for: captureTarget) else {
            appendTraceRedactionMarker(flushAt: boundary)
            return
        }

        let contextBefore: String?
        let contextAfter: String?
        switch captureTarget {
        case .hostApp:
            // Cross-process IPC to the host app; the dominant cost in this path.
            let readStart = DispatchTime.now().uptimeNanoseconds
            contextBefore = textDocumentProxy.documentContextBeforeInput
            contextAfter = textDocumentProxy.documentContextAfterInput
            keystrokeCostProfiler.recordTraceContextRead(
                DispatchTime.now().uptimeNanoseconds - readStart
            )
        case .emojiSearch:
            contextBefore = keyboardView?.emojiSearchOverlay.searchField.text
            contextAfter = nil
        }
        let event = KeystrokeTraceKeyEvent(
            action: action,
            keyValue: keyValue,
            epoch: keystrokeEpoch,
            caretPosition: contextBefore?.utf16.count,
            contextBefore: contextBefore,
            contextAfter: contextAfter,
            deleteCount: deleteCount,
            liveContextSuffix: liveContextSuffix ?? contextBefore
        )
        appendTrace(.key(event), flushAt: boundary)
    }

    /// Identifies the keyboard process across VC instances. Set once per process launch.
    static let processLaunchId: String = UUID().uuidString
    /// Process-wide build counter. Owned by SharedPredictionStack (the
    /// process-global holder): advances exactly once per process lifetime,
    /// so this reads 1 from the first build onward — never 2, 3, … per show.
    private static var buildGeneration: Int { SharedPredictionStack.shared.generation }

    /// One-shot flag: set the first time the active spell language is
    /// unavailable on this device, so the `.debug` diagnostic fires at most
    /// once per process. Touched only on the main thread (applyLanguageSetting).
    private static var spellLanguageUnavailableLogged = false

    /// Tracks the current server-poll data task so it can be cancelled before
    /// the next poll starts or when transports are stopped.
    private var currentPollTask: URLSessionDataTask?

    private var keyboardView: KeyboardView!

    private let keystrokeTrace = KeyboardKeystrokeTrace.shared
    private let keystrokeCostProfiler = KeystrokeCostProfiler()
    private var traceRecordedPredictionStackLoaded = false
    private var traceRecordedTrigramLoaded = false
    private var lastTraceInputWasSecure = false

    private var heightConstraint: NSLayoutConstraint?

    // MARK: - Backspace State

    private var backspaceTimer: Timer?
    private var backspacePhase: BackspacePhase?
    private var backspaceSingleCharCount = 0
    private var backspaceNilContextRetries = 0
    // MARK: - Autocorrect-on-space

    private var wordOrigin = WordOriginTracker()
    private let autocorrectWordLearningTracker = AutocorrectWordLearningTracker()
    /// Tracks the most recent autocorrect for potential revert-on-backspace (Phase 4).
    private var lastAutoCorrection: (typed: String, replacement: String)?

    /// The word whose trailing σ was auto-converted to ς (Greek final sigma).
    /// Set when the conversion applies on a commit trigger; the next backspace
    /// that lands directly after the ς reverts it to σ (Apple system-keyboard
    /// behavior). Cleared by any other keystroke, navigation, external text
    /// change, language switch, or teardown.
    private var lastSigmaConvertedWord: String?

    // MARK: - Deferred Autocorrect (background compute)

    /// Monotonic keystroke epoch. Bumped by every document mutation, selection
    /// change, input-target switch, and teardown. Any background autocorrect
    /// result whose captured epoch no longer matches is dropped on the main-hop.
    /// This is the supersession guard for the background→main hop (GCD, not
    /// async/await — re-entrancy arrives via nested run-loop turns, and the
    /// epoch check covers it).
    private var keystrokeEpoch: UInt64 = 0

    /// Detects documentIdentifier churn (host input-session flapping, e.g.
    /// WKWebView+React) so the retroactive-correction apply path can pause
    /// while the host re-anchors the selection. Main-thread-only; must never
    /// be read inside a background work item.
    private var identityMonitor = DocumentIdentityMonitor()

    /// Serial background queue for the heavy autocorrect compute
    /// (PredictionEngine.topCorrection + AutocorrectController.evaluate),
    /// keeping SymSpell/LM scoring off the keystroke hot path.
    private let keyboardProcessingQueue = DispatchQueue(
        label: "com.ritoras.keyboard.processing",
        qos: .userInitiated
    )
    private let deferredKeystrokeWorkGate = DeferredKeystrokeWorkGate()

    /// Cancellable handle for the deferred autocorrect compute + main apply hop.
    private var deferredKeystrokeWorkItem: DispatchWorkItem?
    private var scheduledInlineVerdictIdentity: (typedWord: String, commitContextSuffix: String)?

    /// Bounded ring of recently committed words eligible for retroactive
    /// autocorrect (≤4 entries, well under 1 KB — Jetsam-safe).
    private var recentWordBuffer = RecentWordBuffer()

    // MARK: - Dictation State

    private var waitTimer: Timer?
    private var errorResetWorkItem: DispatchWorkItem?
    private var suggestionRefreshWorkItem: DispatchWorkItem?
    private var lastSuggestionRefreshContextToken: UInt64?
    private var pollTimer: Timer?
    private var pollCount = 0

    private var followMeAwaitingFocus = false
    private var completedResultAwaitingFocusID: UUID?

    // MARK: - Snapshot Polling & Darwin Notifications

    private var snapshotPollTimer: DispatchSourceTimer?
    /// Single-flight task for timer-driven snapshot refreshes and the adoption
    /// path's initial refresh. LocalhostClient bounds a no-response probe to 2s.
    private var snapshotPollRefreshTask: Task<Void, Never>?
    /// Preserve adoption's immediate refresh without queuing ordinary timer ticks.
    private var snapshotPollRefreshPending = false
    private var adoptionProbeContinuation: CheckedContinuation<LocalhostStateProbe?, Never>?
    private var adoptionProbeTask: Task<Void, Never>?
    private var adoptionProbeTimeoutTask: Task<Void, Never>?
    private var darwinStateChangedToken: DarwinObserverToken?

    /// Miss-streak thresholds for the snapshot fallback tiers. Internal
    /// constants, not user-tunable runtime parameters.
    private enum SnapshotThresholds {
        /// After this many consecutive app-group misses, poll the localhost
        /// /state endpoint. Deliberately 1: on SideStore the app-group
        /// container is structurally nil and cfprefsd lags ~1–2s, but the
        /// container app's in-memory payload holder is populated synchronously
        /// before the Darwin post — so localhost already holds the fresh
        /// payload when the first Darwin-driven refresh fires. Waiting one
        /// more cycle would miss the transient `.recording` phase.
        static let localhostFallbackMisses = 1
        /// Start /jobs after this many polls without a fresh app-group revision.
        /// A matching localhost payload is liveness evidence and resets the
        /// streak; snapshot misses alone do not establish that the app is dead.
        static let serverPollMisses = 6
        /// After this many consecutive dead/no-session localhost probes while
        /// the keyboard is in `.recording`, treat the session as lost and reset
        /// to idle. ~3s of sustained probes at the 0.5s poll cadence, chosen to
        /// outlast transient listener restarts while the app's 10s health timer
        /// heals.
        static let sessionLostMisses = 6
    }

    private enum AdoptionThresholds {
        /// Keep the no-session fallback responsive while allowing loopback IPC
        /// more time than its normal millisecond-scale response.
        static let probeTimeoutNanoseconds: UInt64 = 350_000_000
        static let activePayloadFreshnessSeconds: TimeInterval = 60
    }

    /// Tracks consecutive app-group reads with no fresh revision for this
    /// session. A steady recording normally keeps one revision; matching
    /// localhost /state evidence resets this streak before /jobs can start.
    private var consecutiveSnapshotMisses: Int = 0
    /// Tracks consecutive localhost /state probes that returned no session or
    /// unreachable while the keyboard believed a recording was active. Only
    /// these outcomes count as session-loss evidence.
    private var consecutiveSessionEvidenceMiss: Int = 0
    /// Stored task for appearance/Darwin refresh scheduling or pending-session
    /// reconciliation, cancelled on teardown and superseded by newer events.
    private var appearRefreshTask: Task<Void, Never>?

    /// The `documentIdentifier` of the text field that started the current
    /// dictation. Gate on this in `insertDictationResult` to defer results
    /// that arrive after the user switched text fields.
    private var dictationTargetDocId: UUID? = nil

    /// Session ID retained after local cancellation so late snapshots cannot
    /// restore recording state or insert a result.
    private var locallyCancelledSessionID: String?

    private var stopRequestInFlight = false
    private var cancelRequestInFlight = false

    // Settings cache (refreshed by Darwin notification from container app)
    private let settingsCache = KeyboardSettingsCache()
    private var darwinSettingsChangedToken: DarwinObserverToken?
    private var darwinLearnedWordsChangedToken: DarwinObserverToken?
    private var darwinKeyboardServicesPinChangedToken: DarwinObserverToken?
    private var keyboardServicesSnapshotPollTimer: Timer?
    private let keyboardServicesSuggestionCoordinator = KeyboardServicesSuggestionCoordinator()

    // Persisted across keyboard process restarts
    private var lastProcessedPayloadId: UUID? {
        get { UUID(uuidString: UserDefaults.standard.string(forKey: "ritoras_last_pid") ?? "") }
        set { UserDefaults.standard.set(newValue?.uuidString, forKey: "ritoras_last_pid") }
    }
    private var consumedPayloadIDs: [String] {
        get { UserDefaults.standard.stringArray(forKey: "ritoras_consumed_ids") ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: "ritoras_consumed_ids") }
    }

    private var deliveryState = DictationDeliveryState()
    private let deliveryStateKey = "ritoras_delivery_state"

    private func loadDeliveryState() {
        guard let data = UserDefaults.standard.data(forKey: deliveryStateKey),
              let state = try? JSONDecoder().decode(DictationDeliveryState.self, from: data) else { return }
        deliveryState = state
    }

    private func persistDeliveryState(id: UUID, timestamp: Date, phase: DictationDeliveryState.Phase) {
        deliveryState.advance(id: id, originalTimestamp: timestamp, to: phase)
        guard let data = try? JSONEncoder().encode(deliveryState) else { return }
        UserDefaults.standard.set(data, forKey: deliveryStateKey)
    }

    // MARK: - Server Polling

    /// In-memory dedup timestamp for server polling (not persisted — only the
    /// id-based dedup guard in handleTerminalResult crosses process restarts).
    private var lastProcessedTimestamp: Double = 0

    /// Tracks the highest revision seen from the app-group snapshot to avoid
    /// re-processing in-progress updates that have already been reflected in the
    /// UI. Reset to 0 when a new dictation starts.
    private var lastSeenSnapshotRevision: UInt64 = 0

    /// The active dictation request ID, persisted so the keyboard can resume
    /// waiting for its result even after iOS terminates the extension process
    /// (which happens routinely when the user switches apps). Setting it to nil
    /// also clears the companion start timestamp so no stale state lingers.
    private var pendingRequestId: UUID? {
        get { UUID(uuidString: UserDefaults.standard.string(forKey: "ritoras_pending_id") ?? "") }
        set {
            tracePendingDictationID = traceCaptureGeneration == nil ? nil : newValue
            completedResultAwaitingFocusID = nil
            if let newValue = newValue {
                UserDefaults.standard.set(newValue.uuidString, forKey: "ritoras_pending_id")
            } else {
                UserDefaults.standard.removeObject(forKey: "ritoras_pending_id")
                UserDefaults.standard.removeObject(forKey: "ritoras_pending_start")
            }
        }
    }

    /// Wall-clock time the current pending request was started, used to expire
    /// requests that never resolved so they don't haunt every keyboard reappearance.
    private var pendingRequestStart: Double {
        get { UserDefaults.standard.double(forKey: "ritoras_pending_start") }
        set { UserDefaults.standard.set(newValue, forKey: "ritoras_pending_start") }
    }

    private var serverPollTimer: Timer?
    private var serverPollCount = 0
    private var serverPollUnresponsiveCount = 0
    private var serverPollWorkItem: DispatchWorkItem?
    private var lastPollStartTime: Date?

    // MARK: - Prediction Engine

    /// Kicks the one-shot prediction stack load. The stack is process-global
    /// (SharedPredictionStack) and persists across show/hide cycles, so this
    /// is a no-op once the load has begun — no per-show rebuild.
    ///
    /// Gated on cold state: the completion fires for EVERY settled state
    /// (including `.ready`), so an ungated kick from viewDidLoad would
    /// refreshSuggestions → snapshot → loadIfNeeded(.ready) → refresh … on
    /// every run-loop cycle once the stack is ready.
    private func buildPredictionEngine() {
        guard !SharedPredictionStack.shared.isReady, !SharedPredictionStack.shared.isLoading else { return }
        SharedPredictionStack.shared.loadIfNeeded { [weak self] ok in
            DispatchQueue.main.async {
                if ok {
                    self?.recordPredictionStackLoadedForTraceIfNeeded()
                }
                self?.scheduleSuggestionRefresh(attribution: .unscoped)
            }
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        // Wire FileLogger broadcast to ship logs to container app via localhost.
        // Set before any log calls so we capture everything from the start.
        FileLogger.broadcast = { entry in
            KeyboardLogShipper.shared.append(entry)
        }
        KeyboardLogShipper.shared.start()

        loadDeliveryState()
        FileLogger.shared.debug(.lifecycle, "boot baseline",
            payload: ["launchId": KeyboardViewController.processLaunchId,
                      "footprint": MemoryMonitor.currentFootprint()])

        // Log the resolved app-group identifier via FileLogger (post-resolution, safe to use FileLogger now).
        FileLogger.shared.debug(.keyboard, "AppGroupResolver outcome", payload: [
            "resolvedIdentifier": SharedConfig.Defaults.appGroupId,
            "strategy": AppGroupResolver.shared.resolvedStrategy,
            "bundleId": Bundle.main.bundleIdentifier ?? "?",
            "path": SharedConfig.snapshotFilePathDescription(),
            "containerAvailable": AppGroupResolver.shared.containerAvailable,
            "resolutionTrace": AppGroupResolver.shared.resolutionTrace
        ])
        // Full resolution diagnostics incl. ALTAppGroups.
        SharedConfig.logAppGroupDiagnostics(component: .keyboard)

        NSSetUncaughtExceptionHandler { exception in
            let msg = "FATAL: \(exception.name.rawValue): \(exception.reason ?? "unknown")"
            var logs = UserDefaults.standard.array(forKey: "ritoras_logs") as? [String] ?? []
            logs.append("[FATAL] \(msg)")
            UserDefaults.standard.set(logs, forKey: "ritoras_logs")
        }

        setupKeyboardView()
        keystrokeTrace.startShipping()
        keyboardServicesSuggestionCoordinator.onCandidates = { [weak self] endpoint,
                                                                candidates,
                                                                revision,
                                                                epoch,
                                                                contextToken in
            self?.keyboardView?.applyServerSuggestionResult(
                candidates,
                from: endpoint,
                revision: revision,
                epoch: epoch,
                contextToken: contextToken
            )
        }
        keyboardServicesSuggestionCoordinator.onAugmentationInvalidated = { [weak self] in
            self?.keyboardView?.clearServerSuggestionAugmentation()
        }
        let legacyDeferredKeys = ["ritoras_deferred_text", "ritoras_deferred_ts", "ritoras_deferred_doc_id"]
        let hadLegacyDeferredValue = legacyDeferredKeys.contains { key in
            guard let value = UserDefaults.standard.object(forKey: key) else { return false }
            if let string = value as? String { return !string.isEmpty }
            return (value as? NSNumber)?.doubleValue != 0
        }
        legacyDeferredKeys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        if hadLegacyDeferredValue {
            FileLogger.shared.info(.keyboard, "legacy deferred dictation keys cleared")
        }
        registerStateChangedObserver()
        HapticsManager.shared.reloadEnabledFromAppGroup()
        settingsCache.refresh()
        darwinSettingsChangedToken = DarwinNotifier.observe(SharedConfig.Defaults.darwinSettingsChangedNotificationName) { [weak self] in
            guard let self = self else { return }
            let previousSuggestionSettings = self.settingsCache.serverSuggestionSettings
            self.settingsCache.refresh()
            let currentSuggestionSettings = self.settingsCache.serverSuggestionSettings
            let serverSuggestionSettingsChanged =
                previousSuggestionSettings.enabled != currentSuggestionSettings.enabled
                || previousSuggestionSettings.spellingEnabled
                    != currentSuggestionSettings.spellingEnabled
                || previousSuggestionSettings.vocabularyEnabled
                    != currentSuggestionSettings.vocabularyEnabled
                || previousSuggestionSettings.predictionEnabled
                    != currentSuggestionSettings.predictionEnabled
                || previousSuggestionSettings.strictRemoteOnlyEnabled
                    != currentSuggestionSettings.strictRemoteOnlyEnabled
            DispatchQueue.main.async {
                HapticsManager.shared.reloadEnabledFromAppGroup()
                if serverSuggestionSettingsChanged {
                    self.keyboardView?.noteSuggestionContextChange()
                    self.keyboardView?.clearServerSuggestionAugmentation()
                }
                self.applyLanguageSetting()
                self.refreshKeyboardServicesPinSnapshot()
            }
        }
        darwinLearnedWordsChangedToken = DarwinNotifier.observe(SharedConfig.Defaults.darwinLearnedWordsChangedNotificationName) { [weak self] in
            guard let self = self else { return }
            DispatchQueue.main.async {
                LearnedWordsStore.shared.absorbRemoteSnapshot()
                self.scheduleSuggestionRefresh(attribution: .unscoped)
            }
        }
        darwinKeyboardServicesPinChangedToken = DarwinNotifier.observe(
            SharedConfig.Defaults.darwinKeyboardServicesPinChangedNotificationName
        ) { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.refreshKeyboardServicesPinSnapshot()
            }
        }
        refreshKeyboardServicesPinSnapshot()
        buildPredictionEngine()
        state = .idle
        FileLogger.shared.debug(.lifecycle, "process launch",
            payload: ["launchId": KeyboardViewController.processLaunchId])
        NetworkChangeMonitor.shared.start()
        FileLogger.shared.info(.keyboard, "viewDidLoad OK",
                               payload: ["hasFullAccess": hasFullAccess])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        keystrokeTrace.shipPending()
        keyboardView.updateFullAccess(hasFullAccess)
        registerStateChangedObserver()
        refreshKeyboardServicesPinSnapshot()
        startKeyboardServicesSnapshotPolling()
        followMeInboxCheck(reason: "viewDidAppear")

        // App-group snapshot polling (primary transport).
        consecutiveSessionEvidenceMiss = 0
        scheduleSnapshotRefreshReplacingAppearTask()
        if pendingRequestId != nil { startSnapshotPolling() }

        // T_wake — diagnostic anchor for the paste-delay timeline: wake event with
        // the pending request (or nil), snapshot revision, and the appear refresh.
        FileLogger.shared.debug(.keyboard, "viewDidAppear — wake",
                                payload: ["pendingRequestId": pendingRequestId?.uuidString ?? "nil",
                                          "lastSeenRevision": lastSeenSnapshotRevision,
                                          "appearRefresh": true])

        // Absorb any learned-words changes made by the container app while
        // the keyboard was dead (e.g. app-side deletes from DictionaryView).
        LearnedWordsStore.shared.absorbRemoteSnapshot()

        // Defensive: never resume in search mode after keyboard dismiss/reappear
        inputTarget = .hostApp
        recordPredictionStackLoadedForTraceIfNeeded(attribution: traceAttribution)
        recordTrigramLoadedForTraceIfNeeded(attribution: traceAttribution)
        if uiMode == .emojiSearch {
            keyboardView.emojiSearchOverlay.searchField.resignFirstResponder()
            uiMode = .emoji
        }

        // Resume a dictation that was in progress when iOS suspended/terminated
        // the extension. pendingRequestId survives in UserDefaults, so even a
        // fully relaunched keyboard process can recover the result.
        if let id = pendingRequestId {
            FileLogger.shared.info(.keyboard, "viewDidAppear — resuming pending dictation",
                                   payload: ["pendingRequestId": id.uuidString], session: .init(id: id))
            appearRefreshTask?.cancel()
            appearRefreshTask = Task { @MainActor [weak self] in
                await self?.reconcilePendingDictationOnReappear(id: id)
            }
        } else {
            // Check for a deferred result — a dictation completed while the keyboard
            // was hidden and the paste was deferred until the keyboard reappears.
            state = .idle
            FileLogger.shared.info(.keyboard, "viewDidAppear — idle",
                                   payload: ["hasFullAccess": hasFullAccess])
        }

        scheduleFocusSeededSuggestionRefresh()
    }

    private var traceCaptureGeneration: TraceCaptureGeneration?
    // A persisted request can be resumed for delivery without resuming trace attribution.
    private var tracePendingDictationID: UUID?
    private var synchronousSuggestionTraceAttribution: TraceAttribution?

    override func viewWillAppear(_ animated: Bool) {
        if traceCaptureGeneration == nil {
            traceCaptureGeneration = TraceCaptureGeneration()
            FileLogger.shared.info(.keyboard, "viewWillAppear")
        }
        super.viewWillAppear(animated)
        startKeystrokeTraceCapture()
        installOrUpdateHeightConstraint()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        clearStrictRemoteSuggestionDisplayIfNeeded()
        applyLanguageSetting()
        refreshKeyboardServicesPinSnapshot()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        installOrUpdateHeightConstraint()
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    /// Applies the active keyboard language as the runtime `primaryLanguage`,
    /// superseding the plist's `PrimaryLanguage` value (which stays "en-US").
    /// Called on appear (fresh cache) and on the settings-changed Darwin
    /// notification (after `settingsCache.refresh()`), on the main thread.
    ///
    /// The key grid receives the persisted language at construction, so this
    /// appearance-time call normally leaves it unchanged while still applying
    /// the runtime language and prediction-stack settings below.
    private func applyLanguageSetting() {
        let language = settingsCache.language
        primaryLanguage = language.bcp47Tag
        keyboardView.setLanguage(language)
        SharedPredictionStack.shared.switchLanguageIfNeeded(to: language) { [weak self] ok in
            DispatchQueue.main.async {
                if ok {
                    self?.recordPredictionStackLoadedForTraceIfNeeded()
                }
                self?.scheduleSuggestionRefresh(attribution: .unscoped)
            }
        }
        logSpellLanguageUnavailableIfNeeded()
        FileLogger.shared.info(.keyboard, "keyboard language set",
                               payload: ["language": language.rawValue])
    }

    /// One-time `.debug` log when the active spell language has no lexicon on
    /// this device (e.g. Greek without the Greek UITextChecker dictionary).
    /// `rangeOfMisspelledWord` then reports no misspellings, which is acceptable
    /// degradation: SymSpell still drives suggestions and autocorrect.
    private func logSpellLanguageUnavailableIfNeeded() {
        guard settingsCache.language == .greek,
              !UITextChecker.availableLanguages.contains(KeyboardLanguage.greek.appleSpellTag),
              !Self.spellLanguageUnavailableLogged else { return }
        Self.spellLanguageUnavailableLogged = true
        FileLogger.shared.debug(.keyboard, "UITextChecker unavailable for spell language",
            payload: ["language": KeyboardLanguage.greek.appleSpellTag])
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        // Tiered shed: drop only the KenLM trigram (~8-10 MB). The dictionary +
        // engine persist — rebuilding SymSpell (~25 MB) per memory warning would
        // reintroduce the per-cycle footprint climb this architecture removes.
        let before = MemoryMonitor.currentFootprint()
        let freed = SharedPredictionStack.shared.unloadTrigram()
        let after = MemoryMonitor.currentFootprint()
        if freed > 0 {
            traceRecordedTrigramLoaded = false
            captureTraceState(action: .modelUnloaded, model: "trigram")
        }
        FileLogger.shared.warn(.lifecycle,
            "didReceiveMemoryWarning: trigram shed \(before) → \(after) (\(freed) freed)")

        // Under memory pressure, shed restartable background work. When a dictation
        // is in flight, preserve its recovery path (waitTimer, polling, snapshot) so
        // the in-flight request can still complete or time out; shed only the
        // suggestion lookup, which is the heaviest restartable per-keystroke work.
        // When no dictation is active, the full teardown is safe.
        if pendingRequestId != nil {
            keyboardView.cancelSuggestionLookup()
        } else {
            cancelOutstandingAsyncWork()
        }
    }

    /// Keyboard hide: the prediction stack is retained (load-once per process).
    /// Nothing is shed here — the trigram is only shed on memory warning, and
    /// the dictionary + engine persist across show/hide cycles so the next show
    /// reuses the already-loaded stack instead of rebuilding ~25 MB.
    private func shedPredictionEngine() {
        FileLogger.shared.debug(.lifecycle, "hide — prediction stack retained",
            payload: ["buildId": Self.buildGeneration])
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if traceCaptureGeneration != nil {
            FileLogger.shared.info(.keyboard, "viewWillDisappear")
        }
        traceCaptureGeneration = nil
        tracePendingDictationID = nil
        keystrokeCostProfiler.emitSummaryIfSampled()
        keystrokeTrace.stopCapture()
        shedPredictionEngine()

        // Cancel timers so they don't fire across app switches.
        // Darwin observers are intentionally kept alive: dictation may complete
        // while hidden, and pin revisions must also be observed on reappear.
        // Dictation state notifications are filtered by pendingRequestId; pin
        // revisions remain observable until the controller is deinitialized.
        cancelOutstandingAsyncWork()
        stopKeyboardServicesSnapshotPolling()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        FileLogger.shared.info(.keyboard, "viewDidDisappear")
    }

    deinit {
        FileLogger.shared.info(.lifecycle, "KeyboardViewController deinit",
            payload: ["launchId": KeyboardViewController.processLaunchId,
                      "buildId": Self.buildGeneration])
        keystrokeTrace.stopCapture()
        keystrokeTrace.stopShipping()
        KeyboardLogShipper.shared.stop()
        FileLogger.broadcast = nil
        cancelOutstandingAsyncWork()
        darwinStateChangedToken = nil
        darwinSettingsChangedToken = nil
        darwinLearnedWordsChangedToken = nil
        darwinKeyboardServicesPinChangedToken = nil
        stopKeyboardServicesSnapshotPolling()
    }

    // MARK: - Setup

    private func setupKeyboardView() {
        keyboardView = KeyboardView(frame: .zero, language: settingsCache.language)
        keyboardView.translatesAutoresizingMaskIntoConstraints = false
        keyboardView.delegate = self
        view.addSubview(keyboardView)

        NSLayoutConstraint.activate([
            keyboardView.topAnchor.constraint(equalTo: view.topAnchor),
            keyboardView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboardView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyboardView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        keyboardView.emojiPanelDidCreate = { [weak self] panel in
            panel.onSearchActivate = { [weak self] in
                guard let self = self else { return }
                self.inputTarget = .emojiSearch
                self.lastAutoCorrection = nil
                self.uiMode = .emojiSearch
            }

            panel.onSearchDismiss = { [weak self] in
                guard let self = self else { return }
                self.inputTarget = .hostApp
                self.keyboardView.emojiSearchOverlay.searchField.resignFirstResponder()
                self.keyboardView.emojiPanelView.searchField.resignFirstResponder() // resign trigger field so textFieldDidBeginEditing re-fires on next tap
                self.uiMode = .emoji
            }

            panel.onSearchReturn = { [weak self] in
                guard let self = self else { return }
                self.inputTarget = .hostApp
                self.keyboardView.emojiSearchOverlay.searchField.resignFirstResponder()
                self.keyboardView.emojiPanelView.searchField.resignFirstResponder() // resign trigger field so textFieldDidBeginEditing re-fires on next tap
                self.uiMode = .emoji
            }
        }

        keyboardView.emojiSearchOverlayDidCreate = { [weak self] overlay in
            overlay.onSelect = { [weak self] emoji in
                guard let self else { return }
                // Insert directly into host document (NOT via insertTargeted, which would
                // route into the search field since inputTarget == .emojiSearch).
                self.textDocumentProxy.insertText(emoji)
                self.captureKeyTrace(
                    action: .insert,
                    keyValue: emoji,
                    contextTarget: .hostApp
                )
                // EmojiRecents.add is already called inside the overlay on tap.
            }

            overlay.onDismiss = { [weak self] in
                guard let self = self else { return }
                self.inputTarget = .hostApp
                self.keyboardView.emojiSearchOverlay.searchField.resignFirstResponder()
                self.keyboardView.emojiPanelView.searchField.resignFirstResponder() // resign trigger field so textFieldDidBeginEditing re-fires on next tap
                self.uiMode = .emoji
            }
        }

        // Route emoji-panel ABC button dismissal through uiMode so toggle state stays in sync
        keyboardView.onReturnToLetters = { [weak self] in
            self?.uiMode = .letters
        }

        keyboardView.settingsTapped = { [weak self] in
            self?.presentKeyboardSettingsPanel()
        }
        keyboardView.settingsPanelDidCreate = { [weak self] panel in
            panel.onDismiss = { [weak self] in
                self?.keyboardView.dismissSettingsPanel()
            }
            panel.onLanguageChange = { [weak self] language in
                self?.handleLanguageSelection(language)
            }
            panel.onVADSourceSelected = { source in
                SharedConfig.setVADSource(source)
            }
            panel.onTrimTrailingSilenceOnStopChange = { enabled in
                SharedConfig.setTrimTrailingSilenceOnStopEnabled(enabled)
            }
            panel.onVADSilenceFilteringChange = { enabled in
                SharedConfig.setVADSilenceFilteringEnabled(enabled)
            }
            panel.onTraceExport = { [weak self, weak panel] in
                guard let self, let panel else { return }
                self.beginTraceExport(on: panel)
            }
        }
    }

    /// Applies a panel selection: persists it, switches the key grid, resets to
    /// the letters layout, applies the runtime primaryLanguage, and swaps the
    /// prediction stack (SymSpell + providers) to the selected language.
    private func handleLanguageSelection(_ language: KeyboardLanguage) {
        lastSigmaConvertedWord = nil  // a language switch closes the sigma revert window
        // Proceed when the selection differs from the grid OR the prediction
        // stack. They are tracked independently: at launch the grid already
        // shows the persisted language while the stack may still be English
        // (lazy Greek build) — re-selecting that language must still swap it.
        guard language != keyboardView.currentLanguage
            || language != SharedPredictionStack.shared.language else { return }
        SharedConfig.setKeyboardLanguage(language)
        keyboardView.setLanguage(language)
        layoutMode = .letters
        settingsCache.refresh()
        applyLanguageSetting()
        // Swap the prediction stack off the main thread (heavy dictionary build
        // for Greek; English is a no-op). Suggestions go cold during the swap
        // and come back when the new stack is ready.
        SharedPredictionStack.shared.switchLanguageIfNeeded(to: language) { [weak self] _ in
            DispatchQueue.main.async {
                self?.scheduleSuggestionRefresh(attribution: .unscoped)
            }
        }
        FileLogger.shared.info(.keyboard, "keyboard language switched",
                               payload: ["language": language.rawValue])
    }

    private func installOrUpdateHeightConstraint() {
        if heightConstraint == nil {
            heightConstraint = view.heightAnchor.constraint(equalToConstant: 265)
            heightConstraint?.priority = .defaultHigh
            heightConstraint?.isActive = true
        }
    }

    private func updateKeyboardHeight(for mode: UIMode) {
        installOrUpdateHeightConstraint()
        let base: CGFloat = 265
        heightConstraint?.constant = (mode == .emojiSearch) ? base + EmojiSearchOverlay.overlayHeight : base
        view.setNeedsLayout()
        view.layoutIfNeeded()
    }

    // MARK: - Mic Button

    private func handleMicButtonTap() {
        switch state {
        case .idle:
            probeActiveSessionOrOpenContainerApp()
        case .recording:
            FileLogger.shared.info(.keyboard, "Mic: .recording -> POST /stop")
            requestStop()

        case .waiting:
            FileLogger.shared.info(.keyboard, "Mic: .waiting -> POST /stop")
            requestStop()
        case .error:
            cancelOutstandingAsyncWork()
            probeActiveSessionOrOpenContainerApp()
        default:
            break   // ignore taps while openingApp/inserting
        }
    }

    private func presentKeyboardSettingsPanel() {
        keyboardView.showSettingsPanel(
            activeLanguage: settingsCache.language,
            activeVADSource: SharedConfig.vadSource(),
            trimTrailingSilenceOnStopEnabled: SharedConfig.trimTrailingSilenceOnStopEnabled(),
            vadSilenceFilteringEnabled: SharedConfig.vadSilenceFilteringEnabled()
        )
    }

    private func beginTraceExport(on panel: KeyboardSettingsPanel) {
        panel.setTraceExportInProgress(true)
        KeyboardKeystrokeTraceExporter.prepareLastFiveMinutes { [weak self, weak panel] result in
            guard let self, let panel else { return }
            panel.setTraceExportInProgress(false)

            switch result {
            case .failure:
                panel.showTraceExportFeedback("Could not read the trace. Try again.")
            case let .success(export):
                guard export.recordCount > 0 else {
                    panel.showTraceExportFeedback("No trace records were found in the last five minutes.")
                    return
                }

                let pasteboard = UIPasteboard.general
                let previousChangeCount = pasteboard.changeCount
                pasteboard.string = export.contents
                guard pasteboard.changeCount != previousChangeCount else {
                    panel.showTraceExportFeedback("The clipboard did not confirm the copy. Try again.")
                    return
                }

                panel.showTraceExportFeedback(traceExportSuccessMessage(for: export))
            }
        }
    }

    private func traceExportSuccessMessage(for export: KeystrokeTraceWindowExport) -> String {
        let recordLabel = export.recordCount == 1 ? "record" : "records"
        guard !export.hasFullWindowCoverage,
              let oldestRetainedTimestamp = export.oldestRetainedTimestamp else {
            return "Copied \(export.recordCount) trace \(recordLabel) from the last five minutes."
        }

        let timestampFormatter = ISO8601DateFormatter()
        timestampFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let oldestTimestamp = timestampFormatter.string(from: oldestRetainedTimestamp)
        let capturedAtTimestamp = timestampFormatter.string(from: export.capturedAt)
        let coveredSeconds = Int(export.coverageDuration.rounded(.down))
        let duration = coveredSeconds >= 60
            ? "\(coveredSeconds / 60) min \(coveredSeconds % 60) sec"
            : "\(coveredSeconds) sec"
        return "Copied \(export.recordCount) trace \(recordLabel). Coverage: \(duration), from \(oldestTimestamp) to \(capturedAtTimestamp) (less than five minutes)."
    }

    // MARK: - Dictation via Container App

    private func probeActiveSessionOrOpenContainerApp() {
        guard hasFullAccess else {
            state = .error("Full Access required. Settings \u{2192} General \u{2192} Keyboard \u{2192} Ritoras \u{2192} Allow Full Access.")
            return
        }

        // Lock the tap path before probing so another tap cannot open a second
        // dictation URL or stop a session twice.
        state = .openingApp
        Task { @MainActor [weak self] in
            guard let self else { return }
            let probe = await self.probeStateForAdoption()
            guard self.state == .openingApp else { return }

            guard let payload = self.freshActiveSession(from: probe) else {
                if let probe, case .noSession = probe {
                    self.pendingRequestId = nil
                }
                FileLogger.shared.debug(.keyboard, "Mic: no fresh active session; opening new dictation")
                self.openContainerAppForDictation()
                return
            }

            self.adoptActiveSession(payload)
        }
    }

    private func probeStateForAdoption() async -> LocalhostStateProbe? {
        await withCheckedContinuation { continuation in
            adoptionProbeContinuation = continuation
            adoptionProbeTask = Task { @MainActor [weak self] in
                let probe = await LocalhostClient.probeState()
                self?.finishAdoptionProbe(with: probe)
            }
            adoptionProbeTimeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: AdoptionThresholds.probeTimeoutNanoseconds)
                } catch {
                    return
                }
                self?.finishAdoptionProbe(with: nil)
            }
        }
    }

    private func finishAdoptionProbe(with probe: LocalhostStateProbe?) {
        guard let continuation = adoptionProbeContinuation else { return }
        adoptionProbeContinuation = nil
        adoptionProbeTimeoutTask?.cancel()
        adoptionProbeTimeoutTask = nil
        if case nil = probe {
            adoptionProbeTask?.cancel()
        }
        adoptionProbeTask = nil
        continuation.resume(returning: probe)
    }

    private func freshActiveSession(from probe: LocalhostStateProbe?) -> DictationPayload? {
        guard let probe,
              case let .payload(payload) = probe else { return nil }
        guard payload.status == .recording || payload.status == .transcribing else { return nil }
        let age = abs(Date().timeIntervalSince(payload.timestamp))
        guard age <= AdoptionThresholds.activePayloadFreshnessSeconds else { return nil }
        return payload
    }

    private func adoptActiveSession(_ payload: DictationPayload) {
        guard state == .openingApp else { return }

        resetDictationTrackingForNewRequest()
        locallyCancelledSessionID = nil
        pendingRequestId = payload.id
        pendingRequestStart = Date().timeIntervalSince1970
        dictationTargetDocId = safeDocumentIdentifier()
        updateRecordingInProgressUI(phase: payload.status.rawValue)

        FileLogger.shared.info(.keyboard, "Mic: adopted active dictation",
                               payload: ["id": String(payload.id.uuidString.prefix(8)),
                                         "status": payload.status.rawValue], session: .init(id: payload.id))
        startSnapshotPolling()
        startSnapshotRefreshIfNeeded(afterCurrentRefresh: true)
        requestStop()
    }

    private func openContainerAppForDictation() {
        resetDictationTrackingForNewRequest()

        let id = UUID()
        locallyCancelledSessionID = nil
        pendingRequestId = id
        FileLogger.shared.debug(.keyboard, "dictation start appgroup",
            payload: ["id": String(id.uuidString.prefix(8)),
                      "group": SharedConfig.Defaults.appGroupId,
                      "path": SharedConfig.snapshotFilePathDescription(),
                      "containerAvailable": AppGroupResolver.shared.containerAvailable], session: .init(id: id))
        pendingRequestStart = Date().timeIntervalSince1970

        // Capture the document identifier of the current text field so
        // insertDictationResult can defer the result if the field changed.
        dictationTargetDocId = safeDocumentIdentifier()

        FileLogger.shared.debug(.keyboard, "dictation start footprint",
            payload: ["id": id.uuidString, "footprint": MemoryMonitor.currentFootprint()], session: .init(id: id))

        FileLogger.shared.debug(.keyboard, "openContainerApp", payload: [
            "id": id.uuidString
        ], session: .init(id: id))

        // Build URL with id query param
        var components = URLComponents(url: SharedConfig.Defaults.dictateURL, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "id", value: id.uuidString)]
        guard let url = components.url else {
            pendingRequestId = nil
            dictationTargetDocId = nil
            state = .error("Couldn't create dictation URL.")
            return
        }

        state = .openingApp

        // Use responder chain traversal — extensionContext.open() does NOT work for keyboard extensions
        FileLogger.shared.info(.keyboard, "Opening container app for dictation",
                               payload: ["id": id.uuidString, "url": url.absoluteString], session: .init(id: id))

        let opened = openURL(url, id: id)
        if !opened {
            FileLogger.shared.error(.keyboard, "Failed to traverse responder chain",
                                    payload: ["url": url.absoluteString, "id": id.uuidString], session: .init(id: id))
            pendingRequestId = nil
            dictationTargetDocId = nil
            state = .error("Couldn't open Ritoras app. Make sure it's installed.")
        }
    }

    private func resetDictationTrackingForNewRequest() {
        serverPollTimer?.invalidate()
        serverPollTimer = nil
        serverPollUnresponsiveCount = 0
        serverPollWorkItem?.cancel()
        serverPollWorkItem = nil
        lastSeenSnapshotRevision = 0
        consecutiveSnapshotMisses = 0
        consecutiveSessionEvidenceMiss = 0
    }

    /// Opens a URL by traversing the responder chain to find UIApplication.
    /// This is the ONLY way to open URLs from a keyboard extension.
    /// extensionContext.open() does NOT work for keyboard extensions (returns false by design).
    @discardableResult
    private func openURL(_ url: URL, id: UUID) -> Bool {
        var responder: UIResponder? = self
        while let r = responder {
            if let application = r as? UIApplication {
                application.open(url, options: [:]) { [weak self] success in
                    DispatchQueue.main.async {
                        guard let self = self else { return }
                        if success {
                            FileLogger.shared.info(.keyboard, "Container app opened successfully, waiting for dictation",
                                                   payload: ["id": id.uuidString], session: .init(id: id))
                            self.startWaitingForDictation(id: id)
                        } else {
                            FileLogger.shared.error(.keyboard, "Failed to open container app",
                                                    payload: ["id": id.uuidString], session: .init(id: id))
                            self.state = .error("Couldn't open Ritoras app. Make sure it's installed.")
                        }
                    }
                }
                return true
            }
            responder = r.next
        }
        return false
    }

    private func startWaitingForDictation(id: UUID) {
        FileLogger.shared.debug(.keyboard, "darwin observer registered", payload: [
            "id": id.uuidString
        ], session: .init(id: id))

        registerStateChangedObserver()

        guard pendingRequestStart > 0 else {
            handleTimeout()
            return
        }
        scheduleWaitTimer(until: dictationWaitDeadline(for: id))
    }

    private func dictationWaitDeadline(for id: UUID) -> Date {
        if let payload = SharedConfig.snapshotFile() ?? SharedConfig.dictationSnapshot(),
           payload.id == id,
           let deadline = payload.returnToIdleDeadline,
           deadline.timeIntervalSince1970.isFinite {
            return deadline
        }
        return Date(timeIntervalSince1970: pendingRequestStart
            + SharedConfig.Defaults.dictationTimeoutSeconds)
    }

    private func scheduleWaitTimer(until deadline: Date) {
        waitTimer?.invalidate()
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else {
            handleTimeout()
            return
        }
        waitTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            DispatchQueue.main.async {
                self?.handleTimeout()
            }
        }
    }

    private func scheduleWaitTimer(from payload: DictationPayload) {
        guard pendingRequestId == payload.id,
              let deadline = payload.returnToIdleDeadline else { return }
        scheduleWaitTimer(until: deadline)
    }

    private func registerStateChangedObserver() {
        guard darwinStateChangedToken == nil else { return }
        darwinStateChangedToken = DarwinNotifier.observe(SharedConfig.Defaults.darwinStateChangedNotificationName) { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.scheduleSnapshotRefreshReplacingAppearTask()
            }
        }
    }

    private func scheduleSnapshotRefreshReplacingAppearTask() {
        appearRefreshTask?.cancel()
        appearRefreshTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            self?.startSnapshotRefreshIfNeeded(afterCurrentRefresh: true)
        }
    }

    // MARK: - App-Group Snapshot Polling

    /// Reads the current dictation snapshot from the app-group UserDefaults and
    /// returns it only if it matches `id` and carries a higher revision than
    /// `lastSeenSnapshotRevision` (preventing re-processing of stale data).
    /// Updates `lastSeenSnapshotRevision` on match so the same snapshot is not
    /// returned twice.
    private func readSharedSnapshot(for id: UUID) -> DictationPayload? {
        // Fast path: snapshot file in the app-group container.
        // Data(contentsOf:) reads committed filesystem state with no caching layer,
        // bypassing the ~1–2s cfprefsd propagation lag of UserDefaults. Any status
        // (recording, transcribing, completed, error, cancelled) may be present;
        // refreshFromSharedState dispatches by status. On any miss/stale/id-mismatch,
        // fall through to UserDefaults.
        if let filePayload = SharedConfig.snapshotFile(),
           filePayload.id == id {
            let fileRev = filePayload.revision ?? 0
            if fileRev > lastSeenSnapshotRevision {
                lastSeenSnapshotRevision = fileRev
                FileLogger.shared.debug(.keyboard, "snapshot read: hit (file fast path)",
                                        payload: ["status": filePayload.status.rawValue,
                                                  "rev": fileRev,
                                                  "id": String(filePayload.id.uuidString.prefix(8))], session: .init(id: id))
                return filePayload
            }
        }
        // Fallback: app-group UserDefaults snapshot (cfprefsd, ~1–2s propagation).
        guard let payload = SharedConfig.dictationSnapshot() else {
            FileLogger.shared.debug(.keyboard, "snapshot read: miss no snapshot", session: .init(id: id))
            return nil
        }
        guard payload.id == id else {
            FileLogger.shared.debug(.keyboard, "snapshot read: miss id mismatch",
                                    payload: ["expected": String(id.uuidString.prefix(8)),
                                              "got": String(payload.id.uuidString.prefix(8))])
            return nil
        }
        let rev = payload.revision ?? 0
        guard rev > lastSeenSnapshotRevision else {
            FileLogger.shared.debug(.keyboard, "snapshot read: miss revision stale",
                                    payload: ["lastSeen": lastSeenSnapshotRevision, "payload": rev], session: .init(id: id))
            return nil
        }
        lastSeenSnapshotRevision = rev
        FileLogger.shared.debug(.keyboard, "snapshot read: hit",
                                payload: ["status": payload.status.rawValue,
                                          "rev": rev,
                                          "id": String(payload.id.uuidString.prefix(8))], session: .init(id: id))
        return payload
    }

    /// Reads the current dictation snapshot on keyboard reappear, BYPASSING the
    /// revision guard of `readSharedSnapshot(for:)`. A concurrent Darwin-driven
    /// or appearRefreshTask `refreshFromSharedState` may have already consumed
    /// the current revision before this runs, so gating on `revision >
    /// lastSeenSnapshotRevision` would return nil and mask an in-progress
    /// recording. Still advances `lastSeenSnapshotRevision` so the poller does
    /// not reprocess the same snapshot. Terminal re-reads are deduplicated by
    /// `lastProcessedPayloadId` in `handleTerminalResult`. Used ONLY on
    /// reappear, never during continuous polling.
    private func readSharedSnapshotForReappear(for id: UUID) -> DictationPayload? {
        // Fast path: snapshot file in the app-group container.
        if let filePayload = SharedConfig.snapshotFile(),
           filePayload.id == id {
            lastSeenSnapshotRevision = max(lastSeenSnapshotRevision, filePayload.revision ?? 0)
            FileLogger.shared.debug(.keyboard, "snapshot reappear read: hit (file)",
                                    payload: ["status": filePayload.status.rawValue,
                                              "rev": filePayload.revision ?? 0,
                                              "id": String(filePayload.id.uuidString.prefix(8))], session: .init(id: id))
            return filePayload
        }
        // Fallback: app-group UserDefaults snapshot.
        guard let payload = SharedConfig.dictationSnapshot(),
              payload.id == id else {
            FileLogger.shared.debug(.keyboard, "snapshot reappear read: miss no snapshot", session: .init(id: id))
            FileLogger.shared.debug(.keyboard, "snapshot reappear miss", payload: ["group": SharedConfig.Defaults.appGroupId, "containerAvailable": AppGroupResolver.shared.containerAvailable, "id": String(id.uuidString.prefix(8))],
                                    session: .init(id: id))
            return nil
        }
        lastSeenSnapshotRevision = max(lastSeenSnapshotRevision, payload.revision ?? 0)
        FileLogger.shared.debug(.keyboard, "snapshot reappear read: hit (defaults)",
                                payload: ["status": payload.status.rawValue,
                                          "rev": payload.revision ?? 0,
                                          "id": String(payload.id.uuidString.prefix(8))], session: .init(id: id))
        return payload
    }

    /// Reads the current dictation snapshot from the app-group. Called from
    /// the snapshot poll timer and from the Darwin state-changed notification.
    /// The app-group snapshot (via `readSharedSnapshot`) is the primary channel;
    /// after 1 consecutive miss the localhost /state endpoint is polled as a
    /// fallback (container app still alive, app-group container nil under
    /// SideStore). The threshold is 1 because on SideStore the app-group
    /// container is structurally nil and cfprefsd lags ~1–2s, but the container
    /// app's in-memory payload holder is populated synchronously before the
    /// Darwin post — so localhost already holds the fresh payload on the first
    /// Darwin-driven refresh. Waiting for a second miss would let the transient
    /// `.recording` phase advance to `.transcribing`.
    private func refreshFromSharedState() async {
        guard let id = pendingRequestId else {
            return
        }
        FileLogger.shared.debug(.keyboard, "refreshFromSharedState entry",
                                payload: ["id": String(id.uuidString.prefix(8))], session: .init(id: id))

        // App-group snapshot is the PRIMARY channel
        if let payload = readSharedSnapshot(for: id) {
            applySnapshotPayload(payload, source: "appgroup")
            return
        }

        // Miss — no matching snapshot this poll cycle. Increment counter.
        consecutiveSnapshotMisses += 1
        FileLogger.shared.debug(.keyboard, "snapshot miss",
                                payload: ["consecutive": consecutiveSnapshotMisses], session: .init(id: id))

        // Localhost fallback tier: after 1 consecutive app-group miss, poll the
        // container app's localhost /state endpoint. Local and instant — the same
        // payload the app-group path would deliver (id + revision dedup identical).
        // On SideStore the app-group container is structurally nil and cfprefsd
        // lags ~1–2s, but lastPayloadHolder is populated synchronously before the
        // Darwin post, so localhost already holds the fresh payload on the first
        // Darwin-driven refresh. Waiting one more cycle would miss the transient
        // `.recording` phase.
        if consecutiveSnapshotMisses >= SnapshotThresholds.localhostFallbackMisses {
            switch await LocalhostClient.probeState(sessionID: id) {
            case .payload(let httpPayload):
                if httpPayload.id == pendingRequestId {
                    consecutiveSnapshotMisses = 0
                    consecutiveSessionEvidenceMiss = 0
                    if serverPollWorkItem != nil {
                        serverPollWorkItem?.cancel()
                        serverPollWorkItem = nil
                        currentPollTask?.cancel()
                        currentPollTask = nil
                        serverPollUnresponsiveCount = 0
                    }

                    let revision = httpPayload.revision ?? 0
                    if revision > lastSeenSnapshotRevision {
                        lastSeenSnapshotRevision = revision
                        applySnapshotPayload(httpPayload, source: "localhost")
                    }
                    return
                }
                // A different-session payload is not liveness evidence, so it
                // continues to the existing /jobs fallback.
            case .malformed:
                // App is alive but its payload failed to decode — not miss
                // evidence; fall through to the /jobs tier unchanged.
                break
            case .noSession, .unreachable:
                consecutiveSessionEvidenceMiss += 1
                if resetIfSessionLost() { return }
            }
        }

        // Start /jobs server polling if the threshold is reached and polling
        // is not already running.
        if consecutiveSnapshotMisses >= SnapshotThresholds.serverPollMisses, serverPollWorkItem == nil {
            FileLogger.shared.warn(.keyboard, "snapshot miss streak",
                payload: ["consecutive": consecutiveSnapshotMisses,
                          "id": String(id.uuidString.prefix(8)),
                          "group": SharedConfig.Defaults.appGroupId,
                          "containerAvailable": AppGroupResolver.shared.containerAvailable,
                          "path": SharedConfig.snapshotFilePathDescription()], session: .init(id: id))
            startServerPolling()
        }
    }

    /// Applies a received snapshot payload: dispatches by status, then resets
    /// the miss counter. Shared by the app-group (file + defaults) and the
    /// localhost /state fallback transports.
    private func applySnapshotPayload(_ payload: DictationPayload, source: String) {
        if payload.status == .cancelled, payload.id != pendingRequestId {
            FileLogger.shared.debug(.keyboard, "ignored cancelled snapshot for non-pending session",
                                    payload: ["id": String(payload.id.uuidString.prefix(8)),
                                              "pendingID": pendingRequestId.map { String($0.uuidString.prefix(8)) } ?? "nil"])
            return
        }
        guard !discardLocallyCancelledSnapshot(payload) else { return }
        if completedResultAwaitingFocusID == payload.id
            && (payload.status == .recording || payload.status == .transcribing) {
            FileLogger.shared.debug(.keyboard, "reject in-progress: completed retained",
                                    payload: ["id": String(payload.id.uuidString.prefix(8)),
                                              "status": payload.status.rawValue], session: .init(id: payload.id))
            return
        }
        switch payload.status {
        case .completed:
            handleTerminalResult(id: payload.id, text: payload.text, errorMessage: nil,
                                 terminalAt: payload.timestamp)
        case .error:
            handleTerminalResult(id: payload.id, text: nil,
                                 errorMessage: payload.errorMessage ?? "Transcription failed",
                                 terminalAt: payload.timestamp)
        case .cancelled:
            stopDictationTransports()
            persistDeliveryState(id: payload.id, timestamp: payload.timestamp, phase: .cleared)
            pendingRequestId = nil
            dictationTargetDocId = nil
            state = .idle
        case .recording, .transcribing:
            FileLogger.shared.info(.keyboard, "refreshFromSharedState — in-progress",
                                   payload: ["status": payload.status.rawValue], session: .init(id: payload.id))
            updateRecordingInProgressUI(phase: payload.status.rawValue)
            scheduleWaitTimer(from: payload)
        }
        consecutiveSnapshotMisses = 0
        consecutiveSessionEvidenceMiss = 0
        FileLogger.shared.debug(.keyboard, "snapshot hit",
                                payload: ["src": source,
                                          "status": payload.status.rawValue,
                                          "rev": payload.revision ?? 0,
                                          "id": String(payload.id.uuidString.prefix(8))],
                                session: .init(id: payload.id))
    }

    private func discardLocallyCancelledSnapshot(_ payload: DictationPayload) -> Bool {
        guard locallyCancelledSessionID == payload.id.uuidString else { return false }
        switch payload.status {
        case .cancelled:
            locallyCancelledSessionID = nil
        case .completed, .error, .transcribing, .recording:
            FileLogger.shared.warn(.keyboard, "ignored snapshot after local cancel",
                                   payload: ["status": payload.status.rawValue], session: .init(id: payload.id))
        }
        return true
    }

    /// Conservatively-gated silent reset for a session the keyboard positively
    /// saw as `.recording` but the container app now affirms is gone (sustained
    /// dead/no-session probes). The container app declares `UIBackgroundModes:
    /// audio`, so a live recording keeps it running and the listener answering —
    /// sustained unreachability means no recording can still be active. All
    /// conditions must hold:
    /// - `state == .recording` only — never `.waiting`, which protects the
    ///   mic-permission / pre-first-snapshot window where 204 is normal, and
    ///   the transcribing phase (`.waiting` set by `updateRecordingInProgressUI`),
    ///   where an app death mid-transcription is deliberately NOT covered by
    ///   this fast reset — it relies on the pre-existing `/jobs` tier plus the
    ///   900s timeout.
    /// - `consecutiveSessionEvidenceMiss` at threshold (~3s of dead probes)
    /// - the pending request started more than 20s ago
    /// Returns `true` when the reset fired (dictation cancelled), `false` when
    /// a guard blocked it.
    @discardableResult
    private func resetIfSessionLost() -> Bool {
        guard state == .recording,
              consecutiveSessionEvidenceMiss >= SnapshotThresholds.sessionLostMisses else { return false }
        let age = pendingRequestStart > 0 ? Date().timeIntervalSince1970 - pendingRequestStart : 0
        guard age > 20 else { return false }
        FileLogger.shared.warn(.keyboard, "session lost — resetting to idle",
                               payload: ["id": String(pendingRequestId?.uuidString.prefix(8) ?? "nil"),
                                         "misses": consecutiveSessionEvidenceMiss])
        cancelDictation()
        return true
    }

    /// Starts a 0.5s repeating timer that calls `refreshFromSharedState`.
    /// Uses `DispatchSourceTimer` (negligible memory overhead) instead of
    /// `Timer` to avoid RunLoop coupling in the keyboard extension.
    /// This is a safety net against dropped Darwin notifications.
    private func startSnapshotPolling() {
        stopSnapshotPolling()
        // Snapshot poll runs until the dictation resolves or the 900s dictation timeout fires.
        // /jobs server polling starts after 6 polls without a fresh snapshot
        // revision and without matching localhost liveness evidence.
        // First fire is at +0.2s to catch an in-flight terminal result quickly
        // after wake (viewDidAppear already did an immediate refresh), then
        // settles to the normal 0.5s cadence.
        let initialDelay: TimeInterval = 0.2
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + initialDelay, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.startSnapshotRefreshIfNeeded()
            }
        }
        timer.resume()
        snapshotPollTimer = timer
    }

    private func startSnapshotRefreshIfNeeded(afterCurrentRefresh: Bool = false) {
        guard snapshotPollRefreshTask == nil else {
            snapshotPollRefreshPending = snapshotPollRefreshPending || afterCurrentRefresh
            return
        }
        snapshotPollRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.snapshotPollRefreshTask = nil
                if self.snapshotPollRefreshPending {
                    self.snapshotPollRefreshPending = false
                    self.startSnapshotRefreshIfNeeded()
                }
            }
            await self.refreshFromSharedState()
        }
    }

    private func stopSnapshotPolling() {
        snapshotPollTimer?.cancel()
        snapshotPollTimer = nil
        snapshotPollRefreshPending = false
        snapshotPollRefreshTask?.cancel()
    }

    /// Shared terminal handler for both app-group and localhost result paths.
    /// Uses `lastProcessedPayloadId` for idempotency across transports — once
    /// a payload ID is processed, no other path will re-insert or re-state it.
    /// Text takes priority: if non-empty, inserts and transitions via
    /// `insertDictationResult`. Otherwise transitions to the error state
    /// (preventing silent hangs from empty-text results).
    @MainActor
    private func handleTerminalResult(id: UUID, text: String?, errorMessage: String?, terminalAt: Date = Date()) {
        guard locallyCancelledSessionID != id.uuidString else {
            FileLogger.shared.warn(.keyboard, "ignored terminal result after local cancel",
                                   payload: ["id": String(id.uuidString.prefix(8))], session: .init(id: id))
            return
        }
        if let text, !text.isEmpty {
            guard let fieldId = safeDocumentIdentifier(), fieldId != Self.noFieldDocumentId else {
                if pendingRequestId == id {
                    completedResultAwaitingFocusID = id
                    tracePendingDictationID = nil
                    waitTimer?.invalidate()
                    waitTimer = nil
                    serverPollWorkItem?.cancel()
                    serverPollWorkItem = nil
                    currentPollTask?.cancel()
                    currentPollTask = nil
                }
                followMeAwaitingFocus = true
                state = .idle
                return
            }
        }
        var ring = FollowMeConsumedIDRing(ids: consumedPayloadIDs.isEmpty
            ? FollowMeConsumedIDRing.legacySeed(lastProcessedPayloadId?.uuidString).ids
            : consumedPayloadIDs)
        guard !ring.contains(id.uuidString) else { return }
        ring.append(id.uuidString)
        consumedPayloadIDs = ring.ids
        lastProcessedPayloadId = id
        persistDeliveryState(id: id, timestamp: terminalAt, phase: .claimed)
        stopDictationTransports()
        if let text = text, !text.isEmpty {
            insertDictationResult(text: text, id: id, terminalAt: terminalAt)
        } else {
            let belongsToPendingRequest = pendingRequestId == id
            SharedConfig.clearSnapshotFile()
            SharedConfig.clearDictationSnapshot()
            persistDeliveryState(id: id, timestamp: terminalAt, phase: .cleared)
            pendingRequestId = nil
            dictationTargetDocId = nil
            if belongsToPendingRequest {
                state = .error(errorMessage ?? "Transcription failed")
            } else {
                FileLogger.shared.info(.keyboard, "follow-me terminal failure consumed",
                                        payload: ["id": String(id.uuidString.prefix(8))], session: .init(id: id))
            }
        }
    }

    /// Updates the recording-in-progress UI based on the phase string.
    /// This is the Symptom 4 fix: transitions from `.idle` to `.waiting` when
    /// the server reports "recording" or "transcribing", so the mic button
    /// shows the active state without waiting for a localhost response.
    private func updateRecordingInProgressUI(phase: String) {
        if let completedID = completedResultAwaitingFocusID,
           completedID == pendingRequestId {
            return
        }
        switch phase {
        case "recording":
            state = .recording
        case "transcribing":
            state = .waiting
        case "idle", "done", "error":
            // Don't change state here — handleTerminalResult handles terminal states
            break
        default:
            // Treat any unrecognized non-terminal phase as in-flight rather than
            // leaving the UI stuck in a stale state.
            state = .waiting
        }
    }

    private func handleTimeout() {
        if let completedID = completedResultAwaitingFocusID,
           completedID == pendingRequestId {
            waitTimer?.invalidate()
            waitTimer = nil
            return
        }
        FileLogger.shared.warn(.keyboard, "Dictation timed out",
                               payload: ["pendingRequestId": pendingRequestId?.uuidString ?? "nil"])
        stopDictationTransports()
        // Backspace auto-repeat has no dictation-state guard, so a timeout during a
        // held backspace would leave backspaceTimer firing deleteBackward() into the
        // next focused field. Tear it down here (teardown-full-cleanup skill).
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        backspacePhase = nil
        backspaceSingleCharCount = 0
        backspaceNilContextRetries = 0
        waitTimer = nil
        pendingRequestId = nil
        dictationTargetDocId = nil
        state = .error("Dictation timed out. Try again.")
    }

    // MARK: - Pending Dictation (Recovery on Keyboard Reappear)

    private func reconcilePendingDictationOnReappear(id: UUID) async {
        guard pendingRequestId == id else { return }
        FileLogger.shared.info(.keyboard, "recovery reappear", payload: ["id": String(id.uuidString.prefix(8))],
                               session: .init(id: id))
        switch await LocalhostClient.probeState(sessionID: id) {
        case .payload(let payload):
            guard pendingRequestId == id else { return }
            guard payload.id == id else {
                FileLogger.shared.debug(.keyboard, "recovery mismatch", payload: ["id": String(id.uuidString.prefix(8))])
                clearStalePendingDictation(id: id)
                return
            }
            guard !discardLocallyCancelledSnapshot(payload) else { return }
            if completedResultAwaitingFocusID == id
                && (payload.status == .recording || payload.status == .transcribing) {
                FileLogger.shared.debug(.keyboard, "reject in-progress: completed retained",
                                        payload: ["id": String(id.uuidString.prefix(8)),
                                                  "status": payload.status.rawValue], session: .init(id: id))
                return
            }
            if let revision = payload.revision {
                lastSeenSnapshotRevision = max(lastSeenSnapshotRevision, revision)
            }
            applySnapshotPayload(payload, source: "localhost-reappear")
            guard pendingRequestId == id else { return }
            checkForPendingDictation(
                snapshotAlreadyReconciled: true,
                completedResultAwaitingFocus: payload.status == .completed)
        case .noSession:
            guard pendingRequestId == id else { return }
            let snapshot = readSharedSnapshotForReappear(for: id)
            if completedResultAwaitingFocusID == id,
               let snapshot,
               (snapshot.status == .recording || snapshot.status == .transcribing) {
                FileLogger.shared.debug(.keyboard, "reject in-progress: completed retained",
                                        payload: ["id": String(id.uuidString.prefix(8)),
                                                  "status": snapshot.status.rawValue], session: .init(id: id))
                return
            }
            if let snapshot,
               snapshot.status == .completed || snapshot.status == .error || snapshot.status == .cancelled {
                applySnapshotPayload(snapshot, source: "appgroup-reappear")
                return
            }
            if snapshot == nil,
               state == .idle || state == .openingApp {
                checkForPendingDictation()
                return
            }
            pendingRequestId = nil
            dictationTargetDocId = nil
            stopDictationTransports()
            state = .idle
            FileLogger.shared.info(.keyboard, "recovery no session -> idle", payload: ["id": String(id.uuidString.prefix(8))],
                                   session: .init(id: id))
        case .malformed, .unreachable:
            checkForPendingDictation()
        }
    }

    private func checkForPendingDictation(
        snapshotAlreadyReconciled: Bool = false,
        completedResultAwaitingFocus: Bool = false
    ) {
        guard let id = pendingRequestId else {
            state = .idle
            return
        }
        let preservingCompletedResult = completedResultAwaitingFocus
            || completedResultAwaitingFocusID == id
        FileLogger.shared.info(.keyboard, "Resuming pending dictation",
                               payload: ["pendingRequestId": id.uuidString], session: .init(id: id))

        // Read the snapshot to set the correct initial state instead of
        // defaulting to .waiting, which masks the recording phase. Uses the
        // reappear reader (revision-agnostic) because the appear refresh may
        // have already consumed the current revision.
        if snapshotAlreadyReconciled || preservingCompletedResult {
            // The localhost response already reconciled the current request.
        } else if let payload = readSharedSnapshotForReappear(for: id) {
            guard !discardLocallyCancelledSnapshot(payload) else { return }
            FileLogger.shared.info(.keyboard, "checkForPendingDictation snapshot",
                                   payload: ["status": payload.status.rawValue,
                                             "rev": payload.revision ?? 0], session: .init(id: id))
            switch payload.status {
            case .recording, .transcribing:
                updateRecordingInProgressUI(phase: payload.status.rawValue)
                scheduleWaitTimer(from: payload)
                guard pendingRequestId == id else { return }
            case .completed:
                handleTerminalResult(id: payload.id, text: payload.text, errorMessage: nil,
                                     terminalAt: payload.timestamp)
                return
            case .error:
                handleTerminalResult(id: payload.id, text: nil,
                                     errorMessage: payload.errorMessage ?? "Transcription failed",
                                     terminalAt: payload.timestamp)
                return
            case .cancelled:
                stopDictationTransports()
                pendingRequestId = nil
                dictationTargetDocId = nil
                state = .idle
                return
            }
        } else {
            if snapshotHasDifferentPendingID(from: id) {
                clearStalePendingDictation(id: id)
                return
            }
            FileLogger.shared.debug(.keyboard,
                "checkForPendingDictation — no snapshot for id; defaulting to .waiting",
                payload: ["priorState": String(describing: state)], session: .init(id: id))
            guard pendingRequestStart > 0 else {
                FileLogger.shared.info(.keyboard, "recovery missing start -> timeout", payload: ["id": String(id.uuidString.prefix(8))],
                                       session: .init(id: id))
                handleTimeout()
                return
            }
            let remaining = dictationWaitDeadline(for: id).timeIntervalSinceNow
            guard remaining > 0 else {
                FileLogger.shared.info(.keyboard, "recovery deadline elapsed -> timeout", payload: ["id": String(id.uuidString.prefix(8))],
                                       session: .init(id: id))
                handleTimeout()
                return
            }
            state = .waiting
            FileLogger.shared.debug(.keyboard, "recovery waiting", payload: ["id": String(id.uuidString.prefix(8)), "remainingSec": Int(remaining)],
                                    session: .init(id: id))
        }

        // Re-register the state-changed Darwin observer (it was torn down in viewWillDisappear).
        if darwinStateChangedToken == nil {
            darwinStateChangedToken = DarwinNotifier.observe(SharedConfig.Defaults.darwinStateChangedNotificationName) { [weak self] in
                DispatchQueue.main.async { [weak self] in
                    self?.scheduleSnapshotRefreshReplacingAppearTask()
                }
            }
        }

        // Start snapshot polling.
        startSnapshotPolling()

        // Recreate the waitTimer if it was invalidated in viewWillDisappear.
        // Use the app-published deadline when available, otherwise the original timeout.
        if preservingCompletedResult {
            waitTimer?.invalidate()
            waitTimer = nil
        } else if waitTimer == nil, pendingRequestStart > 0 {
            scheduleWaitTimer(until: dictationWaitDeadline(for: id))
        } else if waitTimer == nil {
            handleTimeout()
        }

    }

    /// Tears down every active result-transport (timers + Darwin observer) so that
    /// once one path resolves the dictation, no competing path re-inserts the text.
    private func stopDictationTransports() {
        currentPollTask?.cancel()
        currentPollTask = nil
        waitTimer?.invalidate()
        pollTimer?.invalidate()
        serverPollTimer?.invalidate()
        darwinStateChangedToken = nil
        serverPollWorkItem?.cancel()
        serverPollWorkItem = nil
        stopSnapshotPolling()
    }

    private func snapshotHasDifferentPendingID(from id: UUID) -> Bool {
        let fileSnapshot = SharedConfig.snapshotFile()
        let defaultsSnapshot = SharedConfig.dictationSnapshot()
        if fileSnapshot?.id == id || defaultsSnapshot?.id == id { return false }
        return fileSnapshot != nil || defaultsSnapshot != nil
    }

    private func clearStalePendingDictation(id: UUID) {
        FileLogger.shared.info(.keyboard, "recovery stale pending -> idle", payload: ["id": String(id.uuidString.prefix(8))],
                               session: .init(id: id))
        pendingRequestId = nil
        dictationTargetDocId = nil
        stopDictationTransports()
        state = .idle
    }

    /// Cancels the common subset of outstanding async work across both
    /// viewWillDisappear and deinit. Does NOT touch Darwin tokens, which stay
    /// alive across disappear and are nilled only in deinit.
    private func cancelOutstandingAsyncWork() {
        // Timers
        waitTimer?.invalidate()
        waitTimer = nil
        pollTimer?.invalidate()
        pollTimer = nil
        serverPollTimer?.invalidate()
        serverPollTimer = nil

        // DispatchWorkItems
        serverPollWorkItem?.cancel()
        serverPollWorkItem = nil
        errorResetWorkItem?.cancel()
        errorResetWorkItem = nil
        suggestionRefreshWorkItem?.cancel()
        suggestionRefreshWorkItem = nil
        lastSuggestionRefreshContextToken = nil
        deferredKeystrokeWorkItem?.cancel()
        deferredKeystrokeWorkItem = nil

        // Invalidate any background autocorrect compute that already started
        // (an executing DispatchWorkItem cannot be cancelled) so it drops at
        // the main-hop.
        keystrokeEpoch &+= 1
        recentWordBuffer.clear()

        // Greek final-sigma revert tracking is session-scoped; a teardown
        // closes the window.
        lastSigmaConvertedWord = nil

        // URLSessionDataTask
        currentPollTask?.cancel()
        currentPollTask = nil

        // Backspace state
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        backspacePhase = nil
        backspaceSingleCharCount = 0
        backspaceNilContextRetries = 0

        // Snapshot polling
        stopSnapshotPolling()

        // Stored Tasks (supersession-by-cancellation)
        appearRefreshTask?.cancel()
        appearRefreshTask = nil

        // Suggestion lookup (releases the engine-capturing work item)
        keyboardView?.cancelSuggestionLookup()
        keyboardServicesSuggestionCoordinator.cancelPendingRequests()
    }

    private func startKeyboardServicesSnapshotPolling() {
        guard settingsCache.serverSuggestionSettings.enabled,
              keyboardView?.window != nil,
              keyboardServicesSnapshotPollTimer == nil else {
            return
        }
        keyboardServicesSnapshotPollTimer = Timer.scheduledTimer(
            withTimeInterval: 0.5,
            repeats: true
        ) { [weak self] _ in
            self?.refreshKeyboardServicesPinSnapshot()
        }
    }

    private func stopKeyboardServicesSnapshotPolling() {
        keyboardServicesSnapshotPollTimer?.invalidate()
        keyboardServicesSnapshotPollTimer = nil
    }

    private func refreshKeyboardServicesPinSnapshot() {
        guard settingsCache.serverSuggestionSettings.enabled else {
            stopKeyboardServicesSnapshotPolling()
            keyboardServicesSuggestionCoordinator.cancelPendingRequests()
            keyboardServicesSuggestionCoordinator.updateSnapshot(nil, configuredServers: [])
            keyboardView?.setServerSuggestionSnapshotRevision(nil)
            return
        }

        let snapshot = KeyboardServicesPinSnapshotStore.snapshot()
        let changed = keyboardServicesSuggestionCoordinator.updateSnapshot(
            snapshot,
            configuredServers: SharedConfig.load().servers
        )

        if changed {
            let activeRevision = keyboardServicesSuggestionCoordinator.activeSnapshotRevision
            keyboardView?.setServerSuggestionSnapshotRevision(activeRevision)
            if activeRevision != nil, keyboardView?.window != nil {
                scheduleSuggestionRefresh(attribution: .unscoped)
            }
        }
        startKeyboardServicesSnapshotPolling()
    }

    /// Cancels the current dictation: stops all polling, clears the pending
    /// request (both in-memory and UserDefaults), and resets the keyboard to
    /// idle. This is a local-only operation — it does NOT attempt to notify
    /// the container app (which may be crashed). The container app cleans up
    /// via its own timeout/error handling.
    private func cancelDictation() {
        stopDictationTransports()
        FileLogger.shared.debug(.keyboard, "Dictation cancelled by user",
                                payload: ["pendingRequestId": pendingRequestId?.uuidString ?? "nil"],
                                session: pendingRequestId.map { .init(id: $0) })
        pendingRequestId = nil
        dictationTargetDocId = nil
        state = .idle
    }

    /// Requests the container app to stop dictation via POST /stop. The
    /// app-group pipeline delivers the terminal phase; no local state change
    /// happens here — the dots keep showing until the transcript lands.
    private func requestStop() {
        let sessionID = pendingRequestId
        FileLogger.shared.info(.keyboard, "Mic: requesting stop via /stop",
                               payload: ["id": sessionID.map { String($0.uuidString.prefix(8)) } ?? "nil"],
                               session: sessionID.map { .init(id: $0) })
        guard !stopRequestInFlight else { return }
        stopRequestInFlight = true
        Task { @MainActor [weak self] in
            defer { self?.stopRequestInFlight = false }
            let ok = await LocalhostClient.postStop(sessionID: sessionID)
            guard let self = self else { return }
            guard self.pendingRequestId == sessionID else { return }
            guard ok else {
                // A failed stop leaves the app's session status unknown. Keep
                // tracking it so the next mic tap can probe and retry safely.
                guard self.state == .recording || self.state == .waiting else { return }
                FileLogger.shared.warn(.keyboard, "POST /stop failed — session may still be active",
                                       session: sessionID.map { .init(id: $0) })
                self.state = .error("Couldn't stop dictation. Tap the mic to check again.")
                return
            }
            // App-group pipeline drives the terminal state; nothing to do here.
        }
    }

    /// Resets the keyboard immediately, then asks the container app to stop
    /// via POST /cancel.
    private func requestCancel() {
        guard !cancelRequestInFlight,
              (state == .recording || state == .waiting) else { return }
        guard let sessionID = pendingRequestId else {
            cancelDictation()
            return
        }
        cancelRequestInFlight = true
        locallyCancelledSessionID = sessionID.uuidString
        SharedConfig.setPendingDictationCancel(sessionID)
        cancelDictation()
        FileLogger.shared.info(.keyboard, "Mic: requesting cancel via /cancel", session: .init(id: sessionID))
        Task { @MainActor [weak self] in
            defer { self?.cancelRequestInFlight = false }
            let ok = await LocalhostClient.postCancel(sessionID: sessionID)
            guard let self = self else { return }
            guard ok else {
                FileLogger.shared.warn(.keyboard, "POST /cancel failed — keyboard remains idle",
                                       session: .init(id: sessionID))
                return
            }
        }
    }

    /// Reads `textDocumentProxy.documentIdentifier` without trapping.
    ///
    /// `documentIdentifier` is declared `UUID` (nonnull) in Swift, but the
    /// underlying Objective-C `NSUUID *` is nil during keyboard transitions,
    /// field switches, and rapid controller recycling (a UIKit annotation bug
    /// shipped since iOS 16). Direct access traps in
    /// `UUID._unconditionallyBridgeFromObjectiveC` with `brk 1` (SIGTRAP).
    /// KVC reads the `NSUUID` as an optional and returns nil instead. Callers
    /// treat nil as "keyboard transitional" and defer the result — the same
    /// shape as the existing `view.window == nil` deferral.
    /// A zero UUID means "no focused field": the proxy exists but has no
    /// backing document. This differs from nil, which means the identity is
    /// not yet readable during a transitional keyboard state.
    private static let noFieldDocumentId = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    private func safeDocumentIdentifier() -> UUID? {
        guard let nsObject = textDocumentProxy as? NSObject,
              let nsUuid = nsObject.value(forKey: "documentIdentifier") as? NSUUID else {
            return nil
        }
        return UUID(uuidString: nsUuid.uuidString)
    }

    /// Inserts the transcribed text, clears the pending request, and resets the
    /// keyboard to idle. Centralizes the shared insert+reset flow and guarantees
    /// every other transport is stopped first (prevents double-insert now that the
    /// Darwin observer and server polling can run concurrently on resume).
    private func insertDictationResult(text: String, id: UUID, terminalAt: Date) {
        FileLogger.shared.debug(.keyboard, "dictation stop footprint",
             payload: ["footprint": MemoryMonitor.currentFootprint()], session: .init(id: id))

        let totalElapsed = pendingRequestStart > 0
            ? (Date().timeIntervalSince1970 - pendingRequestStart) * 1000 : 0
        FileLogger.shared.debug(.keyboard, "insert elapsed",
                                payload: ["total_elapsed_ms": totalElapsed], session: .init(id: id))
        FileLogger.shared.info(.keyboard, "insert", payload: [
            "id": id.uuidString,
            "length": text.count,
            "total_elapsed_ms": totalElapsed
        ], session: .init(id: id))

        // Active emoji-search recovery: if the insertion target is the internal emoji
        // search field, redirect to the host app and exit search mode so the dictation
        // result reaches the intended text field.
        if inputTarget != .hostApp {
            FileLogger.shared.warn(.keyboard, "Dictation result arrived while inputTarget != .hostApp — recovering",
                                   payload: ["inputTarget": String(describing: inputTarget)], session: .init(id: id))
            inputTarget = .hostApp
            keyboardView.emojiSearchOverlay.searchField.resignFirstResponder()
            if uiMode == .emojiSearch {
                uiMode = .emoji
            }
        }

        // Safe accessor: documentIdentifier is nonnull in Swift but nil during
        // keyboard transitions (UIKit bug) — direct access traps. Nil here means
        // the keyboard is transitional even though view.window != nil. Defer the
        // result so it flushes when the user taps into a field.
        guard let currentDocId = safeDocumentIdentifier(), currentDocId != Self.noFieldDocumentId else {
            followMeAwaitingFocus = true
            stopDictationTransports()
            pendingRequestId = nil
            dictationTargetDocId = nil
            return
        }

        // No-field gate: if there is genuinely no focused text field (zero UUID),
        // defer the result so it can be inserted when the user taps into a field.
        let target = dictationTargetDocId == nil || dictationTargetDocId == currentDocId ? "original" : "follow-me"

        FileLogger.shared.info(.keyboard, "insertDictationResult entry",
                               payload: ["length": text.count, "preview": String(text.prefix(30))],
                               session: .init(id: id))
        stopDictationTransports()
        pendingRequestId = nil
        dictationTargetDocId = nil
        if text.isEmpty {
            state = .error("Nothing was heard. Try again.")
            return
        }
        state = .inserting
        persistDeliveryState(id: id, timestamp: terminalAt, phase: .insertionIntent)
        textDocumentProxy.insertText(normalizedDictationInsertion(of: text))
        SharedConfig.clearSnapshotFile()
        SharedConfig.clearDictationSnapshot()
        persistDeliveryState(id: id, timestamp: terminalAt, phase: .cleared)
        followMeAwaitingFocus = false
        FileLogger.shared.info(.keyboard, "Inserted dictation",
                               payload: ["length": text.count, "preview": String(text.prefix(30))],
                               session: .init(id: id))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            FileLogger.shared.debug(.keyboard, "Dictation insertion complete, resetting to idle",
                                    session: .init(id: id))
            self?.state = .idle
        }
    }

    // MARK: - Follow-me delivery inbox

    @MainActor
    private func followMeInboxCheck(reason: String) {
        let payload = SharedConfig.snapshotFile() ?? SharedConfig.dictationSnapshot()
        guard let payload else {
            FileLogger.shared.debug(.keyboard, "follow-me inbox empty")
            return
        }
        guard !discardLocallyCancelledSnapshot(payload) else { return }
        let status: FollowMeDeliveryGate.TerminalStatus
        switch payload.status {
        case .completed: status = .completed
        case .error: status = .error
        case .cancelled: status = .cancelled
        case .recording, .transcribing:
            guard pendingRequestId != nil else { return }
            return
        }
        let ring = FollowMeConsumedIDRing(ids: consumedPayloadIDs.isEmpty
            ? FollowMeConsumedIDRing.legacySeed(lastProcessedPayloadId?.uuidString).ids
            : consumedPayloadIDs)
        let fieldId = safeDocumentIdentifier()
        let hasRealField = fieldId != nil && fieldId != Self.noFieldDocumentId
        // Preserve the former default now that the delivery window is no longer tunable.
        let deliveryWindowSeconds = 120
        let decision = FollowMeDeliveryGate.decide(
            id: payload.id, status: status, terminalAt: payload.timestamp, now: Date(),
            windowSeconds: deliveryWindowSeconds, consumedIDs: ring.ids,
            matchesPendingRequest: pendingRequestId == payload.id,
            hasRealField: hasRealField)
        FileLogger.shared.debug(.keyboard, "follow-me decision", payload: [
            "id": String(payload.id.uuidString.prefix(8)), "verdict": String(describing: decision),
            "ageSec": Int(Date().timeIntervalSince(payload.timestamp)),
            "windowSec": deliveryWindowSeconds,
            "pendingMatch": pendingRequestId == payload.id
        ], session: .init(id: payload.id))
        switch decision {
        case .deliver:
            if payload.status == .cancelled {
                var updatedRing = ring
                updatedRing.append(payload.id.uuidString)
                consumedPayloadIDs = updatedRing.ids
                lastProcessedPayloadId = payload.id
                persistDeliveryState(id: payload.id, timestamp: payload.timestamp, phase: .cleared)
                pendingRequestId = nil
                SharedConfig.clearSnapshotFile()
                SharedConfig.clearDictationSnapshot()
                followMeAwaitingFocus = false
                return
            }
            let age = Date().timeIntervalSince(payload.timestamp)
            let target = dictationTargetDocId == nil || dictationTargetDocId == fieldId ? "original" : "follow-me"
            followMeAwaitingFocus = false
            handleTerminalResult(id: payload.id, text: payload.text, errorMessage: payload.errorMessage,
                                 terminalAt: payload.timestamp)
            FileLogger.shared.info(.keyboard, "follow-me delivered", payload: [
                "id": String(payload.id.uuidString.prefix(8)), "length": payload.text?.count ?? 0,
                "age": age, "reason": reason, "target": target
            ], session: .init(id: payload.id))
        case .waitNoField:
            followMeAwaitingFocus = true
            FileLogger.shared.debug(.keyboard, "follow-me waiting for focus", payload: ["id": String(payload.id.uuidString.prefix(8))],
                                    session: .init(id: payload.id))
        case .dropConsumed:
            FileLogger.shared.debug(.keyboard, "follow-me duplicate consumed", payload: ["id": String(payload.id.uuidString.prefix(8))],
                                    session: .init(id: payload.id))
        case .dropExpired:
            FileLogger.shared.info(.keyboard, "follow-me expired", payload: ["id": String(payload.id.uuidString.prefix(8))],
                                   session: .init(id: payload.id))
        }
    }

    // MARK: - Server Polling (Works when app is backgrounded)

    /// Polls with adaptive backoff: fast (0.3s) for the first 5 polls to catch
    /// quick results, then backs off to 1.2s to limit server load. Each cycle
    /// polls the Whisper /jobs/{id} endpoint directly.
    private func startServerPolling() {
        serverPollCount = 0
        serverPollUnresponsiveCount = 0
        serverPollWorkItem?.cancel()
        serverPollWorkItem = nil
        scheduleNextServerPoll()
    }

    /// Schedules the next server poll with an adaptive interval:
    /// - 0.3s for polls 0-4 (first ~1.5s total) — catches most results sooner.
    /// - 1.2s for poll 5+ — limits server load for long-running transcriptions.
    /// Cancels itself via the `pendingRequestId` guard when the request resolves.
    private func scheduleNextServerPoll() {
        guard pendingRequestId != nil else { return }
        let interval: TimeInterval = serverPollCount < 5 ? 0.3 : 1.2
        let workItem = DispatchWorkItem { [weak self] in
            self?.performServerPollCycle()
        }
        serverPollWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: workItem)
    }

    /// One cycle of server polling. Increments the poll counter, polls
    /// the Whisper /jobs/{id} endpoint directly (source of truth), then
    /// schedules the next poll. Cancellation is handled by the
    /// `pendingRequestId` guard in `scheduleNextServerPoll`.
    private func performServerPollCycle() {
        guard let id = pendingRequestId else { return }
        if completedResultAwaitingFocusID == id {
            serverPollWorkItem?.cancel()
            serverPollWorkItem = nil
            return
        }
        serverPollCount += 1
        serverPollUnresponsiveCount += 1

        if serverPollUnresponsiveCount >= 120 {  // ~140s of unresponsive polls
            FileLogger.shared.warn(.keyboard, "jobs recovery exhausted", payload: ["id": String(id.uuidString.prefix(8)), "poll": serverPollCount],
                                   session: .init(id: id))
            stopDictationTransports()
            serverPollWorkItem?.cancel()
            serverPollWorkItem = nil
            FileLogger.shared.warn(.keyboard, "Server polling timed out (120 unresponsive cycles)",
                                   payload: ["pendingRequestId": pendingRequestId?.uuidString ?? "nil",
                                             "serverPollUnresponsiveCount": serverPollUnresponsiveCount],
                                   session: .init(id: id))
            pendingRequestId = nil
            dictationTargetDocId = nil
            state = .error("Dictation timed out. Try again.")
            return
        }

        // Whisper /jobs/{id} direct (source of truth).
        if serverPollCount == 1 || serverPollCount == 6 {
            FileLogger.shared.debug(.keyboard, "jobs recovery poll tier", payload: ["id": String(id.uuidString.prefix(8)), "poll": serverPollCount],
                                    session: .init(id: id))
        }
        pollWhisperJobStatus(id: id)

        scheduleNextServerPoll()
    }



    /// One-shot HTTP GET to Whisper's /jobs/{id} endpoint (source of truth).
    /// On terminal status (ready/failed), resolves the dictation directly.
    /// On non-terminal status (pending/transcribing/404/error), returns
    /// silently — the next poll cycle will retry.
    private func pollWhisperJobStatus(id: UUID) {
        let config = SharedConfig.load()
        let pendingPayload = SharedConfig.snapshotFile()
            .flatMap { $0.id == id ? $0 : nil }
            ?? SharedConfig.dictationSnapshot().flatMap { $0.id == id ? $0 : nil }
        let payloadServer = pendingPayload.flatMap { payload -> String? in
            guard let server = payload.server,
                  !server.isEmpty,
                  let serverURL = URL(string: server),
                  let scheme = serverURL.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  let host = serverURL.host,
                  !host.isEmpty else { return nil }
            return server
        }
        // The matching payload records the host used by this dictation. For
        // legacy or unusable payload values, keep the existing validated fallback.
        let selected = SharedConfig.selectedServer().flatMap { s -> String? in
            config.servers.contains(s) ? s : nil
        }
        guard let server = payloadServer ?? selected ?? config.servers.first else { return }
        guard let url = URL(string: "\(server)/jobs/\(id.uuidString.lowercased())") else { return }

        FileLogger.shared.debug(.network, "poll job direct", payload: [
            "server": server,
            "jobId": id.uuidString.lowercased(),
            "source": payloadServer != nil ? "payload" : "fallback"
        ], session: .init(id: id))

        currentPollTask?.cancel()
        var request = URLRequest(url: url)
        WhisperClient.applyAuth(to: &request)
        request.timeoutInterval = SharedConfig.AsyncTranscription.pollRequestTimeout
        let task = SessionHolder.shared.get().dataTask(with: request) { [weak self] data, response, error in
            guard let self = self else { return }
            let httpT0 = Date()
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0

            DispatchQueue.main.async {
                guard self.pendingRequestId == id,
                      self.serverPollWorkItem != nil,
                      self.completedResultAwaitingFocusID != id else { return }

                // 404 — job not found yet; keep polling.
                if statusCode == 404 {
                    FileLogger.shared.debug(.network, "poll job: 404, retrying next cycle",
                                            payload: ["statusCode": statusCode,
                                                      "jobId": id.uuidString.lowercased()],
                                            session: .init(id: id))
                    return
                }

                if statusCode == 401 {
                    self.stopDictationTransports()
                    FileLogger.shared.error(.network, "poll job: server rejected API key",
                                            payload: ["jobId": id.uuidString.lowercased()], session: .init(id: id))
                    self.pendingRequestId = nil
                    self.dictationTargetDocId = nil
                    self.state = .error("Server rejected the API key. Update it in the Ritoras app.")
                    return
                }

                // Superseded by the next poll cycle.
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    return
                }

                if error != nil {
                    FileLogger.shared.debug(.network, "poll job: network error, retrying next cycle",
                                            payload: ["statusCode": statusCode,
                                                      "error": error?.localizedDescription ?? "nil",
                                                      "jobId": id.uuidString.lowercased()],
                                            session: .init(id: id))
                    return
                }

                guard let data = data else {
                    FileLogger.shared.debug(.network, "poll job: empty response, retrying next cycle",
                                            payload: ["jobId": id.uuidString.lowercased()], session: .init(id: id))
                    return
                }

                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    FileLogger.shared.debug(.network, "poll job: unparseable body, retrying next cycle",
                                            payload: ["jobId": id.uuidString.lowercased(),
                                                      "bodyPreview": String(data: data, encoding: .utf8).map { String($0.prefix(100)) } ?? "?"],
                                                      session: .init(id: id))
                    return
                }

                let status = json["status"] as? String ?? "none"
                let text = json["text"] as? String
                let elapsed = Date().timeIntervalSince(httpT0) * 1000

                FileLogger.shared.debug(.keyboard, "poll job response", payload: [
                    "statusCode": statusCode,
                    "elapsed_ms": elapsed,
                    "status": status,
                    "hasText": text != nil ? "yes" : "no",
                    "jobId": id.uuidString.lowercased()
                ], session: .init(id: id))

                switch status {
                case "ready":
                    guard self.pendingRequestId != nil else { return }
                    FileLogger.shared.info(.network, "poll job: status=ready",
                                           payload: ["id": String(id.uuidString.prefix(8)), "jobId": id.uuidString.lowercased(),
                                                     "textLength": text?.count ?? 0], session: .init(id: id))
                    self.handleTerminalResult(id: id, text: text, errorMessage: nil)

                case "failed":
                    guard self.pendingRequestId != nil else { return }
                    FileLogger.shared.info(.network, "poll job: status=failed",
                                           payload: ["id": String(id.uuidString.prefix(8)), "jobId": id.uuidString.lowercased()],
                                           session: .init(id: id))
                    self.handleTerminalResult(id: id, text: nil, errorMessage: "Transcription failed.")

                case "pending", "transcribing":
                    self.serverPollUnresponsiveCount = 0
                    FileLogger.shared.debug(.network, "poll job: still processing",
                                            payload: ["status": status, "jobId": id.uuidString.lowercased()],
                                            session: .init(id: id))
                    // Next poll cycle will retry

                default:
                    FileLogger.shared.debug(.network, "poll job: unexpected status, retrying next cycle",
                                            payload: ["status": status, "jobId": id.uuidString.lowercased()],
                                            session: .init(id: id))
                }
            }
        }
        currentPollTask = task
        task.resume()
    }

    // MARK: - Error Auto-Reset

    private func scheduleErrorReset() {
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if case .error = self.state {
                if self.pendingRequestId != nil {
                    guard let id = self.pendingRequestId else { return }
                    let deadline = self.dictationWaitDeadline(for: id)
                    let remaining = deadline.timeIntervalSinceNow
                    guard self.pendingRequestStart > 0, remaining > 0 else {
                        self.handleTimeout()
                        return
                    }
                    if self.waitTimer == nil {
                        self.scheduleWaitTimer(until: deadline)
                    }
                    self.state = .waiting
                } else {
                    self.state = .idle
                }
            }
        }
        errorResetWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 4.0, execute: workItem)
    }
}

// MARK: - KeyboardViewDelegate

extension KeyboardViewController: KeyboardViewDelegate {
    func keyboardView(_ view: KeyboardView, didPerform action: KeyAction) {
        // Funnel for ordinary key presses. The defer also covers any future
        // early return, so a press is never silently omitted from the window.
        let keystrokeStart = DispatchTime.now().uptimeNanoseconds
        defer {
            keystrokeCostProfiler.recordKeystroke(
                DispatchTime.now().uptimeNanoseconds - keystrokeStart
            )
        }

        switch action {
        case .insertText(let s):
            let isTriggerPunct = SharedConfig.Defaults.autocorrectTriggerPunctuation.contains(s)
            let shouldAutoCorrect = isTriggerPunct && uiMode != .emoji
            let text = applyShift(to: s)
            if shouldAutoCorrect {
                // Final-sigma conversion runs BEFORE the commit trigger lands,
                // at the same sites autocorrect-on-space evaluates the word.
                applyFinalSigmaToCommittedWord()
            } else {
                lastSigmaConvertedWord = nil  // any other keystroke clears the revert window
            }
            insertTargeted(text)
            if shouldAutoCorrect {
                recordRepeatedWordForTrigger(triggerChar: text)
                let scheduledInlineCommitContextSuffixForPunctuation = applyAutocorrectForTrigger(triggerChar: text)
                recordRecentWordForTrigger(
                    triggerChar: text,
                    scheduledInlineCommitContextSuffix: scheduledInlineCommitContextSuffixForPunctuation
                )
            }
            if shiftState == .upper {
                shiftState = .lower
            }
            recomputeAutoCap()
            scheduleSuggestionRefresh()
            if shouldAutoCorrect {
                wordOrigin.resetToTyping()
            }
            captureKeyTrace(
                action: isTriggerPunct ? .trigger : .insert,
                keyValue: text,
                flushAt: isTriggerPunct ? .triggerKey : nil
            )

        case .backspace:
            // REVERT-ON-BACKSPACE: If cursor is immediately after "corrected_word " and
            // the previous action was an autocorrect, revert instead of just deleting the space.
            if let correction = lastAutoCorrection,
               isCursorRightAfterTrailingSpaceFollowing(correction.replacement) {
                // Delete the trailing space.
                deleteTargetedBackward()
                // Delete the corrected word.
                for _ in 0..<correction.replacement.count {
                    deleteTargetedBackward()
                }
                // Re-insert the originally-typed word (NO trailing space — cursor lands mid-word).
                insertTargeted(correction.typed)
                // User rejected the autocorrect → keep their spelling (mirrors stock iOS behavior).
                LearnedWordsStore.shared.add(correction.typed)
                lastAutoCorrection = nil
                lastSigmaConvertedWord = nil  // the word region was rewritten
                wordOrigin.resetToTyping()  // user is now back to editing a .typing word
            } else if revertSigmaIfNeeded() {
                // The backspace was consumed by the final-sigma revert (ς → σ).
            } else {
                deleteTargetedBackward()
                lastAutoCorrection = nil  // any non-immediate-backspace invalidates revert
            }
            recomputeAutoCap()
            scheduleSuggestionRefresh()
            captureKeyTrace(action: .backspace)

        case .shift:
            lastSigmaConvertedWord = nil  // any other keystroke clears the revert window
            if effectiveAutoCapActive && shiftState == .lower {
                userOverrodeAutoCap = true
                refreshShiftVisual()
            } else {
                switch shiftState {
                case .lower: shiftState = .upper
                case .upper: shiftState = .locked
                case .locked: shiftState = .lower
                }
            }
            captureKeyTrace(action: .shift, keyValue: "shift")

        case .shiftLock:
            lastSigmaConvertedWord = nil  // any other keystroke clears the revert window
            shiftState = .locked
            captureKeyTrace(action: .shift, keyValue: "shift-lock")

        case .space:
            applyFinalSigmaToCommittedWord()
            insertTargeted(" ")
            recordRepeatedWordForTrigger(triggerChar: " ")
            let scheduledInlineCommitContextSuffixForSpace = applyAutocorrectForTrigger(triggerChar: " ")
            recordRecentWordForTrigger(
                triggerChar: " ",
                scheduledInlineCommitContextSuffix: scheduledInlineCommitContextSuffixForSpace
            )
            recomputeAutoCap()
            scheduleSuggestionRefresh()
            wordOrigin.resetToTyping()
            captureKeyTrace(action: .trigger, keyValue: " ", flushAt: .triggerKey)

        case .return:
            if inputTarget == .emojiSearch {
                keyboardView.emojiPanelView.onSearchReturn?()
            } else {
                applyFinalSigmaToCommittedWord()
                insertTargeted("\n")
                recordRepeatedWordForTrigger(triggerChar: "\n")
                let scheduledInlineCommitContextSuffixForReturn = applyAutocorrectForTrigger(triggerChar: "\n")
                recordRecentWordForTrigger(
                    triggerChar: "\n",
                    scheduledInlineCommitContextSuffix: scheduledInlineCommitContextSuffixForReturn
                )
                recomputeAutoCap()
                wordOrigin.resetToTyping()
                scheduleSuggestionRefresh()
            }
            captureKeyTrace(action: .trigger, keyValue: "\n", flushAt: .triggerKey)

        case .toggleNumber:
            lastSigmaConvertedWord = nil  // surface navigation clears the revert window
            layoutMode = .numbers
            captureKeyTrace(action: .mode, keyValue: "numbers")

        case .toggleLetters:
            lastSigmaConvertedWord = nil  // surface navigation clears the revert window
            layoutMode = .letters
            captureKeyTrace(action: .mode, keyValue: "letters")

        case .toggleSymbols:
            lastSigmaConvertedWord = nil  // surface navigation clears the revert window
            layoutMode = .symbols
            captureKeyTrace(action: .mode, keyValue: "symbols")

        case .mic:
            lastSigmaConvertedWord = nil  // surface navigation clears the revert window
            handleMicButtonTap()
            captureKeyTrace(action: .mode, keyValue: "mic")

        case .emoji:
            lastSigmaConvertedWord = nil  // surface navigation clears the revert window
            switch uiMode {
            case .letters:      uiMode = .emoji
            case .emoji:        uiMode = .letters
            case .emojiSearch:
                inputTarget = .hostApp
                keyboardView.emojiSearchOverlay.searchField.resignFirstResponder()
                uiMode = .emoji
            }
            captureKeyTrace(action: .mode, keyValue: "emoji")

        case .globe:
            lastSigmaConvertedWord = nil  // surface navigation clears the revert window
            advanceToNextInputMode()
            captureKeyTrace(action: .mode, keyValue: "globe")
        }
    }

    /// Strips display-only quotes wrapping an unknown-verbatim candidate.
    /// The quotes exist only in the suggestion-bar rendering; the document
    /// and the learned-words store must see the bare word.
    private func deQuotedSuggestion(_ text: String) -> String {
        let isQuoted = text.count >= 2 && text.hasPrefix("\"") && text.hasSuffix("\"")
        return isQuoted ? String(text.dropFirst().dropLast()) : text
    }

    func keyboardView(_ view: KeyboardView, didLongPressSuggestion text: String) {
        let bareWord = deQuotedSuggestion(text)

        // Learn-only gesture — must NOT insert or modify text.
        LearnedWordsStore.shared.add(bareWord)

        // Haptic confirmation so the user knows the word was learned.
        HapticsManager.shared.tapImpact()
    }

    func keyboardView(_ view: KeyboardView, didTapSuggestion text: String) {
        let context = textDocumentProxy.documentContextBeforeInput ?? ""

        // Extract the typed word before deleting it (needed for the learn path).
        let typedWord = CurrentWordExtractor.extract(from: context).currentWord

        // Strip display-only quotes wrapping an unknown-verbatim candidate.
        // The quotes exist only in the suggestion-bar rendering (Step 2.3);
        // the document and the learned-words store must see the bare word.
        let insertText = deQuotedSuggestion(text)
        let isQuotedVerbatim = (insertText != text)

        var deleteCount = 0
        for char in context.reversed() {
            if char.isLetter || char.isNumber {
                deleteCount += 1
            } else {
                break
            }
        }
        for _ in 0..<deleteCount {
            deleteTargetedBackward()
        }
        wordOrigin.markSuggestionTap()
        insertTargeted(insertText + " ")
        wordOrigin.resetToTyping()
        captureKeyTrace(
            action: .suggestionTap,
            keyValue: insertText,
            deleteCount: deleteCount,
            liveContextSuffix: context
        )
        lastAutoCorrection = nil          // Suggestion tap invalidates any pending revert
        lastSigmaConvertedWord = nil      // Suggestion tap rewrites the word region
        // Refresh is async; the token guard rejects any result whose captured state no longer matches.
        scheduleSuggestionRefresh()

        // Learn the word the user kept.
        //
        // R1: Tapping the verbatim candidate (the quoted form) learns the
        //     user's typed word immediately.
        // R2: Tapping any candidate that matches the typed word
        //     case-insensitively also learns the typed form (preserves the
        //     user's actual spelling). The store normalizes case on add.
        if isQuotedVerbatim {
            LearnedWordsStore.shared.add(insertText)
        } else if !typedWord.isEmpty,
                  typedWord.lowercased() == insertText.lowercased() {
            LearnedWordsStore.shared.add(typedWord)
        }
    }

    func keyboardViewSuggestionSnapshot(_ view: KeyboardView) -> SuggestionInputSnapshot? {
        guard inputTarget == .hostApp else { return nil }
        // Kick the one-time load ONLY while the stack is still cold. Once
        // `.ready` (or `.loading`), refreshSuggestions must not re-enter here —
        // loadIfNeeded fires its completion for every settled state including
        // `.ready`, so an ungated kick would loop
        // refresh → snapshot → loadIfNeeded(.ready) → refresh → … forever.
        // Every subsequent show finds the stack `.ready` and reuses it — no rebuild.
        if !SharedPredictionStack.shared.isReady, !SharedPredictionStack.shared.isLoading {
            SharedPredictionStack.shared.loadIfNeeded { [weak self] ok in
                DispatchQueue.main.async {
                    if ok {
                        self?.recordPredictionStackLoadedForTraceIfNeeded()
                    }
                    self?.scheduleSuggestionRefresh(attribution: .unscoped)
                }
            }
        }
        guard isPredictionEngineReady, predictionEngine != nil else { return nil }
        let context = textDocumentProxy.documentContextBeforeInput
        let extracted = CurrentWordExtractor.extract(from: context)
        return SuggestionInputSnapshot(
            currentWord: extracted.currentWord,
            lookupWord: extracted.lookupWord,
            previousWord: extracted.previousWord,
            previousWord2: extracted.previousWord2,
            context: settingsCache.serverSuggestionSettings.enabled
                ? boundedSuggestionContext(context ?? "")
                : ""
        )
    }

    func keyboardViewServerSuggestionsEnabled(_ view: KeyboardView) -> Bool {
        settingsCache.serverSuggestionSettings.enabled
    }

    private func boundedSuggestionContext(_ context: String) -> String {
        var suffix = String.UnicodeScalarView()
        for scalar in context.unicodeScalars.suffix(512) {
            suffix.append(scalar)
        }
        return String(suffix)
    }

    func keyboardViewPredictionEngine(_ view: KeyboardView) -> PredictionEngine? {
        return predictionEngine
    }

    func keyboardView(
        _ view: KeyboardView,
        didDisplayLocalSuggestions suggestions: [String],
        for input: SuggestionInputSnapshot,
        epoch: UInt64,
        contextToken: UInt64
    ) {
        keyboardServicesSuggestionCoordinator.requestSuggestions(
            input: input,
            localCandidates: suggestions,
            language: view.currentLanguage,
            epoch: epoch,
            contextToken: contextToken,
            settings: settingsCache.serverSuggestionSettings
        )
    }

    func keyboardContextToken(_ view: KeyboardView) -> UInt64 {
        guard inputTarget == .hostApp else { return 0 }
        guard view.window != nil else {
            if SharedConfig.Defaults.predictionDebugLoggingEnabled {
                FileLogger.shared.debug(.keyboard, "keyboard context token rejected: window nil")
            }
            return 0
        }
        let documentIdentity = safeDocumentIdentifier()?.uuidString ?? "unknown"
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        let suffix = String(context.suffix(50))
        let currentWord = CurrentWordExtractor.extract(from: context).currentWord
        // A field switch can preserve identical text while changing the request target.
        return ContextHash.fnv1a("\(documentIdentity)|\(suffix)|\(currentWord)")
    }

    private func scheduleFocusSeededSuggestionRefresh() {
        let hasDocumentContext = !(textDocumentProxy.documentContextBeforeInput ?? "").isEmpty
        guard hasDocumentContext else {
            clearStrictRemoteSuggestionDisplayIfNeeded()
            return
        }

        let contextToken = keyboardContextToken(keyboardView)
        guard contextToken != lastSuggestionRefreshContextToken else { return }
        clearStrictRemoteSuggestionDisplayIfNeeded()
        scheduleSuggestionRefresh()
    }

    private func clearStrictRemoteSuggestionDisplayIfNeeded() {
        let suggestionSettings = settingsCache.serverSuggestionSettings
        guard suggestionSettings.enabled && suggestionSettings.strictRemoteOnlyEnabled else { return }
        keyboardView.clearServerSuggestionAugmentation()
    }

    /// Debounces keyboard-context refreshes so typing, host callbacks, and focus
    /// activation coalesce through the same local lookup and server dispatch path.
    private func scheduleSuggestionRefresh(
        coalescing: TimeInterval = 0.03,
        attribution: TraceAttribution? = nil
    ) {
        suggestionRefreshWorkItem?.cancel()
        let capturedAttribution = attribution ?? traceAttribution
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lastSuggestionRefreshContextToken = self.keyboardContextToken(self.keyboardView)
            // Only callbacks delivered inside this refresh have a known capture scope.
            let previousAttribution = self.synchronousSuggestionTraceAttribution
            self.synchronousSuggestionTraceAttribution = capturedAttribution
            defer { self.synchronousSuggestionTraceAttribution = previousAttribution }
            self.keyboardView.refreshSuggestions()
        }
        suggestionRefreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + coalescing, execute: workItem)
    }

    func keyboardViewMicState(_ view: KeyboardView) -> KeyboardState {
        return state
    }

    func keyboardViewTraceShouldRedact(_ view: KeyboardView) -> Bool {
        traceInputIsSecure
    }

    func keyboardViewTraceDocumentContext(_ view: KeyboardView) -> String {
        textDocumentProxy.documentContextBeforeInput ?? ""
    }

    func keyboardViewTraceSuggestionSnapshot(_ view: KeyboardView) -> SuggestionInputSnapshot? {
        guard inputTarget == .hostApp else { return nil }
        let context = textDocumentProxy.documentContextBeforeInput
        let extracted = CurrentWordExtractor.extract(from: context)
        return SuggestionInputSnapshot(
            currentWord: extracted.currentWord,
            lookupWord: extracted.lookupWord,
            previousWord: extracted.previousWord,
            previousWord2: extracted.previousWord2,
            context: ""
        )
    }

    func keyboardView(_ view: KeyboardView, didCaptureTrace event: KeystrokeTraceEvent) {
        let attribution = synchronousSuggestionTraceAttribution ?? .unscoped
        guard !traceInputIsSecure else {
            appendTraceRedactionMarker(attribution: attribution)
            return
        }
        appendTrace(event, attribution: attribution)
        if case .suggestion = event {
            recordTrigramLoadedForTraceIfNeeded(attribution: attribution)
        }
    }

    func keyboardViewDidRequestCancelDictation(_ view: KeyboardView) {
        guard state == .recording || state == .waiting else { return }
        requestCancel()
    }

    // MARK: - Backspace Long-Press

    func keyboardViewBackspaceDidBegin(_ view: KeyboardView) {
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        backspaceSingleCharCount = 0
        backspacePhase = nil
        // The single-backspace final-sigma revert (ς → σ) consumes this press;
        // otherwise the normal delete runs. The revert is checked only on the
        // first press of a fresh sequence, never inside the repeat timer.
        if !revertSigmaIfNeeded() {
            deleteTargetedBackward()
        }
        captureKeyTrace(action: .backspace)
        backspaceSingleCharCount = 1
        scheduleSuggestionRefresh()
        backspacePhase = .charRepeat
        scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceInitialRepeatDelay, repeats: false)
    }

    func keyboardViewBackspaceDidEnd(_ view: KeyboardView) {
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        backspacePhase = nil
        backspaceSingleCharCount = 0
        backspaceNilContextRetries = 0
    }

    // MARK: - Text Changes

    /// One KVC read + in-place ring update per host callback. Main-thread only.
    private func observeIdentityForFlapDetection() {
        let wasDefensive = identityMonitor.isDefensive
        let isDefensive = identityMonitor.observe(safeDocumentIdentifier(),
                                                  at: Date().timeIntervalSince1970)
        if !wasDefensive && isDefensive {
            FileLogger.shared.warn(.keyboard, "identity flap detected — defensive mode")
        } else if wasDefensive && !isDefensive {
            FileLogger.shared.info(.keyboard, "identity stable — defensive mode exited")
        }
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        observeIdentityForFlapDetection()

        keystrokeEpoch &+= 1  // any text change invalidates a pending deferred autocorrect
        captureTraceState(
            action: .epochBump,
            reasonCode: .hostTextDidChangeEpochBump
        )
        keyboardView.noteSuggestionContextChange()
        lastAutoCorrection = nil  // host text change invalidates any pending revert
        lastSigmaConvertedWord = nil  // external text change invalidates the sigma revert window
        recentWordBuffer.clear()  // committed-word records are stale once the doc changes
        captureTraceState(action: .ringCleared, reasonCode: .hostRingCleared)
        // Host edits and focus-activation callbacks share the same coalescing window.
        scheduleSuggestionRefresh()
        recomputeAutoCap()

        // Flush deferred dictation result if one exists (the user has now
        // focused/activated a text field).
        if followMeAwaitingFocus { followMeInboxCheck(reason: "textDidChange") }
    }

    override func textWillChange(_ textInput: UITextInput?) {
        super.textWillChange(textInput)
        observeIdentityForFlapDetection()
        keyboardView.noteSuggestionContextChange()
        backspaceNilContextRetries = 0
    }

    override func selectionWillChange(_ textInput: UITextInput?) {
        super.selectionWillChange(textInput)
        observeIdentityForFlapDetection()
        keyboardView.noteSuggestionContextChange()
        keystrokeEpoch &+= 1  // any selection change invalidates a pending deferred autocorrect
        captureTraceState(
            action: .epochBump,
            reasonCode: .hostSelectionChangeEpochBump
        )
        recentWordBuffer.clear()  // cursor moves invalidate committed-word offsets
        captureTraceState(action: .ringCleared, reasonCode: .hostRingCleared)
        backspaceTimer?.invalidate()
        backspaceTimer = nil
        backspacePhase = nil
        backspaceSingleCharCount = 0
        backspaceNilContextRetries = 0
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        super.selectionDidChange(textInput)
        observeIdentityForFlapDetection()

        keyboardView.noteSuggestionContextChange()
        keystrokeEpoch &+= 1  // any selection change invalidates a pending deferred autocorrect
        captureTraceState(
            action: .epochBump,
            reasonCode: .hostSelectionChangeEpochBump
        )
        lastAutoCorrection = nil  // cursor move invalidates any pending revert
        lastSigmaConvertedWord = nil  // cursor move invalidates the sigma revert window
        recentWordBuffer.clear()  // committed-word records are stale once the cursor moves
        captureTraceState(action: .ringCleared, reasonCode: .hostRingCleared)
        backspaceNilContextRetries = 0
        recomputeAutoCap()
        scheduleSuggestionRefresh()

        // Flush deferred dictation result if one exists (the user has now
        // focused/activated a text field).
        if followMeAwaitingFocus { followMeInboxCheck(reason: "selectionDidChange") }
    }

    // MARK: - Autocorrect-on-space

    /// Snapshots the autocorrect context on the main thread and defers the heavy
    /// compute (PredictionEngine.topCorrection + AutocorrectController.evaluate)
    /// to a background serial queue so the trigger character lands instantly and
    /// no keystroke is lost under fast typing.
    ///
    /// The trigger character (space / punct / return) has already been inserted
    /// by the caller. UITextChecker is a UIKit API and must run on the main
    /// thread, so spell-check runs here in the snapshot phase; the engine lookup
    /// + scoring run off-main. The main apply hop re-validates the result with
    /// the monotonic keystroke epoch, the content-hash token, the document id,
    /// and AutocorrectApplicationGuard before mutating the document, so any
    /// state change since the keystroke silently drops the result.
    private func applyAutocorrectForTrigger(triggerChar: String) -> String? {
        // --- Synchronous early-return guards (same as today) ---
        guard inputTarget == .hostApp else {
            captureTraceSkip(.autocorrectExtractionFailed)
            return nil
        }
        guard settingsCache.autocorrectOnSpace else {
            captureTraceSkip(.autocorrectSettingDisabled)
            return nil
        }

        if AutoCorrectTraits.shouldSuppress(
            keyboardType: textDocumentProxy.keyboardType,
            autocorrectionType: textDocumentProxy.autocorrectionType,
            spellCheckingType: textDocumentProxy.spellCheckingType
        ) {
            captureTraceSkip(.autocorrectTraitsBlocked)
            return nil
        }

        guard wordOrigin.current == .typing else {
            captureTraceSkip(.autocorrectOriginNotTyping)
            return nil
        }

        // The trigger has already been inserted. Extract the typed word from
        // context BEFORE the trigger char was appended.
        let contextAfterInsert = textDocumentProxy.documentContextBeforeInput ?? ""
        let contextBeforeTrigger = String(contextAfterInsert.dropLast())
        let extracted = CurrentWordExtractor.extract(from: contextBeforeTrigger)

        guard extracted.currentWord == extracted.lookupWord else {
            captureTraceSkip(.autocorrectCurrentWordLookupWordMismatch)
            return nil
        }
        if let inputOutcome = PredictionEngine.emptyInputOutcome(
            currentWord: extracted.currentWord,
            lookupWord: extracted.lookupWord
        ), case .emptyInput = inputOutcome {
            captureTraceSkip(.autocorrectEmptyInput)
            return nil
        }
        guard let engine = predictionEngine, isPredictionEngineReady else {
            captureTraceSkip(.autocorrectEngineNotReady)
            return nil
        }

        // --- Snapshot on main thread (all Sendable) ---
        let typedWord = extracted.lookupWord
        let currentWord = extracted.currentWord
        let previousWord = extracted.previousWord
        let previousWord2 = extracted.previousWord2
        let contextAtDispatch = contextAfterInsert  // ends with typedWord + triggerChar
        let isLearned = LearnedWordsStore.shared.contains(typedWord)
        let originAtDispatch = wordOrigin.current
        let languageAtDispatch = settingsCache.language

        // Defensive: the suffix must match what we expect.
        guard contextAtDispatch.hasSuffix(typedWord + triggerChar) else {
            captureTraceSkip(.autocorrectExtractionFailed)
            return nil
        }

        // --- Main-thread spell-check (UITextChecker is a UIKit API) ---
        let computeStart = Date()
        let isMisspelled = isWordMisspelled(typedWord, engine: engine)
        FileLogger.shared.debug(.keyboard, "autocorrect snapshot",
            payload: ["uitextcheckerMs": Int(Date().timeIntervalSince(computeStart) * 1000)])

        // Two-layer invalidation captured at dispatch: the monotonic keystroke
        // epoch and the content-hash context token. Both are re-checked on the
        // main-hop so stale background results are dropped.
        let capturedEpoch = keystrokeEpoch
        guard let capturedDocId = safeDocumentIdentifier() else {
            captureTraceSkip(.deferredApplyHostTargetGone)
            return nil
        }
        let capturedToken = keyboardContextToken(keyboardView)
        let commitContextSuffix = String(contextAtDispatch.suffix(50))

        // --- Retroactive candidate snapshot (all main-thread work) ---
        // Resolve the ring's candidates NOW: per-candidate spell-check state
        // (UITextChecker is UIKit, main-only) and each word's live offset come
        // from the document on main. The background scan consumes only this
        // snapshot, so the ring buffer and the document are never touched
        // off-main. The current trigger's word is handled by the inline path;
        // it enters the ring via recordRecentWordForTrigger and is scanned on
        // the NEXT trigger.
        let retroactiveCandidates = resolveRetroactiveCandidates(
            candidates: recentWordBuffer.candidates,
            liveContext: contextAfterInsert,
            engine: engine
        )
        scheduleDeferredKeystrokeWork(
            typedWord: typedWord,
            currentWord: currentWord,
            previousWord: previousWord,
            previousWord2: previousWord2,
            isLearned: isLearned,
            isMisspelled: isMisspelled,
            originAtDispatch: originAtDispatch,
            languageAtDispatch: languageAtDispatch,
            triggerChar: triggerChar,
            commitContextSuffix: commitContextSuffix,
            retroactiveCandidates: retroactiveCandidates,
            engine: engine,
            capturedEpoch: capturedEpoch,
            capturedToken: capturedToken,
            capturedDocId: capturedDocId
        )
        return commitContextSuffix
    }

    /// Learns an unlisted word only after repeated user commits, before the
    /// current trigger snapshot checks the learned-word gate.
    private func recordRepeatedWordForTrigger(triggerChar: String) {
        guard inputTarget == .hostApp,
              wordOrigin.current == .typing else { return }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        guard context.hasSuffix(triggerChar) else { return }
        let typedWord = CurrentWordExtractor.extract(
            from: String(context.dropLast())
        ).lookupWord
        guard !typedWord.isEmpty else { return }

        // A spelling autocorrect just removed is not evidence that the user accepted it.
        if let lastAutoCorrection,
           lastAutoCorrection.typed.lowercased() == typedWord.lowercased() {
            return
        }

        guard let engine = predictionEngine,
              let isBuiltInWord = engine.isBuiltInWord(typedWord),
              !isBuiltInWord,
              !LearnedWordsStore.shared.contains(typedWord) else { return }
        if autocorrectWordLearningTracker.recordCommit(of: typedWord) {
            LearnedWordsStore.shared.add(typedWord)
        }
    }

    /// Appends the just-committed word (the token before `triggerChar`) to the
    /// retroactive-autocorrect ring. The origin is whatever `wordOrigin` held
    /// at commit time; non-`.typing` records are never re-scanned.
    private func recordRecentWordForTrigger(
        triggerChar: String,
        scheduledInlineCommitContextSuffix: String?
    ) {
        guard inputTarget == .hostApp else { return }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        guard context.hasSuffix(triggerChar) else { return }
        let contextBeforeTrigger = String(context.dropLast())
        // Stored in canonical form (apostrophes normalized) so it matches the
        // extractor's lookupWord and the engine's lookup key.
        let typedWord = CurrentWordExtractor.extract(from: contextBeforeTrigger).lookupWord
        guard !typedWord.isEmpty else { return }
        let commitContextSuffix = scheduledInlineCommitContextSuffix ?? String(context.suffix(50))
        recentWordBuffer.append(RecentWordRecord(
            typedWord: typedWord,
            origin: wordOrigin.current,
            evaluatedAndSkipped: false,
            verdict: scheduledInlineCommitContextSuffix == nil ? .notEvaluated : .pending,
            commitContextSuffix: commitContextSuffix
        ))
    }

    /// Resolves the ring's candidates into a snapshot for the background scan:
    /// each word's live `offsetFromCursorEnd` comes from the document (via
    /// RecentWordsExtractor on the captured context), and its OWN
    /// `isLearned`/`isMisspelled` are computed here on main (UITextChecker is a
    /// UIKit API). Candidates whose committed context no longer appears in the
    /// live context are dropped — they are simply not scanned this pass and
    /// remain eligible for a later trigger. Newest first, at most 3 (the
    /// extractor walks back at most 3 committed words).
    private func resolveRetroactiveCandidates(
        candidates: [RecentWordRecord],
        liveContext: String,
        engine: PredictionEngine
    ) -> [RetroactiveCandidateSnapshot] {
        guard !candidates.isEmpty else { return [] }
        let recentWords = RecentWordsExtractor.extract(from: liveContext, maxCount: 3)
        var resolved: [RetroactiveCandidateSnapshot] = []
        resolved.reserveCapacity(candidates.count)
        for candidate in candidates.reversed() {
            guard let live = recentWords.first(where: {
                $0.lookupWord == candidate.typedWord || $0.word == candidate.typedWord
            }) else {
                captureTraceSkip(
                    .deferredApplyLiveContextMismatch,
                    checkedWord: candidate.typedWord
                )
                continue
            }
            // The committed context (~50 chars before the word) must still be
            // present, proving the word's region has not been edited.
            guard liveContext.contains(candidate.commitContextSuffix) else {
                captureTraceSkip(
                    .deferredApplyLiveContextMismatch,
                    checkedWord: candidate.typedWord
                )
                continue
            }
            resolved.append(RetroactiveCandidateSnapshot(
                typedWord: candidate.typedWord,
                lookupWord: live.lookupWord,
                wordBody: live.wordBody,
                offsetFromCursorEnd: live.offsetFromCursorEnd,
                isLearned: LearnedWordsStore.shared.contains(live.lookupWord),
                isMisspelled: isWordMisspelled(live.lookupWord, engine: engine),
                origin: candidate.origin,
                commitContextSuffix: candidate.commitContextSuffix
            ))
        }
        return resolved
    }

    /// Main-thread spell-check (UITextChecker is a UIKit API). Mirrors the
    /// inline snapshot's spell-check block.
    private func isWordMisspelled(_ word: String, engine: PredictionEngine) -> Bool {
        let checker = UITextChecker()
        let nsString = word as NSString
        let range = NSRange(location: 0, length: nsString.length)
        let misspelledRange = checker.rangeOfMisspelledWord(
            in: word,
            range: range,
            startingAt: 0,
            wrap: false,
            language: settingsCache.language.appleSpellTag
        )
        let isBuiltInWord = engine.isBuiltInWord(word) ?? true
        return AutocorrectController.isMisspelledForAutocorrect(
            typedWord: word,
            systemSpellCheckerReportsMisspelled: misspelledRange.location != NSNotFound,
            isBuiltInWord: isBuiltInWord
        )
    }

    /// Schedules the deferred autocorrect compute on the background processing
    /// queue (mirrors scheduleSuggestionRefresh's cancel-previous + asyncAfter
    /// shape, but dispatches to keyboardProcessingQueue so the heavy engine
    /// work never runs on the keystroke hot path). The compute hops back to
    /// main for the guarded apply.
    private func scheduleDeferredKeystrokeWork(
        typedWord: String,
        currentWord: String,
        previousWord: String?,
        previousWord2: String?,
        isLearned: Bool,
        isMisspelled: Bool,
        originAtDispatch: WordOrigin,
        languageAtDispatch: KeyboardLanguage,
        triggerChar: String,
        commitContextSuffix: String,
        retroactiveCandidates: [RetroactiveCandidateSnapshot],
        engine: PredictionEngine,
        capturedEpoch: UInt64,
        capturedToken: UInt64,
        capturedDocId: UUID,
        coalescing: TimeInterval = 0.016
    ) {
        let workGate = deferredKeystrokeWorkGate
        let schedule = workGate.scheduleNext()
        if schedule.previousWasUnstarted,
           let previous = scheduledInlineVerdictIdentity {
            recentWordBuffer.markInlineEvaluationAborted(
                typedWord: previous.typedWord,
                commitContextSuffix: previous.commitContextSuffix
            )
        }
        deferredKeystrokeWorkItem?.cancel()
        scheduledInlineVerdictIdentity = (typedWord, commitContextSuffix)
        let workGeneration = schedule.generation
        let attribution = traceAttribution
        let workItem = DispatchWorkItem { [weak self, weak engine, workGate] in
            guard workGate.begin(generation: workGeneration) else { return }
            guard let self = self else { return }
            guard let engine = engine else {
                DispatchQueue.main.async { [weak self] in
                    self?.recentWordBuffer.markInlineEvaluationAborted(
                        typedWord: typedWord,
                        commitContextSuffix: commitContextSuffix
                    )
                }
                return
            }

            // --- Off-main compute (engine lookup + scoring are pure) ---
            let computeStart = Date()
            let topCorrectionOutcome = engine.topCorrectionOutcome(
                forCurrentWord: currentWord,
                lookupWord: typedWord,
                previousWord: previousWord,
                previousWord2: previousWord2
            )

            let fusionActive = engine.fusionIsActive(previousWord: previousWord)
            let config = AutocorrectController.Config(
                minWordLength: SharedConfig.Defaults.autocorrectMinWordLength,
                maxWordLength: SharedConfig.Defaults.autocorrectMaxWordLength,
                minConfidenceScore: fusionActive
                    ? SharedConfig.Defaults.autocorrectMinConfidenceScoreFused
                    : SharedConfig.Defaults.autocorrectMinConfidenceScore
            )

            let decision = AutocorrectController.evaluate(
                typedWord: typedWord,
                origin: originAtDispatch,
                topCorrection: topCorrectionOutcome.suggestion,
                isLearned: isLearned,
                isMisspelled: isMisspelled,
                language: languageAtDispatch,
                config: config
            )
            let decisionSkipReason = autocorrectSkipReason(
                decision: decision,
                typedWord: typedWord,
                origin: originAtDispatch,
                outcome: topCorrectionOutcome,
                isLearned: isLearned,
                isMisspelled: isMisspelled,
                config: config
            )
            let rawLMLogProb = topCorrectionOutcome.rawLMLogProb
            let conditionalLMLogProb = topCorrectionOutcome.conditionalLMLogProb
            let typedLiteralRawLMLogProb = topCorrectionOutcome.typedLiteralRawLMLogProb
            FileLogger.shared.debug(.keyboard, "autocorrect compute",
                payload: ["ms": Int(Date().timeIntervalSince(computeStart) * 1000)])

            DispatchQueue.main.async { [weak self] in
                self?.applyAutocorrectResultIfNeeded(
                    decision: decision,
                    typedWord: typedWord,
                    triggerChar: triggerChar,
                    commitContextSuffix: commitContextSuffix,
                    capturedEpoch: capturedEpoch,
                    capturedToken: capturedToken,
                    capturedDocId: capturedDocId,
                    decisionSkipReason: decisionSkipReason,
                    rawLMLogProb: rawLMLogProb,
                    conditionalLMLogProb: conditionalLMLogProb,
                    typedLiteralRawLMLogProb: typedLiteralRawLMLogProb,
                    attribution: attribution
                )
            }

            // --- Retroactive autocorrect scan (additive to inline) ---
            // Pure compute over the main-thread snapshot ONLY: per-candidate
            // spell-check state and offsets were resolved at dispatch, so the
            // ring buffer and the document are never touched off-main. At most
            // one correction is queued per trigger (the scan breaks on the
            // first .correct); the remaining candidates stay eligible and retry
            // on the next trigger.
            if !retroactiveCandidates.isEmpty {
                let retroactiveStart = Date()
                var evaluatedEntries: [(typedWord: String, commitContextSuffix: String)] = []
                var retroactiveSkips: [KeystrokeTraceDecisionSkip] = []
                var pendingCorrection: (
                    plan: RetroactiveApplyPlan.Plan,
                    typedWord: String,
                    rawLMLogProb: Double?,
                    typedLiteralRawLMLogProb: Double?
                )?
                for entry in retroactiveCandidates {
                    guard pendingCorrection == nil else { break }
                    evaluatedEntries.append((entry.typedWord, entry.commitContextSuffix))

                    let retroactiveOutcome = engine.topCorrectionOutcome(
                        forCurrentWord: entry.lookupWord,
                        lookupWord: entry.lookupWord
                    )
                    let retroactiveDecision = AutocorrectController.evaluate(
                        typedWord: entry.lookupWord,
                        origin: entry.origin,
                        topCorrection: retroactiveOutcome.suggestion,
                        isLearned: entry.isLearned,
                        isMisspelled: entry.isMisspelled,
                        language: languageAtDispatch,
                        config: config
                    )
                    if let reason = autocorrectSkipReason(
                        decision: retroactiveDecision,
                        typedWord: entry.lookupWord,
                        origin: entry.origin,
                        outcome: retroactiveOutcome,
                        isLearned: entry.isLearned,
                        isMisspelled: entry.isMisspelled,
                        config: config,
                        includeCheckedWord: true
                    ) {
                        retroactiveSkips.append(reason)
                    }
                    guard case .correct(_, let correction) = retroactiveDecision else { continue }

                    let plan = RetroactiveApplyPlan.plan(
                        typedWord: entry.wordBody,
                        correction: correction,
                        offsetFromCursorEnd: entry.offsetFromCursorEnd,
                        contextAnchor: entry.commitContextSuffix
                    )
                    pendingCorrection = (
                        plan,
                        entry.lookupWord,
                        retroactiveOutcome.rawLMLogProb,
                        retroactiveOutcome.typedLiteralRawLMLogProb
                    )
                    let queued = KeystrokeTraceDecisionQueued(
                        checkedWord: entry.lookupWord,
                        candidate: correction
                    )
                    DispatchQueue.main.async { [weak self] in
                        self?.captureTraceQueuedCorrection(queued, attribution: attribution)
                    }
                    break
                }

                if !retroactiveSkips.isEmpty {
                    DispatchQueue.main.async { [weak self] in
                        for skip in retroactiveSkips {
                            self?.captureTraceSkip(skip, attribution: attribution)
                        }
                    }
                }
                if let correction = pendingCorrection {
                    DispatchQueue.main.async { [weak self] in
                        self?.applyRetroactiveCorrection(
                            plan: correction.plan,
                            typedWord: correction.typedWord,
                            capturedEpoch: capturedEpoch,
                            capturedDocId: capturedDocId,
                            capturedToken: capturedToken,
                            rawLMLogProb: correction.rawLMLogProb,
                            typedLiteralRawLMLogProb: correction.typedLiteralRawLMLogProb,
                            attribution: attribution
                        )
                    }
                }
                if !evaluatedEntries.isEmpty {
                    let evaluated = evaluatedEntries
                    DispatchQueue.main.async { [weak self] in
                        self?.markRecentWordsEvaluated(
                            evaluated,
                            capturedEpoch: capturedEpoch,
                            capturedDocId: capturedDocId,
                            capturedToken: capturedToken,
                            attribution: attribution
                        )
                    }
                }
                FileLogger.shared.debug(.keyboard, "retroactive scan",
                    payload: ["candidates": retroactiveCandidates.count,
                              "corrected": pendingCorrection == nil ? 0 : 1,
                              "ms": Int(Date().timeIntervalSince(retroactiveStart) * 1000)])
            }
        }
        deferredKeystrokeWorkItem = workItem
        keyboardProcessingQueue.asyncAfter(deadline: .now() + coalescing, execute: workItem)
    }

    private func autocorrectSkipReason(
        decision: AutocorrectController.Decision,
        typedWord: String,
        origin: WordOrigin,
        outcome: PredictionEngine.TopCorrectionOutcome,
        isLearned: Bool,
        isMisspelled: Bool,
        config: AutocorrectController.Config,
        includeCheckedWord: Bool = false
    ) -> KeystrokeTraceDecisionSkip? {
        guard case .leaveAsIs = decision else { return nil }

        let candidateForTrace = outcome.candidateForTrace
        func makeSkip(_ reasonCode: KeystrokeTraceReasonCode) -> KeystrokeTraceDecisionSkip {
            let needsCheckedWord = includeCheckedWord
                || reasonCode == .autocorrectLearnedWord
                || reasonCode == .autocorrectSpellcheckPass
            return KeystrokeTraceDecisionSkip(
                reasonCode: reasonCode,
                candidate: candidateForTrace?.text,
                fusedScore: candidateForTrace?.score,
                rawLMLogProb: outcome.rawLMLogProb,
                conditionalLMLogProb: outcome.conditionalLMLogProb,
                typedLiteralRawLMLogProb: outcome.typedLiteralRawLMLogProb,
                typedLiteralLogProbMargin: outcome.typedLiteralLogProbMargin,
                absoluteLogProbFloor: outcome.absoluteLogProbFloor,
                checkedWord: needsCheckedWord ? typedWord : nil
            )
        }

        guard origin == .typing else { return makeSkip(.autocorrectOriginNotTyping) }
        guard typedWord.count >= config.minWordLength,
              typedWord.count <= config.maxWordLength else {
            return makeSkip(.autocorrectLengthOutOfBounds)
        }

        let candidate = outcome.suggestion
        let isContraction = candidate?.source == .contraction
        let isAmbiguousContraction = candidate?.source == .ambiguousContraction
        if !isContraction, isLearned {
            return makeSkip(.autocorrectLearnedWord)
        }
        if !isContraction, !isAmbiguousContraction, !isMisspelled {
            return makeSkip(.autocorrectSpellcheckPass)
        }

        switch outcome {
        case .emptyInput:
            return makeSkip(.autocorrectEmptyInput)
        case .poolEmptyAfterFilters:
            return makeSkip(.autocorrectPoolEmptyAfterFilters)
        case .languageModelFloor:
            return makeSkip(.autocorrectLanguageModelFloor)
        case .contractionMargin:
            return makeSkip(.autocorrectContractionMargin)
        case let .candidate(candidate, _, _):
            guard candidate.text.lowercased() != typedWord.lowercased() else {
                return makeSkip(.autocorrectSameWord)
            }
            if !isContraction, candidate.score < config.minConfidenceScore {
                return makeSkip(.autocorrectScoreBelowThreshold)
            }
            guard let typedFirst = typedWord.lowercased().first,
                  let candidateFirst = candidate.text.lowercased().first,
                  typedFirst == candidateFirst else {
                return makeSkip(.autocorrectFirstLetterMismatch)
            }
        }
        return nil
    }

    private func isSettledInlineRejection(
        _ decisionSkipReason: KeystrokeTraceDecisionSkip?,
        typedWord: String
    ) -> Bool {
        if AutocorrectController.containsNumberOrSymbol(typedWord) {
            return true
        }
        guard let reasonCode = decisionSkipReason?.reasonCode else { return false }
        switch reasonCode {
        case .autocorrectSpellcheckPass,
             .autocorrectLearnedWord,
             .autocorrectScoreBelowThreshold,
             .autocorrectLanguageModelFloor,
             .autocorrectContractionMargin,
             .autocorrectPoolEmptyAfterFilters,
             .autocorrectFirstLetterMismatch,
             .autocorrectSameWord:
            return true
        default:
            return false
        }
    }

    /// Main-thread apply for a deferred autocorrect result. Every guard runs
    /// BEFORE any shared-state access or document mutation: the keyboard
    /// liveness gate, the monotonic keystroke epoch (supersession guard — this
    /// GCD background→main hop is re-entrant via nested run-loop turns), the
    /// target-bound document id, the content-hash token, and the application
    /// guard. Once past them the delete-burst + re-insert runs synchronously,
    /// byte-identical to the pre-FIX B outcome.
    private func applyAutocorrectResultIfNeeded(
        decision: AutocorrectController.Decision,
        typedWord: String,
        triggerChar: String,
        commitContextSuffix: String,
        capturedEpoch: UInt64,
        capturedToken: UInt64,
        capturedDocId: UUID,
        decisionSkipReason: KeystrokeTraceDecisionSkip?,
        rawLMLogProb: Double?,
        conditionalLMLogProb: Double?,
        typedLiteralRawLMLogProb: Double?,
        attribution: TraceAttribution
    ) {
        var correctionApplied = false
        defer {
            // Rejections settle; a correction settles only after its guarded apply lands.
            recentWordBuffer.recordInlineEvaluation(
                typedWord: typedWord,
                commitContextSuffix: commitContextSuffix,
                decision: decision,
                settledRejection: isSettledInlineRejection(decisionSkipReason, typedWord: typedWord),
                correctionApplied: correctionApplied
            )
        }

        // Liveness gate: if the keyboard is no longer in a window,
        // the textDocumentProxy is dead — reading it in the guards below
        // would crash with SIGSEGV.
        if self.view.window == nil {
            captureTraceSkip(.deferredApplyKeyboardNotLive, secureInputAvailable: false, attribution: attribution)
            return
        }

        // Supersession guard (monotonic epoch): any text/selection/target
        // mutation since dispatch bumped keystrokeEpoch — the result is stale.
        guard keystrokeEpoch == capturedEpoch else {
            captureTraceSkip(.deferredApplyEpochChanged, attribution: attribution)
            return
        }

        // Target-bound guard: the first-responder field must be unchanged.
        let liveDocumentId = safeDocumentIdentifier()
        guard liveDocumentId == capturedDocId else {
            let reasonCode: KeystrokeTraceReasonCode =
                liveDocumentId == nil || liveDocumentId == Self.noFieldDocumentId
                    ? .deferredApplyHostTargetGone
                    : .deferredApplyDocumentIdentityChanged
            captureTraceSkip(reasonCode, attribution: attribution)
            return
        }

        // Content-hash guard: the live context must still match dispatch.
        let liveToken = keyboardContextToken(keyboardView)
        guard shouldApplyLookupResult(capturedToken: capturedToken, liveToken: liveToken) else {
            captureTraceSkip(.deferredApplyContextTokenChanged, attribution: attribution)
            return
        }

        // Application guard: all three must hold or the result is stale.
        let liveContext = textDocumentProxy.documentContextBeforeInput ?? ""
        let isHostApp = inputTarget == .hostApp
        let shouldApply = AutocorrectApplicationGuard.shouldApply(
            snapshot: AutocorrectAsyncSnapshot(
                typedWord: typedWord,
                triggerChar: triggerChar
            ),
            liveContext: liveContext,
            isHostApp: isHostApp,
            wordOrigin: wordOrigin.current
        )
        guard shouldApply else {
            let reasonCode: KeystrokeTraceReasonCode
            if !isHostApp {
                reasonCode = .deferredApplyHostTargetGone
            } else if wordOrigin.current != .typing {
                reasonCode = .autocorrectOriginNotTyping
            } else {
                reasonCode = .deferredApplyLiveContextMismatch
            }
            captureTraceSkip(
                reasonCode,
                checkedWord: reasonCode == .deferredApplyLiveContextMismatch
                    ? typedWord
                    : nil,
                attribution: attribution
            )
            return
        }

        switch decision {
        case .correct(_, let correction):
            // No word learned here — intentionally.
            //
            // The correction target is already a valid dictionary word
            // (learning it is a no-op), and the user's typed input was a
            // misspelling that would pollute the dictionary. Only the
            // revert-on-backspace path (L-revert) or an explicit long-press
            // (L-longpress) should learn — not passive autocorrect-accept.
            // Delete typedWord + triggerChar and re-insert correction + triggerChar.
            // Byte-identical to today's synchronous outcome: document ends with
            // `correction<triggerChar>` and cursor is at the end.
            let deleteCount = typedWord.count + triggerChar.count
            for _ in 0..<deleteCount {
                deleteTargetedBackward()
            }
            let appliedText = correction + triggerChar
            insertTargeted(appliedText)
            correctionApplied = true
            lastAutoCorrection = (typed: typedWord, replacement: correction)
            if traceInputIsSecure {
                appendTraceRedactionMarker(attribution: attribution)
            } else {
                let afterText = textDocumentProxy.documentContextBeforeInput ?? ""
                appendTrace(.decision(.apply(KeystrokeTraceDecisionApply(
                    reasonCode: .autocorrectApplied,
                    path: .inline,
                    rawLMLogProb: rawLMLogProb,
                    conditionalLMLogProb: conditionalLMLogProb,
                    typedLiteralRawLMLogProb: typedLiteralRawLMLogProb,
                    beforeText: liveContext,
                    afterText: afterText,
                    deleteCount: deleteCount,
                    insertCount: appliedText.count
                ))), attribution: attribution)
            }
        case .leaveAsIs:
            lastAutoCorrection = nil
            if let decisionSkipReason {
                captureTraceSkip(decisionSkipReason, attribution: attribution)
            }
        }
    }

    /// Main-thread synchronous apply of a retroactive autocorrect plan: move the
    /// cursor back to the typed word, delete it, insert the correction, and
    /// return the cursor to its relative spot — all in ONE synchronous block
    /// with no suspension between proxy mutations. Guards run before any
    /// mutation: the keyboard liveness gate, the document-identity defensive
    /// mode (flapping host sessions), the monotonic keystroke epoch
    /// (supersession guard), the target-bound document id, and the content-hash
    /// context token. The context is re-read after the mutations to verify;
    /// there is no retry on failure. The tail epoch bump drops any retroactive
    /// or inline hop still queued for this dispatch — the document changed.
    private func applyRetroactiveCorrection(
        plan: RetroactiveApplyPlan.Plan,
        typedWord: String,
        capturedEpoch: UInt64,
        capturedDocId: UUID,
        capturedToken: UInt64,
        rawLMLogProb: Double?,
        typedLiteralRawLMLogProb: Double?,
        attribution: TraceAttribution
    ) {
        if self.view.window == nil {
            captureTraceSkip(
                .deferredApplyKeyboardNotLive,
                secureInputAvailable: false,
                checkedWord: typedWord,
                attribution: attribution
            )
            return
        }

        // Defensive mode: the host is flapping document identities (input-session
        // churn, e.g. WKWebView+React), so the cursor-reanchoring retroactive
        // mutation pattern would fight the re-anchoring host. Pause until stable.
        guard !identityMonitor.isDefensive else {
            FileLogger.shared.debug(.keyboard, "retroactive correction suppressed — defensive mode")
            captureTraceSkip(
                .deferredApplyDocumentIdentityChanged,
                checkedWord: typedWord,
                attribution: attribution
            )
            return
        }

        // Supersession guard (monotonic epoch): if the inline apply or any other
        // mutation ran first, the epoch moved and this stale plan is dropped.
        guard keystrokeEpoch == capturedEpoch else {
            captureTraceSkip(.deferredApplyEpochChanged, checkedWord: typedWord, attribution: attribution)
            return
        }

        // Target-bound guard: the first-responder field must be unchanged.
        let liveDocumentId = safeDocumentIdentifier()
        guard liveDocumentId == capturedDocId else {
            let reasonCode: KeystrokeTraceReasonCode =
                liveDocumentId == nil || liveDocumentId == Self.noFieldDocumentId
                    ? .deferredApplyHostTargetGone
                    : .deferredApplyDocumentIdentityChanged
            captureTraceSkip(reasonCode, checkedWord: typedWord, attribution: attribution)
            return
        }

        // Content-hash guard: the live context must still match dispatch.
        let liveToken = keyboardContextToken(keyboardView)
        let liveContext = textDocumentProxy.documentContextBeforeInput ?? ""
        guard shouldApplyLookupResult(capturedToken: capturedToken, liveToken: liveToken),
              let livePlan = RetroactiveApplyPlan.revalidated(plan, in: liveContext) else {
            captureTraceSkip(.deferredApplyContextTokenChanged, checkedWord: typedWord, attribution: attribution)
            return
        }

        let traceApplyIsSecure = traceInputIsSecure
        let beforeText = !traceApplyIsSecure
            ? liveContext
            : nil
        textDocumentProxy.adjustTextPosition(byCharacterOffset: livePlan.backMove)
        let targetContext = textDocumentProxy.documentContextBeforeInput
        guard RetroactiveApplyPlan.matchesApplyTarget(livePlan, in: targetContext) else {
            // The moved caret can invalidate the batch's later context-token
            // bookkeeping, so consume this record here to prevent a stale re-queue.
            recentWordBuffer.markEvaluated(
                typedWord: typedWord,
                commitContextSuffix: plan.contextAnchor
            )
            captureTraceSkip(KeystrokeTraceDecisionSkip(
                reasonCode: .autocorrectApplyTargetMismatch,
                path: .retro,
                checkedWord: typedWord,
                expectedWindow: livePlan.expectedText,
                foundWindow: RetroactiveApplyPlan.deletionWindow(
                    in: targetContext,
                    count: livePlan.deleteCount
                ) ?? "<unreadable>"
            ), attribution: attribution)
            return
        }

        for _ in 0..<livePlan.deleteCount {
            textDocumentProxy.deleteBackward()
        }
        textDocumentProxy.insertText(livePlan.insert)
        textDocumentProxy.adjustTextPosition(byCharacterOffset: livePlan.forwardMove)

        // Re-read the context to verify the correction landed; no retry.
        let verifyContext = textDocumentProxy.documentContextBeforeInput ?? ""
        let verified = verifyContext.contains(plan.insert)
        if traceApplyIsSecure {
            appendTraceRedactionMarker(attribution: attribution)
        } else {
            appendTrace(.decision(.apply(KeystrokeTraceDecisionApply(
                reasonCode: .autocorrectApplied,
                path: .retro,
                rawLMLogProb: rawLMLogProb,
                typedLiteralRawLMLogProb: typedLiteralRawLMLogProb,
                beforeText: beforeText ?? "",
                afterText: verifyContext,
                deleteCount: plan.deleteCount,
                insertCount: plan.insert.count
            ))), attribution: attribution)
        }
        if verified {
            FileLogger.shared.debug(.keyboard, "retroactive autocorrect",
                payload: ["typed": typedWord,
                          "insert": plan.insert,
                          "verified": true])
        } else {
            FileLogger.shared.warn(.keyboard, "retroactive autocorrect did not land",
                payload: ["typed": typedWord,
                          "insert": plan.insert,
                          "verified": false])
        }

        // Defense-in-depth: any hop queued after this one (retroactive or
        // inline) now fails its epoch guard — the document was mutated.
        keystrokeEpoch &+= 1
    }

    /// Main-thread bookkeeping for a retroactive scan batch. Runs the same
    /// guards as the apply hop so words are marked evaluated ONLY when the
    /// epoch still matches at main-hop time — a dropped batch (fast typing)
    /// leaves every scanned word eligible for the next trigger's scan instead
    /// of permanently suppressing it.
    private func markRecentWordsEvaluated(
        _ entries: [(typedWord: String, commitContextSuffix: String)],
        capturedEpoch: UInt64,
        capturedDocId: UUID,
        capturedToken: UInt64,
        attribution: TraceAttribution
    ) {
        if self.view.window == nil {
            captureTraceSkip(
                .deferredApplyKeyboardNotLive,
                secureInputAvailable: false,
                attribution: attribution
            )
            return
        }
        guard keystrokeEpoch == capturedEpoch else {
            captureTraceSkip(.deferredApplyEpochChanged, attribution: attribution)
            return
        }
        let liveDocumentId = safeDocumentIdentifier()
        guard liveDocumentId == capturedDocId else {
            let reasonCode: KeystrokeTraceReasonCode =
                liveDocumentId == nil || liveDocumentId == Self.noFieldDocumentId
                    ? .deferredApplyHostTargetGone
                    : .deferredApplyDocumentIdentityChanged
            captureTraceSkip(reasonCode, attribution: attribution)
            return
        }
        let liveToken = keyboardContextToken(keyboardView)
        guard shouldApplyLookupResult(capturedToken: capturedToken, liveToken: liveToken) else {
            captureTraceSkip(.deferredApplyContextTokenChanged, attribution: attribution)
            return
        }
        for entry in entries {
            recentWordBuffer.markEvaluated(
                typedWord: entry.typedWord,
                commitContextSuffix: entry.commitContextSuffix
            )
        }
    }

    /// Returns true if the cursor sits immediately after an autocorrect of `word`,
    /// tolerating UITextProxy quirks (missing/multiple trailing whitespace).
    /// Delegates to `BackspaceRevertMatcher` for the pure logic; see that type's
    /// documentation for the matching contract and revert-path safety analysis.
    private func isCursorRightAfterTrailingSpaceFollowing(_ word: String) -> Bool {
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        return BackspaceRevertMatcher.isCursorRightAfter(word: word, inContext: context)
    }

    /// Returns the text to insert so the document never has two consecutive spaces,
    /// regardless of what trailing whitespace the transcription carried or what the
    /// document already ends with.
    private func normalizedDictationInsertion(of text: String) -> String {
        let trimmedText = text.trimmingCharacters(in: .whitespaces)
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        if context.isEmpty { return trimmedText }
        if context.last?.isWhitespace == true { return trimmedText }
        return trimmedText + " "
    }

    // MARK: - Greek Final Sigma

    /// Applies the Greek final-sigma rule to the just-completed word: a
    /// trailing `σ` becomes `ς`. Runs BEFORE the commit trigger (space /
    /// punctuation / return) is inserted, at the same sites autocorrect-on-space
    /// evaluates the word. Only in Greek mode and only when the keyboard is the
    /// input target. Rewrites via backspace-and-retype of the single final
    /// character — no second rewriting path is invented.
    private func applyFinalSigmaToCommittedWord() {
        guard settingsCache.language == .greek, inputTarget == .hostApp else {
            lastSigmaConvertedWord = nil  // a commit trigger outside Greek closes the window
            return
        }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        let currentWord = CurrentWordExtractor.extract(from: context).currentWord
        let converted = GreekText.finalSigma(atWordEnd: currentWord)
        guard converted != currentWord else {
            lastSigmaConvertedWord = nil  // nothing to convert — the window is closed
            return
        }
        // The word ends in σ: replace the trailing σ with ς before the trigger
        // lands. The cursor sits after the word, so one backspace removes the σ.
        deleteTargetedBackward()
        insertTargeted("ς")
        lastSigmaConvertedWord = converted
    }

    /// Backspace revert for the Greek final sigma: when the cursor sits directly
    /// after an auto-converted ς, replace it with the typed σ instead of deleting
    /// (Apple system-keyboard behavior), then consume the tracking. The tracking
    /// is deliberately KEPT when the shape check fails — the first backspace
    /// after a space/punctuation commit deletes the trigger character, leaving
    /// the cursor directly after the ς for the next backspace to revert.
    /// No logging on this hot path (Jetsam; docs/LOGGING.md).
    private func revertSigmaIfNeeded() -> Bool {
        guard settingsCache.language == .greek else {
            lastSigmaConvertedWord = nil
            return false
        }
        guard lastSigmaConvertedWord != nil else { return false }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        guard GreekText.shouldRevertSigma(before: context) else { return false }
        deleteTargetedBackward()   // remove the ς
        insertTargeted("σ")        // put the typed form back
        lastSigmaConvertedWord = nil
        return true
    }

    // MARK: - Auto-Capitalization Helpers

    private var effectiveAutoCapActive: Bool { autoCapActive && !userOverrodeAutoCap }

    private var displayedShiftState: ShiftState {
        if shiftState == .lower && effectiveAutoCapActive { return .upper }
        return shiftState
    }

    private func recomputeAutoCap() {
        guard inputTarget == .hostApp else { return }
        // User-facing master toggle (default ON). Read from the App Group on every recompute.
        guard settingsCache.autoCapitalization else {
            autoCapActive = false
            lastAtSentenceStart = false
            lastRecomputedContext = nil
            refreshShiftVisual()
            return
        }

        // Respect the host field's text-input traits — no auto-cap in URL/email/numeric fields
        // or when the host explicitly disables capitalization.
        if AutoCapTraits.shouldSuppress(
            keyboardType: textDocumentProxy.keyboardType,
            autocapitalizationType: textDocumentProxy.autocapitalizationType
        ) {
            autoCapActive = false
            lastAtSentenceStart = false
            lastRecomputedContext = nil
            refreshShiftVisual()
            return
        }
        let context = textDocumentProxy.documentContextBeforeInput ?? ""
        // Dedup: if context is unchanged since the last recompute, the result will be identical — skip.
        if context == lastRecomputedContext { return }
        let wants = AutoCapitalizer.shouldCapitalizeNext(contextBeforeCursor: context, language: settingsCache.language)
        if wants && !lastAtSentenceStart {
            userOverrodeAutoCap = false
        }
        lastAtSentenceStart = wants
        autoCapActive = wants
        lastRecomputedContext = context
        refreshShiftVisual()
    }

    private func refreshShiftVisual() {
        keyboardView.apply(shift: displayedShiftState, layoutMode: layoutMode)
    }

    // MARK: - Helpers

    private func applyShift(to text: String) -> String {
        guard !text.isEmpty else { return text }
        let wantsCaps = shiftState != .lower || effectiveAutoCapActive
        guard wantsCaps else { return text }
        if text == "ς" {
            // Final sigma has no uppercase form; the picker offers Σ separately.
            return text
        }
        if text.rangeOfCharacter(from: .letters) != nil {
            return text.uppercased()
        }
        return text
    }

    // MARK: - Input Target Helpers

    private var hasTextInCurrentTarget: Bool {
        switch inputTarget {
        case .hostApp:     return textDocumentProxy.hasText
        case .emojiSearch: return !(keyboardView.emojiSearchOverlay.searchField.text?.isEmpty ?? true)
        }
    }

    private func insertTargeted(_ text: String) {
        keystrokeEpoch &+= 1  // any document mutation invalidates a pending deferred autocorrect
        switch inputTarget {
        case .hostApp:     textDocumentProxy.insertText(text)
        case .emojiSearch: keyboardView.emojiSearchOverlay.searchField.insertText(text)
        }
    }

    private func deleteTargetedBackward() {
        keystrokeEpoch &+= 1  // any document mutation invalidates a pending deferred autocorrect
        switch inputTarget {
        case .hostApp:
            textDocumentProxy.deleteBackward()
        case .emojiSearch:
            keyboardView.emojiSearchOverlay.searchField.deleteBackward()
        }
    }

    // MARK: - Backspace Timer

    private func scheduleBackspaceTimer(after interval: TimeInterval, repeats: Bool) {
        backspaceTimer?.invalidate()
        backspaceTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: repeats) { [weak self] timer in
            guard let self = self else { timer.invalidate(); return }
            self.handleBackspaceTick()
        }
    }

    private func handleBackspaceTick() {
        // In search mode, always use char-repeat (no word-mode) since the
        // search field is a single-line input with no need for word-level deletion.
        if inputTarget == .emojiSearch {
            guard hasTextInCurrentTarget else {
                backspaceTimer?.invalidate()
                backspaceTimer = nil
                backspacePhase = nil
                backspaceNilContextRetries = 0
                return
            }
            deleteTargetedBackward()
            captureKeyTrace(action: .backspace)
            HapticsManager.shared.tapImpact()
            scheduleSuggestionRefresh()
            scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceCharRepeatInterval, repeats: true)
            return
        }

        switch backspacePhase {
        case .charRepeat:
            deleteTargetedBackward()
            captureKeyTrace(action: .backspace)
            HapticsManager.shared.tapImpact()
            backspaceSingleCharCount += 1
            scheduleSuggestionRefresh()

            let context = textDocumentProxy.documentContextBeforeInput
            if context == nil || context?.isEmpty == true {
                backspaceNilContextRetries += 1
                if backspaceNilContextRetries > SharedConfig.Defaults.backspaceNilContextRetryLimit {
                    backspaceTimer?.invalidate()
                    backspaceTimer = nil
                    backspacePhase = nil
                    backspaceNilContextRetries = 0
                    return
                }
                scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceNilContextRetryInterval, repeats: false)
                return
            }

            backspaceNilContextRetries = 0

            if backspaceSingleCharCount >= SharedConfig.Defaults.backspaceCharsBeforeWordMode {
                backspacePhase = .wordRepeat
                scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceWordRepeatInterval, repeats: false)
            } else {
                scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceCharRepeatInterval, repeats: true)
            }

        case .wordRepeat:
            let context = textDocumentProxy.documentContextBeforeInput
            if context == nil || context?.isEmpty == true {
                // Host withholding context — retry after delay instead of deleting blind.
                backspaceNilContextRetries += 1
                if backspaceNilContextRetries > SharedConfig.Defaults.backspaceNilContextRetryLimit {
                    backspaceTimer?.invalidate()
                    backspaceTimer = nil
                    backspacePhase = nil
                    backspaceNilContextRetries = 0
                    return
                }
                scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceNilContextRetryInterval, repeats: false)
                return
            }

            // Got context — reset retries and do whole-word burst deletion.
            backspaceNilContextRetries = 0
            let n = BackspaceModel.wordUnitLength(for: context)
            guard n > 0 else {
                backspaceTimer?.invalidate()
                backspaceTimer = nil
                backspacePhase = nil
                return
            }
            for _ in 0..<n {
                deleteTargetedBackward()
                captureKeyTrace(action: .backspace)
                HapticsManager.shared.tapImpact()
            }
            scheduleSuggestionRefresh()
            scheduleBackspaceTimer(after: SharedConfig.Defaults.backspaceWordRepeatInterval, repeats: false)

        case nil:
            break
        }
    }
}
