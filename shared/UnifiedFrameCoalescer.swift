/// Ordered sample accumulator for the continuous streaming send path.
struct UnifiedFrameCoalescer {
    static let sampleRate = 16_000
    /// 8,960 samples at 16 kHz yields a 0.56-second frame.
    static let frameSampleCount = 8_960

    private var pendingSamples = [Float]()

    /// Adds one converted buffer and returns every complete frame it finishes.
    mutating func append(_ samples: [Float]) -> [[Float]] {
        guard !samples.isEmpty else { return [] }

        var frames = [[Float]]()
        var sampleIndex = 0
        while sampleIndex < samples.count {
            let availableFrameSamples = Self.frameSampleCount - pendingSamples.count
            let samplesToAppend = min(availableFrameSamples, samples.count - sampleIndex)
            let endIndex = sampleIndex + samplesToAppend
            pendingSamples.append(contentsOf: samples[sampleIndex..<endIndex])
            sampleIndex = endIndex

            if pendingSamples.count == Self.frameSampleCount {
                frames.append(pendingSamples)
                pendingSamples = []
            }
        }
        return frames
    }

    /// Returns and clears any remainder, or `nil` when no samples are pending.
    mutating func flush() -> [Float]? {
        guard !pendingSamples.isEmpty else { return nil }
        let remainder = pendingSamples
        pendingSamples = []
        return remainder
    }
}

/// Session-local framing state for the continuous Stream send path.
///
/// Wraps `UnifiedFrameCoalescer` with numbered output, a finish-once flush,
/// abort, and a sticky rejection latch. Frame IDs start at 1 and never wrap.
/// Buffer IDs from the audio callback are unrelated and are not used here.
/// The caller passes the current FIFO depth, which includes in-flight frames.
struct UnifiedFrameSession {
    /// Frames allowed in the continuous FIFO (about 36 seconds of audio).
    static let maxQueuedFrames = 64

    enum Rejection: Equatable {
        case queueOverflow
        case frameIDsExhausted
        case finished
        case aborted
    }

    struct NumberedFrame: Equatable {
        let id: UInt32
        let samples: [Float]
    }

    enum Outcome: Equatable {
        case frames([NumberedFrame])
        case rejected(Rejection)
    }

    private enum Phase: Equatable {
        case open
        case finished
        case aborted
        case failed(Rejection)
    }

    private var coalescer = UnifiedFrameCoalescer()
    private var phase: Phase = .open
    /// Next ID to assign. Held as UInt64 so the exhaustion check cannot overflow.
    private var nextFrameID: UInt64

    /// - Parameter firstFrameID: The first ID to issue. Production uses 1.
    init(firstFrameID: UInt64 = 1) {
        nextFrameID = firstFrameID
    }

    /// Adds one converted buffer and returns every frame it completes, numbered.
    mutating func append(_ samples: [Float], queuedFrameCount: Int) -> Outcome {
        if let rejection = openRejection() {
            return .rejected(rejection)
        }
        return numberFrames(coalescer.append(samples), queuedFrameCount: queuedFrameCount)
    }

    /// Emits the remainder once. A duplicate finish returns no frames.
    mutating func finish(queuedFrameCount: Int) -> Outcome {
        if phase == .finished {
            return .frames([])
        }
        if let rejection = openRejection() {
            return .rejected(rejection)
        }
        let remainder = coalescer.flush()
        phase = .finished
        return numberFrames(remainder.map { [$0] } ?? [], queuedFrameCount: queuedFrameCount)
    }

    /// Discards pending samples. Later appends are rejected as `.aborted`.
    /// Only an open session changes phase, so a finished or failed session
    /// keeps its latched state.
    mutating func abort() {
        _ = coalescer.flush()
        if phase == .open {
            phase = .aborted
        }
    }

    private func openRejection() -> Rejection? {
        switch phase {
        case .open:
            return nil
        case .finished:
            return .finished
        case .aborted:
            return .aborted
        case .failed(let rejection):
            return rejection
        }
    }

    private mutating func numberFrames(_ frames: [[Float]], queuedFrameCount: Int) -> Outcome {
        guard !frames.isEmpty else {
            return .frames([])
        }
        let idsRemaining = UInt64(UInt32.max) + 1 - nextFrameID
        if UInt64(frames.count) > idsRemaining {
            return fail(.frameIDsExhausted)
        }
        if queuedFrameCount + frames.count > Self.maxQueuedFrames {
            return fail(.queueOverflow)
        }
        var numbered = [NumberedFrame]()
        numbered.reserveCapacity(frames.count)
        for samples in frames {
            numbered.append(NumberedFrame(id: UInt32(nextFrameID), samples: samples))
            nextFrameID += 1
        }
        return .frames(numbered)
    }

    private mutating func fail(_ rejection: Rejection) -> Outcome {
        phase = .failed(rejection)
        return .rejected(rejection)
    }
}
