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
        return "Session logs are unavailable. All logs is still available."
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

private typealias ArtifactStore = DictationDiagnosticsAudioStore

private extension ArtifactStore.LatestMetadata {
    var sessionHeader: LogStore.Session {
        let start = Int64(startedAt.timeIntervalSince1970 * 1e9)
        let end = Int64(endedAt.timeIntervalSince1970 * 1e9)
        return LogStore.Session(id: id, kind: .dictation, startedNs: start, endedNs: end,
                                outcome: outcome == .transcribed ? "completed" : "transcription_error",
                                latestActivityNs: end)
    }
}

struct DebugLogSessionPicker: View {
    let selectedID: UUID?
    let scrubPII: Bool
    let select: (LogStore.Session?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var dictations: [LogStore.Session] = []
    @State private var appearances: [LogStore.Session] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var latest: SessionBundle.Target?
    @State private var exportHandle: LogQueryHandle?
    @State private var archive: SessionBundle.Archive?
    @State private var isActivityPresented = false
    @State private var exportError: SessionBundle.ExportFailure?

    var body: some View {
        NavigationStack {
            List {
                Button { choose(nil) } label: { choiceLabel("All logs", session: nil) }
                    .accessibilityValue(selectedID == nil ? "Selected" : "")
                if isLoading {
                    ProgressView("Loading sessions")
                } else {
                    if let loadError { Text(loadError) }
                    if exportHandle != nil {
                        HStack {
                            ProgressView("Preparing dictation ZIP")
                            Spacer()
                            Button("Cancel export", action: cancelExport).buttonStyle(.borderless)
                        }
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
        .sheet(isPresented: $isActivityPresented, onDismiss: discardArchive) {
            if let archive { ActivityShareSheet(items: [archive.url]) }
        }
        .alert("Dictation Export Failed", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } }
        ), presenting: exportError) { failure in
            if failure == .snapshotChanged {
                Button("Refresh Dictations") { Task { await loadSessions() } }
            } else {
                Button("Retry") { if let latest { prepareBundle(latest) } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { failure in
            Text(failure.message)
        }
        .onDisappear {
            cancelExport()
            if !isActivityPresented { discardArchive() }
        }
    }

    private func sessionSection(_ title: String, sessions: [LogStore.Session]) -> some View {
        Section(title) {
            if sessions.isEmpty {
                Text("No recorded starts").foregroundColor(.secondary)
            }
            ForEach(sessions) { session in
                HStack {
                    let target = latest.flatMap { $0.session.id == session.id ? $0 : nil }
                    Button { choose(session) } label: {
                        choiceLabel(session.displayTitle, session: session,
                                    subtitle: target == nil ? session.displayOutcome
                                        : "\(session.displayOutcome) · Last dictation")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityValue(selectedID == session.id ? "Selected" : "")
                    if let target {
                        Button { prepareBundle(target) } label: {
                            Image(systemName: "archivebox")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Export everything for last dictation")
                        .accessibilityHint("Includes available audio and diagnostic data. Text scrubbing is best-effort and does not anonymize the recording.")
                        .disabled(exportHandle != nil || archive != nil)
                    }
                }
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
        cancelExport()
        select(session)
        dismiss()
    }

    private func loadSessions() async {
        isLoading = true
        loadError = nil
        latest = nil
        let metadata: ArtifactStore.LatestMetadata?
        do {
            metadata = try await ArtifactStore.shared.latestMetadata()
        } catch {
            metadata = nil
            loadError = "Could not read the last dictation. Reopen this picker to retry."
        }
        guard !Task.isCancelled else { return }
        let handle = makeDebugLogQueryHandle()
        dictations = []
        appearances = []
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
        if let metadata {
            let header = metadata.sessionHeader
            dictations.removeAll { $0.id == header.id }
            let index = dictations.firstIndex { $0.startedNs < header.startedNs } ?? dictations.endIndex
            dictations.insert(header, at: index)
            latest = SessionBundle.Target(session: header, generation: metadata.generation)
        } else if loadError == nil, let legacy = dictations
            .filter({ $0.outcome == "completed" && $0.completeIntervalNs != nil })
            .max(by: { ($0.startedNs, $0.id.uuidString) < ($1.startedNs, $1.id.uuidString) }) {
            latest = SessionBundle.Target(session: legacy, generation: nil)
        }
        isLoading = false
    }

    private func cancelExport() {
        exportHandle?.cancel()
        exportHandle = nil
    }

    private func discardArchive() {
        if let archive {
            SessionBundle.discard(archive)
        }
        archive = nil
    }

    private func prepareBundle(_ target: SessionBundle.Target) {
        guard exportHandle == nil, archive == nil else { return }
        let handle = makeDebugLogQueryHandle()
        let scrub = scrubPII
        exportHandle = handle
        exportError = nil
        Task { @MainActor in
            do {
                let prepared = try await Task.detached(priority: .utility) {
                    defer { handle.finish() }
                    return try await SessionBundle.build(target: target, scrub: scrub, cancellation: handle)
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
                exportError = error as? SessionBundle.ExportFailure ?? .preparationFailed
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

    struct Target {
        let session: LogStore.Session
        let generation: UUID?
    }

    enum ExportFailure: Error {
        case snapshotChanged
        case preparationFailed

        var message: String {
            switch self {
            case .snapshotChanged: return "The last dictation changed. Refresh and choose the export action again."
            case .preparationFailed: return "Could not prepare the dictation ZIP. Try again."
            }
        }
    }

    struct Archive: Sendable {
        let url: URL
    }

    private struct Part: Encodable {
        enum Status: String, Encodable { case included, unavailable, failed }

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
        let version = 2
        let sessionID: UUID
        let mode: String?
        let startedNs: Int64
        let endedNs: Int64?
        let outcome: String?
        let coverage: String
        let scrubPII: Bool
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

    static func build(target: Target, scrub: Bool, cancellation: LogQueryHandle) async throws -> Archive {
        let session = target.session
        let files = FileManager.default
        let workspace = files.temporaryDirectory.appendingPathComponent(
            "\(workspacePrefix)\(runID)-\(UUID().uuidString)", isDirectory: true)
        let staging = workspace.appendingPathComponent("staging", isDirectory: true)
        let contents = staging.appendingPathComponent("Dictation diagnostics", isDirectory: true)
        let archive = Archive(url: workspace.appendingPathComponent("Ritoras dictation diagnostics.zip"))
        var keepArchive = false
        defer { if !keepArchive { removeTemporaryItem(workspace) } }
        try checkCancellation(cancellation)
        try files.createDirectory(at: workspace, withIntermediateDirectories: false,
                                  attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        try files.createDirectory(at: contents, withIntermediateDirectories: true)

        let artifacts = try await stageArtifacts(target: target, scrub: scrub, staging: staging,
                                                 contents: contents, cancellation: cancellation)
        var parts = artifacts.parts
        parts.append(try stageLogs(sessionID: session.id, scrub: scrub,
                                   staging: staging, contents: contents, cancellation: cancellation))
        try checkCancellation(cancellation)
        parts.append(stageTrace(id: session.id, scrub: scrub, contents: contents, cancellation: cancellation))
        try checkCancellation(cancellation)
        parts.append(stageMetricKit(interval: session.completeIntervalNs, scrub: scrub, contents: contents))
        let manifest = Manifest(sessionID: session.id, mode: artifacts.mode?.rawValue,
                                startedNs: session.startedNs, endedNs: session.endedNs,
                                outcome: session.outcome ?? (session.endedNs == nil ? "No end recorded" : nil),
                                coverage: coverageNotice, scrubPII: scrub, parts: parts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: contents.appendingPathComponent("manifest.json"), options: .atomic)

        try checkCancellation(cancellation)
        try DiagnosticsZip.write(directory: contents, to: archive.url, cancellation: cancellation)
        try checkCancellation(cancellation)
        // Do not keep unscrubbed staging data while the share sheet is open.
        try files.removeItem(at: staging)
        keepArchive = true
        return archive
    }

    fileprivate static func checkCancellation(_ handle: LogQueryHandle?) throws {
        if handle?.isCancelled == true { throw LogStoreError.cancelled }
    }

    private static func stageLogs(sessionID: UUID, scrub: Bool, staging: URL, contents: URL,
                                  cancellation: LogQueryHandle) throws -> Part {
        let file = scrub ? "logs-scrubbed.txt" : "logs-raw.ndjson"
        // Keep partial files outside the directory that will be zipped.
        let destination = staging.appendingPathComponent(file)
        let snapshot = scrub ? staging.appendingPathComponent("raw.ndjson") : destination
        let count = try LogStore.shared.exportSession(sessionID: sessionID, to: snapshot,
                                                      cancellation: cancellation)
        guard count > 0 else {
            try FileManager.default.removeItem(at: snapshot)
            return Part("Logs", .unavailable, "No retained rows for this UUID.")
        }
        if scrub {
            try writeScrubbedLines(from: snapshot, to: destination, structured: false, cancellation: cancellation)
            try FileManager.default.removeItem(at: snapshot)
        }
        try FileManager.default.moveItem(at: destination, to: contents.appendingPathComponent(file))
        return Part("Logs", .included, "Retained rows: \(count).", file: file)
    }

    private static func writeScrubbedLines(from source: URL, to destination: URL, structured: Bool,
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
                try checkCancellation(cancellation)
                try writeScrubbedLine(Data(pending[start..<end]), to: output, structured: structured)
                start = end + 1
            }
            pending = Data(pending[start...])
        }
        if !pending.isEmpty {
            try writeScrubbedLine(pending, to: output, structured: structured)
        }
        try output.close()
        didClose = true
    }

    private static func writeScrubbedLine(_ data: Data, to output: FileHandle, structured: Bool) throws {
        let scrubbed: Data
        if structured {
            scrubbed = try scrubJSON(data)
        } else {
            guard let text = String(data: data, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding)
            }
            scrubbed = Data(LogScrubber.scrub(text).utf8)
        }
        try output.write(contentsOf: scrubbed)
        try output.write(contentsOf: Data([0x0A]))
    }

    private static func scrubJSON(_ data: Data) throws -> Data {
        let value = try JSONSerialization.jsonObject(with: data)
        return try JSONSerialization.data(withJSONObject: scrubJSONValue(value), options: [.sortedKeys])
    }

    private static func scrubJSONValue(_ value: Any) -> Any {
        switch value {
        case let text as String: return LogScrubber.scrub(text)
        case let object as [String: Any]: return object.mapValues(scrubJSONValue)
        case let array as [Any]: return array.map(scrubJSONValue)
        default: return value
        }
    }

    private static func stageTrace(id: UUID, scrub: Bool, contents: URL, cancellation: LogQueryHandle) -> Part {
        let name = "Keystroke trace"
        let file = "trace.ndjson"
        do {
            let data = try KeystrokeTraceFileStore.exportTrace(for: .dictation(id))
            guard !data.isEmpty else { return Part(name, .unavailable, "No retained exact trace rows.") }
            var output = data
            if scrub {
                output = Data()
                for row in data.split(separator: 0x0A) {
                    try checkCancellation(cancellation)
                    output.append(try scrubJSON(Data(row)))
                    output.append(0x0A)
                }
            }
            try output.write(to: contents.appendingPathComponent(file), options: .atomic)
            return Part(name, .included, "Exact dictation trace records only.", file: file)
        } catch {
            return Part(name, .failed, "Could not read, validate, or write the retained trace.")
        }
    }

    private static func stageArtifacts(
        target: Target, scrub: Bool, staging: URL, contents: URL, cancellation: LogQueryHandle
    ) async throws -> (mode: ArtifactStore.Mode?, parts: [Part]) {
        let store = ArtifactStore.shared
        let textParts: [ArtifactStore.Part] = [.responseEvents, .serverFinal, .recoveredServerFinal,
                                                .deliveredFinal, .vadTelemetry]
        guard let generation = target.generation else {
            guard try await store.latestMetadata() == nil else { throw ExportFailure.snapshotChanged }
            return (nil, (["Full audio", "Local chunks"] + textParts.map(\.filename)).map {
                Part($0, .unavailable, "No committed artifacts for this legacy dictation.")
            })
        }
        guard let lease = try await store.acquireExportLease(for: target.session.id, generation: generation) else {
            throw ExportFailure.snapshotChanged
        }
        return try withExtendedLifetime(lease) {
            let metadata = lease.metadata
            var parts: [Part] = []
            let audio: ArtifactStore.Part = metadata.mode == .batch ? .batchAudio : .streamAudio
            let expected = [audio] + textParts
            let stored = metadata.parts.map(\.part)
            for part in stored + expected.filter({ !stored.contains($0) }) {
                try checkCancellation(cancellation)
                let file = part.filename
                let availability = metadata.parts.first { $0.part == part }?.availability
                guard availability == .present else {
                    let reason = availability.map { "Capture status: \($0.rawValue)." } ?? "Not captured."
                    parts.append(Part(file, .unavailable, reason))
                    continue
                }
                guard let source = lease.url(for: part) else {
                    parts.append(Part(file, .failed, "Committed file reference missing."))
                    continue
                }
                let destination = staging.appendingPathComponent(file)
                do {
                    switch part {
                    case .responseEvents, .vadTelemetry:
                        if scrub {
                            try writeScrubbedLines(from: source, to: destination, structured: true,
                                                   cancellation: cancellation)
                        } else {
                            try copyFile(from: source, to: destination, cancellation: cancellation)
                        }
                    case .serverFinal, .recoveredServerFinal, .deliveredFinal:
                        if scrub {
                            let text = try String(contentsOf: source, encoding: .utf8)
                            try Data(LogScrubber.scrub(text).utf8).write(to: destination, options: .atomic)
                        } else {
                            try copyFile(from: source, to: destination, cancellation: cancellation)
                        }
                    default:
                        try copyFile(from: source, to: destination, cancellation: cancellation)
                    }
                    try FileManager.default.moveItem(at: destination, to: contents.appendingPathComponent(file))
                    parts.append(Part(file, .included, "Committed dictation artifact.", file: file))
                } catch {
                    try checkCancellation(cancellation)
                    removeTemporaryItem(destination)
                    parts.append(Part(file, .failed, "Could not read, scrub, or stage the committed file."))
                }
            }
            let hasLocalChunks = stored.contains { part in
                if case .localChunk = part { return true }
                return false
            }
            if !hasLocalChunks {
                parts.append(Part("Local chunks", .unavailable, "No local chunks were captured."))
            }
            return (metadata.mode, parts)
        }
    }

    fileprivate static func copyFile(from source: URL, to destination: URL, cancellation: LogQueryHandle?) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil,
                                             attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let output = try FileHandle(forWritingTo: destination)
        var didClose = false
        defer { if !didClose { try? output.close() } }
        while let block = try input.read(upToCount: 64 * 1024), !block.isEmpty {
            try checkCancellation(cancellation)
            try output.write(contentsOf: block)
        }
        try output.close()
        didClose = true
    }

    private static func stageMetricKit(interval: ClosedRange<Int64>?, scrub: Bool, contents: URL) -> Part {
        let name = "MetricKit — \(overlapLabel)"
        guard let interval else { return Part(name, .unavailable, "No known start/end interval.") }
        let file = "metrickit-time-overlap-unconfirmed.json"
        do {
            let reports = try MetricKitSubscriber.reports(overlappingNs: interval)
            guard !reports.isEmpty else { return Part(name, .unavailable, "No stored report timestamps overlap.") }
            let rows = try reports.map {
                let report = $0.report
                let rawJSON = scrub
                    ? String(decoding: try scrubJSON(Data(report.rawJSON.utf8)), as: UTF8.self)
                    : report.rawJSON
                return OverlappingReport(timestampMs: $0.timestampMs,
                                         kind: scrub ? LogScrubber.scrub(report.kind) : report.kind,
                                         summary: scrub ? LogScrubber.scrub(report.summary) : report.summary,
                                         rawJSON: rawJSON)
            }
            let encoder = JSONEncoder()
            try encoder.encode(rows).write(to: contents.appendingPathComponent(file), options: .atomic)
            return Part(name, .included, "\(overlapLabel). Reports: \(rows.count).", file: file)
        } catch {
            return Part(name, .failed, "Could not read, validate, or write stored reports.")
        }
    }
}

enum DiagnosticsZip {
    static func write(directory: URL, to destination: URL, cancellation: LogQueryHandle? = nil) throws {
        try SessionBundle.checkCancellation(cancellation)
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: directory, options: .forUploading,
                                       error: &coordinationError) { zippedURL in
            do {
                if let cancellation {
                    try SessionBundle.copyFile(from: zippedURL, to: destination, cancellation: cancellation)
                } else {
                    try FileManager.default.copyItem(at: zippedURL, to: destination)
                }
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
