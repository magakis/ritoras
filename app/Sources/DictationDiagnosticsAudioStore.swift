import Foundation

struct DictationDiagnosticsAttachment: Sendable {
    enum Kind: String, Sendable {
        case audio
        case vadTelemetry
    }

    enum Availability: String, Sendable {
        case present
        case missing
        case expired
        case oversizeSkipped = "oversize-skipped"
    }

    let kind: Kind
    let availability: Availability
    let url: URL?
}

final class DictationDiagnosticsAudioStore: @unchecked Sendable {
    static let shared = DictationDiagnosticsAudioStore()
    static let enabledKey = "dictationDiagnosticsAudioRetentionEnabled"
    static let enabledDefault = false

    private static let maxBytes = 100 * 1024 * 1024
    private static let maxAge: TimeInterval = 24 * 60 * 60
    private static let blockSize = 64 * 1024
    private static let maxStatusFiles = 100

    private let queue = DispatchQueue(label: "com.ritoras.dictation-diagnostics-audio", qos: .utility)
    private let consentLock = NSLock()
    private var generation = 0
    private let files = FileManager.default
    private let stagingQueue = DispatchQueue(label: "com.ritoras.dictation-artifact-staging", qos: .utility)
    private let latestQueue = DispatchQueue(label: "com.ritoras.dictation-artifact-publish", qos: .utility)
    private var activeCandidates: Set<UUID> = []
    private var exportLeases: [UUID: Int] = [:]
    private var retiredGenerations: Set<UUID> = []

    private init() {}

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? enabledDefault
    }

    func setEnabled(_ enabled: Bool) {
        consentLock.lock()
        defer { consentLock.unlock() }
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if !enabled {
            generation += 1
            queue.async { self.runMaintenance(purge: true) }
        }
    }

    func maintainOnLaunch() {
        consentLock.lock()
        defer { consentLock.unlock() }
        let purge = !Self.isEnabled
        queue.async { self.runMaintenance(purge: purge) }
    }

    /// Pin the finalized inode before the caller can delete or move its path.
    /// Only the open happens on the caller's thread; the byte copy is queued.
    func retainFinalizedRecording(at source: URL?, for id: UUID) {
        consentLock.lock()
        defer { consentLock.unlock() }
        guard Self.isEnabled, !Task.isCancelled, let source,
              let canonical = canonicalAudioURLs(for: id).first(where: {
                  $0.standardizedFileURL == source.standardizedFileURL
              }) else { return }
        do {
            let input = try FileHandle(forReadingFrom: canonical)
            let ticket = generation
            let completedAt = Date()
            queue.async {
                defer { self.close(input) }
                do {
                    try self.retain(input, name: canonical.lastPathComponent, id: id,
                                    ticket: ticket, completedAt: completedAt)
                } catch {
                    FileLogger.shared.warn(.audio, "Could not retain diagnostics audio", session: .init(id: id))
                }
            }
        } catch {
            FileLogger.shared.warn(.audio, "Finalized diagnostics audio unavailable", session: .init(id: id))
        }
    }

    /// A snapshot of exactly two attachment slots. Callers must still handle files
    /// disappearing before export (opt-out, eviction, or saved recovery deletion).
    func attachments(
        for id: UUID, recordingInProgress: Bool
    ) async -> [DictationDiagnosticsAttachment] {
        await withCheckedContinuation { continuation in
            consentLock.lock()
            let ticket = generation
            let enabled = Self.isEnabled
            queue.async {
                self.runMaintenance(purge: !enabled)
                let audio = self.resolveAudio(for: id, recordingInProgress: recordingInProgress, ticket: ticket)
                let telemetry = recordingInProgress ? nil : RecordingStore.shared.streamTelemetryURL(for: id)
                let url = telemetry.flatMap { self.isNonemptyFile($0) ? $0 : nil }
                continuation.resume(returning: [
                    audio,
                    .init(kind: .vadTelemetry, availability: url == nil ? .missing : .present, url: url)
                ])
            }
            consentLock.unlock()
        }
    }

    private var directoryURL: URL {
        get throws {
            guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                throw CocoaError(.fileNoSuchFile)
            }
            return support.appendingPathComponent("DictationDiagnosticsAudio", isDirectory: true)
        }
    }

    private func canonicalAudioURLs(for id: UUID) -> [URL] {
        [RecordingStore.shared.directoryURL?.appendingPathComponent("\(id.uuidString).m4a"),
         RecordingStore.shared.streamWavURL(for: id)].compactMap { $0 }
    }

    private func resolveAudio(
        for id: UUID, recordingInProgress: Bool, ticket: Int
    ) -> DictationDiagnosticsAttachment {
        if !recordingInProgress {
            let paths = FailedJobStore.shared.list().filter { $0.jobId == id }.map(\.audioFilePath)
                + FailedJobStore.shared.listPending().filter { $0.jobId == id }.map(\.audioFilePath)
            let canonical = canonicalAudioURLs(for: id)
            if let source = canonical.first(where: { url in
                paths.contains(url.path) && hasAudio(url)
            }) {
                return .init(kind: .audio, availability: .present, url: source)
            }
            if hasConsent(ticket), let directory = try? directoryURL {
                let cutoff = Date().addingTimeInterval(-Self.maxAge)
                let copies = canonical.map { directory.appendingPathComponent($0.lastPathComponent) }
                if let copy = copies.first(where: { url in
                    isNonemptyFile(url) && (modificationDate(url) ?? .distantPast) > cutoff
                }) {
                    return .init(kind: .audio, availability: .present, url: copy)
                }
                for status in [DictationDiagnosticsAttachment.Availability.expired, .oversizeSkipped] {
                    if files.fileExists(atPath: statusURL(status, id: id, directory: directory).path)
                        || (status == .expired && copies.contains(where: isNonemptyFile)) {
                        return .init(kind: .audio, availability: status, url: nil)
                    }
                }
            }
        }
        return .init(kind: .audio, availability: .missing, url: nil)
    }

    private func retain(
        _ input: FileHandle, name: String, id: UUID, ticket: Int, completedAt: Date
    ) throws {
        guard hasConsent(ticket) else { return }
        var directory = try directoryURL
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let protection: [FileAttributeKey: Any] = [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]
        try files.setAttributes(protection, ofItemAtPath: directory.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        try prune(in: directory)
        let destination = directory.appendingPathComponent(name)
        guard !canonicalAudioURLs(for: id).contains(where: {
            files.fileExists(atPath: directory.appendingPathComponent($0.lastPathComponent).path)
        }) else { return }

        let size = try input.seekToEnd()
        guard size > 0 else { return }
        if name.hasSuffix(".stream.wav"), try !hasWAVSamples(input, size: size) { return }
        if size > Self.maxBytes {
            try withConsent(ticket) {
                try writeStatus(.oversizeSkipped, id: id, directory: directory)
            }
            return
        }
        try prune(in: directory, reserving: Int(size))
        try input.seek(toOffset: 0)
        let scratch = directory.appendingPathComponent(".partial")
        if files.fileExists(atPath: scratch.path) { try files.removeItem(at: scratch) }
        guard files.createFile(atPath: scratch.path, contents: nil, attributes: protection) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { removeIfPresent(scratch) }
        guard try copy(input, to: scratch, size: size, ticket: ticket) else { return }
        guard completedAt > Date().addingTimeInterval(-Self.maxAge) else { return }
        try files.setAttributes([.modificationDate: completedAt], ofItemAtPath: scratch.path)
        try withConsent(ticket) {
            try files.moveItem(at: scratch, to: destination)
            removeIfPresent(statusURL(.expired, id: id, directory: directory))
            removeIfPresent(statusURL(.oversizeSkipped, id: id, directory: directory))
        }
    }

    private func copy(_ input: FileHandle, to url: URL, size: UInt64, ticket: Int) throws -> Bool {
        let output = try FileHandle(forWritingTo: url)
        var closed = false
        defer { if !closed { close(output) } }
        var remaining = Int(size)
        while remaining > 0 {
            guard hasConsent(ticket) else { return false }
            guard let data = try input.read(upToCount: min(Self.blockSize, remaining)), !data.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try output.write(contentsOf: data)
            remaining -= data.count
        }
        try output.synchronize()
        try output.close()
        closed = true
        return true
    }

    private func hasConsent(_ ticket: Int) -> Bool {
        consentLock.lock()
        defer { consentLock.unlock() }
        return generation == ticket && Self.isEnabled
    }

    private func withConsent(_ ticket: Int, _ action: () throws -> Void) rethrows {
        consentLock.lock()
        defer { consentLock.unlock() }
        guard generation == ticket, Self.isEnabled else { return }
        try action()
    }

    private func runMaintenance(purge: Bool) {
        do {
            let directory = try directoryURL
            guard files.fileExists(atPath: directory.path) else { return }
            if purge {
                try files.removeItem(at: directory)
            } else {
                removeIfPresent(directory.appendingPathComponent(".partial"))
                try prune(in: directory)
            }
        } catch {
            FileLogger.shared.warn(.audio, "Could not maintain diagnostics audio directory")
        }
    }

    private func prune(in directory: URL, reserving bytes: Int = 0) throws {
        let cutoff = Date().addingTimeInterval(-Self.maxAge)
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil,
                                                    options: [.skipsHiddenFiles])
        var copies: [(url: URL, date: Date, size: Int)] = []
        for url in entries {
            let suffix = url.lastPathComponent.hasSuffix(".stream.wav") ? ".stream.wav" : ".m4a"
            guard url.lastPathComponent.hasSuffix(suffix),
                  let id = UUID(uuidString: String(url.lastPathComponent.dropLast(suffix.count))),
                  let size = fileSize(url) else { continue }
            let date = modificationDate(url) ?? .distantPast
            if date <= cutoff {
                try files.removeItem(at: url)
                try writeStatus(.expired, id: id, directory: directory)
            } else {
                copies.append((url, date, size))
            }
        }
        var total = copies.reduce(bytes) { $0 + $1.size }
        for copy in copies.sorted(by: {
            ($0.date, $0.url.lastPathComponent) < ($1.date, $1.url.lastPathComponent)
        }) {
            guard total > Self.maxBytes else { break }
            try files.removeItem(at: copy.url)
            total -= copy.size
        }
    }

    private func statusURL(
        _ status: DictationDiagnosticsAttachment.Availability, id: UUID, directory: URL
    ) -> URL {
        directory.appendingPathComponent("\(id.uuidString).\(status.rawValue)")
    }

    private func writeStatus(
        _ status: DictationDiagnosticsAttachment.Availability, id: UUID, directory: URL
    ) throws {
        try Data().write(to: statusURL(status, id: id, directory: directory), options: .atomic)
        let entries = try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let statuses = entries.filter { ["expired", "oversize-skipped"].contains($0.pathExtension) }
            .sorted {
                (modificationDate($0) ?? .distantPast, $0.lastPathComponent) >
                    (modificationDate($1) ?? .distantPast, $1.lastPathComponent)
            }
        for old in statuses.dropFirst(Self.maxStatusFiles) {
            try files.removeItem(at: old)
        }
    }

    private func fileSize(_ url: URL) -> Int? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true else { return nil }
        return values.fileSize
    }

    private func isNonemptyFile(_ url: URL) -> Bool {
        (fileSize(url) ?? 0) > 0
    }

    private func hasAudio(_ url: URL) -> Bool {
        guard let size = fileSize(url), size > 0 else { return false }
        guard url.lastPathComponent.hasSuffix(".stream.wav") else { return true }
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { close(handle) }
            return try hasWAVSamples(handle, size: UInt64(size))
        } catch {
            return false // A recovery file may have been deleted after the record lookup.
        }
    }

    /// AVAudioFile can emit a padded header even when no samples were written.
    private func hasWAVSamples(_ handle: FileHandle, size: UInt64) throws -> Bool {
        try handle.seek(toOffset: 0)
        guard let header = try handle.read(upToCount: 12), header.count == 12,
              header.prefix(4).elementsEqual("RIFF".utf8),
              header.suffix(4).elementsEqual("WAVE".utf8) else { return false }
        var offset: UInt64 = 12
        while offset + 8 <= size {
            try handle.seek(toOffset: offset)
            guard let chunk = try handle.read(upToCount: 8), chunk.count == 8 else { return false }
            let length = chunk.suffix(4).enumerated().reduce(UInt64(0)) {
                $0 | (UInt64($1.element) << ($1.offset * 8))
            }
            offset += 8
            guard length <= size - offset else { return false }
            if chunk.prefix(4).elementsEqual("data".utf8) { return length > 0 }
            offset += length + (length % 2)
        }
        return false
    }

    private func modificationDate(_ url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }

    private func removeIfPresent(_ url: URL) {
        guard files.fileExists(atPath: url.path) else { return }
        do {
            try files.removeItem(at: url)
        } catch {
            FileLogger.shared.warn(.audio, "Could not remove diagnostics audio artifact")
        }
    }

    private func close(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {
            FileLogger.shared.warn(.audio, "Could not close diagnostics audio file")
        }
    }
}

// MARK: - Latest finalized dictation

extension DictationDiagnosticsAudioStore {
    enum Mode: String, Codable, Sendable {
        case batch, standardStream, unifiedStream
    }

    enum Outcome: String, Codable, Sendable {
        case transcribed, transcriptionError
    }

    enum RecordingState: Sendable {
        case nonempty, empty, cancelled
    }

    enum Part: Hashable, Codable, Sendable {
        case batchAudio, streamAudio, localChunk(UInt32), responseEvents, serverFinal, deliveredFinal, vadTelemetry

        var filename: String {
            switch self {
            case .batchAudio: return "recording.m4a"
            case .streamAudio: return "recording.wav"
            case .localChunk(let sequence): return "local-chunk-\(sequence).wav"
            case .responseEvents: return "responses.ndjson"
            case .serverFinal: return "server-final.txt"
            case .deliveredFinal: return "delivered-final.txt"
            case .vadTelemetry: return "vad.json"
            }
        }
    }

    enum Availability: String, Codable, Sendable {
        case present, notProduced, unavailable
    }

    struct PartMetadata: Codable, Sendable {
        let part: Part
        let filename: String?
        let availability: Availability

        fileprivate init(part: Part, availability: Availability) {
            self.part = part
            self.availability = availability
            filename = availability == .present ? part.filename : nil
        }
    }

    struct LatestMetadata: Codable, Sendable {
        let id: UUID
        let generation: UUID
        let startedAt: Date
        let endedAt: Date
        let mode: Mode
        let outcome: Outcome
        let parts: [PartMetadata]
    }

    final class Candidate: @unchecked Sendable {
        let id: UUID
        let startedAt: Date
        let mode: Mode
        fileprivate let generation: UUID
        fileprivate let directory: URL
        // Only the staging queue may change these after creation.
        fileprivate var parts: [Part: PartMetadata] = [:]
        fileprivate var writeFailure: Error?

        fileprivate init(id: UUID, startedAt: Date, mode: Mode, generation: UUID, directory: URL) {
            self.id = id
            self.startedAt = startedAt
            self.mode = mode
            self.generation = generation
            self.directory = directory
        }
    }

    /// Open only finalized files. Pinning protects against removal or rename,
    /// not against a producer continuing to write into the same inode.
    final class PinnedSource: @unchecked Sendable {
        fileprivate let input: Result<FileHandle, Error>

        fileprivate init(_ url: URL) {
            input = Result { try FileHandle(forReadingFrom: url) }
        }

        deinit {
            if case .success(let handle) = input {
                DictationDiagnosticsAudioStore.shared.close(handle)
            }
        }
    }

    final class ExportLease: Sendable {
        let metadata: LatestMetadata
        private let directory: URL

        fileprivate init(metadata: LatestMetadata, directory: URL) {
            self.metadata = metadata
            self.directory = directory
        }

        /// Keep the lease strongly held until all consumers have finished reading.
        func url(for part: Part) -> URL? {
            guard metadata.parts.contains(where: { $0.part == part && $0.availability == .present }) else {
                return nil
            }
            return directory.appendingPathComponent(part.filename)
        }

        deinit {
            DictationDiagnosticsAudioStore.shared.releaseExportLease(metadata.generation)
        }
    }

    enum PublishResult: Equatable, Sendable {
        case committed, superseded, discarded
    }

    enum LatestStoreError: Error {
        case inactiveCandidate
        case invalidMetadata
        case emptyAudioFile
        case producerWriteFailed
        case recoveryRequiresIdleStaging
    }

    // The failed open stays attached to the part so it cannot be mistaken for
    // evidence the mode never produced.
    func pinFinalizedSource(at url: URL) -> PinnedSource {
        PinnedSource(url)
    }

    func beginCandidate(id: UUID, startedAt: Date, mode: Mode) async throws -> Candidate {
        try await onQueue(stagingQueue) {
            let generation = UUID()
            let directory = try self.stagingRoot
                .appendingPathComponent(id.uuidString, isDirectory: true)
                .appendingPathComponent(generation.uuidString, isDirectory: true)
            try self.prepareLatestDirectory()
            try self.files.createDirectory(at: directory, withIntermediateDirectories: true)
            self.activeCandidates.insert(generation)
            return Candidate(id: id, startedAt: startedAt, mode: mode, generation: generation, directory: directory)
        }
    }

    /// Await outstanding stage calls before finalizing. If replacing a part,
    /// supply its complete new contents, not a delta to the previous file.
    func stage(_ part: Part, from source: PinnedSource, in candidate: Candidate) async throws {
        try await onQueue(stagingQueue) {
            try self.requireActive(candidate)
            try self.stageFile(part, source: source, candidate: candidate)
        }
    }

    /// Use when a producer fails to write evidence before it can pin a source.
    func recordProducerWriteFailure(in candidate: Candidate) async throws {
        try await onQueue(stagingQueue) {
            try self.requireActive(candidate)
            if candidate.writeFailure == nil { candidate.writeFailure = LatestStoreError.producerWriteFailed }
        }
    }

    /// Call after producers stop. The recorder supplies sample eligibility
    /// (container headers alone are not evidence of a recording).
    func finalize(
        _ candidate: Candidate, endedAt: Date, outcome: Outcome, recording: RecordingState,
        sources: [Part: PinnedSource] = [:], unavailableParts: [Part: Availability] = [:]
    ) async throws -> PublishResult {
        try await onQueue(stagingQueue) {
            try self.requireActive(candidate)
            defer { self.removeCandidate(candidate) }
            guard recording == .nonempty else { return .discarded }
            if let failure = candidate.writeFailure { throw failure }
            for (part, availability) in unavailableParts where candidate.parts[part] == nil {
                guard availability != .present else { throw LatestStoreError.invalidMetadata }
                candidate.parts[part] = PartMetadata(part: part, availability: availability)
            }
            for (part, source) in sources {
                try self.stageFile(part, source: source, candidate: candidate)
            }
            return try self.latestQueue.sync {
                try self.publish(candidate, endedAt: endedAt, outcome: outcome)
            }
        }
    }

    func discard(_ candidate: Candidate) async throws {
        try await onQueue(stagingQueue) {
            try self.requireActive(candidate)
            self.removeCandidate(candidate)
        }
    }

    func latestMetadata() async throws -> LatestMetadata? {
        try await onQueue(latestQueue) { try self.readLatestMetadata() }
    }

    /// A nil result means the clicked snapshot is no longer current. Do not
    /// fall back to another generation (including another generation of this ID).
    func acquireExportLease(for id: UUID, generation: UUID) async throws -> ExportLease? {
        try await onQueue(latestQueue) {
            guard let metadata = try self.readLatestMetadata(), metadata.id == id,
                  metadata.generation == generation else { return nil }
            let directory = try self.generationDirectory(generation)
            self.exportLeases[generation, default: 0] += 1
            return ExportLease(metadata: metadata, directory: directory)
        }
    }

    /// Invoke on launch before producers begin accepting work. A corrupt or
    /// temporarily unreadable pointer must not cause pruning of generations.
    func recoverLatestStorageOnLaunch() async throws {
        try await onQueue(stagingQueue) {
            guard self.activeCandidates.isEmpty else { throw LatestStoreError.recoveryRequiresIdleStaging }
            let root = try self.latestRoot
            guard self.files.fileExists(atPath: root.path) else { return }
            try self.latestQueue.sync {
                let keep = try self.readPointer()
                let staging = try self.stagingRoot
                if self.files.fileExists(atPath: staging.path) { try self.files.removeItem(at: staging) }
                let generations = try self.generationsRoot
                guard self.files.fileExists(atPath: generations.path) else { return }
                for url in try self.files.contentsOfDirectory(at: generations, includingPropertiesForKeys: nil) {
                    guard let id = UUID(uuidString: url.lastPathComponent),
                          id != keep, self.exportLeases[id] == nil else { continue }
                    self.removeIfPresent(url)
                }
            }
        }
    }

    func purgeLegacyDiagnosticsAudio() async throws {
        try await onQueue(queue) {
            let legacy = try self.directoryURL
            if self.files.fileExists(atPath: legacy.path) { try self.files.removeItem(at: legacy) }
            UserDefaults.standard.removeObject(forKey: Self.enabledKey)
        }
    }

    // MARK: - Staging and publication

    private func onQueue<T: Sendable>(
        _ queue: DispatchQueue, _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: operation)) }
        }
    }

    private var latestRoot: URL {
        get throws {
            try directoryURL.deletingLastPathComponent()
                .appendingPathComponent("LatestDictationArtifacts", isDirectory: true)
        }
    }

    private var stagingRoot: URL {
        get throws { try latestRoot.appendingPathComponent("staging", isDirectory: true) }
    }

    private var generationsRoot: URL {
        get throws { try latestRoot.appendingPathComponent("generations", isDirectory: true) }
    }

    private var pointerURL: URL {
        get throws { try latestRoot.appendingPathComponent("latest.json") }
    }

    private var artifactProtection: [FileAttributeKey: Any] {
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
    }

    private func prepareLatestDirectory() throws {
        var root = try latestRoot
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        try files.setAttributes(artifactProtection, ofItemAtPath: root.path)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
    }

    private func generationDirectory(_ generation: UUID) throws -> URL {
        try generationsRoot.appendingPathComponent(generation.uuidString, isDirectory: true)
    }

    private func requireActive(_ candidate: Candidate) throws {
        guard activeCandidates.contains(candidate.generation) else { throw LatestStoreError.inactiveCandidate }
    }

    private func removeCandidate(_ candidate: Candidate) {
        activeCandidates.remove(candidate.generation)
        removeIfPresent(candidate.directory)
        let parent = candidate.directory.deletingLastPathComponent()
        do {
            if try files.contentsOfDirectory(atPath: parent.path).isEmpty { try files.removeItem(at: parent) }
        } catch {
            FileLogger.shared.warn(.audio, "Could not clean up dictation staging directory")
        }
    }

    private func stageFile(_ part: Part, source: PinnedSource, candidate: Candidate) throws {
        let scratch = candidate.directory.appendingPathComponent(".part")
        defer { removeIfPresent(scratch) }
        do {
            let input = try source.input.get()
            let size = try input.seekToEnd()
            if size == 0, part == .batchAudio || part == .streamAudio {
                throw LatestStoreError.emptyAudioFile
            }
            try input.seek(toOffset: 0)
            guard files.createFile(atPath: scratch.path, contents: nil, attributes: artifactProtection) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try copyArtifact(input, size: size, to: scratch)
            let destination = candidate.directory.appendingPathComponent(part.filename)
            if files.fileExists(atPath: destination.path) { try files.removeItem(at: destination) }
            try files.moveItem(at: scratch, to: destination)
            candidate.parts[part] = PartMetadata(part: part, availability: .present)
        } catch {
            candidate.writeFailure = error
            throw error
        }
    }

    private func copyArtifact(_ input: FileHandle, size: UInt64, to scratch: URL) throws {
        let output = try FileHandle(forWritingTo: scratch)
        var closed = false
        defer { if !closed { close(output) } }
        var remaining = size
        while remaining > 0 {
            let count = Int(min(UInt64(Self.blockSize), remaining))
            guard let data = try input.read(upToCount: count), !data.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try output.write(contentsOf: data)
            remaining -= UInt64(data.count)
        }
        try output.synchronize()
        try output.close()
        closed = true
    }

    private func readPointer() throws -> UUID? {
        do {
            return try JSONDecoder().decode(UUID.self, from: Data(contentsOf: pointerURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func readLatestMetadata() throws -> LatestMetadata? {
        guard let generation = try readPointer() else { return nil }
        let url = try generationDirectory(generation).appendingPathComponent("metadata.json")
        let metadata = try JSONDecoder().decode(LatestMetadata.self, from: Data(contentsOf: url))
        guard metadata.generation == generation,
              Set(metadata.parts.map(\.part)).count == metadata.parts.count,
              metadata.parts.allSatisfy({
                  $0.filename == ($0.availability == .present ? $0.part.filename : nil)
              }) else { throw LatestStoreError.invalidMetadata }
        return metadata
    }

    private func publish(_ candidate: Candidate, endedAt: Date, outcome: Outcome) throws -> PublishResult {
        let current = try readLatestMetadata()
        let sameID = current?.id == candidate.id ? current : nil
        if let current, sameID == nil {
            let incomingOrder = (candidate.startedAt, candidate.id.uuidString)
            let currentOrder = (current.startedAt, current.id.uuidString)
            guard incomingOrder > currentOrder else { return .superseded }
        }
        var parts = candidate.parts
        if let sameID {
            let previous = try generationDirectory(sameID.generation)
            for part in sameID.parts where parts[part.part] == nil {
                if part.availability == .present {
                    let filename = part.part.filename
                    try files.linkItem(at: previous.appendingPathComponent(filename),
                                       to: candidate.directory.appendingPathComponent(filename))
                }
                parts[part.part] = part
            }
        }

        let metadata = LatestMetadata(
            id: candidate.id, generation: candidate.generation, startedAt: sameID?.startedAt ?? candidate.startedAt,
            endedAt: sameID?.endedAt ?? endedAt, mode: sameID?.mode ?? candidate.mode,
            outcome: sameID?.outcome == .transcribed ? .transcribed : outcome,
            parts: parts.values.sorted { $0.part.filename < $1.part.filename })
        let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        let encoder = JSONEncoder()
        try encoder.encode(metadata).write(
            to: candidate.directory.appendingPathComponent("metadata.json"), options: options)
        try files.createDirectory(at: generationsRoot, withIntermediateDirectories: true)
        let destination = try generationDirectory(candidate.generation)
        try files.moveItem(at: candidate.directory, to: destination)
        // The atomic pointer write is the only commit point.
        do {
            try encoder.encode(candidate.generation).write(to: pointerURL, options: options)
        } catch {
            removeIfPresent(destination)
            throw error
        }
        if let current {
            retiredGenerations.insert(current.generation)
            pruneRetiredGeneration(current.generation)
        }
        return .committed
    }

    private func releaseExportLease(_ generation: UUID) {
        latestQueue.async {
            guard let count = self.exportLeases[generation] else { return }
            self.exportLeases[generation] = count == 1 ? nil : count - 1
            self.pruneRetiredGeneration(generation)
        }
    }

    private func pruneRetiredGeneration(_ generation: UUID) {
        guard exportLeases[generation] == nil, retiredGenerations.remove(generation) != nil else { return }
        do {
            removeIfPresent(try generationDirectory(generation))
        } catch {
            FileLogger.shared.warn(.audio, "Could not retire dictation artifact generation")
        }
    }
}
