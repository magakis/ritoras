import Dispatch
import Foundation
import AVFoundation
import UIKit

/// Wakes one recording's chunk consumer. Signals coalesce: a signal sent while no
/// one waits is kept as a single pending wake, so an enqueue that lands between the
/// consumer's empty check and its wait is never lost.
final class ChunkConsumerWake: @unchecked Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Never>
    }

    // Guards every field. Each wait carries an id so a timeout or cancel left over from
    // an earlier wait can never release a later one.
    private let lock = NSLock()
    private var pending = false
    private var finished = false
    private var waiter: Waiter?

    func signal() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        guard let current = waiter else {
            pending = true
            lock.unlock()
            return
        }
        waiter = nil
        lock.unlock()
        current.continuation.resume()
    }

    /// Releases current and later waits; used when a recording's queue is replaced.
    func finish() {
        lock.lock()
        finished = true
        let current = waiter
        waiter = nil
        lock.unlock()
        current?.continuation.resume()
    }

    /// Returns on the next signal, on `finish()`, on cancellation, or after the timeout.
    /// The timeout keeps the consumer's transport-health check running while idle, so
    /// callers must re-check their state after every return.
    func wait(timeoutNanoseconds: UInt64) async {
        let waitID = UUID()
        var timeoutTask: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.lock()
                if pending {
                    pending = false
                    lock.unlock()
                    continuation.resume()
                    return
                }
                if finished || Task.isCancelled {
                    lock.unlock()
                    continuation.resume()
                    return
                }
                let displaced = waiter
                waiter = Waiter(id: waitID, continuation: continuation)
                lock.unlock()
                // A concurrent wait takes over the slot; the displaced caller returns and re-checks.
                displaced?.continuation.resume()
                timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                    self.resumeWait(waitID)
                }
            }
        } onCancel: {
            self.resumeWait(waitID)
        }
        timeoutTask?.cancel()
    }

    private func resumeWait(_ waitID: UUID) {
        lock.lock()
        guard let current = waiter, current.id == waitID else { lock.unlock(); return }
        waiter = nil
        lock.unlock()
        current.continuation.resume()
    }
}

/// Thread-safe in-memory queue of audio chunks awaiting WebSocket send.
/// Shared between the chunk splitter audio thread (producer, off-MainActor), the
/// @MainActor view model, and the background consumer Task. Marked
/// @unchecked Sendable because all access is serialized via internal NSLock.
final class ChunkSendQueue: @unchecked Sendable {
    enum CapacityWaitResult: Sendable {
        case available
        case inactive
        case timedOut
        case cancelled
    }

    // The next recovery chunk can occupy one additional slot after this threshold.
    static let maximumRecoveryQueueDepth = 1
    private static let recoveryCapacityPollNanoseconds: UInt64 = 5_000_000

    private var chunks: [(UInt32, [Float])] = []
    private var producedChunks = 0
    private var recordingActive = false
    private var wake = ChunkConsumerWake()
    private let lock = NSLock()

    /// Wake for the current recording's consumer. Replaced on each new recording so a
    /// previous session's consumer cannot be woken by, or wake into, the next one.
    var consumerWake: ChunkConsumerWake { lock.lock(); defer { lock.unlock() }; return wake }

    @discardableResult
    func enqueue(id: UInt32, samples: [Float]) -> Bool {
        lock.lock()
        guard recordingActive else { lock.unlock(); return false }
        chunks.append((id, samples))
        producedChunks += 1
        let currentWake = wake
        lock.unlock()
        currentWake.signal()
        return true
    }

    func dequeue() -> (UInt32, [Float])? {
        lock.lock(); defer { lock.unlock() }
        guard !chunks.isEmpty else { return nil }
        return chunks.removeFirst()
    }

    var isEmpty: Bool { lock.lock(); defer { lock.unlock() }; return chunks.isEmpty }
    var depth: Int { lock.lock(); defer { lock.unlock() }; return chunks.count }
    var producedCount: Int { lock.lock(); defer { lock.unlock() }; return producedChunks }
    var isRecordingActive: Bool { lock.lock(); defer { lock.unlock() }; return recordingActive }

    func waitForRecoveryCapacity(until deadlineUptimeNanoseconds: UInt64) async -> CapacityWaitResult {
        while true {
            guard !Task.isCancelled else { return .cancelled }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadlineUptimeNanoseconds else { return .timedOut }
            let snapshot = recoveryCapacitySnapshot()
            guard snapshot.isRecordingActive else { return .inactive }
            if snapshot.depth <= Self.maximumRecoveryQueueDepth { return .available }

            do {
                try await Task.sleep(nanoseconds: min(
                    Self.recoveryCapacityPollNanoseconds,
                    deadlineUptimeNanoseconds - now
                ))
            } catch {
                return .cancelled
            }
        }
    }

    func setRecordingActive(_ value: Bool) {
        lock.lock()
        recordingActive = value
        let currentWake = wake
        lock.unlock()
        currentWake.signal()
    }

    /// Reset queue contents for a new recording (keeps recordingActive).
    func resetForNewRecording() {
        lock.lock()
        chunks.removeAll()
        producedChunks = 0
        let previousWake = wake
        wake = ChunkConsumerWake()
        lock.unlock()
        previousWake.finish()
    }

    /// Full reset including recordingActive (used by cancel).
    func clearAll() {
        lock.lock()
        chunks.removeAll()
        producedChunks = 0
        recordingActive = false
        let currentWake = wake
        lock.unlock()
        currentWake.signal()
    }

    private func recoveryCapacitySnapshot() -> (depth: Int, isRecordingActive: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (chunks.count, recordingActive)
    }
}

private func remainingStopBudgetNanoseconds(until deadlineUptimeNanoseconds: UInt64) -> UInt64 {
    let now = DispatchTime.now().uptimeNanoseconds
    return deadlineUptimeNanoseconds > now ? deadlineUptimeNanoseconds - now : 0
}

/// Turns continuous Stream PCM into numbered frames and appends them to the
/// send queue. Wraps `UnifiedFrameSession`, and counts frames that are queued
/// or in flight so the session's 64-frame bound covers the whole pipeline.
/// Marked @unchecked Sendable because all state is serialized via NSLock.
final class ContinuousFrameProducer: @unchecked Sendable {
    enum Failure: Equatable {
        case frameRejected(UnifiedFrameSession.Rejection)
        /// The send queue is no longer accepting audio (recording ended or cancelled).
        case queueInactive
    }

    private let lock = NSLock()
    private var session = UnifiedFrameSession()
    private var outstandingFrames = 0
    private let queue: ChunkSendQueue

    init(queue: ChunkSendQueue) {
        self.queue = queue
    }

    /// Appends one converted buffer. Returns a failure once the producer stops accepting audio.
    func append(_ samples: [Float]) -> Failure? {
        lock.lock(); defer { lock.unlock() }
        return apply(session.append(samples, queuedFrameCount: outstandingFrames))
    }

    /// Emits the remainder exactly once. A repeated call returns no frames.
    func finish() -> Failure? {
        lock.lock(); defer { lock.unlock() }
        return apply(session.finish(queuedFrameCount: outstandingFrames))
    }

    /// Discards pending samples and rejects later appends. Frames already in
    /// the send queue are cleared by the caller.
    func abort() {
        lock.lock(); defer { lock.unlock() }
        session.abort()
        outstandingFrames = 0
    }

    /// Called by the consumer after a frame has been sent successfully.
    func markSent() {
        lock.lock(); defer { lock.unlock() }
        outstandingFrames = max(0, outstandingFrames - 1)
    }

    private func apply(_ outcome: UnifiedFrameSession.Outcome) -> Failure? {
        switch outcome {
        case .rejected(let rejection):
            return .frameRejected(rejection)
        case .frames(let frames):
            for frame in frames {
                guard queue.enqueue(id: frame.id, samples: frame.samples) else {
                    return .queueInactive
                }
                outstandingFrames += 1
            }
            return nil
        }
    }
}

/// Thread-safe holder of the latest published dictation snapshot. Read by the
/// localhost server's background `conn_queue` (via the `/state` route), written
/// by the @MainActor view model. Marked @unchecked Sendable because all access
/// is serialized via internal NSLock.
private final class LastPayloadHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _payload: DictationPayload?

    func get() -> DictationPayload? {
        lock.lock(); defer { lock.unlock() }
        return _payload
    }

    func set(_ payload: DictationPayload?) {
        lock.lock(); defer { lock.unlock() }
        _payload = payload
    }
}

struct ChunkReviewRecord {
    let id: UInt32
    let index: Int
    let reason: String
    let silenceMs: Double
    let speechMs: Double
    let totalMs: Double
    var sentAt: Date?
    let offsetMsFromStart: Double
    var audioURL: URL?
    var responseText: String?
}

@MainActor
final class DictationViewModel: ObservableObject {
    enum DictationPhase: Equatable {
        case connecting
        case recording
        case transcribing
        case done(String)
        case error(String)
        case cancelled
    }

    private enum StreamChunkConsumerOutcome: Equatable, Sendable {
        case drained
        case sendFailed
        case cancelled
        case timedOut
    }

    private struct StopCompletionWaiter {
        let continuation: CheckedContinuation<Bool, Never>
        var timeoutTask: Task<Void, Never>?
    }

    @Published var phase: DictationPhase = .recording {
        didSet {
            if case .done = oldValue, case .error = phase {
                FileLogger.shared.debug(.transcription, "preserving .done from racing error publish")
                phase = oldValue
                return
            }
            if isTerminalResult(oldValue), phase == .cancelled {
                phase = oldValue
                return
            }
            if earlyCancelledSessionID == activeID,
               earlyCancelledSessionID != nil,
               phase != .cancelled {
                phase = .cancelled
                return
            }
            if let activeID,
               SharedConfig.pendingDictationCancel()?.id == activeID,
               isActivePhase(oldValue),
               isTerminalResult(phase) {
                phase = oldValue
                scheduleDurableCancellation(for: activeID)
                return
            }
            updateServerProbeRefreshTimer()
            let intermediatePublished = updateStateSnapshot()        // publish intermediate states first (app-group)
            let terminalPublished = storeTerminalResultIfNeeded()    // publish terminal result — BEFORE the post
            switch phase {
            case .connecting, .recording, .transcribing:
                if localhostServer != nil {
                    startHealthCheckTimer()
                }
            default:
                stopHealthCheckTimer()
            }
            if intermediatePublished || terminalPublished {
                DarwinNotifier.post(SharedConfig.Defaults.darwinStateChangedNotificationName)  // LAST — only signal after data is visible
            }
        }
    }
    @Published private(set) var livePartial: String = ""
    @Published private(set) var activeModeLabel: String = ""
    @Published private(set) var streamConnectionNotice: String?
    @Published private(set) var streamConnectionRetrySessionID: UUID?
    @Published private(set) var streamConnectionRetryInProgress = false
    @Published private(set) var chunkSplitterState: ChunkSplitterFrameState?
    @Published private(set) var chunkDispatchCount = 0
    @Published private(set) var chunkReviews: [ChunkReviewRecord] = []
    @Published private(set) var fallbackNotice: String?
    @Published private(set) var currentResultUsedSavedAudioFallback = false

    // MARK: - Localhost Server (Phase 1)

    private var localhostServer: LocalhostServer?

    /// Re-entrancy guard + generation token for ensureLocalhostServerHealthy().
    /// The boolean is set synchronously before the first await; the token is
    /// compared after the await so a rapid foreground→background→foreground
    /// cycle cannot run two concurrent health checks that both restart the server.
    private var isEnsuringLocalhostHealth = false
    private var ensureHealthToken = 0

    /// Periodic localhost health check timer. Runs only while a dictation is
    /// connecting, recording, or transcribing so a "ready but wedged" listener
    /// is caught even when the app stays foregrounded (no scenePhase transition).
    private var healthCheckTimer: Timer?
    private static let healthCheckInterval: TimeInterval = 10.0
    private var serverProbeRefreshTimer: Timer?
    private var serverProbeRefreshTask: Task<Void, Never>?
    private var serverProbeRefreshTaskID: UUID?
    private var sceneIsActive = false

    /// Locked holder of the latest published snapshot, readable from the
    /// localhost server's background conn_queue without touching @MainActor state.
    private let lastPayloadHolder = LastPayloadHolder()

    /// Monotonic revision counter for app-group snapshot writes.
    /// Bumped on every write so the keyboard can detect freshness.
    private var snapshotRevision: UInt64 = 0
    private var returnToIdleDeadline: Date?

    private var recorder: AudioRecorder?
    private var artifactCaptures: [UUID: DictationArtifactCapture] = [:]
    private(set) var activeID: UUID?
    private var loggedDictationEndIDs: Set<UUID> = []
    private var activeDictationMode: SharedConfig.DictationMode?
    /// Stream only: frames the continuous PCM path appends to the send queue. Nil in other modes.
    private var continuousFrameProducer: ContinuousFrameProducer?
    /// Session whose consumer has attempted an audio send. Stream never reconnects
    /// after this point, because audio on the old socket cannot be replayed.
    private var continuousAudioAttemptedSessionID: UUID?
    /// True for both live transports (Chunked and Stream); Full (batch) is false.
    var activeModeIsLiveStream: Bool {
        activeDictationMode == .stream || activeDictationMode == .unifiedStream
    }
    private var stopInFlightSessionID: UUID?
    private var stopFinalizationReadySessionIDs: Set<UUID> = []
    private var stopFinalizationReadyWaiters: [UUID: [CheckedContinuation<Bool, Never>]] = [:]
    private var stopCompletionWaiters: [UUID: [UUID: StopCompletionWaiter]] = [:]
    private var replacementFinalizingSessionIDs: Set<UUID> = []
    private var replacementFinalizationDeadlines: [UUID: Date] = [:]
    private var replacementAudioURLs: [UUID: URL] = [:]
    private var replacementFailureMessages: [UUID: String] = [:]
    private var earlyCancelledSessionID: UUID?
    private var cancellationInProgressID: UUID?
    private var cancellationTasks: [UUID: Task<Void, Never>] = [:]
    private var isStartInProgress = false
    private var queuedStartContinuations: [CheckedContinuation<Void, Never>] = []
    private var scheduledDurableCancelID: UUID?
    /// Start of the current recording; @Published so the overlay badge can render
    /// live elapsed time. Deliberately has NO didSet — unlike `phase`, publishing
    /// this must not write IPC snapshots.
    @Published private(set) var recordingStartTime: Date?
    private var firstChunkSentAt: Date?
    private var firstPartialReceivedAt: Date?
    private var chunksSentThisSession = 0
    private var chunkSentAt: [UInt32: Date] = [:]
    private var chunkResultsReceived: Set<UInt32> = []
    private var chunkFinalTexts: [UInt32: String] = [:]
    private var chunkFinalResultKinds: [UInt32: StreamChunkResultKind] = [:]

    private var streamRecorder: StreamingAudioRecorder?
    private var streamClient: WhisperStreamClient?
    /// Bounds initial candidate attempts; reconnects keep the client's 32s default.
    private static let streamConnectAttemptTimeout: TimeInterval = 3
    private var finalRecordingToken: String?
    private var chunkAudioStore: ChunkAudioStore?
    // One fresh-server-session recovery attempt bounds each dictation's reconnect budget.
    private var streamReconnectAttemptedSessionID: UUID?
    private var chunkSplitterTelemetryWriter: ChunkSplitterTelemetryFileWriter?
    private var streamChunkSplitterTelemetry: StreamingChunkSplitterTelemetry?
    private var lastChunkSplitterPublishTime: Date?
    private var lastPublishedChunkSplitterState: ChunkSplitterFrameState?

    private var selectedServer: String?
    private var serverSelectionTask: Task<ServerSelectionResult, Never>?
    private var streamConnectGraceSessionID: UUID?
    /// Lets stop skip its connect grace after every candidate is definitively exhausted.
    private var streamConnectWalkFinishedSessionID: UUID?
    private static let streamRetryableConnectNotice = "Couldn't connect. Retry connection, or stop to save audio."

    private struct StreamConnectionInputs {
        let sessionID: UUID
        let mode: SharedConfig.DictationMode
        let recorder: StreamingAudioRecorder
        let servers: [String]
        let aacEnabled: Bool
        let aacSourceSampleRate: Int
    }

    private struct StreamConnectionCandidateList {
        let valid: [String]
        let rejected: [String]
    }

    private struct StreamRetryContext {
        let inputs: StreamConnectionInputs
        let orderedServers: [String]
        let probeSelectedServer: String?
        let candidates: StreamConnectionCandidateList
    }

    private enum StreamConnectAttemptOutcome {
        case connected
        case failed
        case stale
    }

    private var streamRetryContext: StreamRetryContext?
    private var streamConnectWalkID: UUID?

    // MARK: - Stream Chunk Queue

    private let chunkSendQueue = ChunkSendQueue()
    private var streamConnectTask: Task<Void, Never>?
    private var chunkConsumerTask: Task<StreamChunkConsumerOutcome, Never>?
    /// The current recording's Test chunk policy, captured right after its recorder's start() succeeds.
    /// Reset at each queue setup so a previous recording's value never carries over.
    private var chunkConsumerUsesTestPolicy = false
    private var receiveTask: Task<String, Error>?
    // A replacement may need a new receiver while the prior session still awaits its final.
    private var streamReceiveTaskSessionID: UUID?
    private var streamReceiveTasksBySessionID: [UUID: Task<String, Error>] = [:]
    private var transcriptionTask: Task<Void, Never>?

    /// Diagnostic only: true once the streaming server has returned ≥1 partial
    /// transcription for the current session. Reset in start() and retained for
    /// failure diagnostics; it does not gate acceptance of a non-empty final.
    private var transcriptionDeliveredThisSession = false

    /// Idempotency guard: tracks job IDs currently being retried to prevent
    /// concurrent retries of the same job (defense against retry loops).
    private var retryingJobIds: Set<UUID> = []
    private var finalizingRecoveredJobIDs: Set<UUID> = []
    private let retryLock = NSLock()
    private var backgroundSubmissionWaitIDs: Set<UUID> = []
    private var reconcilingBackgroundUploadIDs: Set<UUID> = []
    private var backgroundUploadObserver: NSObjectProtocol?

    /// Matches `streamFinalTimeout` (300 seconds). A replacement session may wait that
    /// long for a slow server's final before a new start is allowed. A stalled server
    /// can therefore block a new start for up to 5 minutes.
    private static let replacementFinalizeBudget: TimeInterval = 300

    init() {
        backgroundUploadObserver = NotificationCenter.default.addObserver(
            forName: BackgroundTranscriptionUploader.durableUpdateNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let id = notification.object as? UUID,
                  let record = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if record.uploadTerminalKind == "accepted",
                   let jobId = record.serverJobId,
                   let endpoint = record.statusEndpoint {
                    self.reconcileLateBackgroundAcceptance(
                        id: id, serverJobId: jobId, statusEndpoint: endpoint)
                } else if !self.backgroundSubmissionWaitIDs.contains(id) {
                    self.routePendingJobToSavedAudio(
                        record, error: record.uploadTerminalReason ?? "Background upload failed")
                }
            }
        }
    }

    // MARK: - Localhost Server Helpers

    /// Returns the latest published snapshot. `nonisolated` so the localhost
    /// server's background conn_queue can call it directly — it touches only
    /// the locked `lastPayloadHolder`, never @MainActor state.
    nonisolated func currentSnapshot() -> DictationPayload? {
        lastPayloadHolder.get()
    }

    /// Starts the localhost HTTP server if not already running. Idempotent.
    func startLocalhostServer() {
        guard localhostServer == nil else {
            FileLogger.shared.debug(.network, "DictationViewModel: localhost server already running")
            return
        }

        let server = LocalhostServer(
            port: SharedConfig.Defaults.localhostServerPort,
            onStop:   { [weak self] sessionID in
                guard let self else { return }
                await self.stop(expectedID: sessionID)
            },
            onCancel: { [weak self] sessionID in
                guard let self else { return }
                await self.cancel(expectedID: sessionID)
            },
            onState:  { [weak self] in self?.currentSnapshot() }
        )

        do {
            try server.start()
            localhostServer = server
            FileLogger.shared.info(.app, "DictationViewModel: localhost server started",
                                   payload: ["port": SharedConfig.Defaults.localhostServerPort])
        } catch {
            FileLogger.shared.error(.app, "DictationViewModel: failed to start localhost server",
                                    payload: ["error": error.localizedDescription])
        }
    }

    /// Verifies the localhost server is still responding and restarts it if not.
    /// Called on app activation after the idempotent launch/activation start.
    /// Not async: the SwiftUI scenePhase call site stays synchronous; the async
    /// work runs in a @MainActor Task guarded against re-entrancy.
    func ensureLocalhostServerHealthy() {
        guard let server = localhostServer else { return }

        Task { @MainActor [weak self] in
            guard let self, !self.isEnsuringLocalhostHealth else { return }
            self.isEnsuringLocalhostHealth = true
            defer { self.isEnsuringLocalhostHealth = false }

            let token = self.ensureHealthToken
            let healthy = await LocalhostClient.healthCheck()

            guard token == self.ensureHealthToken,
                  self.localhostServer === server else { return }

            if healthy {
                FileLogger.shared.debug(.network, "localhost health check ok")
                return
            }
            // Replacing a non-ready listener can race its startup or automatic retry.
            if !server.isHealthy && server.hasListener { return }
            FileLogger.shared.warn(.network, "localhost server unhealthy on probe, restarting")
            server.restart()
        }
    }

    /// Starts the periodic localhost health check timer. Runs only while a
    /// dictation is actively recording or transcribing; stopped on terminal
    /// phases and in deinit so it never survives a session.
    private func startHealthCheckTimer() {
        guard healthCheckTimer == nil else { return }
        healthCheckTimer = Timer.scheduledTimer(withTimeInterval: Self.healthCheckInterval, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                // Fast-path: the listener is already dead — restart synchronously
                // without the GET /health network round-trip.
                if self.localhostServer?.isHealthy == false || self.localhostServer?.hasListener == false {
                    FileLogger.shared.warn(.network, "localhost server listener dead, restarting")
                    self.localhostServer?.restart()
                    return
                }
                self.ensureLocalhostServerHealthy()
            }
        }
    }

    private func stopHealthCheckTimer() {
        healthCheckTimer?.invalidate()
        healthCheckTimer = nil
    }

    func setSceneActive(_ isActive: Bool) {
        sceneIsActive = isActive
        updateServerProbeRefreshTimer()
    }

    private func isServerProbeRefreshEligible() -> Bool {
        sceneIsActive || (activeID != nil && isActivePhase(phase))
    }

    private func updateServerProbeRefreshTimer() {
        guard isServerProbeRefreshEligible() else {
            serverProbeRefreshTimer?.invalidate()
            serverProbeRefreshTimer = nil
            serverProbeRefreshTaskID = nil
            serverProbeRefreshTask?.cancel()
            serverProbeRefreshTask = nil
            return
        }

        guard serverProbeRefreshTimer == nil else { return }
        serverProbeRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: SharedConfig.Defaults.serverProbeRefreshIntervalSeconds,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshServerProbeRanking()
            }
        }
    }

    private func refreshServerProbeRanking() {
        guard isServerProbeRefreshEligible() else {
            FileLogger.shared.debug(.network, "server selection refresher tick skipped", payload: [
                "reason": "scene-inactive-and-no-active-dictation"
            ])
            return
        }
        guard serverProbeRefreshTask == nil else { return }
        let servers = SharedConfig.load().servers
        let refreshID = UUID()
        serverProbeRefreshTaskID = refreshID
        FileLogger.shared.debug(.network, "server selection refresher tick", payload: [
            "serverCount": servers.count,
            "sceneActive": sceneIsActive,
            "dictationActive": activeID != nil && isActivePhase(phase)
        ])

        serverProbeRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.serverProbeRefreshTaskID == refreshID {
                    self.serverProbeRefreshTaskID = nil
                    self.serverProbeRefreshTask = nil
                }
            }

            let selection = await WhisperClient.refreshServerRanking(
                servers: servers,
                collectKeyboardServicesSlots: true
            )
            guard !Task.isCancelled,
                  self.serverProbeRefreshTaskID == refreshID,
                  let server = selection.server,
                  selection.modelLoaded == false else { return }
            Task.detached(priority: .utility) {
                await WhisperClient.warmup(serverURL: server)
            }
        }
    }

    /// Publishes intermediate states (connecting, recording, transcribing, cancelled) to app-group snapshot.
    private func updateStateSnapshot() -> Bool {
        let payloadStatus: DictationPayload.Status?
        switch phase {
        case .connecting:
            payloadStatus = .recording
        case .recording:
            payloadStatus = .recording
        case .transcribing:
            payloadStatus = .transcribing
        case .cancelled:
            payloadStatus = .cancelled
        case .done, .error:
            payloadStatus = nil   // terminal results handled by storeTerminalResultIfNeeded
        }
        if let payloadStatus = payloadStatus {
            return publishSnapshot(status: payloadStatus)
        }
        return false
    }

    private func setPinnedServer(_ server: String?, for jobId: UUID) {
        if replacementFinalizingSessionIDs.contains(jobId), activeID != jobId {
            if var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
                pending.resolvedServer = server
                _ = FailedJobStore.shared.updatePending(pending)
            }
            if let server {
                FailedJobStore.shared.updateServer(jobId: jobId, server: server)
            }
            return
        }
        SharedConfig.setSelectedServer(server)
        if var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
            pending.resolvedServer = server
            if !FailedJobStore.shared.updatePending(pending) {
                FileLogger.shared.error(.app, "Could not persist resolved transcription server",
                                        payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
            }
        }
        if let server {
            FailedJobStore.shared.updateServer(jobId: jobId, server: server)
        }
        guard activeID == jobId, selectedServer != server else { return }
        selectedServer = server
        switch phase {
        case .connecting, .recording, .transcribing:
            if updateStateSnapshot() {
                DarwinNotifier.post(SharedConfig.Defaults.darwinStateChangedNotificationName)
            }
        case .done, .error, .cancelled:
            break
        }
    }

    /// Captures terminal results (`.done`, `.error`) and publishes them
    /// through the app-group canonical snapshot.
    private func storeTerminalResultIfNeeded() -> Bool {
        guard let id = activeID else { return false }
        let snapshotStatus: DictationPayload.Status?
        let snapshotText: String?
        let snapshotError: String?
        switch phase {
        case .done(let text):
            snapshotStatus = .completed
            snapshotText = text
            snapshotError = nil
        case .error(let msg):
            snapshotStatus = .error
            snapshotText = nil
            snapshotError = msg
        default:
            snapshotStatus = nil
            snapshotText = nil
            snapshotError = nil
        }
        if let snapshotStatus = snapshotStatus {
            return publishSnapshot(status: snapshotStatus, text: snapshotText, errorMessage: snapshotError)
        }
        return false
    }

    /// Publishes the current dictation state to the app-group canonical snapshot.
    @discardableResult
    private func publishSnapshot(status: DictationPayload.Status, text: String? = nil, errorMessage: String? = nil) -> Bool {
        guard let activeID = activeID else {
            FileLogger.shared.warn(.app, "publishSnapshot: no activeID, skipping")
            return false
        }
        if isActiveSnapshotStatus(status),
           SharedConfig.pendingDictationCancel()?.id == activeID {
            scheduleDurableCancellation(for: activeID)
            return false
        }
        snapshotRevision &+= 1
        let payload = DictationPayload(
            id: activeID,
            status: status,
            text: text,
            errorMessage: errorMessage,
            returnToIdleDeadline: returnToIdleDeadline,
            server: selectedServer,
            timestamp: Date(),
            revision: snapshotRevision
        )
        // Mirror into the locked holder so the localhost /state fallback can serve
        // the same payload even when the app-group container is nil (SideStore).
        lastPayloadHolder.set(payload)
        // ALL snapshots go to the app-group container FILE (cfprefsd bypass) so the
        // keyboard discovers each state — recording, transcribing, terminal —
        // sub-second instead of waiting ~2s for cfprefsd. Order is deliberate: file
        // BEFORE UserDefaults, both before the Darwin post. The keyboard clears the
        // file only on terminal results.
        SharedConfig.setSnapshotFile(payload)
        FileLogger.shared.debug(.app, "snapshot file written",
                                payload: ["status": status.rawValue,
                                          "rev": snapshotRevision,
                                          "id": String(activeID.uuidString.prefix(8))],
                                session: .init(id: activeID), eventTimestamp: payload.timestamp)
        SharedConfig.setDictationSnapshot(payload)
        if status == .cancelled || status == .completed || status == .error {
            SharedConfig.clearPendingDictationCancel(matching: activeID)
            logDictationEnd(id: activeID, outcome: status.rawValue, at: payload.timestamp)
        }
        return true
    }

    private func publishFinalizingSessionTerminalSnapshot(
        id: UUID,
        status: DictationPayload.Status,
        text: String? = nil,
        errorMessage: String? = nil
    ) {
        // The new session owns `phase`; detached results must publish with their captured ID.
        snapshotRevision &+= 1
        let payload = DictationPayload(
            id: id,
            status: status,
            text: text,
            errorMessage: errorMessage,
            returnToIdleDeadline: nil,
            server: nil,
            timestamp: Date(),
            revision: snapshotRevision)
        lastPayloadHolder.set(payload)
        SharedConfig.setSnapshotFile(payload)
        SharedConfig.setDictationSnapshot(payload)
        SharedConfig.clearPendingDictationCancel(matching: id)
        logDictationEnd(id: id, outcome: status.rawValue, at: payload.timestamp)
        DarwinNotifier.post(SharedConfig.Defaults.darwinStateChangedNotificationName)
    }

    private func logDictationEnd(id: UUID, outcome: String, at timestamp: Date = Date()) {
        guard loggedDictationEndIDs.insert(id).inserted else { return }
        FileLogger.shared.info(.transcription, "dictation ended",
                               session: .init(id: id, lifecycle: .end(.dictation, outcome: outcome)),
                               eventTimestamp: timestamp)
    }

    private func isDetachedReplacementFinalization(_ id: UUID) -> Bool {
        replacementFinalizingSessionIDs.contains(id) && activeID != id
    }

    private func finishArtifactCapture(
        _ id: UUID, audio: URL?, server: String? = nil, delivered: String? = nil,
        outcome: DictationDiagnosticsAudioStore.Outcome
    ) {
        guard let capture = artifactCaptures.removeValue(forKey: id) else { return }
        guard let audio else {
            capture.discard()
            return
        }
        if let server { capture.append(.text(.serverFinal, server)) }
        if let delivered { capture.append(.text(.deliveredFinal, delivered)) }
        capture.finish(audio: audio, outcome: outcome, endedAt: Date())
    }

    private func captureRecoveredArtifacts(
        id: UUID, audio: URL, text: String, delivered: Bool, endedAt: Date,
        provenance: DictationArtifactCapture.Provenance?
    ) {
        if let capture = artifactCaptures.removeValue(forKey: id) {
            capture.append(.text(.recoveredServerFinal, text))
            if delivered { capture.append(.text(.deliveredFinal, text)) }
            capture.finish(audio: audio, outcome: .transcribed, endedAt: endedAt)
        } else {
            DictationArtifactCapture.recover(id: id, audio: audio, text: text, delivered: delivered,
                                             endedAt: endedAt, provenance: provenance)
        }
    }

    func reconcileOnActivation() {
        if let pendingCancel = SharedConfig.pendingDictationCancel(),
           activeID == pendingCancel.id,
           isActivePhase(phase) {
            scheduleDurableCancellation(for: pendingCancel.id)
        }
        republishCurrentSnapshot()
    }

    private func republishCurrentSnapshot() {
        if let activeID {
            let published: Bool
            switch phase {
            case .connecting, .recording:
                published = publishSnapshot(status: .recording)
            case .transcribing:
                published = publishSnapshot(status: .transcribing)
            case .done(let text):
                published = publishSnapshot(status: .completed, text: text)
            case .error(let message):
                published = publishSnapshot(status: .error, errorMessage: message)
            case .cancelled:
                published = publishSnapshot(status: .cancelled)
            }
            if published {
                DarwinNotifier.post(SharedConfig.Defaults.darwinStateChangedNotificationName)
            }
            return
        }

        guard let payload = currentSnapshot() else { return }
        let pendingCancelMatches = SharedConfig.pendingDictationCancel()?.id == payload.id
        let publishCancelled = pendingCancelMatches && isActiveSnapshotStatus(payload.status)
        let status = publishCancelled ? DictationPayload.Status.cancelled : payload.status
        snapshotRevision = max(snapshotRevision, payload.revision ?? 0) &+ 1
        let refreshedPayload = DictationPayload(
            id: payload.id,
            status: status,
            text: publishCancelled ? nil : payload.text,
            errorMessage: publishCancelled ? nil : payload.errorMessage,
            returnToIdleDeadline: payload.returnToIdleDeadline,
            server: payload.server,
            timestamp: Date(),
            revision: snapshotRevision
        )
        lastPayloadHolder.set(refreshedPayload)
        SharedConfig.setSnapshotFile(refreshedPayload)
        SharedConfig.setDictationSnapshot(refreshedPayload)
        if status == .cancelled || status == .completed || status == .error {
            SharedConfig.clearPendingDictationCancel(matching: payload.id)
        }
        DarwinNotifier.post(SharedConfig.Defaults.darwinStateChangedNotificationName)
    }

    private func isActivePhase(_ phase: DictationPhase) -> Bool {
        switch phase {
        case .connecting, .recording, .transcribing:
            return true
        case .done, .error, .cancelled:
            return false
        }
    }

    private func isActiveSnapshotStatus(_ status: DictationPayload.Status) -> Bool {
        switch status {
        case .recording, .transcribing:
            return true
        case .completed, .error, .cancelled:
            return false
        }
    }

    private func isTerminalResult(_ phase: DictationPhase) -> Bool {
        switch phase {
        case .done, .error:
            return true
        case .connecting, .recording, .transcribing, .cancelled:
            return false
        }
    }

    /// Makes one bounded GET for each previously accepted job. Reconciliation
    /// never submits audio; ambiguous records stay available for manual recovery.
    func reconcilePendingJobsOnLaunch() async {
        let launchSessionID = activeID
        guard launchSessionID == nil, recorder == nil, streamRecorder == nil else { return }

        // The store is app-local Application Support. It cannot repair a missing
        // SideStore app-group container; recovered delivery still uses that channel.
        let records = Array(FailedJobStore.shared.listPending().prefix(20))
        for originalRecord in records {
            guard !Task.isCancelled,
                  activeID == launchSessionID,
                  recorder == nil, streamRecorder == nil else { return }

            guard originalRecord.state == .accepted || originalRecord.state == .ready,
                  let server = originalRecord.resolvedServer,
                  let endpoint = originalRecord.statusEndpoint else { continue }
            guard !reconcilingBackgroundUploadIDs.contains(originalRecord.jobId) else { continue }
            reconcilingBackgroundUploadIDs.insert(originalRecord.jobId)
            defer { reconcilingBackgroundUploadIDs.remove(originalRecord.jobId) }

            if originalRecord.state == .accepted {
                let action = PendingJobRecoveryRules.recoveryAction(
                    state: .accepted, createdAt: originalRecord.createdAt,
                    terminalAt: nil, now: Date())
                guard action == .poll else {
                    routePendingJobToSavedAudio(originalRecord,
                        error: "Server job is outside its recovery window; saved audio is available for manual retry")
                    continue
                }
            } else if Date().timeIntervalSince(originalRecord.terminalAt ?? originalRecord.createdAt)
                        > PendingJobRecoveryRules.serverTTL {
                routePendingJobToSavedAudio(originalRecord,
                    error: "Server result expired; saved audio is available for manual retry")
                continue
            }

            do {
                if originalRecord.state == .accepted {
                    let text = try await WhisperClient.waitForAcceptedJob(
                        statusEndpoint: endpoint,
                        serverURL: server,
                        correlationId: originalRecord.jobId,
                        recordingDurationSeconds: 0)
                    guard !Task.isCancelled,
                          activeID == launchSessionID,
                          recorder == nil, streamRecorder == nil else { return }
                    var record = FailedJobStore.shared.listPending().first {
                        $0.jobId == originalRecord.jobId
                    } ?? originalRecord
                    let terminalAt = record.terminalAt ?? record.acceptedAt ?? record.createdAt
                    record.state = .ready
                    record.terminalAt = terminalAt
                    guard FailedJobStore.shared.updatePending(record) else { continue }
                    let action = PendingJobRecoveryRules.recoveryAction(
                        state: .ready, createdAt: record.createdAt,
                        terminalAt: terminalAt, now: Date())
                    publishRecoveredResult(
                        text, record: record, terminalAt: terminalAt,
                        deliveryEligible: action == .publishReady(deliveryEligible: true))
                    continue
                }
                let status = try await WhisperClient.recoverJobStatus(
                    statusEndpoint: endpoint,
                    serverURL: server,
                    correlationId: originalRecord.jobId)
                guard !Task.isCancelled,
                      activeID == launchSessionID,
                      recorder == nil, streamRecorder == nil else { return }

                switch status.status {
                case "ready":
                    guard let text = status.text, !text.isEmpty else { continue }
                    var record = FailedJobStore.shared.listPending().first {
                        $0.jobId == originalRecord.jobId
                    } ?? originalRecord
                    let terminalAt = record.terminalAt ?? record.createdAt
                    record.state = .ready
                    record.terminalAt = terminalAt
                    guard FailedJobStore.shared.updatePending(record) else { continue }
                    let action = PendingJobRecoveryRules.recoveryAction(
                        state: .ready, createdAt: record.createdAt,
                        terminalAt: terminalAt, now: Date())
                    publishRecoveredResult(text, record: record, terminalAt: terminalAt,
                                            deliveryEligible: action == .publishReady(deliveryEligible: true))
                case "failed":
                    routePendingJobToSavedAudio(originalRecord,
                        error: status.error ?? "Transcription failed on the server")
                case "pending", "transcribing":
                    continue
                default:
                    continue
                }
            } catch WhisperError.jobMissing {
                guard !Task.isCancelled, activeID == launchSessionID else { return }
                let action = PendingJobRecoveryRules.recoveryAction(
                    state: originalRecord.state, createdAt: originalRecord.createdAt,
                    terminalAt: originalRecord.terminalAt, now: Date(), statusWas404: true)
                if action == .savedAudioRetry {
                    routePendingJobToSavedAudio(originalRecord,
                        error: "Server job is missing or expired; saved audio is available for manual retry")
                }
            } catch WhisperError.cancelled {
                return
            } catch {
                // Preserve both the marker and audio for the next launch/manual retry.
                continue
            }
        }
    }

    private func routePendingJobToSavedAudio(_ record: PendingJobRecord, error: String) {
        guard FileManager.default.fileExists(atPath: record.audioFilePath) else { return }
        let existing = FailedJobStore.shared.list().first { $0.jobId == record.jobId }
        FailedJobStore.shared.append(FailedJobRecord(
            jobId: record.jobId,
            audioFilePath: record.audioFilePath,
            errorMessage: error,
            recordedDurationSeconds: existing?.recordedDurationSeconds ?? 0,
            createdAt: record.createdAt,
            retryCount: existing?.retryCount ?? 0,
            lastRetriedAt: existing?.lastRetriedAt,
            server: record.resolvedServer ?? record.candidateServer,
            artifactProvenance: record.artifactProvenance ?? existing?.artifactProvenance))
        // append() has no persistence result; keep the pending marker and audio.
    }

    private func reconcileLateBackgroundAcceptance(
        id: UUID,
        serverJobId: String,
        statusEndpoint: String
    ) {
        guard PendingJobRecoveryRules.mayStartLateReconciliation(
                hasForegroundWaiter: backgroundSubmissionWaitIDs.contains(id),
                alreadyReconciling: reconcilingBackgroundUploadIDs.contains(id)),
              let record = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }),
              let server = record.resolvedServer,
              activeID == nil || (activeID == id && !isActivePhase(phase)) else { return }
        reconcilingBackgroundUploadIDs.insert(id)

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.reconcilingBackgroundUploadIDs.remove(id) }
            let sessionIDAtStart = self.activeID
            do {
                let text = try await WhisperClient.waitForAcceptedJob(
                    statusEndpoint: statusEndpoint,
                    serverURL: server,
                    correlationId: id,
                    recordingDurationSeconds: 0)
                guard self.activeID == sessionIDAtStart,
                      let current = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }) else { return }
                var completed = current
                completed.serverJobId = serverJobId
                completed.statusEndpoint = statusEndpoint
                completed.state = .ready
                let terminalAt = completed.terminalAt ?? completed.acceptedAt ?? completed.createdAt
                completed.terminalAt = terminalAt
                guard FailedJobStore.shared.updatePending(completed) else { return }
                let action = PendingJobRecoveryRules.recoveryAction(
                    state: .ready, createdAt: completed.createdAt,
                    terminalAt: terminalAt, now: Date())
                self.publishRecoveredResult(
                    text, record: completed, terminalAt: terminalAt,
                    deliveryEligible: action == .publishReady(deliveryEligible: true))
            } catch WhisperError.jobFailed(let reason) {
                guard let current = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }) else { return }
                self.routePendingJobToSavedAudio(current, error: reason)
            } catch {
                // Keep the accepted marker and source audio for a later bounded recovery attempt.
                FileLogger.shared.debug(.app, "late background upload reconciliation deferred", payload: [
                    "jobId": id.uuidString,
                    "error": error.localizedDescription
                ], session: .init(id: id))
            }
        }
    }

    private func publishRecoveredResult(
        _ text: String,
        record: PendingJobRecord,
        terminalAt: Date,
        deliveryEligible: Bool
    ) {
        guard PendingJobRecoveryRules.mayClaimCompletion(
            alreadyFinalizing: finalizingRecoveredJobIDs.contains(record.jobId)),
              finalizingRecoveredJobIDs.insert(record.jobId).inserted else { return }
        defer { finalizingRecoveredJobIDs.remove(record.jobId) }
        let resultAlreadyOwned = TranscriptionHistory.shared.entries.contains(where: { $0.id == record.jobId })
        if !resultAlreadyOwned {
            TranscriptionHistory.shared.add(text: text, id: record.jobId, timestamp: terminalAt)
        }
        guard TranscriptionHistory.shared.entries.contains(where: { $0.id == record.jobId }) else { return }
        if !record.audioFilePath.isEmpty {
            captureRecoveredArtifacts(id: record.jobId, audio: URL(fileURLWithPath: record.audioFilePath),
                                      text: text, delivered: deliveryEligible && !resultAlreadyOwned,
                                      endedAt: terminalAt, provenance: record.artifactProvenance)
        }
        if resultAlreadyOwned {
            _ = removeCompletedRecoveryState(jobId: record.jobId)
            return
        }
        guard deliveryEligible else {
            _ = removeCompletedRecoveryState(jobId: record.jobId)
            return
        }

        snapshotRevision &+= 1
        let payload = DictationPayload(
            id: record.jobId,
            status: .completed,
            text: text,
            errorMessage: nil,
            returnToIdleDeadline: nil,
            server: record.resolvedServer,
            timestamp: terminalAt,
            revision: snapshotRevision)
        lastPayloadHolder.set(payload)
        SharedConfig.setSnapshotFile(payload)
        SharedConfig.setDictationSnapshot(payload)
        DarwinNotifier.post(SharedConfig.Defaults.darwinStateChangedNotificationName)
        _ = removeCompletedRecoveryState(jobId: record.jobId)
    }

    private func removeCompletedRecoveryState(jobId: UUID) -> Bool {
        let ownsCompletion = finalizingRecoveredJobIDs.contains(jobId)
        let historyOwned = TranscriptionHistory.shared.entries.contains(where: { $0.id == jobId })
        guard PendingJobRecoveryRules.mayRemoveFailedRecordAfterRecoveredResult(
            historyOwned: historyOwned, ownsCompletion: ownsCompletion) else { return false }
        guard FailedJobStore.shared.removePersisted(jobId: jobId) else { return false }
        guard PendingJobRecoveryRules.mayRemovePendingAudioAfterRecoveredResult(
            historyOwned: historyOwned, failedRecordRemovalPersisted: true,
            ownsCompletion: ownsCompletion) else { return false }
        return FailedJobStore.shared.removePending(jobId: jobId, deleteAudio: true)
    }

    private func scheduleDurableCancellation(for id: UUID) {
        guard cancellationInProgressID != id,
              scheduledDurableCancelID != id else { return }
        scheduledDurableCancelID = id
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.scheduledDurableCancelID == id {
                    self.scheduledDurableCancelID = nil
                }
            }
            await self.cancel(expectedID: id)
        }
    }

    private func makeReturnToIdleDeadline(
        config: SharedConfig,
        recordingDurationSeconds: TimeInterval
    ) -> Date {
        let routeTimeoutBudget = SharedConfig.AsyncTranscription.routeTranscriptionTimeoutBudget(
            baseTimeoutSeconds: config.timeoutSeconds,
            recordingDurationSeconds: recordingDurationSeconds
        )
        let retryCount = max(1, SharedConfig.Defaults.transcriptionAutoRetryMaxAttempts)
        let retryDelayBudget = Double(retryCount - 1)
            * SharedConfig.Defaults.transcriptionAutoRetryDelaySeconds

        // Keep the keyboard alive through every route attempt the app may retry.
        return Date().addingTimeInterval(
            routeTimeoutBudget * Double(retryCount) + retryDelayBudget
        )
    }

    private func shouldAbortStartingSession(_ id: UUID) async -> Bool {
        guard activeID == id, earlyCancelledSessionID != id else { return true }
        guard SharedConfig.pendingDictationCancel()?.id == id else { return false }
        await cancel(expectedID: id)
        return true
    }

    private func canContinueSession(_ id: UUID) -> Bool {
        activeID == id
            && cancellationInProgressID != id
            && earlyCancelledSessionID != id
            && SharedConfig.pendingDictationCancel()?.id != id
    }

    private func canAttemptStreamConnection(
        sessionID: UUID,
        recorder: StreamingAudioRecorder
    ) -> Bool {
        guard !Task.isCancelled,
              canContinueSession(sessionID),
              streamRecorder === recorder else { return false }
        return phase == .connecting || phase == .recording
            || (phase == .transcribing && streamConnectGraceSessionID == sessionID)
    }

    func start(id: UUID) async {
        await acquireStartSlot()
        defer { releaseStartSlot() }
        guard !Task.isCancelled else { return }
        await performStart(id: id)
    }

    private func acquireStartSlot() async {
        guard isStartInProgress else {
            isStartInProgress = true
            return
        }

        await withCheckedContinuation { continuation in
            queuedStartContinuations.append(continuation)
        }
    }

    private func releaseStartSlot() {
        if queuedStartContinuations.isEmpty {
            isStartInProgress = false
        } else {
            queuedStartContinuations.removeFirst().resume()
        }
    }

    private func waitForStopFinalizationReady(_ id: UUID) async -> Bool {
        if stopFinalizationReadySessionIDs.contains(id) {
            return true
        }
        guard activeID == id,
              (isActivePhase(phase) || stopInFlightSessionID == id),
              activeDictationMode != nil || stopInFlightSessionID == id else {
            return false
        }

        return await withCheckedContinuation { continuation in
            if stopFinalizationReadySessionIDs.contains(id) {
                continuation.resume(returning: true)
            } else if activeID != id
                        || (!isActivePhase(phase) && stopInFlightSessionID != id) {
                continuation.resume(returning: false)
            } else {
                stopFinalizationReadyWaiters[id, default: []].append(continuation)
            }
        }
    }

    private func waitForStopCompletion(
        _ id: UUID,
        timeout: TimeInterval? = nil
    ) async -> Bool {
        guard stopInFlightSessionID == id else { return true }

        return await withCheckedContinuation { continuation in
            let waiterID = UUID()
            stopCompletionWaiters[id, default: [:]][waiterID] = StopCompletionWaiter(
                continuation: continuation,
                timeoutTask: nil)
            guard let timeout else { return }

            let timeoutTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                } catch {
                    return
                }
                guard let self else { return }
                self.resolveStopCompletionWaiter(
                    sessionID: id,
                    waiterID: waiterID,
                    completed: false)
            }
            if var waiter = stopCompletionWaiters[id]?[waiterID] {
                waiter.timeoutTask = timeoutTask
                stopCompletionWaiters[id]?[waiterID] = waiter
            }
        }
    }

    private func resolveStopCompletionWaiter(
        sessionID: UUID,
        waiterID: UUID,
        completed: Bool
    ) {
        guard var waiters = stopCompletionWaiters[sessionID],
              let waiter = waiters.removeValue(forKey: waiterID) else { return }
        stopCompletionWaiters[sessionID] = waiters.isEmpty ? nil : waiters
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(returning: completed)
    }

    private func markStopFinalizationReady(_ id: UUID) {
        guard stopFinalizationReadySessionIDs.insert(id).inserted else { return }
        let waiters = stopFinalizationReadyWaiters.removeValue(forKey: id) ?? []
        for waiter in waiters {
            waiter.resume(returning: true)
        }
    }

    private func finishStopSession(_ id: UUID) {
        if stopInFlightSessionID == id {
            stopInFlightSessionID = nil
        }
        stopFinalizationReadySessionIDs.remove(id)
        replacementFinalizingSessionIDs.remove(id)
        replacementFinalizationDeadlines[id] = nil
        replacementAudioURLs[id] = nil
        replacementFailureMessages[id] = nil
        streamReceiveTasksBySessionID[id] = nil
        if streamReceiveTaskSessionID == id {
            receiveTask = nil
            streamReceiveTaskSessionID = nil
        }

        let readyWaiters = stopFinalizationReadyWaiters.removeValue(forKey: id) ?? []
        for waiter in readyWaiters {
            waiter.resume(returning: false)
        }
        let completionWaiters = stopCompletionWaiters.removeValue(forKey: id) ?? [:]
        for waiter in completionWaiters.values {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    private func preserveReplacementFinalizationAudio(
        for id: UUID,
        recordingStartTime: Date?,
        selectedServer: String?
    ) -> Bool {
        let audioURL = replacementAudioURLs[id] ?? RecordingStore.shared.streamWavURL(for: id)
        let audioExists = audioURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        var recordSaved = false

        if audioExists, let audioURL {
            FailedJobStore.shared.append(FailedJobRecord(
                jobId: id,
                audioFilePath: audioURL.path,
                errorMessage: "Replacement dictation began before final transcription completed.",
                recordedDurationSeconds: recordingStartTime.map {
                    Date().timeIntervalSince($0)
                } ?? 0,
                createdAt: Date(),
                retryCount: 0,
                lastRetriedAt: nil,
                server: selectedServer,
                artifactProvenance: artifactCaptures[id]?.provenance))
            recordSaved = FailedJobStore.shared.list().contains {
                $0.jobId == id && $0.audioFilePath == audioURL.path
            }
        }

        replacementFailureMessages[id] = recordSaved
            ? "Previous dictation did not finalize before replacement; recording preserved for retry."
            : "Previous dictation did not finalize before replacement; recording could not be preserved."
        FileLogger.shared.warn(.transcription, "Replacement dictation finalization budget expired", payload: [
            "jobId": id.uuidString,
            "recordSaved": recordSaved,
            "audioExists": audioExists
        ], session: .init(id: id))
        return recordSaved
    }

    private func removeDeliveredFailedJobRecord(for id: UUID) {
        guard FailedJobStore.shared.list().contains(where: { $0.jobId == id }) else { return }
        guard FailedJobStore.shared.removePersisted(jobId: id) else {
            FileLogger.shared.error(.transcription, "Delivered failed-job record cleanup failed", payload: [
                "jobId": id.uuidString
            ], session: .init(id: id))
            return
        }
        FileLogger.shared.info(.transcription, "Delivered failed-job record cleanup complete", payload: [
            "jobId": id.uuidString
        ], session: .init(id: id))
    }

    private func replacementFinalizationTimeRemaining(for id: UUID) -> TimeInterval {
        guard let deadline = replacementFinalizationDeadlines[id] else {
            return Self.replacementFinalizeBudget
        }
        return max(deadline.timeIntervalSinceNow, 0)
    }

    private func finalizePriorSessionForReplacement(_ id: UUID) async {
        let sessionRecordingStartTime = recordingStartTime
        let sessionSelectedServer = selectedServer
        replacementFinalizingSessionIDs.insert(id)
        replacementFinalizationDeadlines[id] = Date().addingTimeInterval(
            Self.replacementFinalizeBudget)
        if stopInFlightSessionID == id {
            FileLogger.shared.debug(.transcription, "replacement joining prior stop", payload: [
                "jobId": id.uuidString
            ], session: .init(id: id))
        } else {
            FileLogger.shared.info(.transcription, "replacement finalizing prior dictation", payload: [
                "jobId": id.uuidString
            ], session: .init(id: id))
            Task { @MainActor [weak self] in
                await self?.stop(expectedID: id)
            }
        }

        guard await waitForStopFinalizationReady(id) else {
            if stopInFlightSessionID != id {
                replacementFinalizingSessionIDs.remove(id)
            }
            return
        }
        let completed = await waitForStopCompletion(
            id,
            timeout: replacementFinalizationTimeRemaining(for: id))
        if !completed {
            _ = preserveReplacementFinalizationAudio(
                for: id,
                recordingStartTime: sessionRecordingStartTime,
                selectedServer: sessionSelectedServer)
        }
    }

    private func performStart(id: UUID) async {
        let mode = SharedConfig.dictationMode()
        let startedAt = Date()
        var priorSessionIDToPreserve: UUID?
        if let priorID = activeID,
           isActivePhase(phase) || stopInFlightSessionID == priorID {
            priorSessionIDToPreserve = priorID
            await finalizePriorSessionForReplacement(priorID)
        } else {
            clearChunkReviews()
        }

        let priorSessionStillFinalizing = activeID.map {
            replacementFinalizingSessionIDs.contains($0)
        } ?? false
        chunkReviews.removeAll()
        if !priorSessionStillFinalizing {
            serverSelectionTask?.cancel()
        }
        serverSelectionTask = nil
        if priorSessionStillFinalizing {
            streamConnectTask = nil
            chunkConsumerTask = nil
            receiveTask = nil
            streamReceiveTaskSessionID = nil
            transcriptionTask = nil
            streamClient = nil
            streamRecorder = nil
            continuousFrameProducer = nil
        }
        streamConnectGraceSessionID = nil
        SharedConfig.clearPendingDictationCancel(exceptSessionID: id)
        if let priorID = priorSessionIDToPreserve, priorID != id {
            logDictationEnd(id: priorID, outcome: "replaced")
        }
        activeID = id
        FileLogger.shared.info(.transcription, "dictation accepted",
                               session: .init(id: id, lifecycle: .start(.dictation)), eventTimestamp: startedAt)
        activeDictationMode = mode
        for staleID in Array(artifactCaptures.keys) where staleID != id
            && !replacementFinalizingSessionIDs.contains(staleID)
            && !FailedJobStore.shared.listPending().contains(where: { $0.jobId == staleID }) {
            artifactCaptures.removeValue(forKey: staleID)?.discard()
        }
        let artifactMode: DictationDiagnosticsAudioStore.Mode
        switch mode {
        case .batch: artifactMode = .batch
        case .stream: artifactMode = .standardStream
        case .unifiedStream: artifactMode = .unifiedStream
        }
        artifactCaptures[id] = DictationArtifactCapture(id: id, startedAt: startedAt, mode: artifactMode)
        var startedRecorder = false
        defer {
            if !startedRecorder, stopInFlightSessionID != id {
                artifactCaptures.removeValue(forKey: id)?.discard()
            }
        }
        streamReconnectAttemptedSessionID = nil
        finalRecordingToken = nil
        earlyCancelledSessionID = nil
        returnToIdleDeadline = nil
        fallbackNotice = nil
        currentResultUsedSavedAudioFallback = false
        let sessionsToPreserve = replacementFinalizingSessionIDs.union(
            priorSessionIDToPreserve.map { [$0] } ?? [])
        chunkAudioStore = ChunkAudioStore(
            sessionID: id,
            preservingSessionIDs: sessionsToPreserve)
        livePartial = ""
        chunkSplitterState = nil
        chunkDispatchCount = 0
        lastChunkSplitterPublishTime = nil
        lastPublishedChunkSplitterState = nil
        transcriptionDeliveredThisSession = false
        firstChunkSentAt = nil
        firstPartialReceivedAt = nil
        chunksSentThisSession = 0
        chunkSentAt.removeAll()
        chunkResultsReceived.removeAll()
        chunkSplitterTelemetryWriter = nil
        selectedServer = nil
        streamConnectionNotice = nil
        clearStreamRetryContext(abandonWalk: true)
        phase = .connecting
        if await shouldAbortStartingSession(id) { return }
        FileLogger.shared.info(.transcription, "dictation connecting", payload: [
            "id": id.uuidString
        ], session: .init(id: id))

        // Chunked (.stream) and Stream (.unifiedStream) share the live client; each
        // mode's route (/chunked or /stream) is fixed by WhisperStreamClient.routePath.
        // AAC is Chunked-only; Stream always sends float32 PCM.
        let streamAacEnabled = mode == .stream ? SharedConfig.streamAacEnabled() : false
        let streamAacSourceSampleRate = mode == .stream
            ? SharedConfig.streamAacSourceSampleRate()
            : SharedConfig.Defaults.streamAacSourceSampleRateDefault

        // Selection runs while microphone permission and recording setup proceed.
        let probeConfig = SharedConfig.load()
        serverSelectionTask = Task { [weak self] in
            let selection: ServerSelectionResult
            if mode == .batch {
                let selected = await WhisperClient.selectFirstHealthyServer(servers: probeConfig.servers)
                selection = ServerSelectionResult(
                    server: selected,
                    modelLoaded: nil,
                    usedPinnedServerPreflight: false
                )
            } else {
                selection = await WhisperClient.selectStreamServer(servers: probeConfig.servers)
            }
            await MainActor.run {
                guard let self, self.activeID == id else { return }
                self.setPinnedServer(selection.server, for: id)
            }
            return selection
        }

        // Fire-and-forget model warm-up: batch mode only connects to the server
        // AFTER recording stops, so pre-load the engine now — the ~5 s load
        // overlaps with the user's speech. Live modes already load at WS connect.
        if mode == .batch {
            let selectionTask = serverSelectionTask
            Task.detached(priority: .utility) {
                guard let selection = await selectionTask?.value,
                      let selected = selection.server,
                      !selected.isEmpty else { return }
                await WhisperClient.warmup(serverURL: selected)
            }
        }

        let modeName: String
        switch mode {
        case .batch:
            modeName = "batch"
            activeModeLabel = "BATCH"
        case .stream:
            modeName = "chunked"
            activeModeLabel = "CHUNKED"
        case .unifiedStream:
            modeName = "stream"
            activeModeLabel = "STREAM"
        }
        FileLogger.shared.info(.transcription, "dictation start", payload: [
            "id": id.uuidString,
            "mode": modeName
        ], session: .init(id: id))

        // Check microphone permission before attempting to record
        switch AVAudioSession.sharedInstance().recordPermission {
        case .undetermined:
            let granted = await withCheckedContinuation { continuation in
                AVAudioSession.sharedInstance().requestRecordPermission { allowed in
                    continuation.resume(returning: allowed)
                }
            }
            if await shouldAbortStartingSession(id) { return }
            if !granted {
                let message = "Microphone access denied. Enable it in Settings \u{2192} Ritoras."
                phase = .error(message)
                serverSelectionTask?.cancel()
                serverSelectionTask = nil
                selectedServer = nil
                return
            }
        case .denied:
            let message = "Microphone access denied. Enable it in Settings \u{2192} Ritoras."
            phase = .error(message)
            serverSelectionTask?.cancel()
            serverSelectionTask = nil
            selectedServer = nil
            return
        case .granted:
            break
        @unknown default:
            break
        }

        switch mode {
        case .unifiedStream:
            startedRecorder = await startContinuousStreamSession(id: id)

        case .batch:
            let newRecorder = AudioRecorder()
            do {
                _ = try await newRecorder.startRecording(jobId: id)
                if await shouldAbortStartingSession(id) {
                    await newRecorder.cleanup()
                    return
                }
                recorder = newRecorder
                startedRecorder = true
                phase = .recording
                recordingStartTime = Date()
                UIApplication.shared.isIdleTimerDisabled = true
            } catch {
                if await shouldAbortStartingSession(id) {
                    await newRecorder.cleanup()
                    return
                }
                serverSelectionTask?.cancel()
                serverSelectionTask = nil
                let message = error.localizedDescription
                phase = .error(message)
            }

        case .stream:
            FileLogger.shared.info(.transcription, "start mode: stream", session: .init(id: id))

            streamConnectTask?.cancel()
            streamConnectTask = nil
            chunkConsumerTask?.cancel()
            chunkConsumerTask = nil
            receiveTask?.cancel()
            receiveTask = nil
            if let oldClient = streamClient {
                await oldClient.disconnect()
            }
            if await shouldAbortStartingSession(id) { return }
            streamClient = nil

            livePartial = ""
            chunkFinalTexts.removeAll()
            chunkFinalResultKinds.removeAll()
            chunkSendQueue.resetForNewRecording()
            chunkSendQueue.setRecordingActive(true)
            chunkConsumerUsesTestPolicy = false

            let config = SharedConfig.load()

            let recorder = StreamingAudioRecorder()
            streamRecorder = recorder

            let wavURL = RecordingStore.shared.streamWavURL(for: id)
            let telemetryWriter: ChunkSplitterTelemetryFileWriter?
            if SharedConfig.chunkSplitterTelemetryEnabled(),
               let telemetryURL = RecordingStore.shared.streamTelemetryURL(for: id) {
                telemetryWriter = ChunkSplitterTelemetryFileWriter(url: telemetryURL, jobId: id)
            } else {
                telemetryWriter = nil
            }
            chunkSplitterTelemetryWriter = telemetryWriter
            let capture = artifactCaptures[id]
            let streamTelemetry = StreamingChunkSplitterTelemetry(writer: telemetryWriter, capture: capture)
            streamChunkSplitterTelemetry = streamTelemetry

            do {
                try await recorder.start(
                    fileURL: wavURL,
                    sessionID: id,
                    onChunk: { [chunkQueue = self.chunkSendQueue,
                                audioStore = self.chunkAudioStore] chunkId, samples in
                        let queued = chunkQueue.enqueue(id: chunkId, samples: samples)
                        capture?.appendChunk(chunkId, samples: samples)
                        guard queued else { return }
                        FileLogger.shared.debug(.audio, "Stream: chunk produced",
                                                payload: ["chunkId": chunkId, "sampleCount": samples.count],
                                                session: .init(id: id))
                        let audioURL = audioStore?.write(chunkId: chunkId, samples: samples)
                        Task { @MainActor [weak self] in
                            guard let self, self.activeID == id else { return }
                            self.chunkDispatchCount += 1
                            self.mergeChunkReview(id: chunkId, update: .audioURL(audioURL))
                        }
                    },
                    onChunkSplitterState: { state in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeID == id else { return }

                            let now = Date()
                            let shouldPublish: Bool
                            let emissionChunkChanged: Bool
                            if let previous = self.lastPublishedChunkSplitterState {
                                let evidenceChanged = (previous.evidence == "silence") != (state.evidence == "silence")
                                emissionChunkChanged = previous.lastEmissionChunkId != state.lastEmissionChunkId
                                shouldPublish = now.timeIntervalSince(self.lastChunkSplitterPublishTime ?? .distantPast) >= 0.05
                                    || previous.endpointState != state.endpointState
                                    || previous.lastEmissionReason != state.lastEmissionReason
                                    || emissionChunkChanged
                                    || evidenceChanged
                            } else {
                                emissionChunkChanged = state.lastEmissionChunkId != nil
                                shouldPublish = true
                            }

                            guard shouldPublish else { return }
                            self.chunkSplitterState = state
                            self.lastChunkSplitterPublishTime = now
                            self.lastPublishedChunkSplitterState = state

                            if emissionChunkChanged, let chunkId = state.lastEmissionChunkId {
                                self.upsertChunkReview(
                                    id: chunkId,
                                    reason: state.lastEmissionReason ?? "",
                                    silenceMs: state.lastEmissionSilenceMs,
                                    speechMs: state.lastEmissionSpeechMs,
                                    totalMs: state.lastEmissionTotalMs)
                            }
                        }
                    },
                    telemetry: streamChunkSplitterTelemetry,
                    onRecordingWriteFailure: { capture?.recordProducerFailure() }
                )
                // The policy is only defined once start() has succeeded.
                chunkConsumerUsesTestPolicy = await recorder.usesTestChunkPolicy
                if await shouldAbortStartingSession(id) {
                    await recorder.stop(recoverDiskRemainder: false, sessionID: id)
                    return
                }
                FileLogger.shared.info(.audio, "Stream: recorder started", session: .init(id: id))
                startedRecorder = true
                recordingStartTime = Date()
                streamConnectionNotice = "Connecting to a streaming server…"

                let inputs = StreamConnectionInputs(
                    sessionID: id,
                    mode: mode,
                    recorder: recorder,
                    servers: config.servers,
                    aacEnabled: streamAacEnabled,
                    aacSourceSampleRate: streamAacSourceSampleRate)
                startStreamConnectWalk(inputs)
                UIApplication.shared.isIdleTimerDisabled = true
                return
            } catch {
                if await shouldAbortStartingSession(id) {
                    await recorder.stop(recoverDiskRemainder: false, sessionID: id)
                    return
                }
                serverSelectionTask?.cancel()
                serverSelectionTask = nil
                FileLogger.shared.error(.transcription, "Stream start error",
                                        payload: ["error": error.localizedDescription], session: .init(id: id))
                chunkSplitterTelemetryWriter?.recordOutcome("aborted")
                chunkSendQueue.clearAll()
                await streamClient?.disconnect()
                receiveTask?.cancel()
                receiveTask = nil
                streamClient = nil
                streamRecorder = nil
                chunkSplitterTelemetryWriter = nil
                chunkSplitterState = nil
                lastChunkSplitterPublishTime = nil
                lastPublishedChunkSplitterState = nil
                DispatchQueue.global(qos: .utility).async {
                    let deactivateStart = Date()
                    AudioSession.deactivate()
                    let elapsed = Date().timeIntervalSince(deactivateStart) * 1000
                    FileLogger.shared.debug(.audio, "audio deactivate (background)",
                                            payload: ["elapsed_ms": elapsed], session: .init(id: id))
                }

                let message = error.localizedDescription
                phase = .error(message)
            }
        }
    }

    /// Stream start: PCM only, fed by the continuous buffer tap. Skips the Chunked
    /// splitter, VAD, AAC and review bookkeeping. Returns true once the recorder runs.
    private func startContinuousStreamSession(id: UUID) async -> Bool {
        FileLogger.shared.info(.transcription, "start mode: stream", session: .init(id: id))

        streamConnectTask?.cancel()
        streamConnectTask = nil
        chunkConsumerTask?.cancel()
        chunkConsumerTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        if let oldClient = streamClient {
            await oldClient.disconnect()
        }
        if await shouldAbortStartingSession(id) { return false }
        streamClient = nil

        livePartial = ""
        chunkFinalTexts.removeAll()
        chunkFinalResultKinds.removeAll()
        chunkSendQueue.resetForNewRecording()
        chunkSendQueue.setRecordingActive(true)
        chunkConsumerUsesTestPolicy = false

        let producer = ContinuousFrameProducer(queue: chunkSendQueue)
        continuousFrameProducer = producer
        let recorder = StreamingAudioRecorder()
        streamRecorder = recorder
        let capture = artifactCaptures[id]
        let servers = SharedConfig.load().servers

        do {
            try await recorder.start(
                fileURL: RecordingStore.shared.streamWavURL(for: id),
                sessionID: id,
                onChunk: { _, _ in },
                onContinuousBuffer: { [weak self] _, samples in
                    guard let failure = producer.append(samples) else { return }
                    Task { @MainActor in
                        self?.handleContinuousFramingFailure(id: id, producer: producer, failure: failure)
                    }
                },
                onRecordingWriteFailure: { capture?.recordProducerFailure() }
            )
            if await shouldAbortStartingSession(id) {
                continuousFrameProducer = nil
                producer.abort()
                await recorder.stop(recoverDiskRemainder: false, sessionID: id)
                return false
            }
            FileLogger.shared.info(.audio, "Stream: recorder started", session: .init(id: id))
            recordingStartTime = Date()
            streamConnectionNotice = "Connecting to a streaming server…"

            let inputs = StreamConnectionInputs(
                sessionID: id,
                mode: .unifiedStream,
                recorder: recorder,
                servers: servers,
                aacEnabled: false,
                aacSourceSampleRate: SharedConfig.Defaults.streamAacSourceSampleRateDefault)
            startStreamConnectWalk(inputs)
            UIApplication.shared.isIdleTimerDisabled = true
            return true
        } catch {
            continuousFrameProducer = nil
            producer.abort()
            if await shouldAbortStartingSession(id) {
                await recorder.stop(recoverDiskRemainder: false, sessionID: id)
                return false
            }
            serverSelectionTask?.cancel()
            serverSelectionTask = nil
            FileLogger.shared.error(.transcription, "Stream start error",
                                    payload: ["error": error.localizedDescription], session: .init(id: id))
            chunkSendQueue.clearAll()
            await streamClient?.disconnect()
            receiveTask?.cancel()
            receiveTask = nil
            streamClient = nil
            streamRecorder = nil
            DispatchQueue.global(qos: .utility).async {
                AudioSession.deactivate()
            }
            phase = .error(error.localizedDescription)
            return false
        }
    }

    /// Stream: the frame session rejected continuous audio. Ends the recording, tears
    /// down the transport without END, then hands the saved audio to the terminal
    /// stream failure path, once per session.
    private func handleContinuousFramingFailure(
        id: UUID,
        producer: ContinuousFrameProducer,
        failure: ContinuousFrameProducer.Failure
    ) {
        guard continuousFrameProducer === producer, activeID == id else { return }
        continuousFrameProducer = nil
        producer.abort()
        chunkSendQueue.clearAll()
        let recorder = streamRecorder
        let client = streamClient
        let message = failure == .frameRejected(.queueOverflow)
            ? "Streaming audio backed up before the server accepted it."
            : "Streaming audio stopped unexpectedly."
        FileLogger.shared.warn(.audio, "Stream: continuous framing rejected",
                               payload: ["failure": String(describing: failure)], session: .init(id: id))
        // Synchronous teardown. Clearing streamRecorder makes canAttemptStreamConnection
        // refuse any connect that is still in flight, and .transcribing blocks a second stop.
        phase = .transcribing
        clearStreamRetryContext(abandonWalk: true)
        streamConnectTask?.cancel()
        streamConnectTask = nil
        chunkConsumerTask?.cancel()
        chunkConsumerTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        streamReceiveTasksBySessionID[id]?.cancel()
        streamReceiveTasksBySessionID[id] = nil
        streamRecorder = nil
        Task { [weak self] in
            await recorder?.stop(recoverDiskRemainder: false, sessionID: id)
            // Disconnect without END: recovery uses the saved WAV, not the socket.
            await client?.disconnect()
            guard let self, self.activeID == id else { return }
            // streamClient stays set until recovery has saved the failure record, so the
            // record keeps the server it was streaming to.
            await self.recoverFromStreamTerminalFailure(jobId: id, error: message)
            guard self.activeID == id else { return }
            self.streamClient = nil
        }
    }

    private func startStreamConnectWalk(_ inputs: StreamConnectionInputs) {
        let walkID = UUID()
        streamConnectWalkID = walkID
        streamRetryContext = nil
        streamConnectionRetrySessionID = nil
        streamConnectionRetryInProgress = false
        streamConnectWalkFinishedSessionID = nil
        streamConnectTask = Task { [weak self] in
            await self?.runStreamConnectLoop(inputs: inputs, walkID: walkID)
        }
    }

    private func runStreamConnectLoop(inputs: StreamConnectionInputs, walkID: UUID) async {
        let sessionID = inputs.sessionID
        let recorder = inputs.recorder
        let selection = await serverSelectionTask?.value
        guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
        let probeResult = selection?.server
        let trimmedServers = inputs.servers
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
            .filter { !$0.isEmpty }

        let orderedServers: [String]
        if let selected = probeResult {
            let base = selected.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !base.isEmpty, trimmedServers.contains(base) {
                orderedServers = [base] + trimmedServers.filter { $0 != base }
            } else {
                orderedServers = trimmedServers
            }
        } else {
            orderedServers = trimmedServers
        }

        guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }

        let candidates = buildStreamConnectCandidates(orderedServers: orderedServers, inputs: inputs)
        let retryContext = StreamRetryContext(
            inputs: inputs,
            orderedServers: orderedServers,
            probeSelectedServer: probeResult,
            candidates: candidates)
        streamRetryContext = retryContext

        FileLogger.shared.info(.network, "Stream: server candidate order", payload: [
            "jobId": sessionID.uuidString,
            "server": orderedServers.first ?? "none",
            "candidates": orderedServers,
            "pinnedServerPreflight": selection?.usedPinnedServerPreflight ?? false
        ], session: .init(id: sessionID))

        guard !orderedServers.isEmpty else {
            FileLogger.shared.warn(.network, "Stream: no configured servers",
                                   payload: ["jobId": sessionID.uuidString, "server": "none"], session: .init(id: sessionID))
            finishStreamConnectWalk(
                sessionID: sessionID,
                message: "No streaming servers configured. Stop to save audio or cancel.")
            return
        }
        logRejectedStreamCandidates(candidates.rejected, sessionID: sessionID)
        guard !candidates.valid.isEmpty else {
            finishStreamConnectWalk(
                sessionID: sessionID,
                message: "No valid streaming server URL. Stop to save audio or cancel.")
            return
        }

        var retryDelay: TimeInterval = 1.0
        var round = 0
        var attemptNumber = 0
        var walkActualConnectCount = 0
        var automaticBypassUsed = false
        while true {
            round += 1
            var attemptedCount = 0
            for server in candidates.valid {
                guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
                guard let permit = await WhisperClient.serverConnectionPermit(server) else {
                    FileLogger.shared.debug(.network, "Stream: server skipped by breaker", payload: [
                        "jobId": sessionID.uuidString,
                        "server": server,
                        "round": round
                    ], session: .init(id: sessionID))
                    continue
                }
                guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }

                attemptNumber += 1
                attemptedCount += 1
                walkActualConnectCount += 1
                let outcome = await attemptStreamConnect(
                    server: server,
                    inputs: inputs,
                    context: retryContext,
                    permit: permit,
                    walkID: walkID,
                    attemptNumber: attemptNumber,
                    round: round,
                    attemptKind: "automatic",
                    retryNotice: "Could not connect to a streaming server. Retrying…")
                switch outcome {
                case .connected, .stale:
                    return
                case .failed:
                    guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
                }
            }

            if attemptedCount == 0 {
                if walkActualConnectCount == 0,
                   !automaticBypassUsed,
                   let bypassServer = candidates.valid.first {
                    automaticBypassUsed = true
                    let permit = await WhisperClient.serverConnectionPermitIgnoringCooldown(bypassServer)
                    guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
                    attemptNumber += 1
                    walkActualConnectCount += 1
                    let outcome = await attemptStreamConnect(
                        server: bypassServer,
                        inputs: inputs,
                        context: retryContext,
                        permit: permit,
                        walkID: walkID,
                        attemptNumber: attemptNumber,
                        round: round,
                        attemptKind: "automatic-bypass",
                        retryNotice: nil)
                    switch outcome {
                    case .connected, .stale:
                        return
                    case .failed:
                        guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
                        finishStreamConnectWalk(
                            sessionID: sessionID,
                            message: Self.streamRetryableConnectNotice)
                        return
                    }
                }
                finishStreamConnectWalk(
                    sessionID: sessionID,
                    message: Self.streamRetryableConnectNotice)
                return
            }

            var hasConnectableServer = false
            for server in candidates.valid {
                if await WhisperClient.serverConnectionPermit(server) != nil {
                    hasConnectableServer = true
                    break
                }
            }
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
            if !hasConnectableServer {
                finishStreamConnectWalk(
                    sessionID: sessionID,
                    message: Self.streamRetryableConnectNotice)
                return
            }

            FileLogger.shared.debug(.network, "Stream: connect round failed",
                                    payload: ["jobId": sessionID.uuidString,
                                              "server": candidates.valid.first ?? "none",
                                              "round": round,
                                              "attemptedCount": attemptedCount,
                                              "nextBackoffSeconds": retryDelay], session: .init(id: sessionID))
            try? await Task.sleep(nanoseconds: UInt64(retryDelay * 1_000_000_000))
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return }
            retryDelay = min(retryDelay * 2.0, 8.0)
        }
    }

    private func buildStreamConnectCandidates(
        orderedServers: [String],
        inputs: StreamConnectionInputs
    ) -> StreamConnectionCandidateList {
        var seen: Set<String> = []
        var valid: [String] = []
        var rejected: [String] = []
        for server in orderedServers {
            let normalized = server.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !normalized.isEmpty, seen.insert(normalized).inserted else { continue }
            let parseable = WhisperStreamClient(
                baseURL: normalized,
                dictationID: inputs.sessionID,
                mode: inputs.mode,
                aacEnabled: inputs.aacEnabled,
                aacSourceSampleRate: inputs.aacSourceSampleRate) != nil
            if parseable {
                valid.append(normalized)
            } else {
                rejected.append(normalized)
            }
        }
        return StreamConnectionCandidateList(valid: valid, rejected: rejected)
    }

    private func logRejectedStreamCandidates(_ rejected: [String], sessionID: UUID) {
        for server in rejected {
            FileLogger.shared.debug(.network, "Stream: invalid server URL",
                                    payload: ["jobId": sessionID.uuidString,
                                              "server": server,
                                              "outcome": "failed",
                                              "error": "Invalid server URL"],
                                    session: .init(id: sessionID))
        }
    }

    private func ownsStreamConnectWalk(
        _ walkID: UUID,
        sessionID: UUID,
        recorder: StreamingAudioRecorder
    ) -> Bool {
        streamConnectWalkID == walkID
            && canAttemptStreamConnection(sessionID: sessionID, recorder: recorder)
    }

    private func attemptStreamConnect(
        server: String,
        inputs: StreamConnectionInputs,
        context: StreamRetryContext,
        permit: ServerConnectionPermit,
        walkID: UUID,
        attemptNumber: Int,
        round: Int,
        attemptKind: String,
        retryNotice: String?
    ) async -> StreamConnectAttemptOutcome {
        let sessionID = inputs.sessionID
        let recorder = inputs.recorder
        let attemptStart = Date()
        guard let candidate = WhisperStreamClient(
            baseURL: server,
            dictationID: sessionID,
            mode: inputs.mode,
            aacEnabled: inputs.aacEnabled,
            aacSourceSampleRate: inputs.aacSourceSampleRate) else {
            let elapsed = Date().timeIntervalSince(attemptStart) * 1000
            FileLogger.shared.debug(.network, "Stream: invalid server URL",
                                    payload: ["jobId": sessionID.uuidString,
                                              "server": server,
                                              "outcome": "failed",
                                              "attempt": attemptNumber,
                                              "round": round,
                                              "elapsed_ms": elapsed,
                                              "error": "Invalid server URL"],
                                    session: .init(id: sessionID))
            return .failed
        }
        FileLogger.shared.debug(.network, "Stream: connect attempt", payload: [
            "jobId": sessionID.uuidString,
            "server": server,
            "attempt": attemptNumber,
            "round": round,
            "attemptKind": attemptKind
        ], session: .init(id: sessionID))

        do {
            try await candidate.connect(timeout: Self.streamConnectAttemptTimeout)
            let elapsed = Date().timeIntervalSince(attemptStart) * 1000
            FileLogger.shared.info(.network, "Stream: server connect succeeded",
                                   payload: ["jobId": sessionID.uuidString,
                                             "server": server,
                                             "outcome": "connected",
                                             "attempt": attemptNumber,
                                             "round": round,
                                             "attemptKind": attemptKind,
                                             "elapsed_ms": elapsed], session: .init(id: sessionID))
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else {
                FileLogger.shared.debug(.network, "Stream: connected client discarded as stale",
                                        payload: ["jobId": sessionID.uuidString,
                                                  "server": server,
                                                  "outcome": "discarded_as_stale",
                                                  "attempt": attemptNumber,
                                                  "round": round], session: .init(id: sessionID))
                await candidate.disconnect()
                return .stale
            }
            await WhisperClient.recordStreamConnectionOutcome(permit, connected: true)
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else {
                FileLogger.shared.debug(.network, "Stream: connected client discarded as stale",
                                        payload: ["jobId": sessionID.uuidString,
                                                  "server": server,
                                                  "outcome": "discarded_as_stale",
                                                  "attempt": attemptNumber,
                                                  "round": round], session: .init(id: sessionID))
                await candidate.disconnect()
                return .stale
            }
            if context.probeSelectedServer?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) != server {
                Task.detached(priority: .utility) {
                    await WhisperClient.warmup(serverURL: server)
                }
            }
            setPinnedServer(server, for: sessionID)
            let attached = await beginStreamingSession(
                client: candidate,
                sessionID: sessionID,
                recorder: recorder,
                serverURL: server,
                aacSourceSampleRate: inputs.aacSourceSampleRate)
            return attached ? .connected : .stale
        } catch {
            let elapsed = Date().timeIntervalSince(attemptStart) * 1000
            FileLogger.shared.debug(.network, "Stream: server connect failed",
                                    payload: ["jobId": sessionID.uuidString,
                                              "server": server,
                                              "outcome": "failed",
                                              "elapsed_ms": elapsed,
                                              "error": String(error.localizedDescription.prefix(160)),
                                              "attempt": attemptNumber,
                                              "round": round,
                                              "attemptKind": attemptKind], session: .init(id: sessionID))
            if !Task.isCancelled,
               isStreamConnectTransportFailure(error) {
                await WhisperClient.recordStreamConnectionOutcome(permit, connected: false)
            }
            await candidate.disconnect()
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: recorder) else { return .stale }
            if let retryNotice, activeID == sessionID, phase == .connecting {
                streamConnectionNotice = retryNotice
            }
            return .failed
        }
    }

    private func finishStreamConnectWalk(sessionID: UUID, message: String) {
        guard activeID == sessionID else { return }
        streamConnectionNotice = message
        streamConnectWalkFinishedSessionID = sessionID
        streamConnectionRetryInProgress = false
        if let context = streamRetryContext,
           context.inputs.sessionID == sessionID,
           !context.candidates.valid.isEmpty,
           phase == .connecting,
           streamConnectGraceSessionID == nil,
           let recorder = streamRecorder,
           recorder === context.inputs.recorder {
            streamConnectionRetrySessionID = sessionID
        } else {
            streamConnectionRetrySessionID = nil
        }
    }

    private func clearStreamRetryContext(abandonWalk: Bool) {
        streamRetryContext = nil
        streamConnectionRetrySessionID = nil
        streamConnectionRetryInProgress = false
        if abandonWalk {
            streamConnectWalkID = nil
            streamConnectWalkFinishedSessionID = nil
        }
    }

    /// Whether a finished live connection walk for this still-recording session
    /// can be re-run without losing buffered speech.
    func canRetryStreamConnection(for requestID: UUID) -> Bool {
        guard let context = streamRetryContext,
              context.inputs.sessionID == requestID,
              let recorder = streamRecorder,
              recorder === context.inputs.recorder,
              activeID == requestID,
              canContinueSession(requestID),
              phase == .connecting,
              streamConnectWalkFinishedSessionID == requestID,
              streamConnectionRetrySessionID == requestID,
              !streamConnectionRetryInProgress,
              !context.candidates.valid.isEmpty
        else { return false }
        return true
    }

    /// Claims the retry synchronously before suspending so repeated taps cannot
    /// start overlapping walks.
    func retryStreamConnection(for requestID: UUID) {
        guard canRetryStreamConnection(for: requestID),
              let context = streamRetryContext,
              context.inputs.sessionID == requestID
        else { return }
        let walkID = UUID()
        streamConnectWalkID = walkID
        streamConnectWalkFinishedSessionID = nil
        streamConnectionRetrySessionID = nil
        streamConnectionRetryInProgress = true
        streamConnectionNotice = "Retrying connection…"
        streamConnectTask = Task { [weak self] in
            await self?.runManualStreamRetry(context: context, walkID: walkID)
        }
    }

    private func runManualStreamRetry(context: StreamRetryContext, walkID: UUID) async {
        let inputs = context.inputs
        let sessionID = inputs.sessionID
        let servers = context.candidates.valid
        guard !servers.isEmpty else {
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: inputs.recorder) else { return }
            finishStreamConnectWalk(sessionID: sessionID, message: Self.streamRetryableConnectNotice)
            return
        }

        var attemptNumber = 0
        for server in servers {
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: inputs.recorder) else { return }
            attemptNumber += 1
            let permit = await WhisperClient.serverConnectionPermitIgnoringCooldown(server)
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: inputs.recorder) else { return }
            let outcome = await attemptStreamConnect(
                server: server,
                inputs: inputs,
                context: context,
                permit: permit,
                walkID: walkID,
                attemptNumber: attemptNumber,
                round: 1,
                attemptKind: "manual-retry",
                retryNotice: nil)
            guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: inputs.recorder) else { return }
            switch outcome {
            case .connected, .stale:
                return
            case .failed:
                continue
            }
        }

        guard ownsStreamConnectWalk(walkID, sessionID: sessionID, recorder: inputs.recorder),
              activeID == sessionID
        else { return }
        finishStreamConnectWalk(sessionID: sessionID, message: Self.streamRetryableConnectNotice)
    }

    private func isStreamConnectTransportFailure(_ error: Error) -> Bool {
        guard let error = error as? WhisperError else { return false }
        switch error {
        case .timeout, .networkError(_):
            return true
        default:
            return false
        }
    }

    @discardableResult
    private func beginStreamingSession(
        client: WhisperStreamClient,
        sessionID: UUID,
        recorder: StreamingAudioRecorder,
        serverURL: String,
        aacSourceSampleRate: Int
    ) async -> Bool {
        // Accept a late client only while stop() is explicitly waiting for it.
        guard canAttemptStreamConnection(sessionID: sessionID, recorder: recorder),
              streamClient == nil else {
            FileLogger.shared.debug(.network, "Stream: connected client discarded as stale",
                                    payload: ["jobId": sessionID.uuidString,
                                              "server": serverURL,
                                              "outcome": "discarded_as_stale",
                                              "activeSession": activeID == sessionID,
                                              "recorderCurrent": streamRecorder === recorder,
                                              "clientAlreadyAttached": streamClient != nil], session: .init(id: sessionID))
            await client.disconnect()
            return false
        }

        streamClient = client
        streamConnectionNotice = nil
        clearStreamRetryContext(abandonWalk: true)
        if phase == .connecting {
            phase = .recording
        }

        startStreamReceive(client: client, sessionID: sessionID)

        chunkConsumerTask?.cancel()
        let consumerClient = client
        // Captured here, after the stale check above, so this session's value is never a later recording's.
        let consumerUsesTestPolicy = chunkConsumerUsesTestPolicy
        chunkConsumerTask = Task { [weak self] in
            guard let self else { return .cancelled }
            return await self.runChunkConsumer(
                client: consumerClient,
                sessionID: sessionID,
                aacSourceSampleRate: aacSourceSampleRate,
                usesTestChunkPolicy: consumerUsesTestPolicy)
        }

        let sinceRecordingStartSec = recordingStartTime.map {
            Date().timeIntervalSince($0)
        } ?? 0
        FileLogger.shared.info(.network, "Stream: WebSocket connected",
                               payload: ["jobId": sessionID.uuidString,
                                         "server": serverURL,
                                         "backlogChunks": chunkSendQueue.depth,
                                         "sinceRecordingStartSec": sinceRecordingStartSec], session: .init(id: sessionID))
        return true
    }

    /// A nil ID is reserved for backward-compatible no-ID `POST /stop` requests.
    func stop(expectedID: UUID?) async {
        if let expectedID, activeID != expectedID {
            FileLogger.shared.info(.transcription, "stop ignored for different dictation", payload: [
                "requested": String(expectedID.uuidString.prefix(8)),
                "active": activeID.map { String($0.uuidString.prefix(8)) } ?? "nil"
            ])
            return
        }
        guard !isTerminalResult(phase), phase != .cancelled else {
            FileLogger.shared.debug(.transcription, "stop ignored for terminal dictation",
                                    session: expectedID.map { .init(id: $0) })
            return
        }
        guard let id = activeID else { return }
        guard stopInFlightSessionID != id else {
            FileLogger.shared.debug(.transcription, "stop ignored while already in flight",
                                    session: .init(id: id))
            return
        }
        guard let mode = activeDictationMode else { return }
        let artifactProvenance = artifactCaptures[id]?.provenance
        stopInFlightSessionID = id
        var stopCompletionDelegated = false
        defer {
            if !stopCompletionDelegated {
                finishStopSession(id)
            }
        }
        chunkSplitterState = nil
        lastChunkSplitterPublishTime = nil
        lastPublishedChunkSplitterState = nil
        let stopStartTime = Date()
        var stagedDiagnosticsUpload: (url: URL, serverURL: String, token: String)?
        var fullRecordingUploadTelemetryWriter: ChunkSplitterTelemetryFileWriter?
        var fullRecordingUploadTelemetry: FullRecordingUploadTelemetry?
        var fullRecordingUploadTelemetryDelegated = false
        defer {
            if !fullRecordingUploadTelemetryDelegated,
               let writer = fullRecordingUploadTelemetryWriter,
               let telemetry = fullRecordingUploadTelemetry {
                writer.recordFullRecordingUploadOutcome(telemetry)
            }
        }
        switch mode {
        case .unifiedStream:
            await stopContinuousStream(id: id)
            return

        case .batch:
            guard let recorder = recorder else { return }
            self.recorder = nil

            let recordedDurationSeconds = recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
            let recordedDurationMs = recordedDurationSeconds * 1000
            FileLogger.shared.info(.transcription, "dictation stop (user requested)", payload: [
                "id": id.uuidString,
                "recordedDurationMs": recordedDurationMs
            ], session: .init(id: id))

            var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
            FileLogger.shared.info(.lifecycle, "WhisperTranscription lease begin",
                                   payload: ["id": String(id.uuidString.prefix(8))], session: .init(id: id))
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "WhisperTranscription") {
                FileLogger.shared.warn(.lifecycle, "WhisperTranscription lease expired",
                                       payload: ["id": String(id.uuidString.prefix(8))], session: .init(id: id))
                self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
            }

            let audioURL = await recorder.stopRecording(sessionID: id)
            guard canContinueSession(id) else {
                endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
                if SharedConfig.pendingDictationCancel()?.id == id {
                    await cancel(expectedID: id)
                }
                return
            }

            replacementAudioURLs[id] = audioURL
            guard let url = audioURL else {
                artifactCaptures.removeValue(forKey: id)?.discard()
                endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
                UIApplication.shared.isIdleTimerDisabled = false
                DispatchQueue.global(qos: .utility).async {
                    let deactivateStart = Date()
                    AudioSession.deactivate()
                    let elapsed = Date().timeIntervalSince(deactivateStart) * 1000
                    FileLogger.shared.debug(.audio, "audio deactivate (background)",
                                            payload: ["elapsed_ms": elapsed], session: .init(id: id))
                }
                let message = "Recording was empty. Please try again."
                phase = .error(message)
                return
            }

            let config = SharedConfig.load()
            returnToIdleDeadline = makeReturnToIdleDeadline(
                config: config,
                recordingDurationSeconds: recordedDurationSeconds
            )
            phase = .transcribing
            UIApplication.shared.isIdleTimerDisabled = false
            // Deactivate audio session on a background queue — do not block the upload.
            DispatchQueue.global(qos: .utility).async {
                let deactivateStart = Date()
                AudioSession.deactivate()
                let elapsed = Date().timeIntervalSince(deactivateStart) * 1000
                FileLogger.shared.debug(.audio, "audio deactivate (background)",
                                        payload: ["elapsed_ms": elapsed], session: .init(id: id))
            }

            // Foreground upload (Scenario A) — runs immediately while the app is in
            // the foreground and updates the UI directly. A background task keeps
            // the app alive briefly if the user switches away mid-flight.
            let sessionServerSelectionTask = serverSelectionTask
            transcriptionTask = Task { [weak self] in
                guard let self = self else {
                    if backgroundTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(backgroundTaskID)
                    }
                    return
                }

                defer { self.finishStopSession(id) }
                defer {
                    self.endStopBackgroundTask(
                        &backgroundTaskID,
                        name: "WhisperTranscription",
                        dictationID: id
                    )
                }
                defer { if self.activeID == id { self.transcriptionTask = nil } }

                let uploadT0 = Date()
                do {
                    let audioBytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? UInt64 ?? 0

                    // Fast path: await the health probe started in start(). The probe completes
                    // during recording, so this is ~0s on the happy path. If no server was
                    // found, pass nil below so routeTranscription performs a fresh probe and
                    // fast connection failures are retried instead of aborting before upload.
                    let selection = await sessionServerSelectionTask?.value
                    let chosenServer = selection?.server
                    if self.activeID == id {
                        self.serverSelectionTask = nil
                    }

                    FileLogger.shared.info(.transcription, "upload start", payload: [
                        "id": id.uuidString,
                        "audioBytes": audioBytes,
                        "serverCount": config.servers.count,
                        "server": chosenServer ?? "pending selection"
                    ], session: .init(id: id))

                    let pending = PendingJobRecord(
                        jobId: id,
                        audioFilePath: url.path,
                        candidateServer: chosenServer ?? config.servers.first,
                        resolvedServer: chosenServer,
                        createdAt: Date(),
                        submittedAt: nil,
                        acceptedAt: nil,
                        terminalAt: nil,
                        state: .recorded,
                        serverJobId: nil,
                        statusEndpoint: nil,
                        artifactProvenance: artifactProvenance)
                    guard FailedJobStore.shared.upsertPending(pending) else {
                        throw WhisperError.jobFailed("Could not save transcription recovery state")
                    }

                    let text = try await transcribeWithAutoRetry(
                        audioURL: url, jobId: id, config: config,
                        correlationId: id, initialServer: chosenServer,
                        backgroundSubmitter: BackgroundTranscriptionUploader.shared,
                        language: SharedConfig.keyboardLanguage().dictationLanguageField,
                        recordingDurationSeconds: recordedDurationSeconds)
                    FileLogger.shared.debug(.network, "async transcription succeeded",
                                            payload: ["textLength": text.count], session: .init(id: id))
                    let isCurrentSession = self.canContinueSession(id)
                    let isDetachedReplacement = self.isDetachedReplacementFinalization(id)
                    guard isCurrentSession || isDetachedReplacement else {
                        self.endStopBackgroundTask(
                            &backgroundTaskID,
                            name: "WhisperTranscription",
                            dictationID: id)
                        return
                    }

                    let uploadElapsed = Date().timeIntervalSince(uploadT0) * 1000
                    FileLogger.shared.info(.transcription, "upload complete", payload: [
                        "id": id.uuidString,
                        "elapsed_ms": uploadElapsed,
                        "textLength": text.count
                    ], session: .init(id: id))

                    self.artifactCaptures[id]?.append(.text(.serverFinal, text))
                    if var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }) {
                        pending.state = .ready
                        pending.terminalAt = Date()
                        guard FailedJobStore.shared.updatePending(pending) else {
                            if isDetachedReplacement {
                                self.finishArtifactCapture(id, audio: url, delivered: text.isEmpty ? nil : text,
                                                           outcome: text.isEmpty ? .transcriptionError : .transcribed)
                                TranscriptionHistory.shared.add(text: text, id: id)
                                self.removeDeliveredFailedJobRecord(for: id)
                                self.publishFinalizingSessionTerminalSnapshot(
                                    id: id,
                                    status: .completed,
                                    text: text)
                                return
                            }
                            throw WhisperError.jobFailed("Could not finalize transcription recovery state")
                        }
                    }
                    self.finishArtifactCapture(id, audio: url, delivered: text.isEmpty ? nil : text,
                                               outcome: text.isEmpty ? .transcriptionError : .transcribed)
                    TranscriptionHistory.shared.add(text: text, id: id)
                    if isDetachedReplacement {
                        self.removeDeliveredFailedJobRecord(for: id)
                    }
                    if !self.replacementFinalizingSessionIDs.contains(id) {
                        guard FailedJobStore.shared.removePending(jobId: id, deleteAudio: true) else {
                            throw WhisperError.jobFailed("Could not finalize transcription recovery state")
                        }
                        RecordingStore.shared.delete(jobId: id)
                    }
                    if !self.replacementFinalizingSessionIDs.contains(id) {
                        FileLogger.shared.debug(.audio, "audio deleted on success",
                                                payload: ["jobId": id.uuidString], session: .init(id: id))
                    }
                    if isDetachedReplacement {
                        self.publishFinalizingSessionTerminalSnapshot(
                            id: id,
                            status: .completed,
                            text: text)
                        return
                    }
                    chunkSplitterTelemetryWriter?.recordOutcome("success")
                    phase = .done(text)
                } catch let waitError as BackgroundUploadWaitError {
                    if self.isDetachedReplacementFinalization(id) {
                        self.publishFinalizingSessionTerminalSnapshot(
                            id: id,
                            status: .error,
                            errorMessage: self.replacementFailureMessages[id]
                                ?? waitError.localizedDescription)
                        return
                    }
                    guard self.canContinueSession(id) else {
                        self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
                        return
                    }
                    // The daemon may still finish. Keep the pending marker and source audio;
                    // offering a retry here could create a concurrent duplicate POST.
                    phase = .error(waitError.localizedDescription)
                } catch WhisperError.cancelled {
                    self.artifactCaptures.removeValue(forKey: id)?.discard()
                    if self.isDetachedReplacementFinalization(id) {
                        self.publishFinalizingSessionTerminalSnapshot(
                            id: id,
                            status: .error,
                            errorMessage: self.replacementFailureMessages[id]
                                ?? "Previous dictation transcription was cancelled.")
                        return
                    }
                    guard self.canContinueSession(id) else { self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id); return }
                    // User cancelled — do not record as failure.
                    FileLogger.shared.debug(.app, "transcription cancelled",
                                            payload: ["jobId": id.uuidString], session: .init(id: id))
                    chunkSplitterTelemetryWriter?.recordOutcome("cancelled")
                    phase = .cancelled
                } catch {
                    if self.isDetachedReplacementFinalization(id) {
                        self.finishArtifactCapture(id, audio: url, outcome: .transcriptionError)
                        self.publishFinalizingSessionTerminalSnapshot(
                            id: id,
                            status: .error,
                            errorMessage: self.replacementFailureMessages[id]
                                ?? error.localizedDescription)
                        return
                    }
                    guard self.canContinueSession(id) else { self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id); return }
                    let message = error.localizedDescription
                    let failedElapsed = Date().timeIntervalSince(uploadT0) * 1000
                    FileLogger.shared.info(.transcription, "upload failed", payload: [
                        "id": id.uuidString,
                        "elapsed_ms": failedElapsed,
                        "error": message
                    ], session: .init(id: id))
                    if let pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }),
                       pending.uploadTerminalKind == "accepted" {
                        phase = .error("The server accepted this transcription; its saved result is still being checked.")
                        if let serverJobId = pending.serverJobId, let endpoint = pending.statusEndpoint {
                            self.reconcileLateBackgroundAcceptance(
                                id: id, serverJobId: serverJobId, statusEndpoint: endpoint)
                        }
                        return
                    }
                    // Audio preserved on disk for Phase 4 retry.
                    self.finishArtifactCapture(id, audio: url, outcome: .transcriptionError)
                    FileLogger.shared.debug(.audio, "audio preserved for retry",
                                            payload: ["jobId": id.uuidString], session: .init(id: id))
                    // Phase 4: preserve failed job for retry if audio exists.
                    FileLogger.shared.debug(.app, "transcription failed, checking audio for recovery", payload: [
                        "jobId": id.uuidString,
                        "audioPath": url.path,
                        "audioExists": FileManager.default.fileExists(atPath: url.path)
                    ], session: .init(id: id))
                    if FileManager.default.fileExists(atPath: url.path) {
                        if var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == id }) {
                            pending.state = .failed
                            pending.terminalAt = Date()
                            if !FailedJobStore.shared.updatePending(pending) {
                                FileLogger.shared.error(.app, "Could not persist failed transcription state",
                                                        payload: ["jobId": id.uuidString], session: .init(id: id))
                            }
                        }
                        FailedJobStore.shared.append(FailedJobRecord(
                            jobId: id,
                            audioFilePath: url.path,
                            errorMessage: message,
                            recordedDurationSeconds: recordedDurationSeconds,
                            createdAt: Date(),
                            retryCount: 0,
                            lastRetriedAt: nil,
                            server: self.selectedServer,
                            artifactProvenance: artifactProvenance))
                        FileLogger.shared.debug(.app, "failed-job record appended",
                                                payload: ["jobId": id.uuidString, "durationSec": recordedDurationSeconds, "audioPath": url.path],
                                                session: .init(id: id))
                    } else {
                        FileLogger.shared.debug(.app, "failed-job record SKIPPED — audio file not found", payload: [
                            "jobId": id.uuidString,
                            "audioPath": url.path
                        ], session: .init(id: id))
                    }
                    chunkSplitterTelemetryWriter?.recordOutcome("upload-failed")
                    phase = .error(message)
                }

                if backgroundTaskID != .invalid {
                    self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
                }
            }
            stopCompletionDelegated = true
            markStopFinalizationReady(id)

        case .stream:
            FileLogger.shared.info(.transcription, "stop mode: stream", session: .init(id: id))
            clearStreamRetryContext(abandonWalk: false)

            fullRecordingUploadTelemetryWriter = chunkSplitterTelemetryWriter
            fullRecordingUploadTelemetry = FullRecordingUploadTelemetry(
                uploadEnabled: SharedConfig.fullRecordingUploadEnabled(),
                tokenPresent: false,
                finalTextNonempty: false,
                streamWavPresent: false,
                stageOutcome: .notReached,
                uploadAttempted: false,
                uploadCompleted: false,
                httpStatus: nil,
                errorDomain: nil)
            let sessionRecorder = streamRecorder
            let sessionReceiveTask = streamReceiveTasksBySessionID[id] ?? receiveTask
            let sessionClient = streamClient
            let clientAttachedAtStop = sessionClient != nil
            var connectGraceEntered = false
            var connectGraceElapsedMs: Double?
            FileLogger.shared.info(.network, "Stream: stop entered", payload: [
                "jobId": id.uuidString,
                "server": selectedServer ?? "none",
                "clientAttachedAtStop": clientAttachedAtStop
            ], session: .init(id: id))

            let recordedDurationMs = recordingStartTime.map { Date().timeIntervalSince($0) * 1000 } ?? 0
            FileLogger.shared.info(.transcription, "dictation stop (user requested)", payload: [
                "id": id.uuidString,
                "recordedDurationMs": recordedDurationMs
            ], session: .init(id: id))

            returnToIdleDeadline = makeReturnToIdleDeadline(
                config: SharedConfig.load(),
                recordingDurationSeconds: recordedDurationMs / 1000
            )
            streamConnectGraceSessionID = streamClient == nil ? id : nil
            phase = .transcribing
            UIApplication.shared.isIdleTimerDisabled = false

            var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "WhisperTranscription") {
                FileLogger.shared.warn(.lifecycle, "WhisperTranscription lease expired",
                                       payload: ["id": String(id.uuidString.prefix(8))], session: .init(id: id))
                self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
            }
            FileLogger.shared.log(
                backgroundTaskID == .invalid ? .warn : .info,
                .lifecycle,
                "WhisperTranscription lease begin",
                payload: ["id": String(id.uuidString.prefix(8)),
                          "active": backgroundTaskID != .invalid],
                session: .init(id: id)
            )
            defer {
                endStopBackgroundTask(
                    &backgroundTaskID,
                    name: "WhisperTranscription",
                    dictationID: id
                )
            }

            // Signal recording done and drain queue
            let stopBudgetSeconds = replacementFinalizingSessionIDs.contains(id)
                ? replacementFinalizationTimeRemaining(for: id)
                : SharedConfig.Defaults.streamFinalTimeout
            let stopSafetyDeadline = DispatchTime.now().uptimeNanoseconds &+
                UInt64(stopBudgetSeconds * 1_000_000_000)
            let recoveryQueue = chunkSendQueue
            // Before each read, cap recovery at two queued chunks, one consumer-in-flight
            // chunk, and one bounded AVAudioPCMBuffer/Float-array pair. This mirrors the
            // existing network-stalled drain timeout: WAV remains retained for manual
            // recovery if the shared budget expires. VAD decisions remain ungated; outage
            // survival is not indefinite.
            let recoveryCompleted: Bool
            if let sessionRecorder {
                recoveryCompleted = await sessionRecorder.stop(
                    recoverDiskRemainder: true,
                    sessionID: id,
                    beforeRecoveryChunk: {
                        let outcome = await recoveryQueue.waitForRecoveryCapacity(
                            until: stopSafetyDeadline
                        )
                        if case .available = outcome { return true }
                        if case .timedOut = outcome {
                            FileLogger.shared.warn(.network,
                                                    "Stream: WAV recovery pacing budget exhausted; retaining recording",
                                                    payload: ["jobId": id.uuidString,
                                                              "queueDepth": recoveryQueue.depth,
                                                              "budget_seconds": stopBudgetSeconds], session: .init(id: id))
                        }
                        return false
                    })
            } else {
                recoveryCompleted = true
            }
            let streamWavURL = RecordingStore.shared.streamWavURL(for: id)
            fullRecordingUploadTelemetry?.streamWavPresent = streamWavURL.map {
                FileManager.default.fileExists(atPath: $0.path)
            } ?? false
            if streamClient != nil, streamConnectGraceSessionID == id {
                streamConnectGraceSessionID = nil
            }

            guard canContinueSession(id) else {
                if SharedConfig.pendingDictationCancel()?.id == id {
                    await cancel(expectedID: id)
                }
                return
            }
            chunkSplitterState = nil
            lastChunkSplitterPublishTime = nil
            lastPublishedChunkSplitterState = nil
            chunkSendQueue.setRecordingActive(false)
            let queueDepthAtStop = chunkSendQueue.depth

            if streamClient == nil {
                connectGraceEntered = true
                let connectGraceStart = Date()
                let remainingConnectGraceSeconds = Double(remainingStopBudgetNanoseconds(
                    until: stopSafetyDeadline
                )) / 1_000_000_000
                let connectGraceTimeout = min(
                    SharedConfig.Defaults.streamWsConnectTimeout,
                    remainingConnectGraceSeconds
                )
                let connectGraceDeadline = connectGraceStart.addingTimeInterval(connectGraceTimeout)
                FileLogger.shared.debug(.network, "Stream: connect grace started", payload: [
                    "jobId": id.uuidString,
                    "server": selectedServer ?? "none",
                    "clientAttachedAtStop": clientAttachedAtStop,
                    "timeout_sec": connectGraceTimeout
                ], session: .init(id: id))
                while streamClient == nil
                    && streamConnectWalkFinishedSessionID != id
                    && Date() < connectGraceDeadline
                    && DispatchTime.now().uptimeNanoseconds < stopSafetyDeadline {
                    try? await Task.sleep(nanoseconds: min(
                        200_000_000,
                        remainingStopBudgetNanoseconds(until: stopSafetyDeadline)
                    ))
                    guard canContinueSession(id) else { return }
                }
                guard canContinueSession(id) else { return }

                let attachedDuringGrace = streamClient != nil
                if !attachedDuringGrace {
                    streamConnectTask?.cancel()
                    serverSelectionTask?.cancel()
                    serverSelectionTask = nil
                }
                streamConnectTask = nil
                let graceElapsedMs = Date().timeIntervalSince(connectGraceStart) * 1000
                connectGraceElapsedMs = graceElapsedMs
                FileLogger.shared.log(attachedDuringGrace ? .info : .warn, .network,
                                      "Stream: connect grace finished", payload: [
                    "jobId": id.uuidString,
                    "server": selectedServer ?? "none",
                    "clientAttachedAtStop": clientAttachedAtStop,
                    "graceEntered": true,
                    "lateConnectionAttached": attachedDuringGrace,
                    "outcome": attachedDuringGrace ? "attached" : "grace_exhausted",
                    "elapsed_ms": graceElapsedMs
                ], session: .init(id: id))
                streamConnectGraceSessionID = nil
            }

            let canStream = streamClient != nil
            var queueDrained = false
            var queueDrainOutcome: StreamChunkConsumerOutcome?
            var queueDrainElapsedMs: Double?
            if canStream, let consumerTask = chunkConsumerTask {
                guard activeID == id else { return }

                let drainStart = Date()
                let (drainEvents, drainContinuation) =
                    AsyncStream<StreamChunkConsumerOutcome>.makeStream()
                let drainWaitTask = Task {
                    let outcome = await consumerTask.value
                    drainContinuation.yield(outcome)
                    drainContinuation.finish()
                }
                let drainTimeoutNanoseconds = Int(min(
                    remainingStopBudgetNanoseconds(until: stopSafetyDeadline),
                    UInt64(Int.max)
                ))
                let drainTimeoutSource = DispatchSource.makeTimerSource(
                    flags: .strict,
                    queue: DispatchQueue.global(qos: .userInitiated))
                drainTimeoutSource.schedule(
                    deadline: .now() + .nanoseconds(drainTimeoutNanoseconds),
                    leeway: .nanoseconds(0))
                // Keep the deadline producer off MainActor while the consumer is suspended.
                drainTimeoutSource.setEventHandler {
                    drainContinuation.yield(.timedOut)
                    drainContinuation.finish()
                }
                drainTimeoutSource.resume()

                guard activeID == id else {
                    drainWaitTask.cancel()
                    drainTimeoutSource.cancel()
                    return
                }
                queueDrainOutcome = await drainEvents.first(where: { _ in true }) ?? .timedOut
                queueDrained = queueDrainOutcome == .drained && recoveryCompleted
                if !recoveryCompleted { queueDrainOutcome = .sendFailed }
                drainWaitTask.cancel()
                drainTimeoutSource.cancel()
                guard canContinueSession(id) else { return }

                if queueDrained, let client = streamClient,
                   !(await client.isConnected()) {
                    guard canContinueSession(id) else { return }
                    let reconnected = await reconnectStreamTransport(
                        client: client,
                        sessionID: id,
                        reason: "stop_drain_transport_unavailable")
                    guard canContinueSession(id) else { return }
                    if !reconnected {
                        queueDrained = false
                        queueDrainOutcome = .sendFailed
                    }
                }

                let drainElapsedMs = Date().timeIntervalSince(drainStart) * 1000
                queueDrainElapsedMs = drainElapsedMs
                FileLogger.shared.log(queueDrained ? .info : .warn, .network,
                                      "Stream: backlog flushed", payload: [
                    "jobId": id.uuidString,
                    "server": selectedServer ?? "none",
                    "depth": queueDepthAtStop,
                    "drained": queueDrained,
                    "outcome": queueDrainOutcome.map { String(describing: $0) } ?? "unknown",
                    "elapsed_ms": drainElapsedMs
                ], session: .init(id: id))
            }

            guard activeID == id else { return }
            chunkConsumerTask?.cancel()
            chunkConsumerTask = nil

            let uploadT0 = Date()

            if queueDrained && canStream {
                var didSendEndSuccessfully = false
                let client = sessionClient
                do {
                    guard let client else {
                        throw WhisperError.networkError(URLError(.notConnectedToInternet))
                    }
                    let initiallyHealthy = await client.isHealthyForTelemetry()
                    guard canContinueSession(id) else { return }
                    guard initiallyHealthy else {
                        throw WhisperError.networkError(URLError(.notConnectedToInternet))
                    }
                    if let telemetry = streamChunkSplitterTelemetry,
                       let startedAt = recordingStartTime,
                       let payload = telemetry.payload(jobId: id, startedAt: startedAt,
                                                       duration: Date().timeIntervalSince(startedAt)) {
                        do {
                            // Do not cancel the WebSocket: dropping the connection would
                            // discard streamed audio and force an unacceptable re-upload.
                            // URLSession serializes writes; a late <=768 KiB frame is
                            // harmless after END (the server ignores it). If this link
                            // cannot flush it, END is equally doomed; existing liveness
                            // and fallback logic owns that case.
                            try await client.sendTelemetry(payload)
                        } catch is StreamTelemetrySendError {
                            FileLogger.shared.warn(.network, "Stream: chunk splitter telemetry abandoned after timeout; continuing to END", payload: [
                                "jobId": id.uuidString,
                                "timeout_seconds": 3
                            ], session: .init(id: id))
                        } catch {
                            FileLogger.shared.warn(.network, "Stream: chunk splitter telemetry send failed; continuing to END", payload: [
                                "jobId": id.uuidString,
                                "error": String(error.localizedDescription.prefix(160))
                            ], session: .init(id: id))
                        }
                        guard canContinueSession(id) else { return }
                    }
                    let healthyBeforeEnd = await client.isHealthyForTelemetry()
                    guard canContinueSession(id) else { return }
                    guard healthyBeforeEnd else {
                        throw WhisperError.networkError(URLError(.notConnectedToInternet))
                    }
                    try await client.sendEnd()
                    didSendEndSuccessfully = true
                    guard canContinueSession(id) else { return }
                    FileLogger.shared.info(.network, "Stream: END sent, awaiting final from receive task",
                                           payload: ["jobId": id.uuidString,
                                                      "server": selectedServer ?? "none"],
                                           session: .init(id: id))
                    markStopFinalizationReady(id)

                    FileLogger.shared.info(.transcription, "upload start", payload: [
                        "id": id.uuidString
                    ], session: .init(id: id))

                    let finalMergeTelemetry = streamChunkSplitterTelemetry
                    let finalChunkTexts = chunkFinalTexts
                    let serverFinal = try await sessionReceiveTask?.value
                    let receivedText = serverFinal ?? ""
                    let receivedRecordingToken = await client.finalRecordingToken

                    let mergeEnabled = SharedConfig.Defaults.chunkFinalMergeEnabled
                    let maxGapMs = min(max(SharedConfig.Defaults.chunkFinalMergeMaxGapMs, 500), 10_000)
                    let text: String
                    if mergeEnabled, let finalMergeTelemetry {
                        text = ChunkFinalMerger.merge(
                            receivedText,
                            segments: finalMergeTelemetry.chunkFinalSegments(texts: finalChunkTexts),
                            maxGapMs: Double(maxGapMs))
                    } else {
                        text = receivedText
                    }

                    if isDetachedReplacementFinalization(id) {
                        finishArtifactCapture(id, audio: streamWavURL, server: serverFinal,
                                              delivered: text.isEmpty ? nil : text,
                                              outcome: text.isEmpty ? .transcriptionError : .transcribed)
                        if text.isEmpty {
                            publishFinalizingSessionTerminalSnapshot(
                                id: id,
                                status: .error,
                                errorMessage: replacementFailureMessages[id]
                                    ?? "Nothing was heard. Try again.")
                        } else {
                            TranscriptionHistory.shared.add(text: text, id: id)
                            removeDeliveredFailedJobRecord(for: id)
                            publishFinalizingSessionTerminalSnapshot(
                                id: id,
                                status: .completed,
                                text: text)
                        }
                        await client.disconnect()
                        return
                    }
                    guard canContinueSession(id) else { return }
                    finalRecordingToken = receivedRecordingToken
                    fullRecordingUploadTelemetry?.tokenPresent =
                        receivedRecordingToken?.isEmpty == false

                    // Detached replacement completion uses captured session inputs
                    // above; the ordinary path still requires the active ID to match.
                    let transcriptionValid = !text.isEmpty
                    if !transcriptionValid, let serverFinal {
                        artifactCaptures[id]?.append(.text(.serverFinal, serverFinal))
                    }
                    fullRecordingUploadTelemetry?.finalTextNonempty = transcriptionValid
                    if !transcriptionValid {
                        fullRecordingUploadTelemetry?.stageOutcome = .finalTextEmpty
                        FileLogger.shared.warn(.transcription,
                            "stream stop: no transcription delivered this session — treating as failure",
                            payload: ["jobId": id.uuidString,
                                      "textLen": text.count,
                                      "partialsReceived": transcriptionDeliveredThisSession,
                                      "queueDepthAtStop": queueDepthAtStop,
                                      "queueDrained": queueDrained,
                                      "firstChunkSentMs": streamOffsetMs(from: firstChunkSentAt),
                                      "firstPartialMs": streamOffsetMs(from: firstPartialReceivedAt)], session: .init(id: id))
                        handleStreamTerminalFailure(
                            jobId: id,
                            error: "Nothing was heard. Try again.")
                    } else {
                        let uploadElapsed = Date().timeIntervalSince(uploadT0) * 1000
                        FileLogger.shared.info(.transcription, "upload complete", payload: [
                            "id": id.uuidString,
                            "elapsed_ms": uploadElapsed,
                            "textLength": text.count
                        ], session: .init(id: id))

                        FileLogger.shared.info(.transcription, "Stream final received",
                                               payload: ["preview": String(text.prefix(60)),
                                                         "length": text.count],
                                               session: .init(id: id))

                        guard activeID == id else { return }

                        finishArtifactCapture(id, audio: streamWavURL, server: serverFinal, delivered: text,
                                              outcome: .transcribed)
                        TranscriptionHistory.shared.add(text: text, id: id)
                        let fullRecordingUploadEnabled = SharedConfig.fullRecordingUploadEnabled()
                        fullRecordingUploadTelemetry?.uploadEnabled = fullRecordingUploadEnabled
                        let recordingToken = receivedRecordingToken
                        let recordingTokenPresent = recordingToken.map { !$0.isEmpty } ?? false
                        fullRecordingUploadTelemetry?.tokenPresent = recordingTokenPresent
                        let serverURLAvailable = selectedServer.map { !$0.isEmpty } ?? false
                        let sourceWavURL = streamWavURL
                        let stagingGate: String
                        if !fullRecordingUploadEnabled {
                            stagingGate = "disabled"
                        } else if !recordingTokenPresent {
                            stagingGate = "recording_token_absent"
                        } else if !serverURLAvailable {
                            stagingGate = "server_unavailable"
                        } else if sourceWavURL == nil {
                            stagingGate = "source_url_unavailable"
                        } else {
                            stagingGate = "eligible"
                        }
                        FileLogger.shared.debug(.network, "Full recording upload staging gate", payload: [
                            "enabled": fullRecordingUploadEnabled,
                            "recordingTokenPresent": recordingTokenPresent,
                            "recordingTokenLength": recordingToken?.count ?? 0,
                            "serverAvailable": serverURLAvailable,
                            "sourceURLAvailable": sourceWavURL != nil,
                            "decision": stagingGate
                        ], session: .init(id: id))

                        if !replacementFinalizingSessionIDs.contains(id) {
                            if fullRecordingUploadEnabled,
                               recordingTokenPresent {
                                if let recordingToken,
                                   let serverURL = selectedServer,
                                   !serverURL.isEmpty,
                                   let sourceURL = sourceWavURL {
                                    do {
                                        let stagedURL = try FullRecordingDiagnosticsUploader.stage(
                                            sourceURL: sourceURL,
                                            sessionID: id)
                                        fullRecordingUploadTelemetry?.stageOutcome = .staged
                                        stagedDiagnosticsUpload = (
                                            url: stagedURL,
                                            serverURL: serverURL,
                                            token: recordingToken)
                                    } catch {
                                        RecordingStore.shared.deleteStreamWav(for: id)
                                        fullRecordingUploadTelemetry?.stageOutcome = .stagingFailed
                                        fullRecordingUploadTelemetry?.errorDomain =
                                            (error as NSError).domain
                                        FileLogger.shared.warn(.network,
                                            "Full recording upload staging failed",
                                            payload: ["jobId": id.uuidString,
                                                      "errorDomain": (error as NSError).domain],
                                            session: .init(id: id))
                                    }
                                } else {
                                    RecordingStore.shared.deleteStreamWav(for: id)
                                    fullRecordingUploadTelemetry?.stageOutcome = .sourceUnavailable
                                    FileLogger.shared.warn(.network,
                                        "Full recording upload staging unavailable",
                                        payload: ["jobId": id.uuidString], session: .init(id: id))
                                }
                            } else {
                                fullRecordingUploadTelemetry?.stageOutcome = fullRecordingUploadEnabled
                                    ? .missingToken
                                    : .uploadDisabled
                                RecordingStore.shared.deleteStreamWav(for: id)
                                FileLogger.shared.info(.audio, "stream wav deleted on success",
                                                       payload: ["jobId": id.uuidString], session: .init(id: id))
                            }
                        }
                        chunkSplitterTelemetryWriter?.recordOutcome("success")
                        phase = .done(text)
                    }
                } catch WhisperError.cancelled {
                    if isDetachedReplacementFinalization(id) {
                        publishFinalizingSessionTerminalSnapshot(
                            id: id,
                            status: .error,
                            errorMessage: replacementFailureMessages[id]
                                ?? "Previous dictation transcription was cancelled.")
                        await client?.disconnect()
                        return
                    }
                    guard canContinueSession(id) else { return }
                    // User cancelled — do not record as failure.
                    artifactCaptures.removeValue(forKey: id)?.discard()
                    fullRecordingUploadTelemetry?.stageOutcome = .cancelled
                    chunkSplitterTelemetryWriter?.recordOutcome("cancelled")
                    if !replacementFinalizingSessionIDs.contains(id) {
                        RecordingStore.shared.deleteStreamWav(for: id)
                    }
                    FileLogger.shared.debug(.app, "transcription cancelled, wav deleted",
                                            payload: ["jobId": id.uuidString], session: .init(id: id))
                    phase = .cancelled
                } catch {
                    if isDetachedReplacementFinalization(id) {
                        finishArtifactCapture(id, audio: streamWavURL, outcome: .transcriptionError)
                        publishFinalizingSessionTerminalSnapshot(
                            id: id,
                            status: .error,
                            errorMessage: replacementFailureMessages[id]
                                ?? "Previous dictation could not be finalized.")
                        await client?.disconnect()
                        return
                    }
                    guard canContinueSession(id) else { return }
                    let errorMessage = error.localizedDescription
                    let transportUnavailable: Bool
                    if let client {
                        transportUnavailable = !(await client.isConnected())
                    } else {
                        transportUnavailable = false
                    }
                    if transportUnavailable && !didSendEndSuccessfully {
                        handleStreamTerminalFailure(
                            jobId: id,
                            error: "stream send failed — recording preserved for retry")
                    } else if didSendEndSuccessfully, !errorMessage.contains("send failed") {
                        await recoverFromStreamTerminalFailure(
                            jobId: id,
                            error: errorMessage)
                    } else {
                        handleStreamTerminalFailure(jobId: id, error: errorMessage)
                    }
                }
            } else {
                FileLogger.shared.debug(.network, "Stream: END not sent", payload: [
                    "jobId": id.uuidString,
                    "server": selectedServer ?? "none",
                    "sent": false,
                    "result": "skipped",
                    "reason": canStream ? "queue_drain_failed" : "no_client",
                    "timestamp_ms": Date().timeIntervalSince1970 * 1000
                ], session: .init(id: id))
                let message = canStream
                    ? "stream send failed — recording preserved for retry"
                    : "Could not connect to the server in time — recording preserved for retry"
                handleStreamTerminalFailure(jobId: id, error: message)
            }

            sessionReceiveTask?.cancel()
            streamReceiveTasksBySessionID[id] = nil
            if streamReceiveTaskSessionID == id {
                receiveTask = nil
                streamReceiveTaskSessionID = nil
            }

            await sessionClient?.disconnect()
            if let stagedDiagnosticsUpload {
                let uploadLease = FullRecordingDiagnosticsUploadLease.begin(sessionID: id)
                let uploadTelemetryWriter = fullRecordingUploadTelemetryWriter
                let uploadTelemetry = fullRecordingUploadTelemetry
                fullRecordingUploadTelemetryDelegated =
                    uploadTelemetryWriter != nil && uploadTelemetry != nil
                let uploadTask = Task.detached(priority: .utility) {
                    let result = await FullRecordingDiagnosticsUploader.upload(
                        stagedURL: stagedDiagnosticsUpload.url,
                        serverURL: stagedDiagnosticsUpload.serverURL,
                        recordingToken: stagedDiagnosticsUpload.token,
                        sessionID: id)
                    if let uploadTelemetryWriter, var uploadTelemetry {
                        uploadTelemetry.uploadAttempted = result.uploadAttempted
                        uploadTelemetry.uploadCompleted = result.uploadCompleted
                        uploadTelemetry.httpStatus = result.httpStatus
                        uploadTelemetry.errorDomain = result.errorDomain
                        uploadTelemetryWriter.recordFullRecordingUploadOutcome(uploadTelemetry)
                    }
                    await uploadLease.end()
                }
                uploadLease.installUploadTask(uploadTask)
            }
            guard canContinueSession(id) else { return }
            streamClient = nil
            streamRecorder = nil
            chunkSplitterTelemetryWriter = nil
            chunkSentAt.removeAll()

            let producedChunks = chunkSendQueue.producedCount
            let droppedOrOverflowedChunks = max(producedChunks - chunksSentThisSession, 0)
            var stopSummary: [String: Any] = [
                "id": id.uuidString,
                "jobId": id.uuidString,
                "server": selectedServer ?? "none",
                "recordedDurationMs": recordedDurationMs,
                "chunksProduced": producedChunks,
                "chunksSent": chunksSentThisSession,
                "chunksDroppedOrOverflowed": droppedOrOverflowedChunks,
                "connectOutcome": canStream ? "connected" : "failed",
                "clientAttachedAtStop": clientAttachedAtStop,
                "connectGraceEntered": connectGraceEntered,
                "queueDepthAtStop": queueDepthAtStop,
                "queueDrainAttempted": queueDrainElapsedMs != nil,
                "queueDrained": queueDrained,
                "firstChunkSentMs": streamOffsetMs(from: firstChunkSentAt),
                "firstPartialMs": streamOffsetMs(from: firstPartialReceivedAt)
            ]
            stopSummary["connect_grace_elapsed_ms"] = connectGraceElapsedMs.map { $0 as Any } ?? NSNull()
            stopSummary["queue_drain_elapsed_ms"] = queueDrainElapsedMs.map { $0 as Any } ?? NSNull()
            FileLogger.shared.info(.network, "Stream: stop summary", payload: stopSummary,
                                   session: .init(id: id))
        }
    }

    /// Stream stop: ends the continuous recording, flushes the frame session once,
    /// drains the send queue, then sends END and awaits the receive task's final.
    /// No VAD replay, synthetic tail, or merge. A missing final goes to the
    /// terminal failure path, which keeps the WAV for saved-audio recovery.
    private func stopContinuousStream(id: UUID) async {
        guard activeID == id,
              activeDictationMode == .unifiedStream,
              phase == .connecting || phase == .recording else { return }
        clearStreamRetryContext(abandonWalk: false)

        let sessionRecorder = streamRecorder
        let recordedDurationMs = recordingStartTime.map {
            Date().timeIntervalSince($0) * 1000
        } ?? 0
        FileLogger.shared.info(.transcription, "stream stop requested", payload: [
            "jobId": id.uuidString,
            "recordedDurationMs": recordedDurationMs
        ], session: .init(id: id))

        returnToIdleDeadline = makeReturnToIdleDeadline(
            config: SharedConfig.load(),
            recordingDurationSeconds: recordedDurationMs / 1000
        )
        phase = .transcribing
        UIApplication.shared.isIdleTimerDisabled = false

        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "WhisperTranscription") {
            FileLogger.shared.warn(.lifecycle, "WhisperTranscription lease expired", payload: [
                "id": String(id.uuidString.prefix(8))
            ], session: .init(id: id))
            self.endStopBackgroundTask(&backgroundTaskID, name: "WhisperTranscription", dictationID: id)
        }
        defer {
            endStopBackgroundTask(
                &backgroundTaskID,
                name: "WhisperTranscription",
                dictationID: id)
        }

        // Capture stops first. Frames already produced stay queued for the drain.
        await sessionRecorder?.stop(recoverDiskRemainder: false, sessionID: id)
        guard canContinueSession(id) else { return }

        // The frame session's remainder is emitted exactly once, before the queue closes.
        if let producer = continuousFrameProducer, let failure = producer.finish() {
            handleContinuousFramingFailure(id: id, producer: producer, failure: failure)
            return
        }
        guard canContinueSession(id) else { return }
        chunkSendQueue.setRecordingActive(false)

        let client = streamClient
        let stopBudgetSeconds = isDetachedReplacementFinalization(id)
            ? replacementFinalizationTimeRemaining(for: id)
            : SharedConfig.Defaults.streamFinalTimeout
        let stopSafetyDeadline = DispatchTime.now().uptimeNanoseconds &+
            UInt64(stopBudgetSeconds * 1_000_000_000)

        var queueDrained = false
        var queueDrainOutcome: StreamChunkConsumerOutcome = .timedOut
        if let consumerTask = chunkConsumerTask {
            let drainStart = Date()
            let (drainEvents, drainContinuation) =
                AsyncStream<StreamChunkConsumerOutcome>.makeStream()
            let drainWaitTask = Task {
                let outcome = await consumerTask.value
                drainContinuation.yield(outcome)
                drainContinuation.finish()
            }
            let drainTimeoutNanoseconds = Int(min(
                remainingStopBudgetNanoseconds(until: stopSafetyDeadline),
                UInt64(Int.max)
            ))
            let drainTimeoutSource = DispatchSource.makeTimerSource(
                flags: .strict,
                queue: DispatchQueue.global(qos: .userInitiated))
            drainTimeoutSource.schedule(
                deadline: .now() + .nanoseconds(drainTimeoutNanoseconds),
                leeway: .nanoseconds(0))
            // Keep the deadline producer off MainActor while the consumer is suspended.
            drainTimeoutSource.setEventHandler {
                drainContinuation.yield(.timedOut)
                drainContinuation.finish()
            }
            drainTimeoutSource.resume()
            queueDrainOutcome = await drainEvents.first(where: { _ in true }) ?? .timedOut
            drainWaitTask.cancel()
            drainTimeoutSource.cancel()
            queueDrained = queueDrainOutcome == .drained
            let drainElapsedMs = Date().timeIntervalSince(drainStart) * 1000
            FileLogger.shared.log(queueDrained ? .info : .warn, .network,
                                  "Stream: backlog flushed", payload: [
                "jobId": id.uuidString,
                "server": selectedServer ?? "none",
                "depth": chunkSendQueue.depth,
                "drained": queueDrained,
                "outcome": String(describing: queueDrainOutcome),
                "elapsed_ms": drainElapsedMs
            ], session: .init(id: id))
        }
        guard canContinueSession(id) || isDetachedReplacementFinalization(id) else { return }
        chunkConsumerTask?.cancel()
        chunkConsumerTask = nil

        // No reconnect here: audio already sent on the old socket cannot be replayed
        // onto a fresh one, so a lost connection at stop is a terminal failure.
        var connected = false
        if let client {
            connected = await client.isConnected()
        }
        var serverFinal: String?
        var stopFailure: String?
        var endSent = false
        if !queueDrained {
            stopFailure = "audio backlog did not drain (\(String(describing: queueDrainOutcome)))"
        } else if let client, connected {
            do {
                try await client.sendEnd()
                endSent = true
                markStopFinalizationReady(id)
                guard let sessionReceiveTask = streamReceiveTasksBySessionID[id] ?? receiveTask else {
                    throw WhisperError.networkError(URLError(.notConnectedToInternet))
                }
                serverFinal = try await sessionReceiveTask.value
            } catch {
                stopFailure = error.localizedDescription
            }
        } else {
            stopFailure = "stream connection was lost before END"
        }
        guard canContinueSession(id) || isDetachedReplacementFinalization(id) else { return }

        let finalText = serverFinal?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if stopFailure == nil, !finalText.isEmpty {
            deliverContinuousStreamFinal(id: id, text: finalText)
        } else {
            let reason = stopFailure ?? "The streaming server returned no final transcript."
            FileLogger.shared.error(.transcription, "Stream produced no final transcript", payload: [
                "jobId": id.uuidString,
                "reason": String(reason.prefix(160))
            ], session: .init(id: id))
            if isDetachedReplacementFinalization(id) {
                finishArtifactCapture(id, audio: RecordingStore.shared.streamWavURL(for: id),
                                      server: serverFinal, delivered: nil,
                                      outcome: .transcriptionError)
                publishFinalizingSessionTerminalSnapshot(
                    id: id,
                    status: .error,
                    errorMessage: replacementFailureMessages[id]
                        ?? "Streaming could not produce a transcript.")
            } else if endSent {
                // END reached the server, so the saved whole-recording retry is the recovery.
                await recoverFromStreamTerminalFailure(jobId: id, error: "Stream final unavailable: \(reason)")
            } else {
                handleStreamTerminalFailure(jobId: id, error: "Stream final unavailable: \(reason)")
            }
        }

        // A replacement owns the active slot and its own stream state; only this
        // session's local client is disconnected here.
        if isDetachedReplacementFinalization(id) {
            await client?.disconnect()
            return
        }
        guard activeID == id else { return }
        continuousFrameProducer = nil
        streamRecorder = nil
        streamClient = nil
        await client?.disconnect()
    }

    /// Delivers a nonempty Stream final. Detached replacement finalization publishes
    /// through the finalizing snapshot instead of the visible phase.
    private func deliverContinuousStreamFinal(id: UUID, text: String) {
        let detached = isDetachedReplacementFinalization(id)
        finishArtifactCapture(id, audio: RecordingStore.shared.streamWavURL(for: id),
                              server: text, delivered: text, outcome: .transcribed)
        TranscriptionHistory.shared.add(text: text, id: id)
        if detached {
            removeDeliveredFailedJobRecord(for: id)
            publishFinalizingSessionTerminalSnapshot(id: id, status: .completed, text: text)
            return
        }
        if !replacementFinalizingSessionIDs.contains(id) {
            RecordingStore.shared.deleteStreamWav(for: id)
        }
        fallbackNotice = nil
        FileLogger.shared.info(.transcription, "Stream final received", payload: [
            "jobId": id.uuidString,
            "textLength": text.count
        ], session: .init(id: id))
        phase = .done(text)
    }

    // MARK: - Recovery (Phase 4)

    /// Retries a failed transcription job from saved audio. Structurally
    /// isolated from `activeID` — does NOT fire Darwin notifications,
    /// publishes directly to app-group (no HTTP server), and refuses to run while a
    /// live dictation is in `.recording` or `.transcribing` phase.
    /// Returns the transcribed text on success, `nil` on failure/cancel/skip.
    func retry(jobId: UUID) async -> String? {
        // HARD GUARD: never retry while a live dictation is in flight.
        // phase may be .recording at startup or .connecting before any dictation
        // recorder exists — those states are not live from this guard's
        // perspective. A live dictation only exists when an AudioRecorder or
        // StreamingAudioRecorder is actively recording.
        switch phase {
        case .transcribing:
            return nil  // definitely live
        case .recording, .connecting:
            // A startup phase without a recorder is not live; only block if a
            // recorder is actually active.
            if recorder != nil || streamRecorder != nil {
                return nil
            }
        default:
            break
        }

        let retrySessionID = activeID
        do {
            if FailedJobStore.shared.list().first(where: { $0.jobId == jobId }) == nil,
               let pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
                routePendingJobToSavedAudio(pending, error: "Saved audio is available for manual recovery")
            }
            guard FailedJobStore.shared.list().contains(where: { $0.jobId == jobId }) else {
                throw WhisperError.jobFailed("Could not preserve this job in the recovery list")
            }
            let text = try await transcribeSavedAudio(jobId: jobId)
            guard activeID == retrySessionID else { return nil }
            return text
        } catch is RetryAlreadyInFlight {
            // Skip — a concurrent retry for this job is already in flight.
            return nil
        } catch WhisperError.cancelled {
            FileLogger.shared.debug(.app, "retry cancelled", payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
            phase = .cancelled
            return nil
        } catch {
            handleRetryFailure(error: error, jobId: jobId)
            return nil
        }
    }

    // MARK: - Retry Helpers

    /// Handles a failed retry: logs the error and updates the record's
    /// errorMessage so RecoveryView / DictationView shows the latest error.
    private func handleRetryFailure(error: Error, jobId: UUID) {
        let errorMessage = error.localizedDescription
        FileLogger.shared.info(.app, "retry failed", payload: [
            "jobId": jobId.uuidString,
            "error": errorMessage
        ], session: .init(id: jobId))
        FailedJobStore.shared.updateErrorMessage(jobId: jobId, message: errorMessage)
        if var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
            pending.uploadTerminalReason = errorMessage
            _ = FailedJobStore.shared.updatePending(pending)
        }
    }

    /// Thrown by `transcribeSavedAudio` when the same job is already being
    /// retried. Callers treat it as a no-op, not a failure.
    private struct RetryAlreadyInFlight: Error {}

    private func transcribeWithAutoRetry(
        audioURL: URL,
        jobId: UUID,
        config: SharedConfig,
        correlationId: UUID?,
        initialServer: String?,
        backgroundSubmitter: (any WhisperBackgroundSubmitter)? = nil,
        language: String?,
        recordingDurationSeconds: TimeInterval
    ) async throws -> String {
        var activeBackgroundSubmitter = backgroundSubmitter
        let maxAttempts = max(1, SharedConfig.Defaults.transcriptionAutoRetryMaxAttempts)
        var attempt = 0
        var pinnedServer = initialServer
        var selectFreshServerBeforeNextAttempt = false

        while true {
            if selectFreshServerBeforeNextAttempt {
                pinnedServer = await WhisperClient.selectFirstHealthyServer(servers: config.servers)
                selectFreshServerBeforeNextAttempt = false
            }
            let attemptStart = Date()
            do {
                guard var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) else {
                    throw WhisperError.jobFailed("Could not find transcription recovery state")
                }
                if pending.state == .recorded, activeBackgroundSubmitter == nil {
                    pending.state = .submitting
                    pending.submittedAt = Date()
                    guard FailedJobStore.shared.updatePending(pending) else {
                        throw WhisperError.jobFailed("Could not update transcription recovery state")
                    }
                }
                return try await WhisperClient.routeTranscription(
                    audioURL: audioURL, jobId: jobId, config: config,
                    correlationId: correlationId,
                    preferredServer: pinnedServer,
                    onServerSelected: { [weak self] server in
                        self?.setPinnedServer(server, for: jobId)
                    },
                    onEvent: { event in
                        guard var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) else {
                            return
                        }
                        switch event {
                        case .accepted(let serverJobId, let statusEndpoint):
                            pending.serverJobId = serverJobId
                            pending.statusEndpoint = statusEndpoint
                            pending.submittedAt = Date()
                            pending.acceptedAt = Date()
                            pending.state = .accepted
                        case .syncFallbackEngaged:
                            pending.state = .syncFallback
                        }
                        if !FailedJobStore.shared.updatePending(pending) {
                            FileLogger.shared.error(.app, "Could not persist transcription recovery event",
                                                    payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
                        }
                    },
                    backgroundSubmitter: activeBackgroundSubmitter,
                    language: language,
                    onDurableAcceptance: { [weak self] id, serverJobId, statusEndpoint in
                        guard let self,
                              !self.backgroundSubmissionWaitIDs.contains(id) else { return }
                        self.reconcileLateBackgroundAcceptance(
                            id: id,
                            serverJobId: serverJobId,
                            statusEndpoint: statusEndpoint)
                    },
                    recordingDurationSeconds: recordingDurationSeconds)
            } catch WhisperError.cancelled {
                throw WhisperError.cancelled
            } catch {
                // Any return from the injected path is a durable terminal failure;
                // subsequent ordinary retries may now use the existing sync route.
                activeBackgroundSubmitter = nil
                let attemptNumber = attempt + 1
                let attemptElapsed = Date().timeIntervalSince(attemptStart)
                let isRetryable = (error as? WhisperError)?.isRetryableConnectionFailure ?? false
                let attemptsRemain = attemptNumber < maxAttempts

                guard !Task.isCancelled else {
                    throw error
                }
                guard isRetryable else {
                    throw error
                }
                if !attemptsRemain {
                    FileLogger.shared.warn(.transcription, "transcription retries exhausted", payload: [
                        "jobId": jobId.uuidString,
                        "attempts": attemptNumber,
                        "error": error.localizedDescription
                    ], session: .init(id: jobId))
                    throw error
                }

                let retryElapsedWindow: TimeInterval
                if let whisperError = error as? WhisperError,
                   case .timeout = whisperError {
                    retryElapsedWindow = max(
                        SharedConfig.Defaults.transcriptionFastFailWindowSeconds,
                        SharedConfig.AsyncTranscription.routeTranscriptionTimeoutBudget(
                            baseTimeoutSeconds: config.timeoutSeconds,
                            recordingDurationSeconds: recordingDurationSeconds
                        )
                    )
                } else {
                    retryElapsedWindow = SharedConfig.Defaults.transcriptionFastFailWindowSeconds
                }
                guard attemptElapsed < retryElapsedWindow else {
                    throw error
                }

                FileLogger.shared.debug(.transcription, "transcription attempt failed, retrying", payload: [
                    "jobId": jobId.uuidString,
                    "attempt": attemptNumber,
                    "error": error.localizedDescription
                ], session: .init(id: jobId))
                try await Task.sleep(nanoseconds: UInt64(
                    SharedConfig.Defaults.transcriptionAutoRetryDelaySeconds * 1_000_000_000))
                attempt += 1
                selectFreshServerBeforeNextAttempt = true
            }
        }
    }

    // Retained actors are safe only when they are the same session's stopped recorders.
    private func savedAudioRecoveryGuardAllows(
        jobId: UUID,
        initialSessionID: UUID?,
        initialRecorder: AudioRecorder?,
        initialStreamRecorder: StreamingAudioRecorder?
    ) async -> Bool {
        let recorderAtCheck = recorder
        let streamRecorderAtCheck = streamRecorder
        let recorderIsRecording = await recorderAtCheck?.isCurrentlyRecording() ?? false
        let streamRecorderIsRecording = await streamRecorderAtCheck?.isCurrentlyRecording() ?? false
        let activeSessionMatches = activeID == initialSessionID
        let recorderReferenceStable = recorderAtCheck === initialRecorder
            && recorder === recorderAtCheck
        let streamRecorderReferenceStable = streamRecorderAtCheck === initialStreamRecorder
            && streamRecorder === streamRecorderAtCheck
        let recorderState = recorderAtCheck == nil
            ? "absent"
            : (recorderIsRecording ? "recording" : "retained-but-stopped")
        let streamRecorderState = streamRecorderAtCheck == nil
            ? "absent"
            : (streamRecorderIsRecording ? "recording" : "retained-but-stopped")

        FileLogger.shared.debug(.transcription, "Saved-audio recovery guard evaluated", payload: [
            "jobId": jobId.uuidString,
            "activeSessionMatches": activeSessionMatches,
            "recorderState": recorderState,
            "streamRecorderState": streamRecorderState,
            "recorderReferenceStable": recorderReferenceStable,
            "streamRecorderReferenceStable": streamRecorderReferenceStable
        ])

        return activeSessionMatches
            && recorderReferenceStable
            && streamRecorderReferenceStable
            && !recorderIsRecording
            && !streamRecorderIsRecording
    }

    /// Loads saved audio for `jobId`, routes it through the saved-audio transcription
    /// entrypoint, and on success cleans up the audio file + failed-job record.
    /// Returns the transcribed text on success; throws on failure. Does NOT touch
    /// `phase` or `activeID` — callers own delivery.
    private func transcribeSavedAudio(
        jobId: UUID,
        recoveredViaFallback: Bool? = nil
    ) async throws -> String {
        // Idempotency guard — prevent concurrent retries of the same job.
        // This stops programmatic retry loops dead regardless of their source.
        retryLock.lock()
        if retryingJobIds.contains(jobId) {
            retryLock.unlock()
            FileLogger.shared.debug(.app, "retry skipped — already in flight",
                                    payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
            throw RetryAlreadyInFlight()
        }
        retryingJobIds.insert(jobId)
        retryLock.unlock()

        defer {
            retryLock.lock()
            retryingJobIds.remove(jobId)
            retryLock.unlock()
        }

        backgroundSubmissionWaitIDs.insert(jobId)
        defer { backgroundSubmissionWaitIDs.remove(jobId) }
        guard !reconcilingBackgroundUploadIDs.contains(jobId) else {
            throw WhisperError.jobFailed("The server result is already being reconciled; saved audio has not been resubmitted")
        }

        guard let record = FailedJobStore.shared.list().first(where: { $0.jobId == jobId }) else {
            FileLogger.shared.debug(.app, "retry: no record found",
                                    payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
            throw WhisperError.jobFailed("Saved audio no longer available")
        }

        let audioURL = URL(fileURLWithPath: record.audioFilePath)
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            FileLogger.shared.debug(.app, "retry: audio file no longer exists", payload: [
                "jobId": jobId.uuidString,
                "path": record.audioFilePath
            ], session: .init(id: jobId))
            throw WhisperError.jobFailed("Saved audio no longer available")
        }

        let config = SharedConfig.load()
        let initialSessionID = activeID
        let initialRecorder = recorder
        let initialStreamRecorder = streamRecorder
        let liveUploadIDs = await BackgroundTranscriptionUploader.shared.liveUploadIDs()
        guard await savedAudioRecoveryGuardAllows(
            jobId: jobId,
            initialSessionID: initialSessionID,
            initialRecorder: initialRecorder,
            initialStreamRecorder: initialStreamRecorder
        ) else {
            throw WhisperError.jobFailed("A dictation started while recovery status was being checked")
        }
        guard !liveUploadIDs.contains(jobId) else {
            throw WhisperError.jobFailed("A background upload is still active; saved audio remains available")
        }
        if var existingPending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
            guard let latestPending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) else {
                throw WhisperError.jobFailed("Recovery state changed while checking the background upload")
            }
            existingPending = latestPending
            let hasLiveUpload = liveUploadIDs.contains(jobId)
            let initialDecision = PendingJobRecoveryRules.manualRetryDecision(
                state: existingPending.state, hasLiveUpload: hasLiveUpload)
            if case .wait(let reason) = initialDecision {
                throw WhisperError.jobFailed(reason)
            }
            if case .checkStatus = initialDecision {
                let server = existingPending.resolvedServer ?? existingPending.candidateServer ?? record.server
                guard let server else {
                    throw WhisperError.jobFailed("Server status is unknown; configure a server before retrying")
                }
                let endpoint = existingPending.statusEndpoint
                    ?? PendingJobRecoveryRules.statusEndpoint(for: jobId)
                let status: JobStatusResponse?
                do {
                    status = try await WhisperClient.recoverJobStatus(
                        statusEndpoint: endpoint, serverURL: server, correlationId: jobId)
                } catch WhisperError.jobMissing {
                    let decision = PendingJobRecoveryRules.manualRetryDecision(
                        state: existingPending.state, hasLiveUpload: false, serverStatus: .missing)
                    guard decision == .retry else {
                        throw WhisperError.jobFailed("The server job is missing; saved audio remains available")
                    }
                    status = nil
                } catch WhisperError.unauthorized {
                    throw WhisperError.unauthorized
                } catch {
                    throw WhisperError.jobFailed("Server status is unknown: \(error.localizedDescription). Check status again before retrying.")
                }
                guard await savedAudioRecoveryGuardAllows(
                    jobId: jobId,
                    initialSessionID: initialSessionID,
                    initialRecorder: initialRecorder,
                    initialStreamRecorder: initialStreamRecorder
                ) else {
                    throw WhisperError.jobFailed("A dictation started while recovery status was being checked")
                }
                guard let latestPending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }),
                      latestPending.state == existingPending.state,
                      latestPending.serverJobId == existingPending.serverJobId,
                      latestPending.statusEndpoint == existingPending.statusEndpoint else {
                    throw WhisperError.jobFailed("Recovery state changed during the status check; check status again")
                }
                existingPending = latestPending
                if let status {
                    switch status.status {
                    case "ready":
                        guard let text = status.text, !text.isEmpty else {
                            throw WhisperError.jobFailed("The server result is ready but contains no text")
                        }
                        let terminalAt = existingPending.terminalAt ?? existingPending.acceptedAt ?? existingPending.createdAt
                        existingPending.state = .ready
                        existingPending.terminalAt = terminalAt
                        guard FailedJobStore.shared.updatePending(existingPending) else {
                            throw WhisperError.jobFailed("Could not save the recovered server result")
                        }
                        let deliveryAction = PendingJobRecoveryRules.recoveryAction(
                            state: .ready, createdAt: existingPending.createdAt,
                            terminalAt: terminalAt, now: Date())
                        publishRecoveredResult(
                            text, record: existingPending, terminalAt: terminalAt,
                            deliveryEligible: deliveryAction == .publishReady(deliveryEligible: true))
                        return text
                    case "pending", "transcribing":
                        throw WhisperError.jobFailed("The server is still processing this transcription; saved audio has not been resubmitted")
                    case "failed":
                        let decision = PendingJobRecoveryRules.manualRetryDecision(
                            state: existingPending.state, hasLiveUpload: false, serverStatus: .failed)
                        guard decision == .retry else {
                            throw WhisperError.jobFailed(status.error ?? "Server transcription failed")
                        }
                    case "missing":
                        break
                    default:
                        throw WhisperError.jobFailed("Server returned an unknown status; saved audio has not been resubmitted")
                    }
                } else if PendingJobRecoveryRules.manualRetryDecision(
                    state: existingPending.state, hasLiveUpload: false, serverStatus: .missing) != .retry {
                    throw WhisperError.jobFailed("The server job is missing; the synchronous request may still complete")
                }
            }
            existingPending.state = .recorded
            existingPending.submittedAt = nil
            existingPending.acceptedAt = nil
            existingPending.terminalAt = nil
            existingPending.serverJobId = nil
            existingPending.statusEndpoint = nil
            existingPending.uploadTerminalKind = nil
            existingPending.uploadTerminalStatus = nil
            existingPending.uploadTerminalReason = nil
            existingPending.uploadTerminalRecordedAt = nil
            existingPending.uploadTerminalNotifiedAt = nil
            guard FailedJobStore.shared.updatePending(existingPending) else {
                throw WhisperError.jobFailed("Could not safely transfer this job to manual retry")
            }
        }
        let pending = PendingJobRecord(
            jobId: jobId,
            audioFilePath: audioURL.path,
            candidateServer: record.server ?? config.servers.first,
            resolvedServer: record.server,
            createdAt: record.createdAt,
            submittedAt: nil,
            acceptedAt: nil,
            terminalAt: nil,
            state: .recorded,
            serverJobId: nil,
            statusEndpoint: nil,
            artifactProvenance: record.artifactProvenance ?? artifactCaptures[jobId]?.provenance)
        FailedJobStore.shared.incrementRetry(jobId: jobId)
        FileLogger.shared.debug(.app, "retry: starting transcription",
                                payload: ["jobId": jobId.uuidString,
                                          "path": record.audioFilePath,
                                          "attempt": record.retryCount + 1], session: .init(id: jobId))
        guard FailedJobStore.shared.upsertPending(pending) else {
            throw WhisperError.jobFailed("Could not save transcription recovery state")
        }
        do {
            FileLogger.shared.info(.network, "retry: preferred server from failed-job record", payload: [
                "jobId": jobId.uuidString,
                "server": record.server ?? "none",
                "preferredServerSource": "failed-job-record"
            ], session: .init(id: jobId))
            let text = try await transcribeWithAutoRetry(
                audioURL: audioURL, jobId: jobId, config: config,
                correlationId: jobId, initialServer: record.server,
                backgroundSubmitter: BackgroundTranscriptionUploader.shared,
                language: SharedConfig.keyboardLanguage().dictationLanguageField,
                recordingDurationSeconds: record.recordedDurationSeconds)

            // Add to persistent text history.
            guard var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) else {
                throw WhisperError.jobFailed("Recovery state was already finalized")
            }
            guard PendingJobRecoveryRules.mayClaimCompletion(
                alreadyFinalizing: finalizingRecoveredJobIDs.contains(jobId)),
                  finalizingRecoveredJobIDs.insert(jobId).inserted else { return text }
            defer { finalizingRecoveredJobIDs.remove(jobId) }
            if let current = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
                pending = current
                let originalTerminalAt = pending.terminalAt ?? pending.acceptedAt
                pending.state = .ready
                pending.terminalAt = originalTerminalAt ?? Date()
                guard FailedJobStore.shared.updatePending(pending) else {
                    throw WhisperError.jobFailed("Could not finalize transcription recovery state")
                }
            }
            if !TranscriptionHistory.shared.entries.contains(where: { $0.id == jobId }) {
                TranscriptionHistory.shared.add(
                    text: text,
                    recoveredViaFallback: recoveredViaFallback,
                    id: jobId,
                    timestamp: pending.terminalAt ?? pending.createdAt)
            }

            captureRecoveredArtifacts(id: jobId, audio: audioURL, text: text,
                                      delivered: (recoveredViaFallback ?? false) && canContinueSession(jobId),
                                      endedAt: pending.terminalAt ?? Date(), provenance: pending.artifactProvenance)
            guard TranscriptionHistory.shared.entries.contains(where: { $0.id == jobId }),
                  removeCompletedRecoveryState(jobId: jobId) else {
                throw WhisperError.jobFailed("Could not finalize transcription recovery state")
            }
            RecordingStore.shared.delete(jobId: jobId)

            FileLogger.shared.debug(.app, "retry succeeded, cleaning up",
                                    payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
            return text
        } catch WhisperError.cancelled {
            // Cancelled is not a failure — leave the failed-job record untouched.
            throw WhisperError.cancelled
        } catch let waitError as BackgroundUploadWaitError {
            FailedJobStore.shared.updateErrorMessage(jobId: jobId, message: waitError.localizedDescription)
            throw waitError
        } catch {
            let errorMessage = error.localizedDescription
            FailedJobStore.shared.updateErrorMessage(jobId: jobId, message: errorMessage)
            if var pending = FailedJobStore.shared.listPending().first(where: { $0.jobId == jobId }) {
                if pending.uploadTerminalKind == "accepted" {
                    if let serverJobId = pending.serverJobId, let endpoint = pending.statusEndpoint {
                        reconcileLateBackgroundAcceptance(
                            id: jobId, serverJobId: serverJobId, statusEndpoint: endpoint)
                    }
                    throw error
                }
                pending.state = .failed
                pending.terminalAt = Date()
                if FailedJobStore.shared.updatePending(pending) {
                    _ = FailedJobStore.shared.removePending(jobId: jobId)
                }
            }
            throw error
        }
    }

    // MARK: - Retry As Live Dictation

    /// Retry a failed dictation from the error screen, going through the same
    /// phase transitions as a live dictation. The user sees the transcribing UI.
    func retryAsLiveDictation(jobId: UUID) async {
        activeID = jobId
        selectedServer = nil
        fallbackNotice = nil
        currentResultUsedSavedAudioFallback = false
        if let record = FailedJobStore.shared.list().first(where: { $0.jobId == jobId }) {
            selectedServer = record.server
            returnToIdleDeadline = makeReturnToIdleDeadline(
                config: SharedConfig.load(),
                recordingDurationSeconds: record.recordedDurationSeconds
            )
        } else {
            returnToIdleDeadline = nil
        }
        phase = .transcribing

        do {
            let text = try await transcribeSavedAudio(jobId: jobId)

            // Supersede guard — same pattern as stop()
            guard activeID == jobId else { return }

            phase = .done(text)
            FileLogger.shared.debug(.app, "retryAsLiveDictation succeeded",
                                   payload: ["jobId": jobId.uuidString], session: .init(id: jobId))
        } catch is RetryAlreadyInFlight {
            // Skip — a concurrent retry for this job is already in flight.
            return
        } catch {
            guard activeID == jobId else { return }
            let message = error.localizedDescription
            phase = .error(message)
            FileLogger.shared.info(.app, "retryAsLiveDictation failed",
                                   payload: ["jobId": jobId.uuidString, "error": message], session: .init(id: jobId))
        }
    }

    func clearChunkReviews() {
        chunkReviews.removeAll()
        chunkAudioStore?.removeSessionDirectory()
        chunkAudioStore = nil
    }

    private enum ChunkReviewUpdate {
        case audioURL(URL?)
        case responseText(String)
        case sentAt(Date)
    }

    private func mergeChunkReview(id: UInt32, update: ChunkReviewUpdate) {
        if let index = chunkReviews.firstIndex(where: { $0.id == id }) {
            switch update {
            case .audioURL(let audioURL):
                chunkReviews[index].audioURL = audioURL
            case .responseText(let responseText):
                chunkReviews[index].responseText = responseText
            case .sentAt(let sentAt):
                chunkReviews[index].sentAt = sentAt
            }
            return
        }

        var audioURL: URL?
        var responseText: String?
        var sentAt: Date?
        switch update {
        case .audioURL(let value):
            audioURL = value
        case .responseText(let value):
            responseText = value
        case .sentAt(let value):
            sentAt = value
        }

        chunkReviews.append(ChunkReviewRecord(
            id: id,
            index: chunkReviews.count,
            reason: "",
            silenceMs: 0,
            speechMs: 0,
            totalMs: 0,
            sentAt: sentAt,
            offsetMsFromStart: 0,
            audioURL: audioURL,
            responseText: responseText))
        chunkReviews.sort { $0.id < $1.id }
    }

    private func upsertChunkReview(
        id: UInt32,
        reason: String,
        silenceMs: Double,
        speechMs: Double,
        totalMs: Double
    ) {
        // No session sample clock is exposed by the detector frame, so use the
        // cumulative durations of earlier records plus this chunk as an approximation
        // of this chunk's end time.
        let priorTotalMs = chunkReviews
            .filter { $0.id < id }
            .reduce(0.0) { $0 + $1.totalMs }
        let offsetMsFromStart = priorTotalMs + totalMs

        if let index = chunkReviews.firstIndex(where: { $0.id == id }) {
            let existing = chunkReviews[index]
            chunkReviews[index] = ChunkReviewRecord(
                id: existing.id,
                index: existing.index,
                reason: reason,
                silenceMs: silenceMs,
                speechMs: speechMs,
                totalMs: totalMs,
                sentAt: existing.sentAt,
                offsetMsFromStart: offsetMsFromStart,
                audioURL: existing.audioURL,
                responseText: existing.responseText)
        } else {
            chunkReviews.append(ChunkReviewRecord(
                id: id,
                index: chunkReviews.count,
                reason: reason,
                silenceMs: silenceMs,
                speechMs: speechMs,
                totalMs: totalMs,
                sentAt: nil,
                offsetMsFromStart: offsetMsFromStart,
                audioURL: nil,
                responseText: nil))
            chunkReviews.sort { $0.id < $1.id }
        }
    }

    // MARK: - Stream Chunk Queue Helpers

    private func streamOffsetMs(from timestamp: Date?) -> Any {
        guard let timestamp, let start = recordingStartTime else { return NSNull() }
        return timestamp.timeIntervalSince(start) * 1000
    }

    private func startStreamReceive(client: WhisperStreamClient, sessionID: UUID) {
        if let previousSessionID = streamReceiveTaskSessionID,
           !replacementFinalizingSessionIDs.contains(previousSessionID) {
            streamReceiveTasksBySessionID[previousSessionID]?.cancel()
            streamReceiveTasksBySessionID[previousSessionID] = nil
        }
        let capture = artifactCaptures[sessionID]
        // Continuous Stream has no VAD chunks, so it keeps no per-chunk review rows.
        let continuousSession = activeDictationMode == .unifiedStream
        let sessionTask = Task { [weak self] in
            guard let self else { throw WhisperError.networkError(URLError(.cancelled)) }
            return try await client.receiveMessages(onPartial: { [weak self] partial in
                capture?.append(.response(["type": "partial_aggregate", "text": partial]))
                FileLogger.shared.debug(.transcription, "livePartial updated",
                                        payload: ["preview": String(partial.prefix(60)), "length": partial.count], session: .init(id: sessionID))
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    guard self.activeID == sessionID else { return }
                    if self.firstPartialReceivedAt == nil {
                        let receivedAt = Date()
                        self.firstPartialReceivedAt = receivedAt
                        let deltaMs = self.recordingStartTime.map {
                            receivedAt.timeIntervalSince($0) * 1000
                        } ?? 0
                        FileLogger.shared.info(.transcription,
                                               "Stream: first partial received",
                                               payload: ["deltaMs": deltaMs,
                                                         "textLength": partial.count], session: .init(id: sessionID))
                    }
                    self.livePartial = partial
                    self.transcriptionDeliveredThisSession = true
                }
            }, onChunkResult: { [weak self] chunkId, kind, responseText in
                capture?.append(.response(["type": kind == .final ? "chunk_final" : "chunk_partial",
                                           "chunk_id": chunkId, "text": responseText]))
                await MainActor.run { [weak self] in
                    guard let self, self.activeID == sessionID else { return }
                    // Match scripts/prediction-sim/lib/chunk-result-store.mjs:11–28:
                    // finals replace partials; first results of each kind remain authoritative.
                    if self.chunkFinalTexts[chunkId] == nil
                        || (kind == .final && self.chunkFinalResultKinds[chunkId] == .partial) {
                        self.chunkFinalTexts[chunkId] = responseText
                        self.chunkFinalResultKinds[chunkId] = kind
                    }
                    if self.chunkResultsReceived.insert(chunkId).inserted {
                        let latencyMs = self.chunkSentAt[chunkId].map {
                            Date().timeIntervalSince($0) * 1000
                        }
                        let event = VADTelemetryEvent(
                            kind: .chunkReceived,
                            chunkId: chunkId,
                            latencyMs: latencyMs,
                            chars: responseText.count)
                        self.chunkSplitterTelemetryWriter?.event(event)
                        capture?.append(.vadEvent(event))
                    }
                    if !continuousSession {
                        self.mergeChunkReview(id: chunkId, update: .responseText(responseText))
                    }
                }
            }, partialMode: continuousSession ? .continuousDeltas : .chunked)
        }
        receiveTask = sessionTask
        streamReceiveTaskSessionID = sessionID
        streamReceiveTasksBySessionID[sessionID] = sessionTask
    }

    private func reconnectStreamTransport(
        client: WhisperStreamClient,
        sessionID: UUID,
        reason: String
    ) async -> Bool {
        guard activeID == sessionID, !Task.isCancelled else { return false }
        guard streamReconnectAttemptedSessionID != sessionID else { return false }
        // Stream: once audio was attempted on this socket, a fresh socket would
        // miss it. Fail the session instead of resuming mid-recording.
        if activeDictationMode == .unifiedStream,
           continuousAudioAttemptedSessionID == sessionID {
            FileLogger.shared.warn(.network, "Stream: reconnect refused after audio send attempt", payload: [
                "jobId": sessionID.uuidString,
                "reason": reason
            ], session: .init(id: sessionID))
            return false
        }
        streamReconnectAttemptedSessionID = sessionID

        let startedAt = Date()
        let reconnected = await client.reconnect()
        guard activeID == sessionID, !Task.isCancelled else { return false }

        let elapsedMs = Date().timeIntervalSince(startedAt) * 1000
        guard reconnected else {
            FileLogger.shared.warn(.network, "Stream: bounded reconnect failed", payload: [
                "jobId": sessionID.uuidString,
                "reason": reason,
                "elapsed_ms": elapsedMs
            ], session: .init(id: sessionID))
            return false
        }

        startStreamReceive(client: client, sessionID: sessionID)
        // Give the replacement receive task a chance to attach before the consumer can drain.
        await Task.yield()
        FileLogger.shared.warn(.network, "Stream: reconnected with fresh receive task", payload: [
            "jobId": sessionID.uuidString,
            "reason": reason,
            "elapsed_ms": elapsedMs
        ], session: .init(id: sessionID))
        return true
    }

    /// Retries transient send errors while recording; a dead transport gets one
    /// bounded reconnect. Runs until the stopped queue drains or recovery fails.
    private func runChunkConsumer(
        client: WhisperStreamClient,
        sessionID: UUID,
        aacSourceSampleRate: Int,
        usesTestChunkPolicy: Bool
    ) async -> StreamChunkConsumerOutcome {
        let backoff = SharedConfig.Defaults.streamChunkRetryBackoffSeconds
        // Continuous Stream sends frames, not VAD chunks, so it keeps no per-frame review rows.
        let continuousSession = activeDictationMode == .unifiedStream
        // Test wakes on enqueue, using the policy captured for this recording; other routes keep the fixed idle poll.
        let idlePollNanoseconds: UInt64 = 100_000_000
        let wakesOnEnqueue = usesTestChunkPolicy
        let consumerWake = chunkSendQueue.consumerWake
        var aacEncoder: StreamingAACChunkEncoder?
        while !Task.isCancelled {
            guard activeID == sessionID else { return .cancelled }
            do {
                _ = try await client.waitForNegotiatedAudioMode()
                guard !Task.isCancelled, activeID == sessionID else { return .cancelled }
            } catch {
                guard !Task.isCancelled, activeID == sessionID else { return .cancelled }
                let transportDead = await client.isTransportDead()
                guard !Task.isCancelled, activeID == sessionID else { return .cancelled }
                if transportDead {
                    let reconnected = await reconnectStreamTransport(
                        client: client,
                        sessionID: sessionID,
                        reason: "negotiation_transport_dead")
                    guard activeID == sessionID, !Task.isCancelled else { return .cancelled }
                    guard reconnected else { return .sendFailed }
                    continue
                }
                return .sendFailed
            }

            let entry = chunkSendQueue.dequeue()

            guard let (chunkId, samples) = entry else {
                let transportDead = await client.isTransportDead()
                guard !Task.isCancelled, activeID == sessionID else { return .cancelled }
                if transportDead {
                    let reconnected = await reconnectStreamTransport(
                        client: client,
                        sessionID: sessionID,
                        reason: "idle_queue_transport_dead")
                    guard activeID == sessionID, !Task.isCancelled else { return .cancelled }
                    guard reconnected else { return .sendFailed }
                    continue
                }

                let stillRecording = chunkSendQueue.isRecordingActive
                let queueEmpty = chunkSendQueue.isEmpty
                if !stillRecording && queueEmpty { return .drained }
                if wakesOnEnqueue {
                    // Timeout still returns here so the transport-health check above runs.
                    await consumerWake.wait(timeoutNanoseconds: idlePollNanoseconds)
                    continue
                }
                do {
                    try await Task.sleep(nanoseconds: idlePollNanoseconds)
                } catch {
                    return .cancelled
                }
                continue
            }

            // Keep this chunk in flight until sent or the session fails.
            var attempt = 0
            var transientAttempt = 0
            var sent = false
            var encodedAACPayload: Data?
            while !sent && !Task.isCancelled {
                guard activeID == sessionID else { return .cancelled }
                do {
                    let audioMode = try await client.waitForNegotiatedAudioMode()
                    guard !Task.isCancelled, activeID == sessionID else { return .cancelled }
                    continuousAudioAttemptedSessionID = sessionID
                    switch audioMode {
                    case .float32PCM:
                        try await client.sendChunk(id: chunkId, samples: samples)
                        continuousFrameProducer?.markSent()
                    case .aacM4A:
                        let encoder: StreamingAACChunkEncoder
                        if let aacEncoder {
                            encoder = aacEncoder
                        } else {
                            encoder = await StreamingAACChunkEncoder.make(
                                sourceSampleRate: aacSourceSampleRate)
                            guard !Task.isCancelled, activeID == sessionID else {
                                return .cancelled
                            }
                            aacEncoder = encoder
                        }
                        let payload: Data
                        if let encodedAACPayload {
                            payload = encodedAACPayload
                        } else {
                            payload = try await encoder.encode(samples: samples)
                            encodedAACPayload = payload
                        }
                        guard !Task.isCancelled, activeID == sessionID else {
                            return .cancelled
                        }
                        try await client.sendAACChunk(id: chunkId, payload: payload)
                    }
                    guard !Task.isCancelled, activeID == sessionID else { return .cancelled }
                    sent = true
                    chunksSentThisSession += 1
                    Task { @MainActor [weak self] in
                        guard let self, self.activeID == sessionID else { return }
                        let sentAt = Date()
                        self.chunkSentAt[chunkId] = sentAt
                        if !continuousSession {
                            self.mergeChunkReview(id: chunkId, update: .sentAt(sentAt))
                        }
                    }
                    if firstChunkSentAt == nil {
                        let sentAt = Date()
                        firstChunkSentAt = sentAt
                        let deltaMs = recordingStartTime.map {
                            sentAt.timeIntervalSince($0) * 1000
                        } ?? 0
                        FileLogger.shared.info(.network, "Stream: first chunk sent",
                                               payload: ["deltaMs": deltaMs,
                                                         "chunkId": chunkId], session: .init(id: sessionID))
                    }
                    if attempt > 0 {
                        FileLogger.shared.info(.network, "Chunk sent after retries",
                                                payload: ["chunkId": chunkId, "attempts": attempt], session: .init(id: sessionID))
                    }
                } catch {
                    guard !Task.isCancelled, activeID == sessionID else { return .cancelled }

                    let transportDead: Bool
                    if let transportError = error as? WhisperStreamTransportError {
                        switch transportError {
                        case .dead, .superseded:
                            transportDead = true
                        case .notReady:
                            transportDead = await client.isTransportDead()
                        }
                    } else {
                        transportDead = await client.isTransportDead()
                    }
                    guard !Task.isCancelled, activeID == sessionID else { return .cancelled }

                    attempt += 1
                    if transportDead {
                        FileLogger.shared.debug(.network, "Stream: chunk send found dead transport", payload: [
                            "jobId": sessionID.uuidString,
                            "chunkId": chunkId,
                            "attempt": attempt
                        ], session: .init(id: sessionID))
                        let reconnected = await reconnectStreamTransport(
                            client: client,
                            sessionID: sessionID,
                            reason: "chunk_send_transport_dead")
                        guard activeID == sessionID, !Task.isCancelled else { return .cancelled }
                        guard reconnected else { return .sendFailed }
                        continue
                    }

                    transientAttempt += 1
                    FileLogger.shared.debug(.network, "Chunk send failed, retrying",
                                            payload: ["chunkId": chunkId, "attempt": attempt,
                                                      "error": error.localizedDescription], session: .init(id: sessionID))
                    let sleepIdx = min(transientAttempt - 1, backoff.count - 1)
                    let sleepSec = backoff[sleepIdx]
                    do {
                        try await Task.sleep(nanoseconds: UInt64(sleepSec * 1_000_000_000))
                    } catch {
                        return .cancelled
                    }
                }
            }
            if Task.isCancelled { return .cancelled }
        }
        return .cancelled
    }

    /// Preserves failed stream audio, then delivers the error through the normal
    /// terminal-result path.
    private func handleStreamTerminalFailure(jobId: UUID, error: String) {
        guard let failure = preserveStreamFailure(jobId: jobId, error: error) else { return }
        finishArtifactCapture(jobId, audio: failure.wavExists ? RecordingStore.shared.streamWavURL(for: jobId) : nil,
                              outcome: .transcriptionError)
        deliverStreamTerminalFailure(error: failure.error, payload: failure.payload)
    }

    /// Uses the saved-audio retry path only after END was sent and the final-frame
    /// await failed. The record is persisted before that retry can begin.
    private func recoverFromStreamTerminalFailure(jobId: UUID, error: String) async {
        guard let failure = preserveStreamFailure(jobId: jobId, error: error) else { return }
        guard failure.classification == "terminal", failure.wavExists else {
            finishArtifactCapture(jobId, audio: failure.wavExists ? RecordingStore.shared.streamWavURL(for: jobId) : nil,
                                  outcome: .transcriptionError)
            deliverStreamTerminalFailure(error: failure.error, payload: failure.payload)
            return
        }

        fallbackNotice = "Stream ended unexpectedly. Recovering your recording…"
        FileLogger.shared.warn(.transcription, "Stream terminal error; retrying saved audio", payload: [
            "jobId": jobId.uuidString,
            "error": error
        ], session: .init(id: jobId))

        do {
            let text = try await transcribeSavedAudio(
                jobId: jobId,
                recoveredViaFallback: true)
            guard canContinueSession(jobId) else {
                if activeID == jobId {
                    fallbackNotice = nil
                }
                return
            }
            fallbackNotice = nil
            currentResultUsedSavedAudioFallback = true
            FileLogger.shared.info(.transcription, "Stream transcription recovered from saved audio", payload: [
                "jobId": jobId.uuidString
            ], session: .init(id: jobId))
            phase = .done(text)
        } catch is RetryAlreadyInFlight {
            return
        } catch WhisperError.cancelled {
            artifactCaptures.removeValue(forKey: jobId)?.discard()
            guard canContinueSession(jobId) else {
                if activeID == jobId {
                    fallbackNotice = nil
                }
                return
            }
            fallbackNotice = nil
            chunkSplitterTelemetryWriter?.recordOutcome("cancelled")
            phase = .cancelled
        } catch let fallbackError {
            guard canContinueSession(jobId) else {
                if activeID == jobId {
                    fallbackNotice = nil
                }
                return
            }
            fallbackNotice = nil
            finishArtifactCapture(jobId, audio: RecordingStore.shared.streamWavURL(for: jobId),
                                  outcome: .transcriptionError)
            FileLogger.shared.warn(.transcription, "Stream saved-audio fallback exhausted", payload: [
                "jobId": jobId.uuidString,
                "streamError": error,
                "fallbackError": fallbackError.localizedDescription
            ], session: .init(id: jobId))
            deliverStreamTerminalFailure(error: failure.error, payload: failure.payload)
        }
    }

    private func preserveStreamFailure(
        jobId: UUID,
        error: String
    ) -> (classification: String, wavExists: Bool, error: String, payload: [String: Any])? {
        guard activeID == jobId else { return nil }
        let classification = error.contains("send failed") ? "send" : "terminal"

        chunkSplitterTelemetryWriter?.recordOutcome("stream-failed")

        let wavURL = RecordingStore.shared.streamWavURL(for: jobId)
        let wavExists = wavURL.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        let wavSizeBytes: UInt64?
        let wavSizeError: String?
        if wavExists, let wavURL {
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: wavURL.path)
                wavSizeBytes = attributes[.size] as? UInt64
                wavSizeError = nil
            } catch {
                wavSizeBytes = nil
                wavSizeError = error.localizedDescription
            }
        } else {
            wavSizeBytes = nil
            wavSizeError = nil
        }
        let duration = recordingStartTime.map { Date().timeIntervalSince($0) } ?? 0
        let savedServer = streamClient == nil ? nil : selectedServer

        var recordSaved = false
        if wavExists, let url = wavURL {
            FailedJobStore.shared.append(FailedJobRecord(
                jobId: jobId,
                audioFilePath: url.path,
                errorMessage: error,
                recordedDurationSeconds: duration,
                createdAt: Date(),
                retryCount: 0,
                lastRetriedAt: nil,
                server: savedServer,
                artifactProvenance: artifactCaptures[jobId]?.provenance))
            recordSaved = FailedJobStore.shared.list().contains {
                $0.jobId == jobId && $0.audioFilePath == url.path
            }
        }

        let preservationClaim = " — recording preserved for retry"
        let reportedError: String
        if !recordSaved, error.hasSuffix(preservationClaim) {
            reportedError = String(error.dropLast(preservationClaim.count))
                + " — recording could not be preserved"
        } else {
            reportedError = error
        }

        var failurePayload: [String: Any] = [
            "jobId": jobId.uuidString,
            "server": selectedServer ?? "none",
            "classification": classification,
            "reason": String(reportedError.prefix(120)),
            "savedServer": savedServer ?? "none",
            "recordSaved": recordSaved,
            "wavPath": wavURL?.path ?? "none",
            "wavExists": wavExists
        ]
        if let wavSizeBytes {
            failurePayload["wavSizeBytes"] = wavSizeBytes
        } else {
            failurePayload["wavSizeBytes"] = NSNull()
        }
        if let wavSizeError {
            failurePayload["wavSizeError"] = String(wavSizeError.prefix(160))
        }

        return (classification, wavExists, reportedError, failurePayload)
    }

    private func deliverStreamTerminalFailure(error: String, payload: [String: Any]) {
        if case .done = phase {
            FileLogger.shared.debug(.transcription, "stream failure ignored after completed result")
            return
        }
        FileLogger.shared.error(.transcription, "Stream failure classified", payload: payload)
        phase = .error(error)
    }

    /// Supersession exit for stop(): ends ONLY the caller-local background task.
    /// Does NOT cancel streamClient/streamRecorder/receiveTask/chunkConsumerTask —
    /// a superseding start(id:) has reassigned those to the new session and tearing
    /// them down here would clobber it. (Replaces the buggy cleanupStreamSession-
    /// on-supersession calls.)
    private func endStopBackgroundTask(
        _ id: inout UIBackgroundTaskIdentifier,
        name: String,
        dictationID: UUID?
    ) {
        if id != .invalid {
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
            FileLogger.shared.info(.lifecycle, "\(name) lease end",
                                   payload: ["id": dictationID.map { String($0.uuidString.prefix(8)) } ?? "nil"],
                                   session: dictationID.map { .init(id: $0) })
        }
    }

    func cancel(expectedID: UUID) async {
        guard activeID == expectedID else {
            FileLogger.shared.info(.transcription, "cancel ignored for different dictation", payload: [
                "requested": String(expectedID.uuidString.prefix(8)),
                "active": activeID.map { String($0.uuidString.prefix(8)) } ?? "nil"
            ])
            return
        }
        // Replacement owns the session's stop and recovery outcome.
        guard !replacementFinalizingSessionIDs.contains(expectedID) else {
            FileLogger.shared.info(.transcription, "cancel ignored during replacement finalization", payload: [
                "jobId": String(expectedID.uuidString.prefix(8))
            ], session: .init(id: expectedID))
            return
        }
        let id = expectedID

        if let cancellationTask = cancellationTasks[id] {
            await cancellationTask.value
            return
        }

        let cancellationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.cancellationTasks[id] = nil }
            await self.performCancellation(for: id)
        }
        cancellationTasks[id] = cancellationTask
        await cancellationTask.value
    }

    private func performCancellation(for id: UUID) async {
        guard activeID == id else {
            FileLogger.shared.info(.transcription, "cancel ignored after dictation changed", payload: [
                "requested": String(id.uuidString.prefix(8)),
                "active": activeID.map { String($0.uuidString.prefix(8)) } ?? "nil"
            ])
            return
        }
        // Recheck after task scheduling in case replacement claimed this session.
        guard !replacementFinalizingSessionIDs.contains(id) else {
            FileLogger.shared.info(.transcription, "cancel ignored during replacement finalization", payload: [
                "jobId": String(id.uuidString.prefix(8))
            ], session: .init(id: id))
            return
        }
        guard cancellationInProgressID != id else { return }
        artifactCaptures.removeValue(forKey: id)?.discard()
        let sessionMode = activeDictationMode
        cancellationInProgressID = id
        serverSelectionTask?.cancel()
        serverSelectionTask = nil
        clearStreamRetryContext(abandonWalk: true)
        streamConnectGraceSessionID = nil
        defer {
            if cancellationInProgressID == id {
                cancellationInProgressID = nil
            }
        }

        FileLogger.shared.info(.transcription, "cancel: stream teardown", session: .init(id: id))
        chunkSplitterState = nil
        lastChunkSplitterPublishTime = nil
        lastPublishedChunkSplitterState = nil
        let sessionRecorder = streamRecorder
        // Stream: drop frames not yet queued. Nil for Chunked, so this is a no-op there.
        continuousFrameProducer?.abort()

        // Keep the localhost /state listener alive for cancelGraceSeconds so a
        // suspended keyboard can return and fetch the terminal .cancelled
        // snapshot (Darwin notifications are dropped while it is suspended).
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "DictationCancelGrace") {
            FileLogger.shared.warn(.lifecycle, "DictationCancelGrace lease expired", payload: ["id": String(id.uuidString.prefix(8))],
                                   session: .init(id: id))
            self.endStopBackgroundTask(&backgroundTaskID, name: "DictationCancelGrace", dictationID: id)
        }
        FileLogger.shared.info(.lifecycle, "DictationCancelGrace lease begin", payload: ["id": String(id.uuidString.prefix(8))],
                               session: .init(id: id))
        Task {
            try? await Task.sleep(nanoseconds: UInt64(
                SharedConfig.Defaults.cancelGraceSeconds * 1_000_000_000))
            self.endStopBackgroundTask(&backgroundTaskID, name: "DictationCancelGrace", dictationID: id)
        }

        switch phase {
        case .done, .error:
            SharedConfig.clearPendingDictationCancel(matching: id)
        default:
            earlyCancelledSessionID = id
            if phase != .cancelled {
                chunkSplitterTelemetryWriter?.recordOutcome("aborted")
                FileLogger.shared.info(.transcription, "cancel: publishing cancelled snapshot to keyboard", session: .init(id: id))
                phase = .cancelled
            }
        }

        chunkConsumerTask?.cancel()
        chunkConsumerTask = nil
        receiveTask?.cancel()
        receiveTask = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        streamConnectTask?.cancel()
        streamConnectTask = nil
        chunkSendQueue.clearAll()
        await sessionRecorder?.stop(recoverDiskRemainder: false, sessionID: id)
        guard activeID == id else { return }
        chunkSplitterState = nil
        lastChunkSplitterPublishTime = nil
        lastPublishedChunkSplitterState = nil
        // Disconnects without END: cancel never sends audio end or waits for a final.
        await streamClient?.disconnect()
        guard activeID == id else { return }
        streamClient = nil
        streamRecorder = nil
        continuousFrameProducer = nil

        FileLogger.shared.info(.transcription, "cancel: batch teardown", session: .init(id: id))
        UIApplication.shared.isIdleTimerDisabled = false
        await recorder?.cleanup()
        guard activeID == id else { return }
        recorder = nil

        selectedServer = nil

        guard activeID == id else { return }
        if let currentId = activeID {
            let expectedWavPath = RecordingStore.shared.streamWavURL(for: currentId)?.path
            let hasRecoveryReference = expectedWavPath.map { wavPath in
                FailedJobStore.shared.list().contains {
                    $0.jobId == currentId && $0.audioFilePath == wavPath
                } || FailedJobStore.shared.listPending().contains {
                    $0.jobId == currentId && $0.audioFilePath == wavPath
                }
            } ?? false
            if !hasRecoveryReference {
                RecordingStore.shared.deleteStreamWav(for: currentId)
            }
        }
        chunkSentAt.removeAll()
        clearChunkReviews()
        if case .done = phase {
            FileLogger.shared.info(.transcription, "cancel: preserving .done from racing task, skipping cancelled publish", session: .init(id: id))
            SharedConfig.clearPendingDictationCancel(matching: id)
        } else if case .error = phase {
            FileLogger.shared.info(.transcription, "cancel: preserving .error from racing task, skipping cancelled publish", session: .init(id: id))
            SharedConfig.clearPendingDictationCancel(matching: id)
        } else if phase != .cancelled {
            phase = .cancelled
        }
        chunkSplitterTelemetryWriter = nil
        activeID = nil
        activeDictationMode = nil
        // Retain the terminal .cancelled payload in the localhost /state holder
        // for terminalStateRetentionSeconds so a suspended/reappearing keyboard
        // can still fetch it; id-matching on the keyboard side makes a stale
        // payload harmless to a later session.
        let holder = lastPayloadHolder
        let clearedId = id
        Task.detached(priority: .utility) {
            try? await Task.sleep(nanoseconds: UInt64(
                SharedConfig.Defaults.terminalStateRetentionSeconds * 1_000_000_000))
            if holder.get()?.id == clearedId {
                holder.set(nil)
            }
        }
    }

    deinit {
        if let backgroundUploadObserver {
            NotificationCenter.default.removeObserver(backgroundUploadObserver)
        }
        healthCheckTimer?.invalidate()
        serverProbeRefreshTimer?.invalidate()
        serverProbeRefreshTask?.cancel()
    }
}
