import Foundation

struct DictationDiagnosticsAttachment: Sendable {
    enum Kind: String, Sendable {
        case audio
        case vadTelemetry
    }

    enum Availability: String, Sendable {
        case present
        case missing
    }

    let kind: Kind
    let availability: Availability
    let url: URL?
    var lease: DictationDiagnosticsAudioStore.ExportLease? = nil
}

final class DictationDiagnosticsAudioStore: @unchecked Sendable {
    static let shared = DictationDiagnosticsAudioStore()
    private static let legacyEnabledKey = "dictationDiagnosticsAudioRetentionEnabled"
    private static let blockSize = 64 * 1024

    private let queue = DispatchQueue(label: "com.ritoras.dictation-diagnostics-audio", qos: .utility)
    private let files = FileManager.default
    private let stagingQueue = DispatchQueue(label: "com.ritoras.dictation-artifact-staging", qos: .utility)
    private let latestQueue = DispatchQueue(label: "com.ritoras.dictation-artifact-publish", qos: .utility)
    private var activeCandidates: Set<UUID> = []
    private var exportLeases: [UUID: Int] = [:]
    private var retiredGenerations: Set<UUID> = []

    private init() {}

    private var directoryURL: URL {
        get throws {
            guard let support = files.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
                throw CocoaError(.fileNoSuchFile)
            }
            return support.appendingPathComponent("DictationDiagnosticsAudio", isDirectory: true)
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
        case batchAudio, streamAudio, localChunk(UInt32), responseEvents, serverFinal, recoveredServerFinal, deliveredFinal, vadTelemetry

        var filename: String {
            switch self {
            case .batchAudio: return "recording.m4a"
            case .streamAudio: return "recording.wav"
            case .localChunk(let sequence): return "local-chunk-\(sequence).wav"
            case .responseEvents: return "responses.ndjson"
            case .serverFinal: return "server-final.txt"
            case .recoveredServerFinal: return "recovered-server-final.txt"
            case .deliveredFinal: return "delivered-final.txt"
            case .vadTelemetry: return "vad.ndjson"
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
        fileprivate var evidenceHandles: [Part: FileHandle] = [:]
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

    func committedAttachments(for id: UUID) async -> [DictationDiagnosticsAttachment] {
        do {
            guard let metadata = try await latestMetadata(), metadata.id == id,
                  let lease = try await acquireExportLease(for: id, generation: metadata.generation) else { return [] }
            let audio: Part = metadata.mode == .batch ? .batchAudio : .streamAudio
            return [(DictationDiagnosticsAttachment.Kind.audio, audio), (.vadTelemetry, .vadTelemetry)].map { kind, part in
                let url = lease.url(for: part)
                return DictationDiagnosticsAttachment(
                    kind: kind, availability: url == nil ? .missing : .present, url: url, lease: lease)
            }
        } catch {
            FileLogger.shared.warn(.audio, "Could not read committed dictation attachments", session: .init(id: id))
            return []
        }
    }

    func writeEvidence(_ evidence: DictationArtifactCapture.Evidence, in candidate: Candidate) async throws {
        try await onQueue(stagingQueue) {
            try self.requireActive(candidate)
            let part: Part
            let data: Data
            let append: Bool
            switch evidence {
            case .chunk(let id, let samples):
                part = .localChunk(id)
                try ChunkAudioStore.write(samples: samples, to: candidate.directory.appendingPathComponent(part.filename))
                candidate.parts[part] = PartMetadata(part: part, availability: .present)
                return
            case .response(let fields):
                part = .responseEvents
                var line = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])
                line.append(10)
                data = line
                append = true
            case .frame(let frame):
                part = .vadTelemetry
                guard let line = ChunkSplitterTelemetryFileWriter.jsonLine(for: frame) else {
                    throw LatestStoreError.producerWriteFailed
                }
                data = Data(line.utf8)
                append = true
            case .vadEvent(let event):
                part = .vadTelemetry
                guard let line = ChunkSplitterTelemetryFileWriter.jsonLine(for: event) else {
                    throw LatestStoreError.producerWriteFailed
                }
                data = Data(line.utf8)
                append = true
            case .text(let textPart, let text):
                part = textPart
                data = Data(text.utf8)
                append = false
            }
            let url = candidate.directory.appendingPathComponent(part.filename)
            if append {
                let handle: FileHandle
                if let existing = candidate.evidenceHandles[part] {
                    handle = existing
                } else {
                    guard self.files.createFile(atPath: url.path, contents: nil, attributes: self.artifactProtection) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    handle = try FileHandle(forWritingTo: url)
                    candidate.evidenceHandles[part] = handle
                }
                try handle.write(contentsOf: data)
            } else {
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
            candidate.parts[part] = PartMetadata(part: part, availability: .present)
        }
    }

    func closeEvidence(in candidate: Candidate) async throws {
        try await onQueue(stagingQueue) {
            var failure: Error?
            for handle in candidate.evidenceHandles.values {
                do {
                    try handle.synchronize()
                    try handle.close()
                } catch {
                    failure = error
                }
            }
            candidate.evidenceHandles.removeAll()
            if let failure { throw failure }
        }
    }

    func finalizeCapture(_ candidate: Candidate, audio: PinnedSource, outcome: Outcome, endedAt: Date) async throws {
        let recording: RecordingState
        do {
            recording = try await onQueue(stagingQueue) {
                let handle = try audio.input.get()
                let size = try handle.seekToEnd()
                let hasSamples = candidate.mode == .batch
                    ? size > 1_024
                    : try self.hasWAVSamples(handle, size: size)
                return hasSamples ? .nonempty : .empty
            }
        } catch {
            try await discard(candidate)
            throw error
        }
        let part: Part = candidate.mode == .batch ? .batchAudio : .streamAudio
        _ = try await finalize(candidate, endedAt: endedAt, outcome: outcome, recording: recording, sources: [part: audio])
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
                var keep = try self.readPointer()
                if let generation = keep {
                    do {
                        _ = try self.readMetadata(for: generation)
                    } catch {
                        try self.files.removeItem(at: self.pointerURL)
                        FileLogger.shared.warn(.audio, "Cleared latest dictation pointer with unreadable metadata")
                        if self.exportLeases[generation] != nil {
                            self.retiredGenerations.insert(generation)
                        }
                        keep = nil
                    }
                }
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
            UserDefaults.standard.removeObject(forKey: Self.legacyEnabledKey)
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
        return try readMetadata(for: generation)
    }

    private func readMetadata(for generation: UUID) throws -> LatestMetadata {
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
        let current: LatestMetadata?
        do {
            current = try readLatestMetadata()
        } catch {
            FileLogger.shared.warn(.audio, "Publishing dictation artifacts without unreadable latest metadata")
            current = nil
        }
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
