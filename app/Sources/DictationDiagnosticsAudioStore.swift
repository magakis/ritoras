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
