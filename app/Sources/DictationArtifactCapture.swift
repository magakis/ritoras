import Foundation

/// One producer mailbox per immutable dictation ID. A slow disk may invalidate
/// the candidate, but must never introduce backpressure into recording or delivery.
final class DictationArtifactCapture: Sendable {
    typealias Store = DictationDiagnosticsAudioStore

    struct Provenance: Codable, Equatable, Sendable {
        let startedAt: Date
        let mode: Store.Mode
    }

    static let storageReady = Task.detached(priority: .utility) {
        do {
            try await Store.shared.recoverLatestStorageOnLaunch()
            return true
        } catch {
            FileLogger.shared.warn(.audio, "Could not recover latest dictation storage")
            return false
        }
    }

    static func prepareStorageOnLaunch() {
        Task.detached(priority: .utility) {
            _ = await Self.storageReady.value
            do {
                try await Store.shared.purgeLegacyDiagnosticsAudio()
            } catch {
                FileLogger.shared.warn(.audio, "Could not purge legacy dictation audio")
            }
        }
    }

    enum Evidence: @unchecked Sendable {
        case chunk(UInt32, [Float])
        case response([String: Any])
        case frame(VADTelemetryFrame)
        case vadEvent(VADTelemetryEvent)
        case text(Store.Part, String)
    }

    private let continuation: AsyncStream<Evidence>.Continuation
    private let writer: Task<(Store.Candidate, Bool)?, Never>
    private let overflow: AsyncStream<Void>
    private let overflowSignal: AsyncStream<Void>.Continuation
    private let chunkSlots = DispatchSemaphore(value: 3)
    let provenance: Provenance

    init(id: UUID, startedAt: Date, mode: Store.Mode) {
        provenance = Provenance(startedAt: startedAt, mode: mode)
        let (items, continuation) = AsyncStream<Evidence>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let (overflow, overflowSignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        self.continuation = continuation
        self.overflow = overflow
        self.overflowSignal = overflowSignal
        writer = Task.detached(priority: .utility) { [chunkSlots] in
            let store = Store.shared
            guard await Self.storageReady.value else { return nil }
            do {
                let candidate = try await store.beginCandidate(id: id, startedAt: startedAt, mode: mode)
                var failed = false
                for await item in items {
                    defer { if case .chunk = item { chunkSlots.signal() } }
                    if failed { continue }
                    do {
                        try await store.writeEvidence(item, in: candidate)
                    } catch {
                        failed = true
                    }
                }
                do {
                    try await store.closeEvidence(in: candidate)
                } catch {
                    failed = true
                }
                return (candidate, failed)
            } catch {
                FileLogger.shared.warn(.audio, "Could not start dictation artifact capture", session: .init(id: id))
                return nil
            }
        }
    }

    func append(_ item: Evidence) {
        if case .dropped = continuation.yield(item) { recordProducerFailure() }
    }

    func recordProducerFailure() { overflowSignal.yield(()) }

    func appendChunk(_ id: UInt32, samples: [Float]) {
        guard chunkSlots.wait(timeout: .now()) == .success else {
            recordProducerFailure()
            return
        }
        switch continuation.yield(.chunk(id, samples)) {
        case .enqueued: break
        case .dropped:
            chunkSlots.signal()
            recordProducerFailure()
        default:
            chunkSlots.signal()
        }
    }

    func appendUnified(_ message: UnifiedStreamServerMessage) {
        switch message {
        case .interim(let value):
            append(.response(["type": "interim", "text": value.transcription,
                              "segment_index": value.segmentIndex, "start_s": value.startS,
                              "audio_end_s": value.audioEndS]))
        case .finalSegment(let value):
            var fields = segmentFields(value)
            fields["type"] = "final_segment"
            append(.response(fields))
        case .final(let value):
            append(.response(["type": "final", "text": value.transcription,
                              "reason": value.reason, "segments": value.segments.map(segmentFields)]))
        default:
            break
        }
    }

    private func segmentFields(_ value: UnifiedStreamFinalSegment) -> [String: Any] {
        ["text": value.transcription, "segment_index": value.segmentIndex,
         "start_s": value.startS, "end_s": value.endS, "emitted_at_s": value.emittedAtS,
         "reason": value.reason]
    }

    func finish(audio: URL, outcome: Store.Outcome, endedAt: Date) {
        finish(audio: Store.shared.pinFinalizedSource(at: audio), outcome: outcome, endedAt: endedAt)
    }

    private func finish(audio source: Store.PinnedSource, outcome: Store.Outcome, endedAt: Date) {
        let store = Store.shared
        continuation.finish()
        overflowSignal.finish()
        Task.detached(priority: .utility) { [writer, overflow] in
            guard let (candidate, failed) = await writer.value else { return }
            do {
                var overflowEvents = overflow.makeAsyncIterator()
                let lostEvidence = await overflowEvents.next() != nil
                if failed || lostEvidence { try await store.recordProducerWriteFailure(in: candidate) }
                try await store.finalizeCapture(candidate, audio: source, outcome: outcome, endedAt: endedAt)
            } catch {
                FileLogger.shared.warn(.audio, "Could not commit dictation artifacts", session: .init(id: candidate.id))
            }
        }
    }

    static func recover(id: UUID, audio: URL, text: String, delivered: Bool, endedAt: Date, provenance: Provenance?) {
        let store = Store.shared
        let source = store.pinFinalizedSource(at: audio)
        Task.detached(priority: .utility) {
            guard await storageReady.value else { return }
            do {
                let latest = try await store.latestMetadata()
                let startedAt: Date
                let mode: Store.Mode
                if let latest, latest.id == id {
                    startedAt = latest.startedAt
                    mode = latest.mode
                } else if let provenance {
                    startedAt = provenance.startedAt
                    mode = provenance.mode
                } else {
                    // Retry time is not a recording start and must not affect latest ordering.
                    guard audio.pathExtension.lowercased() == "m4a",
                          let session = try LogStore.shared.sessions(kind: .dictation).first(where: { $0.id == id }) else {
                        FileLogger.shared.warn(.audio, "Recovered dictation has no original capture metadata", session: .init(id: id))
                        return
                    }
                    startedAt = Date(timeIntervalSince1970: Double(session.startedNs) / 1_000_000_000)
                    mode = .batch
                }
                let capture = DictationArtifactCapture(id: id, startedAt: startedAt, mode: mode)
                capture.append(.text(.recoveredServerFinal, text))
                if delivered { capture.append(.text(.deliveredFinal, text)) }
                capture.finish(audio: source, outcome: .transcribed, endedAt: endedAt)
            } catch {
                FileLogger.shared.warn(.audio, "Could not restore recovered dictation artifacts", session: .init(id: id))
            }
        }
    }

    func discard() {
        continuation.finish()
        overflowSignal.finish()
        Task.detached(priority: .utility) { [writer] in
            guard let (candidate, _) = await writer.value else { return }
            do {
                try await Store.shared.discard(candidate)
            } catch {
                FileLogger.shared.warn(.audio, "Could not discard dictation artifacts", session: .init(id: candidate.id))
            }
        }
    }
}
