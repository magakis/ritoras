import Foundation
import SwiftUI

struct DebugLogQueryScope {
    let sessionID: UUID?

    func recent(limit: Int, beforeId: Int64? = nil, levels: Set<LogLevel>?,
                components: Set<LogComponent>?, sinceNs: Int64?, untilNs: Int64?,
                afterId: Int64? = nil, search: String?, ascending: Bool = false,
                cancellation: LogQueryHandle) -> Result<[LogLine], Error> {
        Result {
            if let sessionID {
                return try LogStore.shared.recent(
                    sessionID: sessionID, limit: limit, beforeId: beforeId, levels: levels,
                    components: components, sinceNs: sinceNs, untilNs: untilNs, afterId: afterId,
                    search: search, ascending: ascending, cancellation: cancellation)
            }
            return LogStore.shared.recent(
                limit: limit, beforeId: beforeId, levels: levels, components: components,
                sinceNs: sinceNs, untilNs: untilNs, afterId: afterId, search: search,
                ascending: ascending, cancellation: cancellation)
        }
    }

    func count(levels: Set<LogLevel>?, components: Set<LogComponent>?,
               sinceNs: Int64?, untilNs: Int64?, search: String?,
               cancellation: LogQueryHandle) -> Result<Int, Error> {
        Result {
            if let sessionID {
                return try LogStore.shared.count(
                    sessionID: sessionID, levels: levels, components: components, sinceNs: sinceNs,
                    untilNs: untilNs, search: search, cancellation: cancellation)
            }
            return LogStore.shared.count(
                levels: levels, components: components, sinceNs: sinceNs, untilNs: untilNs,
                search: search, cancellation: cancellation)
        }
    }
}

func debugLogSessionError(_ error: Error) -> String {
    if let storeError = error as? LogStoreError, case .sessionsUnavailable = storeError {
        return "Session diagnostics are unavailable. All logs is still available."
    }
    return "Could not load session logs. Try again."
}

extension LogStore.Session {
    var started: Date { Date(timeIntervalSince1970: Double(startedNs) / 1e9) }

    var completeIntervalNs: ClosedRange<Int64>? {
        guard let endedNs, endedNs >= startedNs else { return nil }
        return startedNs...endedNs
    }

    var displayTitle: String {
        let name = kind == .dictation ? "Dictation" : "Keyboard appearance"
        return "\(name) · \(started.formatted(date: .abbreviated, time: .standard))"
    }

    var displayOutcome: String {
        guard endedNs != nil else { return "No end recorded" }
        return outcome.map { $0.replacingOccurrences(of: "_", with: " ").capitalized } ?? "Ended"
    }
}

struct DebugLogSessionPicker: View {
    let selectedID: UUID?
    let select: (LogStore.Session?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var dictations: [LogStore.Session] = []
    @State private var appearances: [LogStore.Session] = []
    @State private var isLoading = true
    @State private var loadError: String?

    var body: some View {
        NavigationStack {
            List {
                Button { choose(nil) } label: { choiceLabel("All logs", session: nil) }
                    .accessibilityValue(selectedID == nil ? "Selected" : "")
                if isLoading {
                    ProgressView("Loading sessions")
                } else if let loadError {
                    Text(loadError)
                } else {
                    if let last = dictations.first {
                        Button { choose(last) } label: {
                            choiceLabel("Last dictation", session: last, subtitle: last.displayTitle)
                        }
                        .accessibilityValue(selectedID == last.id ? "Selected" : "")
                    }
                    sessionSection("Dictations", sessions: dictations)
                    sessionSection("Keyboard appearances", sessions: appearances)
                }
            }
            .navigationTitle("Log sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task { await loadSessions() }
    }

    private func sessionSection(_ title: String, sessions: [LogStore.Session]) -> some View {
        Section(title) {
            if sessions.isEmpty {
                Text("No recorded starts").foregroundColor(.secondary)
            }
            ForEach(sessions) { session in
                Button { choose(session) } label: {
                    choiceLabel(session.displayTitle, session: session, subtitle: session.displayOutcome)
                }
                .accessibilityValue(selectedID == session.id ? "Selected" : "")
            }
        }
    }

    private func choiceLabel(_ title: String, session: LogStore.Session?,
                             subtitle: String? = nil) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title)
                if let subtitle {
                    Text(subtitle).font(.caption).foregroundColor(.secondary)
                }
            }
            Spacer()
            if selectedID == session?.id {
                Image(systemName: "checkmark").accessibilityHidden(true)
            }
        }
    }

    private func choose(_ session: LogStore.Session?) {
        select(session)
        dismiss()
    }

    private func loadSessions() async {
        let handle = makeDebugLogQueryHandle()
        do {
            let result = try await withTaskCancellationHandler {
                try await Task.detached(priority: .userInitiated) {
                    defer { handle.finish() }
                    return try (LogStore.shared.sessions(kind: .dictation, cancellation: handle),
                                LogStore.shared.sessions(kind: .keyboardAppearance, cancellation: handle))
                }.value
            } onCancel: {
                handle.cancel()
            }
            guard !Task.isCancelled else { return }
            dictations = result.0
            appearances = result.1
        } catch {
            guard !Task.isCancelled else { return }
            loadError = debugLogSessionError(error)
        }
        isLoading = false
    }
}

struct DebugLogSessionShare: View {
    let session: LogStore.Session
    let viewModel: DictationViewModel

    @Environment(\.dismiss) private var dismiss
    @State private var options = SessionBundle.Options()
    @State private var exportHandle: LogQueryHandle?
    @State private var archive: SessionBundle.Archive?
    @State private var isActivityPresented = false
    @State private var errorMessage: String?
    @AccessibilityFocusState private var isStatusFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Session") {
                    Text(session.displayTitle)
                    Text(session.displayOutcome)
                    Text("The bundle includes all retained logs for this UUID, not just the logs on screen.")
                    Text(SessionBundle.coverageNotice)
                }
                Section("Sensitive contents") {
                    Toggle("Scrub logs", isOn: $options.scrubLogs)
                    Text("Scrubbing removes known patterns but may miss private information. Review before sharing.")
                    if session.kind == .dictation {
                        Toggle("Include retained audio", isOn: $options.audio)
                        Text("Audio may contain your voice, other people, and background sounds.")
                    }
                    Toggle("Include raw trace and telemetry", isOn: $options.rawArtifacts)
                    Text("Raw artifacts may contain typing activity, dictation details, or private metadata.")
                    if session.completeIntervalNs != nil {
                        Toggle("Include overlapping MetricKit reports", isOn: $options.metricKit)
                        Text("\(SessionBundle.overlapLabel). Raw reports may contain device and crash details.")
                    }
                }
                .disabled(exportHandle != nil)
                Section {
                    if exportHandle != nil {
                        ProgressView("Preparing session bundle")
                            .accessibilityFocused($isStatusFocused)
                            .onAppear { isStatusFocused = true }
                    } else {
                        Button("Prepare bundle to share", action: prepareBundle)
                        if let errorMessage {
                            Text(errorMessage)
                                .foregroundColor(.secondary)
                                .accessibilityFocused($isStatusFocused)
                                .onAppear { isStatusFocused = true }
                        }
                    }
                }
            }
            .navigationTitle("Share session bundle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .sheet(isPresented: $isActivityPresented, onDismiss: finishSharing) {
            if let archive {
                ActivityShareSheet(items: [archive.url])
            }
        }
        .onDisappear {
            exportHandle?.cancel()
            exportHandle = nil
            if !isActivityPresented {
                discardArchive()
            }
        }
    }

    private func finishSharing() {
        discardArchive()
        dismiss()
    }

    private func discardArchive() {
        if let archive {
            SessionBundle.discard(archive)
        }
        archive = nil
    }

    private func prepareBundle() {
        guard exportHandle == nil, archive == nil else { return }
        let handle = makeDebugLogQueryHandle()
        let request = options
        let selected = session
        exportHandle = handle
        errorMessage = nil
        Task { @MainActor in
            let needsAttachments = selected.kind == .dictation && (request.audio || request.rawArtifacts)
            let attachments = needsAttachments ? await viewModel.diagnosticsAttachments(for: selected.id) : []
            guard exportHandle === handle, !handle.isCancelled else {
                handle.finish()
                return
            }
            do {
                let prepared = try await Task.detached(priority: .userInitiated) {
                    defer { handle.finish() }
                    return try SessionBundle.build(session: selected, options: request,
                                                   attachments: attachments, cancellation: handle)
                }.value
                guard exportHandle === handle, !handle.isCancelled else {
                    SessionBundle.discard(prepared)
                    return
                }
                archive = prepared
                exportHandle = nil
                isActivityPresented = true
            } catch {
                guard exportHandle === handle else { return }
                exportHandle = nil
                errorMessage = "Could not prepare the session bundle. Try again."
            }
        }
    }
}

enum SessionBundle {
    static let coverageNotice = "This is a snapshot of retained data. Keyboard transport is best effort; "
        + "logs and traces may not have reached the app or may have rotated out."
    static let overlapLabel = "Report time overlap only — unconfirmed"
    private static let workspacePrefix = "ritoras-session-bundle-"
    private static let runID = UUID().uuidString

    struct Options: Sendable, Encodable {
        var scrubLogs = true
        var audio = false
        var rawArtifacts = false
        var metricKit = false
    }

    struct Archive: Sendable {
        let url: URL
    }

    private struct Part: Encodable {
        enum Status: String, Encodable { case included, unavailable, omitted, failed }

        let name: String
        let status: Status
        let file: String?
        let detail: String

        init(_ name: String, _ status: Status, _ detail: String, file: String? = nil) {
            self.name = name
            self.status = status
            self.detail = detail
            self.file = file
        }
    }

    private struct Manifest: Encodable {
        let version = 1
        let sessionID: UUID
        let kind: String
        let startedNs: Int64
        let endedNs: Int64?
        let outcome: String?
        let coverage: String
        let options: Options
        let parts: [Part]
    }

    private struct OverlappingReport: Encodable {
        let timestampMs: Int64
        let kind: String
        let summary: String
        let rawJSON: String
    }

    static func cleanupStaleExports() {
        let files = FileManager.default
        do {
            let urls = try files.contentsOfDirectory(at: files.temporaryDirectory,
                                                     includingPropertiesForKeys: nil)
            for url in urls where url.lastPathComponent.hasPrefix(workspacePrefix)
                && !url.lastPathComponent.hasPrefix(workspacePrefix + runID + "-") {
                removeTemporaryItem(url)
            }
        } catch {
            FileLogger.shared.warn(.app, "Could not enumerate stale session bundle exports")
        }
    }

    static func discard(_ archive: Archive) {
        DispatchQueue.global(qos: .utility).async {
            removeTemporaryItem(archive.url.deletingLastPathComponent())
        }
    }

    private static func removeTemporaryItem(_ url: URL) {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            FileLogger.shared.warn(.app, "Could not remove temporary session bundle files")
        }
    }

    static func build(session: LogStore.Session, options: Options,
                      attachments: [DictationDiagnosticsAttachment],
                      cancellation: LogQueryHandle) throws -> Archive {
        let files = FileManager.default
        let workspace = files.temporaryDirectory.appendingPathComponent(
            "\(workspacePrefix)\(runID)-\(UUID().uuidString)", isDirectory: true)
        let staging = workspace.appendingPathComponent("staging", isDirectory: true)
        let contents = staging.appendingPathComponent("Session diagnostics", isDirectory: true)
        let archive = Archive(url: workspace.appendingPathComponent("Ritoras session diagnostics.zip"))
        var keepArchive = false
        defer { if !keepArchive { removeTemporaryItem(workspace) } }
        try checkCancellation(cancellation)
        try files.createDirectory(at: contents, withIntermediateDirectories: true,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])

        var parts = [try stageLogs(sessionID: session.id, scrub: options.scrubLogs,
                                   staging: staging, contents: contents, cancellation: cancellation)]
        try checkCancellation(cancellation)
        parts.append(stageTrace(session: session, include: options.rawArtifacts, contents: contents))
        try checkCancellation(cancellation)
        if session.kind == .dictation {
            parts.append(stageAttachment(.audio, include: options.audio,
                                         attachments: attachments, staging: staging, contents: contents))
            try checkCancellation(cancellation)
            parts.append(stageAttachment(.vadTelemetry, include: options.rawArtifacts,
                                         attachments: attachments, staging: staging, contents: contents))
        }
        try checkCancellation(cancellation)
        if let interval = session.completeIntervalNs {
            parts.append(stageMetricKit(interval: interval, include: options.metricKit, contents: contents))
        }
        let manifest = Manifest(sessionID: session.id, kind: session.kind.rawValue,
                                startedNs: session.startedNs, endedNs: session.endedNs,
                                outcome: session.outcome ?? (session.endedNs == nil ? "No end recorded" : nil),
                                coverage: coverageNotice, options: options, parts: parts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: contents.appendingPathComponent("manifest.json"), options: .atomic)

        try checkCancellation(cancellation)
        try DiagnosticsZip.write(directory: contents, to: archive.url)
        try checkCancellation(cancellation)
        // Do not keep unscrubbed staging data while the share sheet is open.
        try files.removeItem(at: staging)
        keepArchive = true
        return archive
    }

    private static func checkCancellation(_ handle: LogQueryHandle) throws {
        if handle.isCancelled { throw LogStoreError.cancelled }
    }

    private static func stageLogs(sessionID: UUID, scrub: Bool, staging: URL, contents: URL,
                                  cancellation: LogQueryHandle) throws -> Part {
        let file = scrub ? "logs-scrubbed.txt" : "logs-raw.ndjson"
        // Keep partial files outside the directory that will be zipped.
        let destination = staging.appendingPathComponent(file)
        let snapshot = scrub ? staging.appendingPathComponent("raw.ndjson") : destination
        do {
            let count = try LogStore.shared.exportSession(sessionID: sessionID, to: snapshot,
                                                          cancellation: cancellation)
            guard count > 0 else {
                try FileManager.default.removeItem(at: snapshot)
                return Part("Logs", .unavailable, "No retained rows for this UUID.")
            }
            if scrub {
                try writeScrubbedLogs(from: snapshot, to: destination, cancellation: cancellation)
            }
            try FileManager.default.moveItem(at: destination, to: contents.appendingPathComponent(file))
            let detail = scrub ? "Scrubbed retained rows: \(count)." : "Unscrubbed retained rows: \(count)."
            return Part("Logs", .included, detail, file: file)
        } catch LogStoreError.sessionsUnavailable {
            return Part("Logs", .unavailable, "Session log storage is unavailable.")
        } catch {
            try checkCancellation(cancellation)
            removeTemporaryItem(destination)
            return Part("Logs", .failed, "Could not export or scrub the retained session rows.")
        }
    }

    private static func writeScrubbedLogs(from source: URL, to destination: URL,
                                          cancellation: LogQueryHandle) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: destination)
        var didClose = false
        defer { if !didClose { try? output.close() } }
        var pending = Data()
        while let block = try input.read(upToCount: 64 * 1024), !block.isEmpty {
            try checkCancellation(cancellation)
            pending.append(block)
            var start = pending.startIndex
            for end in pending.indices where pending[end] == 0x0A {
                guard let line = String(bytes: pending[start..<end], encoding: .utf8) else {
                    throw CocoaError(.fileReadInapplicableStringEncoding)
                }
                try output.write(contentsOf: Data((LogScrubber.scrub(line) + "\n").utf8))
                start = end + 1
            }
            pending = Data(pending[start...])
        }
        guard pending.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        try output.close()
        didClose = true
    }

    private static func stageTrace(session: LogStore.Session, include: Bool, contents: URL) -> Part {
        let name = "Keystroke trace"
        guard include else { return Part(name, .omitted, "Raw artifacts were not selected.") }
        let file = "trace.ndjson"
        do {
            let scope: KeystrokeTraceSession = session.kind == .dictation
                ? .dictation(session.id) : .keyboardAppearance(session.id)
            let data = try KeystrokeTraceFileStore.exportTrace(for: scope)
            guard !data.isEmpty else { return Part(name, .unavailable, "No retained exact trace rows.") }
            try data.write(to: contents.appendingPathComponent(file), options: .atomic)
            return Part(name, .included, "Raw exact trace records only.", file: file)
        } catch {
            return Part(name, .failed, "Could not read, validate, or write the retained trace.")
        }
    }

    private static func stageAttachment(_ kind: DictationDiagnosticsAttachment.Kind, include: Bool,
                                        attachments: [DictationDiagnosticsAttachment],
                                        staging: URL, contents: URL) -> Part {
        let name = kind == .audio ? "Audio" : "VAD telemetry"
        guard include else { return Part(name, .omitted, "This attachment was not selected.") }
        guard let attachment = attachments.first(where: { $0.kind == kind }) else {
            return Part(name, .unavailable, "No attachment was found for this UUID.")
        }
        guard attachment.availability == .present else {
            return Part(name, .unavailable, "Attachment status: \(attachment.availability.rawValue).")
        }
        guard let source = attachment.url else {
            return Part(name, .failed, "The retained attachment did not provide a file.")
        }
        let files = FileManager.default
        guard files.fileExists(atPath: source.path) else {
            return Part(name, .unavailable, "The retained file disappeared before export.")
        }
        let stem = kind == .audio ? "audio" : "vad-telemetry"
        let file = "\(stem).\(source.pathExtension)"
        let destination = staging.appendingPathComponent(file)
        do {
            try files.copyItem(at: source, to: destination)
            try files.moveItem(at: destination, to: contents.appendingPathComponent(file))
            return Part(name, .included, "Retained attachment linked to this UUID.", file: file)
        } catch {
            removeTemporaryItem(destination)
            if !files.fileExists(atPath: source.path) {
                return Part(name, .unavailable, "The retained file disappeared during export.")
            }
            return Part(name, .failed, "Could not copy the retained attachment.")
        }
    }

    private static func stageMetricKit(interval: ClosedRange<Int64>, include: Bool, contents: URL) -> Part {
        let name = "MetricKit — \(overlapLabel)"
        guard include else { return Part(name, .omitted, "MetricKit reports were not selected.") }
        let file = "metrickit-time-overlap-unconfirmed.json"
        do {
            let reports = try MetricKitSubscriber.reports(overlappingNs: interval)
            guard !reports.isEmpty else { return Part(name, .unavailable, "No stored report timestamps overlap.") }
            let rows = reports.map {
                OverlappingReport(timestampMs: $0.timestampMs, kind: $0.report.kind,
                                  summary: $0.report.summary, rawJSON: $0.report.rawJSON)
            }
            let encoder = JSONEncoder()
            try encoder.encode(rows).write(to: contents.appendingPathComponent(file), options: .atomic)
            return Part(name, .included, "\(overlapLabel). Not exact session evidence.", file: file)
        } catch {
            return Part(name, .failed, "Could not read, validate, or write stored reports.")
        }
    }
}

enum DiagnosticsZip {
    static func write(directory: URL, to destination: URL) throws {
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: .forUploading,
                                       error: &coordinationError) { zippedURL in
            do {
                try FileManager.default.copyItem(at: zippedURL, to: destination)
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordinationError { throw coordinationError }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
