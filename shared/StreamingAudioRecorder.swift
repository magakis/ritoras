import AVFoundation
import Foundation
import os

// This chunk splitter segments a continuous audio stream into chunks for
// streaming ASR. Optional VAD silence filtering applies only between chunks;
// pauses inside an open chunk remain untouched.

// MARK: - Streaming Recorder Error

enum StreamingRecorderError: LocalizedError {
    case alreadyStreaming
    case engineStartFailed(Error)
    case nativeFormatUnavailable(String)
    case converterSetupFailed(String)

    var errorDescription: String? {
        switch self {
        case .alreadyStreaming:
            return "Streaming recorder is already running."
        case .engineStartFailed(let error):
            return "Failed to start audio engine: \(error.localizedDescription)"
        case .nativeFormatUnavailable(let reason):
            return "Audio input native format unavailable: \(reason)"
        case .converterSetupFailed(let reason):
            return "Failed to set up audio converter: \(reason)"
        }
    }
}

// MARK: - Chunk Splitter Emission

struct VADEmission {
    let chunkId: UInt32
    let samples: [Float]
    let trimmedTrailingSilenceSamples: Int
}

private struct SourceSampleSpan: Sendable {
    let startSample: Int
    let endSample: Int

    var sampleCount: Int { endSample - startSample }
}

private enum StopTailAction: String, Equatable {
    case passthrough
    case trim
    case suppress
}

private struct StopTailSnapshot {
    let hasPendingSpeechEvidence: Bool
    let contiguousTrailingSilenceSamples: Int
    let lastEmittedEndSample: Int
    let sessionEndSample: Int
}

private struct StopTailMetrics {
    let action: StopTailAction
    let trimmedSamples: Int
    let suppressedSamples: Int
}

private struct VADFlushResult {
    let emission: VADEmission?
    let stopTailSnapshot: StopTailSnapshot
    let stopTailMetrics: StopTailMetrics
    /// Test continuous coverage: earlier pieces of a no-WAV stop that were split at quiet cuts, in delivery order.
    /// They precede `emission`, which holds the final piece.
    var leadingEmissions: [VADEmission] = []
}

struct EmissionSummary: Sendable {
    let chunkId: UInt32
    let reason: String
    let silenceMs: Double
    let totalMs: Double
    let speechMs: Double
}

/// Receives per-frame and lifecycle observations from the streaming chunk splitter.
protocol VADTelemetrySink: AnyObject, Sendable {
    func frame(_ record: VADTelemetryFrame)
    func event(_ record: VADTelemetryEvent)
}

/// Optional file-flush seam used by sinks that buffer observations in memory.
protocol VADTelemetryFlushable: AnyObject, Sendable {
    func flushIfNeeded()
    func flush()
}

struct VADTelemetryFrame: @unchecked Sendable {
    let seq: UInt64
    // Half-open source coordinates; frame duration and all sample counts are at 16 kHz.
    let sourceStartSample: Int
    let sourceEndSample: Int
    let frameDuration: Double
    let frameDb: Double
    let evidence: String
    let isSpeech: Bool
    let floorDb: Double?
    let floorConverged: Bool?
    let strongThresholdDb: Double?
    let continuationThresholdDb: Double?
    let silenceThresholdDb: Double?
    let dynamicsSpreadDb: Double?
    let shortSpreadDb: Double?
    let speechShaped: Bool?
    let highBandRatioDb: Double?
    let endpointPreviousState: String
    let endpointState: String
    let endpointDecision: String
    let decisionSilenceSamples: Int
    let utteranceDurationSamples: Int
    let isLoudRegime: Bool?
    let utteranceLevelReferenceDb: Double?
    let utteranceLevelQualification: String?
    let ambiguousRunSamples: Double
    let ambiguousFrameCreditSamples: Double
    let weightedSilenceCreditSamples: Double
    let physicalTrailingSilenceSamples: Int
    let sileroRawProbability: Double?
    let sileroSmoothedProbability: Double?
    // Adaptive-only diagnostics; nil for DSP and Silero frames.
    let adaptivePhase: String?
    let adaptiveSupportSeconds: Double?
    let adaptiveCandidateStartSample: Int?
    let shadowDspFloorDb: Double?
    let shadowDspEvidence: String?
    // Adaptive-only, true when the open-utterance rescue voted on this callback. Set before qualification and quiet veto.
    let adaptiveRescueAttempted: Bool?
    // Test continuous coverage only; nil elsewhere. The effective evidence is the vote after shadow promotion,
    // qualification and the quiet veto (`evidence` stays the raw vote). The promotion marker is "start" on the
    // first frame of a promoted stretch and "hold" on later frames in it. The quiet run counts contiguous quiet
    // samples ending at the newest completed window.
    let effectiveEvidence: String?
    let shadowPromotion: String?
    let quietRunSamples: Int?
}

// One callback level in the open-utterance rescue history. Scalars only, so the history stays tiny on the keyboard.
private struct AdaptiveRescueLevel {
    let endSamples: Int
    let frameDb: Double
}

enum VADTelemetryEventKind: String, Sendable {
    case sessionStart = "session_start"
    case startUtterance = "start_utterance"
    case emit
    case discard
    case stopFlush = "stop_flush"
    case sessionEnd = "session_end"
    case outcome
    case fullRecordingUpload = "full_recording_upload"
    case chunkReceived = "chunk_received"
    case flatTerminate = "flat_terminate"
    case reanchor
    case preRoll = "pre_roll"
    case spill
    case primingComplete = "priming_complete"
    case split
    case vadSourceFallback = "vad_source_fallback"

    var defaultReason: String {
        switch self {
        case .sessionStart: return "started"
        case .startUtterance: return "onset_confirmed"
        case .emit: return "endpoint"
        case .discard: return "discarded"
        case .stopFlush: return "stop"
        case .sessionEnd: return "ended"
        case .outcome: return "completed"
        case .fullRecordingUpload: return "completed"
        case .chunkReceived: return "response_received"
        case .flatTerminate: return "flat_spread"
        case .reanchor: return "floor_moved"
        case .preRoll: return "ring_buffer"
        case .spill: return "created"
        case .primingComplete: return "priming-complete"
        case .split: return "split-gap"
        case .vadSourceFallback: return "model_error_fallback"
        }
    }
}

struct VADTelemetryEvent: @unchecked Sendable {
    let kind: VADTelemetryEventKind
    let chunkId: UInt32?
    let samples: Int?
    let reason: String?
    let speechMs: Double?
    let totalMs: Double?
    let config: [String: Any]?
    let startMs: Double?
    let endMs: Double?
    // New timeline fields are additive; startMs/endMs retain their legacy meaning.
    let timestampMs: Double?
    let wallTimestampMs: Double?
    let sourceStartSample: Int?
    let sourceEndSample: Int?
    let endpointState: String?
    let latencyMs: Double?
    let chars: Int?
    let metadata: [String: Any]?

    init(
        kind: VADTelemetryEventKind,
        chunkId: UInt32? = nil,
        samples: Int? = nil,
        reason: String? = nil,
        speechMs: Double? = nil,
        totalMs: Double? = nil,
        config: [String: Any]? = nil,
        startMs: Double? = nil,
        endMs: Double? = nil,
        timestampMs: Double? = nil,
        wallTimestampMs: Double? = nil,
        sourceStartSample: Int? = nil,
        sourceEndSample: Int? = nil,
        endpointState: String? = nil,
        latencyMs: Double? = nil,
        chars: Int? = nil,
        metadata: [String: Any]? = nil
    ) {
        self.kind = kind
        self.chunkId = chunkId
        self.samples = samples
        self.reason = reason ?? kind.defaultReason
        self.speechMs = speechMs
        self.totalMs = totalMs
        self.config = config
        self.startMs = startMs
        self.endMs = endMs
        self.timestampMs = timestampMs
        self.wallTimestampMs = wallTimestampMs
        self.sourceStartSample = sourceStartSample
        self.sourceEndSample = sourceEndSample
        self.endpointState = endpointState
        self.latencyMs = latencyMs
        self.chars = chars
        self.metadata = metadata
    }
}

struct ChunkSplitterFrameState: Sendable {
    let vadSource: String
    let endpointState: String
    let evidence: String
    let frameDb: Double
    let sileroRawProbability: Double?
    let sileroSmoothedProbability: Double?
    let thresholdDb: Double
    let continuationThresholdDb: Double
    let silenceThresholdDb: Double
    let floorDb: Double?
    let accumulatedSilenceMs: Double
    let contiguousTrailingSilenceMs: Double
    let silenceTargetMs: Double
    let endEvidenceMs: Double
    let utteranceDurationMs: Double
    let resumeEvidenceMs: Double
    let lastEmissionReason: String?
    let lastEmissionChunkId: UInt32?
    let lastEmissionSilenceMs: Double
    let lastEmissionTotalMs: Double
    let lastEmissionSpeechMs: Double
}

// MARK: - VAD Context (Thread-safe via internal lock)

/// This chunk splitter retains all audio except voiceless slabs over maxNoiseSec
/// and, when enabled, quiet gaps between emitted chunks. Intra-chunk pauses and
/// speech-evident gap spans remain untouched. During capture, the spill path
/// keeps long utterances bounded in memory. This runs in the container app
/// process, not the keyboard extension.
///
/// Thread safety through internal locking via `os_unfair_lock`.
/// All mutable state is protected — callers call `process()`/`flush()` directly.
private final class VADContext: @unchecked Sendable {
    private static let maximumStrongGustFrameDurationSeconds = 0.02
    // Adaptive evaluates the whisper detector on ~20 ms acoustic subframes inside each callback.
    private static let adaptiveSubframeSamples = 320

    private struct EstablishmentLevelSample {
        let frameDb: Double
        var samples: Int
    }

    // One 20 ms acoustic subframe of the analysis frame, measured for the whisper detector.
    // Linear RMS values are kept so the frame's combined high-band power stays exact.
    private struct AdaptiveSubframe {
        let startSamples: Int
        let sampleCount: Int
        let rms: Float
        let highBandRms: Float
    }

    // MARK: Configuration (constants)
    let gate: VADThresholdGate
    let silenceThresholdSamples: Int
    let minSpeechSamples: Int
    let minChunkSamples: Int
    let maxNoiseSamples: Int
    let minimumVoiceEvidenceToRetainSamples = 100 * 16
    let endpointMachineEnabled: Bool
    let endpoint: StreamingEndpoint
    let utteranceRelativeResetEnabled: Bool
    let utteranceResetMarginDb: Double
    let utteranceEstablishSamples: Int
    let utteranceLevelDescentDbPerSec: Double
    let utteranceLevelDescentCapDb: Double
    let utteranceLevelRaiseSustainSamples: Int
    let loudFlatSpreadDb: Double
    let loudFlatTerminateSeconds: Double
    let loudFlatTerminateEnabled: Bool
    let accumulatorSpillSamples: Int
    let requestedVADSource: VADSource
    let trimTrailingSilenceOnStopEnabled: Bool
    let vadSilenceFilteringEnabled: Bool
    let vadSilenceFilteringPreRollSamples: Int
    let sileroConfiguration: SileroEvidenceConfiguration
    let postRollSamples = 400 * 16
    let analysisHpf: VADHighPassFilter?
    let whisperAnalysisHpf: VADHighPassFilter

    // MARK: Lock
    private var unfairLock = os_unfair_lock()

    // MARK: Mutable state
    var accumulator: [Float] = []
    private var accumulatorSourceSpans: [SourceSampleSpan] = []
    private var retainedGapSourceSpans: [SourceSampleSpan] = []
    private var emittedSourceSpans: [SourceSampleSpan] = []
    private var discardedSourceSpans: [SourceSampleSpan] = []
    /// Adaptive continuous coverage: set when buffered audio cannot be read back from the spill. It latches
    /// live hand-off for the session, so newer audio is never sent ahead of older audio that only the WAV
    /// can deliver. Stop fails only when no WAV can recover it. Guarded by the VAD lock like the other state.
    private(set) var continuousSpillLost = false
    private var sourcePositionWatermark = 0
    // This gap buffer stays near maxNoiseSamples (~6 s / 384 KB float32);
    // filtered gaps compact to pre-roll plus speech-evident spans at transfer.
    private var retainedGapBuffer: [Float] = []
    private var retainedGapStartSessionSamples: Int?
    private var retainedGapEvidenceSamples = 0
    private var retainedGapSpeechEvidenceSourceSpans: [SourceSampleSpan] = []
    private var accumulatorSpillURL: URL?
    private var accumulatorSpillHandle: FileHandle?
    private var spilledSampleCount = 0
    private var contiguousTrailingSilenceSamples = 0
    private var contiguousTrailingSilenceMinimumDb: Double?
    private var contiguousTrailingSilencePeakAboveFloorDb: Double?
    private var retainedGapPeakAboveFloorDb: Double?
    private var filteredSourceSpans: [SourceSampleSpan] = []
    private var accumulatorPeakAboveFloorDb: Double?
    private var accumulatorHasSpeechEvidence = false
    private var accumulatorContainsUtteranceSamples = false
    private var chunkStartSessionSamples: Int?
    private var chunkEndSessionSamples: Int?
    var silenceSamples: Int = 0
    var speechSamples: Int = 0
    var chunkId: UInt32 = 0
    private var sessionElapsedSamples = 0
    private var diagnosticElapsed = 0.0
    private var lastFrameDb = 0.0
    private var previousFrameDbForClassification: Double?
    private var pendingEmissionSummary: EmissionSummary?
    private var sawReanchorDuringUtterance = false
    private var bufferHighWaterSamples = 0
    private var utteranceQuietestStrongDb: Double?
    // Independent max-side reference; VADGate retains its separate running-min ceiling.
    private var utteranceLevelReferenceDb: Double?
    private var utteranceLevelMaximumDb: Double?
    private var utteranceEstablishEvidenceSamples = 0
    private var utteranceEstablishmentWindowSamples = 0
    private var utteranceEstablishmentLevels: [EstablishmentLevelSample] = []
    private var utteranceReferenceEstablished = false
    private var utteranceLevelRaiseEvidenceSamples = 0
    private var utteranceLevelRaiseCandidateMaxDb: Double?
    private var loudFlatStreakMs = 0.0
    private var loudFlatStreakStartSeconds: Double?
    private var loudFlatTerminatorActive = false
    private var telemetrySequence: UInt64 = 0
    private var telemetrySink: VADTelemetrySink?
    private var primingComplete = false
    private var sileroClassifier: SileroVADClassifier?
    private var didSileroFallback = false
    // Adaptive and Test: whisper detector and its latest frame results (nil unless requestedVADSource is one of them).
    private let whisperDetector: VADWhisperDetector?
    private var adaptiveSelectedEvidence: VADEvidence?
    private var adaptiveLatestDetectorOutput: VADWhisperDetectorOutput?
    private var adaptiveCandidateStartSample: Int?
    // Source spans of undecided adaptive evidence, from first support through the onset decision.
    private var adaptiveProtectedSourceSpans: [SourceSampleSpan] = []
    // Weak normal-lock audio. Pinned through trim, filter and stop, but never speech evidence and never a vote.
    private var adaptiveRetentionSourceSpans: [SourceSampleSpan] = []
    private var adaptiveShadowOutput: VADGateOutput?
    // Open-utterance rescue: capped callback levels since the utterance opened, and this callback's attempt.
    private var adaptiveRescueLevels: [AdaptiveRescueLevel] = []
    private var adaptiveRescueAttempted = false
    private let sileroEvidenceProcessor: SileroEvidenceProcessor
    private var idleGapRunSamples = 0
    private var idleGapStartSessionSamples: Int?
    private var idleGapEndSessionSamples: Int?
    private var idleGapPeakLevelDb: Double?
    private var idleGapFloorDbAtPeak: Double?
    private var idleGapStrongThresholdDbAtPeak: Double?
    private var idleGapContinuationThresholdDbAtPeak: Double?
    private var idleGapEvidenceAboveFloor5Samples = 0
    // Adaptive continuous coverage (set by `configureContinuousCoverage` in `start`). When on, every
    // converted sample joins the contiguous accumulator once and legacy retained-gap storage is bypassed.
    private(set) var continuousCoverageEnabled = false
    // Armed pause cut in session samples: the next confirmed onset sends the prefix up to it (Adaptive only).
    private var pendingCutSamples: Int?
    // Speech of the armed utterance, saved at arming. Valid only while pendingCutSamples is set.
    private var pendingCutSpeechSamples = 0
    // First idle->onsetPending frame start in session samples. Cleared on rejection, confirmation and route change.
    private var onsetPendingStartSample: Int?
    // True from the first speech frame until the utterance arms its cut (Adaptive), or until its finalize
    // decision (Test). Each utterance arms or finalizes once.
    private var continuousUtteranceOpen = false
    // Test only: confirmed speech since the last emitted cut. Gates ordinary cuts; only an emission or forced cap resets it.
    private var continuousSpeechSinceCut = 0
    // Trailing silence evidence in samples since the last speech frame. Finalize places its cut from it.
    private var continuousSilenceRunSamples = 0
    // Set per frame when reliable quiet overrode the frame's evidence to silence.
    private var continuousQuietFrame = false
    // Quiet reference: complete 320-sample windows of raw 16 kHz PCM (before analysis filtering) as dBFS in
    // a bounded ring, plus the speech windows that give the speech level.
    private var pauseWindowDb = [Double](repeating: 0, count: pauseRingWindowCount)
    private var pauseWindowsCompleted = 0
    private var pauseWindowSumSquares: Double = 0
    private var pauseWindowFill = 0
    private var pauseWindowSpeech = false
    private var pauseSpeechDb = [Double](repeating: 0, count: pauseSpeechRingWindowCount)
    private var pauseSpeechCount = 0
    // Frame dBFS at or below this threshold is quiet. Nil while the reference is unreliable.
    private var pauseQuietThresholdDb: Double?
    // Test only: each completed window's end sample in session coordinates, the newest window's end, the
    // contiguous quiet samples ending at it, and the end of the newest active window since the last cut (nil when
    // none). Window dB against the quiet threshold drives all of them; endpoint votes never touch them.
    private var pauseWindowEndSamples = [Int](repeating: 0, count: pauseRingWindowCount)
    private var pauseLastWindowEndSample = 0
    private var pauseQuietRunSamples = 0
    private var pauseActivityEndSample: Int?
    // Test only: classified window history for the stop partition, oldest first in ring order from `pauseHistoryHead`.
    // Each completed window is classified once, at ingestion, against the threshold in effect then. Scalars only.
    private var pauseHistoryEndSamples = [Int](repeating: 0, count: pauseHistoryCapacity)
    private var pauseHistoryDb = [Double](repeating: 0, count: pauseHistoryCapacity)
    private var pauseHistoryClasses = [PauseWindowClass](repeating: .unknown, count: pauseHistoryCapacity)
    private var pauseHistoryThresholdDb = [Double](repeating: 0, count: pauseHistoryCapacity)
    private var pauseHistoryHead = 0
    private var pauseHistoryCount = 0
    // Test only: consecutive frames whose shadow vote is strong or continuing at least 8 dB above the shadow floor,
    // recent frame dBs for the trailing 500 ms peak-to-trough check, and whether the last frame was promoted.
    private var continuousShadowRunSamples = 0
    private var continuousShadowRecentDb: [(endSample: Int, db: Double)] = []
    private var continuousShadowPromoting = false
    // Test only: consecutive frames the model did not hear speech on, before promotion and the quiet override.
    // Promotion needs 8 s of it. Only model speech and a session reset clear it, never endpoint or cut resets.
    private var continuousRawSilenceRunSamples = 0

    init(
        gateConfig: VADGateConfig,
        silenceThresholdSamples: Int,
        minSpeechSamples: Int,
        minChunkSamples: Int,
        maxNoiseSamples: Int,
        endpointMachineEnabled: Bool,
        utteranceRelativeResetEnabled: Bool,
        adaptiveThresholds: VADAdaptiveThresholds,
        loudFlatSpreadDb: Double,
        loudFlatTerminateSeconds: Double,
        loudFlatTerminateEnabled: Bool,
        analysisHpfEnabled: Bool,
        analysisHpfCutoffHz: Double,
        vadSource: VADSource,
        trimTrailingSilenceOnStopEnabled: Bool,
        vadSilenceFilteringEnabled: Bool,
        vadSilenceFilteringPreRollSamples: Int,
        sileroConfiguration: SileroEvidenceConfiguration
    ) {
        let gate = VADThresholdGate(config: gateConfig)
        self.gate = gate
        self.primingComplete = gate.snapshot.floorDb == nil
        self.silenceThresholdSamples = silenceThresholdSamples
        self.minSpeechSamples = minSpeechSamples
        self.minChunkSamples = minChunkSamples
        self.maxNoiseSamples = maxNoiseSamples
        self.requestedVADSource = vadSource
        self.whisperDetector = (vadSource == .adaptive || vadSource == .test) ? VADWhisperDetector() : nil
        self.trimTrailingSilenceOnStopEnabled = trimTrailingSilenceOnStopEnabled
        self.vadSilenceFilteringEnabled = vadSilenceFilteringEnabled && endpointMachineEnabled
        self.vadSilenceFilteringPreRollSamples = max(0, vadSilenceFilteringPreRollSamples)
        self.sileroConfiguration = sileroConfiguration
        self.sileroEvidenceProcessor = SileroEvidenceProcessor(configuration: sileroConfiguration)
        self.accumulatorSpillSamples = SharedConfig.streamVadAccumulatorSpillSamples()
        self.endpointMachineEnabled = endpointMachineEnabled
        self.utteranceRelativeResetEnabled = endpointMachineEnabled
            && utteranceRelativeResetEnabled
        self.utteranceResetMarginDb = adaptiveThresholds.utteranceResetMarginDb
        self.utteranceEstablishSamples = adaptiveThresholds.utteranceEstablishMs * 16
        self.utteranceLevelDescentDbPerSec = adaptiveThresholds.utteranceLevelDescentDbPerSec
        self.utteranceLevelDescentCapDb = adaptiveThresholds.utteranceLevelDescentCapDb
        self.utteranceLevelRaiseSustainSamples = adaptiveThresholds.utteranceLevelRaiseSustainMs * 16
        self.endpoint = StreamingEndpoint(configuration: StreamingEndpointConfiguration(
            onsetSamples: Int(Double(SharedConfig.streamVadOnsetMs()) * 16.0),
            endEvidenceSamples: Int(Double(SharedConfig.streamVadEndEvidenceMs()) * 16.0),
            endpointSilenceSamples: silenceThresholdSamples,
            resumeSamples: Int(Double(SharedConfig.streamVadResumeMs()) * 16.0),
            ambiguousRescueSamples: Int(Double(SharedConfig.streamVadAmbiguousRescueMs()) * 16.0),
            ambiguousDecayEnabled: endpointMachineEnabled && utteranceRelativeResetEnabled,
            ambiguousDecayGraceSamples: adaptiveThresholds.ambiguousDecayGraceMs * 16,
            ambiguousDecayRate: adaptiveThresholds.ambiguousDecayRate
        ))
        self.loudFlatSpreadDb = max(0, loudFlatSpreadDb)
        self.loudFlatTerminateSeconds = max(0, loudFlatTerminateSeconds)
        self.loudFlatTerminateEnabled = loudFlatTerminateEnabled
        self.analysisHpf = analysisHpfEnabled
            ? VADHighPassFilter(cutoffHz: analysisHpfCutoffHz)
            : nil
        self.whisperAnalysisHpf = VADHighPassFilter(
            cutoffHz: SharedConfig.Defaults.streamVadWhisperHighPassCutoffHzDefault
        )
    }

    deinit {
        try? accumulatorSpillHandle?.close()
        sileroClassifier?.unload()
        if let accumulatorSpillURL {
            try? FileManager.default.removeItem(at: accumulatorSpillURL)
        }
    }

    func setTelemetrySink(_ sink: VADTelemetrySink?) {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        telemetrySink = sink
        telemetrySequence = 0
        sessionElapsedSamples = 0
        accumulatorSourceSpans.removeAll(keepingCapacity: true)
        retainedGapSourceSpans.removeAll(keepingCapacity: true)
        emittedSourceSpans.removeAll(keepingCapacity: true)
        discardedSourceSpans.removeAll(keepingCapacity: true)
        continuousSpillLost = false
        resetPauseHistory()
        sourcePositionWatermark = 0
        chunkStartSessionSamples = nil
        chunkEndSessionSamples = nil
        previousFrameDbForClassification = nil
        resetUtteranceLevelReference()
        resetIdleGapRun()
        resetAdaptiveDetector()
        guard let sink else { return }

        var config = gate.effectiveParameters
        config["endpointMachineEnabled"] = endpointMachineEnabled
        config["endpointOnsetMs"] = Double(endpoint.configuration.onsetSamples) / 16.0
        config["endpointEndEvidenceMs"] = Double(endpoint.configuration.endEvidenceSamples) / 16.0
        config["endpointSilenceMs"] = Double(endpoint.configuration.endpointSilenceSamples) / 16.0
        config["endpointResumeMs"] = Double(endpoint.configuration.resumeSamples) / 16.0
        config["endpointAmbiguousRescueMs"] = Double(endpoint.configuration.ambiguousRescueSamples) / 16.0
        config["utteranceRelativeResetEnabled"] = utteranceRelativeResetEnabled
        config["utteranceResetMarginDb"] = utteranceResetMarginDb
        config["utteranceEstablishMs"] = Double(utteranceEstablishSamples) / 16.0
        config["utteranceLevelDescentDbPerSec"] = utteranceLevelDescentDbPerSec
        config["utteranceLevelDescentCapDb"] = utteranceLevelDescentCapDb
        config["utteranceLevelRaiseSustainMs"] = Double(utteranceLevelRaiseSustainSamples) / 16.0
        config["ambiguousDecayGraceMs"] = Double(endpoint.configuration.ambiguousDecayGraceSamples) / 16.0
        config["ambiguousDecayRate"] = endpoint.configuration.ambiguousDecayRate
        config["idleGapMinSeconds"] = SharedConfig.Defaults.streamVadIdleGapMinimumSecondsDefault
        config["idleGapPeakAboveFloorDb"] = SharedConfig.Defaults.streamVadIdleGapPeakAboveFloorDbDefault
        config["idleGapEvidenceAboveFloorDb"] = SharedConfig.Defaults.streamVadIdleGapEvidenceAboveFloorDbDefault
        config["loudFlatTerminateEnabled"] = loudFlatTerminateEnabled
        config["loudFlatSpreadDb"] = loudFlatSpreadDb
        config["loudFlatTerminateSeconds"] = loudFlatTerminateSeconds
        config["loudFlatStreakMs"] = loudFlatStreakMs
        config["loudFlatTerminatorActive"] = loudFlatTerminatorActive
        config["accumulatorSpillSamples"] = accumulatorSpillSamples
        config["continuousCapMs"] = Double(maximumDiskRecoveryChunkSamples) / 16.0
        config["maxChunkMs"] = 0
        config["splitSearchWindowMs"] = 0
        config["minSilenceAtSplitMs"] = 0
        config["silenceMs"] = Double(silenceThresholdSamples) / 16.0
        config["minSpeechMs"] = Double(minSpeechSamples) / 16.0
        config["minChunkMs"] = Double(minChunkSamples) / 16.0
        config["maxNoiseSec"] = Double(maxNoiseSamples) / 16000.0
        config["analysisHpfEnabled"] = analysisHpf != nil
        config["trimTrailingSilenceOnStopEnabled"] = trimTrailingSilenceOnStopEnabled
        config["vadSilenceFilteringEnabled"] = vadSilenceFilteringEnabled
        config["vadSilenceFilteringPreRollMs"] = Double(vadSilenceFilteringPreRollSamples) / 16.0
        config["analysisHpfCutoffHz"] = SharedConfig.Defaults.streamVadHpfCutoffHzDefault
        config["whisperHighPassCutoffHz"] = SharedConfig.Defaults.streamVadWhisperHighPassCutoffHzDefault
        config["whisperModulationSpreadDb"] =
            SharedConfig.Defaults.streamVadWhisperModulationSpreadDbDefault
        config["whisperContextMs"] = SharedConfig.Defaults.streamVadWhisperContextMsDefault
        config["gapSpeechPeakAboveFloorDb"] = SharedConfig.Defaults.streamVadGapSpeechPeakAboveFloorDbDefault
        config.merge(sileroTelemetryConfiguration) { _, new in new }
        if let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String {
            config["appShortVersion"] = appVersion
        }
        if let appBuildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String {
            config["appBuildNumber"] = appBuildNumber
        }
        sink.event(VADTelemetryEvent(kind: .sessionStart, config: config))
    }

    func endTelemetrySession() {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        telemetrySink?.event(VADTelemetryEvent(kind: .sessionEnd))
    }

    func resetAnalysisPath() {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        analysisHpf?.reset()
        whisperAnalysisHpf.reset()
        previousFrameDbForClassification = nil
        resetSileroState()
    }

    func resetAfterRouteChange() {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        analysisHpf?.reset()
        whisperAnalysisHpf.reset()
        previousFrameDbForClassification = nil
        resetSileroState()
        gate.resetFloorAfterRouteChange()
        primingComplete = gate.snapshot.floorDb == nil
        utteranceQuietestStrongDb = nil
        sawReanchorDuringUtterance = false
        resetUtteranceLevelReference()
        loudFlatStreakMs = 0
        loudFlatStreakStartSeconds = nil
        loudFlatTerminatorActive = false
        contiguousTrailingSilenceSamples = 0
        contiguousTrailingSilenceMinimumDb = nil
        contiguousTrailingSilencePeakAboveFloorDb = nil
        // Continuous coverage invalidates onset candidates only; PCM, cursor, pending cut and quiet reference stay.
        if continuousCoverageEnabled {
            adaptiveCandidateStartSample = nil
            onsetPendingStartSample = nil
        }
    }

    func frameState(emissionSummary: EmissionSummary?) -> ChunkSplitterFrameState {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }

        let gateSnapshot = gate.snapshot
        let sileroDecision = isSileroEffective ? sileroEvidenceProcessor.latestDecision : nil
        let frameEvidence: String
        if isAdaptiveEffective {
            frameEvidence = (adaptiveSelectedEvidence ?? .silence).rawValue
        } else if isSileroEffective {
            frameEvidence = sileroDecision?.evidence.rawValue ?? VADEvidence.silence.rawValue
        } else {
            frameEvidence = gateSnapshot.evidence.rawValue
        }
        return ChunkSplitterFrameState(
            vadSource: effectiveVADSourceName,
            endpointState: endpoint.state.rawValue,
            evidence: frameEvidence,
            frameDb: lastFrameDb,
            sileroRawProbability: sileroDecision?.rawProbability,
            sileroSmoothedProbability: sileroDecision?.smoothedProbability,
            thresholdDb: gateSnapshot.thresholdDb,
            continuationThresholdDb: gateSnapshot.continuationThresholdDb,
            silenceThresholdDb: gateSnapshot.silenceThresholdDb,
            floorDb: gateSnapshot.floorDb,
            accumulatedSilenceMs: Double(endpoint.accumulatedSilenceSamples) / 16.0,
            contiguousTrailingSilenceMs: Double(contiguousTrailingSilenceSamples) / 16.0,
            silenceTargetMs: Double(silenceThresholdSamples) / 16.0,
            endEvidenceMs: Double(endpoint.configuration.endEvidenceSamples) / 16.0,
            utteranceDurationMs: Double(endpoint.utteranceDurationSamples) / 16.0,
            resumeEvidenceMs: Double(endpoint.resumeEvidenceSamples) / 16.0,
            lastEmissionReason: emissionSummary?.reason,
            lastEmissionChunkId: emissionSummary?.chunkId,
            lastEmissionSilenceMs: emissionSummary?.silenceMs ?? 0,
            lastEmissionTotalMs: emissionSummary?.totalMs ?? 0,
            lastEmissionSpeechMs: emissionSummary?.speechMs ?? 0
        )
    }

    func takePendingEmissionSummary() -> EmissionSummary? {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }

        let summary = pendingEmissionSummary
        pendingEmissionSummary = nil
        return summary
    }

    // Silero and Adaptive both run the Silero classifier; Adaptive and Test add the whisper detector.
    // Test shares Adaptive's evidence path and differs only in its cut policy (see `continuousTestPolicy`).
    private var usesClassifierSource: Bool {
        requestedVADSource == .silero || requestedVADSource == .adaptive || requestedVADSource == .test
    }

    private var isClassifierEffective: Bool {
        usesClassifierSource && !didSileroFallback && sileroClassifier != nil
    }

    private var isSileroEffective: Bool {
        requestedVADSource == .silero && isClassifierEffective
    }

    private var isAdaptiveEffective: Bool {
        (requestedVADSource == .adaptive || requestedVADSource == .test) && isClassifierEffective
    }

    /// Test cut policy: a fixed pause with a 400 ms quiet suffix kept for the next chunk. Only continuous
    /// coverage (chunked dictation) enables it.
    private var continuousTestPolicy: Bool {
        continuousCoverageEnabled && requestedVADSource == .test
    }

    private var effectiveVADSourceName: String {
        switch requestedVADSource {
        case .dsp:
            return VADSource.dsp.rawValue
        case .silero:
            return didSileroFallback ? "silero_fallback_dsp" : VADSource.silero.rawValue
        case .adaptive:
            return didSileroFallback ? "adaptive_fallback_dsp" : VADSource.adaptive.rawValue
        case .test:
            return didSileroFallback ? "test_fallback_dsp" : VADSource.test.rawValue
        }
    }

    private var sileroTelemetryConfiguration: [String: Any] {
        [
            "vadSource": effectiveVADSourceName,
            "sileroStartThreshold": sileroConfiguration.startThreshold,
            "sileroStopThreshold": sileroConfiguration.stopThreshold,
            "sileroSmoothingSteps": sileroConfiguration.smoothingSteps
        ]
    }

    /// Session policy, chosen once in `start` before `prepareForSession()`.
    func configureContinuousCoverage(enabled: Bool) {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        continuousCoverageEnabled = enabled
    }

    func prepareForSession() {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }

        sileroClassifier?.unload()
        sileroClassifier = nil
        didSileroFallback = false
        sileroEvidenceProcessor.reset()
        resetAdaptiveDetector()
        pendingCutSamples = nil
        onsetPendingStartSample = nil
        continuousUtteranceOpen = false
        resetPauseHistory()
        guard usesClassifierSource else { return }

        let classifier = SileroVADClassifier()
        do {
            try classifier.load()
            sileroClassifier = classifier
        } catch {
            fallBackToDSP(error: error)
        }
    }

    func releaseSileroClassifier() {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        sileroClassifier?.unload()
        sileroClassifier = nil
        sileroEvidenceProcessor.reset()
        resetAdaptiveDetector()
    }

    // Clears the whisper detector and every Adaptive frame result, so nothing leaks across sessions or fallback.
    private func resetAdaptiveDetector() {
        whisperDetector?.reset()
        adaptiveSelectedEvidence = nil
        adaptiveLatestDetectorOutput = nil
        adaptiveCandidateStartSample = nil
        adaptiveProtectedSourceSpans.removeAll()
        adaptiveRetentionSourceSpans.removeAll()
        adaptiveShadowOutput = nil
        adaptiveRescueLevels.removeAll()
        adaptiveRescueAttempted = false
    }

    private func fallBackToDSP(error: Error) {
        sileroClassifier?.unload()
        sileroClassifier = nil
        didSileroFallback = true
        sileroEvidenceProcessor.reset()
        resetAdaptiveDetector()
        let classifierName: String
        let fallbackReason: String
        switch requestedVADSource {
        case .adaptive:
            classifierName = "Adaptive"
            fallbackReason = "adaptive_model_error"
        case .test:
            classifierName = "Test"
            fallbackReason = "test_model_error"
        case .dsp, .silero:
            classifierName = "Silero"
            fallbackReason = "silero_model_error"
        }
        FileLogger.shared.error(.audio, "\(classifierName) VAD failed — falling back to DSP",
                                payload: ["error": error.localizedDescription])
        telemetrySink?.event(VADTelemetryEvent(
            kind: .vadSourceFallback,
            reason: fallbackReason,
            config: sileroTelemetryConfiguration
        ))
    }

    private func resetSileroState() {
        sileroEvidenceProcessor.reset()
        resetAdaptiveDetector()
        guard isClassifierEffective, let sileroClassifier else { return }
        do {
            try sileroClassifier.reset()
        } catch {
            fallBackToDSP(error: error)
        }
    }

    private func telemetryDecisionLabel(_ decision: StreamingEndpointDecision) -> String {
        switch decision {
        case .none:
            return "none"
        case .startUtterance:
            return "start_utterance"
        case .continueUtterance:
            return "continue_utterance"
        case .finalizeUtterance(let kind):
            return "finalize_\(kind.rawValue)"
        }
    }

    private func recordTelemetryFrame(
        output: VADGateOutput,
        sourceStartSample: Int,
        sourceEndSample: Int,
        frameDuration: Double,
        previousEndpointState: StreamingEndpointState,
        decision: StreamingEndpointDecision,
        decisionSilenceSamples: Int,
        qualificationState: String?,
        physicalTrailingSilenceSamples: Int,
        sileroDecision: SileroEvidenceDecision?,
        usesSileroEvidence: Bool,
        effectiveEvidence: StreamingEndpointEvidence,
        shadowPromotion: String?
    ) {
        guard let sink = telemetrySink else { return }
        // The shadow output is set only on Adaptive frames, so it marks which frames carry detector fields.
        let adaptiveFrame = adaptiveShadowOutput != nil
        let record = VADTelemetryFrame(
            seq: telemetrySequence,
            sourceStartSample: sourceStartSample,
            sourceEndSample: sourceEndSample,
            frameDuration: frameDuration,
            frameDb: lastFrameDb,
            evidence: output.evidence.rawValue,
            isSpeech: output.isSpeech,
            floorDb: output.floorDb,
            floorConverged: usesSileroEvidence ? nil : output.floorConverged,
            strongThresholdDb: usesSileroEvidence ? nil : output.thresholdDb,
            continuationThresholdDb: usesSileroEvidence ? nil : output.continuationThresholdDb,
            silenceThresholdDb: usesSileroEvidence ? nil : output.silenceThresholdDb,
            dynamicsSpreadDb: output.dynamicsSpreadDb,
            shortSpreadDb: output.shortSpreadDb,
            speechShaped: usesSileroEvidence ? nil : output.speechShaped,
            highBandRatioDb: output.highBandRatioDb,
            endpointPreviousState: previousEndpointState.rawValue,
            endpointState: endpoint.state.rawValue,
            endpointDecision: telemetryDecisionLabel(decision),
            decisionSilenceSamples: decisionSilenceSamples,
            utteranceDurationSamples: endpoint.utteranceDurationSamples,
            isLoudRegime: usesSileroEvidence ? nil : output.isLoudRegime,
            utteranceLevelReferenceDb: utteranceLevelReferenceDb,
            utteranceLevelQualification: qualificationState,
            ambiguousRunSamples: endpoint.lastDecisionAmbiguousRunSamples
                ?? endpoint.ambiguousRunSamples,
            ambiguousFrameCreditSamples: endpoint.lastDecisionAmbiguousFrameCreditSamples
                ?? endpoint.lastFrameAmbiguousCreditSamples,
            weightedSilenceCreditSamples: endpoint.lastDecisionAmbiguousCreditSamples
                ?? endpoint.accumulatedAmbiguousCreditSamples,
            physicalTrailingSilenceSamples: physicalTrailingSilenceSamples,
            sileroRawProbability: sileroDecision?.rawProbability,
            sileroSmoothedProbability: sileroDecision?.smoothedProbability,
            adaptivePhase: adaptiveFrame ? adaptiveLatestDetectorOutput?.phase.rawValue : nil,
            adaptiveSupportSeconds: adaptiveFrame ? adaptiveLatestDetectorOutput?.supportSeconds : nil,
            adaptiveCandidateStartSample: adaptiveFrame ? adaptiveCandidateStartSample : nil,
            shadowDspFloorDb: adaptiveShadowOutput?.floorDb,
            shadowDspEvidence: adaptiveShadowOutput?.evidence.rawValue,
            adaptiveRescueAttempted: (adaptiveFrame && adaptiveRescueAttempted) ? true : nil,
            effectiveEvidence: continuousTestPolicy ? effectiveEvidence.rawValue : nil,
            shadowPromotion: continuousTestPolicy ? shadowPromotion : nil,
            quietRunSamples: continuousTestPolicy ? pauseQuietRunSamples : nil
        )
        telemetrySequence &+= 1
        sink.frame(record)
    }

    private func qualifyEndpointEvidence(
        _ evidence: StreamingEndpointEvidence,
        classifiedEvidence: StreamingEndpointEvidence,
        frameDb: Double,
        frameLength: Int,
        frameDuration: Double,
        previousState: StreamingEndpointState
    ) -> (evidence: StreamingEndpointEvidence, state: String) {
        guard utteranceRelativeResetEnabled else {
            return (evidence, "disabled")
        }

        var qualifiedEvidence = evidence
        var qualificationState = utteranceReferenceEstablished ? "established" : "establishing"
        if isResetQualifyingEvidence(evidence),
           utteranceReferenceEstablished,
           let referenceDb = utteranceLevelReferenceDb,
           referenceDb - frameDb > utteranceResetMarginDb {
            qualifiedEvidence = .ambiguous
            qualificationState = "stripped"
        }

        if !isResetQualifyingEvidence(classifiedEvidence) {
            utteranceLevelRaiseEvidenceSamples = 0
            utteranceLevelRaiseCandidateMaxDb = nil
        }
        updateUtteranceLevelReference(
            classifiedEvidence: classifiedEvidence,
            endpointEvidence: evidence,
            frameDb: frameDb,
            frameLength: frameLength,
            frameDuration: frameDuration,
            previousState: previousState
        )
        if qualificationState != "stripped" {
            qualificationState = utteranceReferenceEstablished ? "established" : "establishing"
        }
        return (qualifiedEvidence, qualificationState)
    }

    private func updateUtteranceLevelReference(
        classifiedEvidence: StreamingEndpointEvidence,
        endpointEvidence: StreamingEndpointEvidence,
        frameDb: Double,
        frameLength: Int,
        frameDuration: Double,
        previousState: StreamingEndpointState
    ) {
        guard isResetQualifyingEvidence(classifiedEvidence) else { return }

        if !utteranceReferenceEstablished {
            guard previousState != .idle || endpointEvidence == .strong else { return }
            let windowSamplesToAdd = utteranceEstablishEvidenceSamples < utteranceEstablishSamples
                ? min(frameLength, utteranceEstablishSamples - utteranceEstablishEvidenceSamples)
                : frameLength
            utteranceEstablishEvidenceSamples += frameLength
            if windowSamplesToAdd > 0 {
                utteranceEstablishmentLevels.append(EstablishmentLevelSample(
                    frameDb: frameDb,
                    samples: windowSamplesToAdd
                ))
                utteranceEstablishmentWindowSamples += windowSamplesToAdd
                trimUtteranceEstablishmentWindow()
            }
            guard utteranceEstablishEvidenceSamples >= utteranceEstablishSamples,
                  let sustainedLevelDb = sustainedEstablishmentLevelDb() else {
                return
            }
            utteranceLevelMaximumDb = sustainedLevelDb
            utteranceLevelReferenceDb = sustainedLevelDb
            utteranceReferenceEstablished = true
            utteranceEstablishmentWindowSamples = 0
            utteranceEstablishmentLevels.removeAll(keepingCapacity: true)
            utteranceLevelRaiseEvidenceSamples = 0
            utteranceLevelRaiseCandidateMaxDb = nil
            return
        }

        guard let referenceDb = utteranceLevelReferenceDb else { return }
        // Only establishment and sustained raises can move the descent floor.
        let minimumReferenceDb = (utteranceLevelMaximumDb ?? referenceDb)
            - utteranceLevelDescentCapDb
        let descendedReferenceDb = max(
            minimumReferenceDb,
            referenceDb - utteranceLevelDescentDbPerSec * frameDuration
        )
        utteranceLevelReferenceDb = descendedReferenceDb

        guard frameDb > referenceDb else {
            utteranceLevelRaiseEvidenceSamples = 0
            utteranceLevelRaiseCandidateMaxDb = nil
            return
        }

        utteranceLevelRaiseEvidenceSamples += frameLength
        utteranceLevelRaiseCandidateMaxDb = max(
            utteranceLevelRaiseCandidateMaxDb ?? frameDb,
            frameDb
        )
        guard utteranceLevelRaiseEvidenceSamples >= utteranceLevelRaiseSustainSamples,
              let raisedReferenceDb = utteranceLevelRaiseCandidateMaxDb else {
            return
        }

        utteranceLevelMaximumDb = max(utteranceLevelMaximumDb ?? raisedReferenceDb, raisedReferenceDb)
        utteranceLevelReferenceDb = max(descendedReferenceDb, raisedReferenceDb)
        utteranceLevelRaiseEvidenceSamples = 0
        utteranceLevelRaiseCandidateMaxDb = nil
    }

    private func trimUtteranceEstablishmentWindow() {
        while utteranceEstablishmentWindowSamples > utteranceEstablishSamples,
              let firstSample = utteranceEstablishmentLevels.first {
            let excessSamples = utteranceEstablishmentWindowSamples - utteranceEstablishSamples
            if firstSample.samples <= excessSamples {
                utteranceEstablishmentWindowSamples -= firstSample.samples
                utteranceEstablishmentLevels.removeFirst()
            } else {
                var trimmedSample = firstSample
                trimmedSample.samples -= excessSamples
                utteranceEstablishmentLevels[0] = trimmedSample
                utteranceEstablishmentWindowSamples -= excessSamples
            }
        }
    }

    private func sustainedEstablishmentLevelDb() -> Double? {
        var classifiedSamples = 0
        // A startup crest with less than the raise dwell cannot define the seed.
        for sample in utteranceEstablishmentLevels.sorted(by: { $0.frameDb > $1.frameDb }) {
            classifiedSamples += sample.samples
            if classifiedSamples >= utteranceLevelRaiseSustainSamples {
                return sample.frameDb
            }
        }
        return nil
    }

    private func isResetQualifyingEvidence(_ evidence: StreamingEndpointEvidence) -> Bool {
        evidence == .strong || evidence == .continuing
    }

    // Adaptive frames pass the shadow DSP floor so peak-above-floor bookkeeping (retained gap,
    // trailing silence, accumulator) sees real levels. Silero frames pass nil.
    private func sileroGateOutput(evidence: VADEvidence, floorDb: Double? = nil) -> VADGateOutput {
        VADGateOutput(
            isSpeech: evidence == .strong || evidence == .continuing,
            evidence: evidence,
            speechShaped: false,
            thresholdDb: 0,
            continuationThresholdDb: 0,
            silenceThresholdDb: 0,
            floorDb: floorDb,
            floorConverged: false,
            dynamicsSpreadDb: nil,
            shortSpreadDb: nil,
            highBandRatioDb: nil,
            isLoudRegime: false,
            didReanchor: false,
            didCompletePriming: false,
            primingDurationSeconds: 0,
            primingEndedAtCap: false
        )
    }

    // Splits the analysis frame into contiguous 20 ms subframes and measures each one. The high-pass
    // filter is stateful and runs once per sample, so the combined high-band RMS matches a whole-frame
    // measurement. Subframe values feed only the whisper detector.
    private func measureAdaptiveSubframes(_ frame: [Float]) -> (subframes: [AdaptiveSubframe], highBandRms: Float) {
        var subframes: [AdaptiveSubframe] = []
        subframes.reserveCapacity((frame.count + Self.adaptiveSubframeSamples - 1) / Self.adaptiveSubframeSamples)
        var highBandPowerSum: Float = 0
        var start = 0
        while start < frame.count {
            let count = min(Self.adaptiveSubframeSamples, frame.count - start)
            let slice = Array(frame[start..<(start + count)])
            let rms = AudioMath.dcCorrectedRMS(slice)
            let highBandRms = whisperAnalysisHpf.rms(slice)
            subframes.append(AdaptiveSubframe(
                startSamples: start,
                sampleCount: count,
                rms: rms,
                highBandRms: highBandRms
            ))
            highBandPowerSum += highBandRms * highBandRms * Float(count)
            start += count
        }
        let frameHighBandRms = frame.isEmpty ? 0 : sqrt(highBandPowerSum / Float(frame.count))
        return (subframes, frameHighBandRms)
    }

    // Runs the whisper detector once per subframe on the latest smoothed Silero evidence. It returns the
    // strongest subframe evidence so the endpoint still receives one value per callback.
    private func runAdaptiveDetector(
        subframes: [AdaptiveSubframe],
        frameStartSamples: Int,
        sileroEvidence: VADEvidence?,
        endpointActive: Bool,
        endpointOnsetPending: Bool,
        floorDb: Double?,
        alternativeOnsetEligible: Bool
    ) -> VADEvidence {
        guard let whisperDetector else { return .silence }
        var selected = VADEvidence.silence
        for subframe in subframes {
            let subframeStartSamples = frameStartSamples + subframe.startSamples
            let frameDb = Double(AudioMath.dbFromRms(subframe.rms))
            let highBandRatioDb = subframe.rms > 1e-10
                ? Double(AudioMath.dbFromRms(subframe.highBandRms / subframe.rms))
                : -100.0
            let output = whisperDetector.process(
                sourceOffsetSeconds: Double(subframeStartSamples) / 16_000.0,
                durationSeconds: Double(subframe.sampleCount) / 16_000.0,
                frameDb: frameDb,
                highBandRatioDb: highBandRatioDb,
                sileroEvidence: sileroEvidence,
                endpointActive: endpointActive,
                floorDb: floorDb,
                alternativeOnsetEligible: alternativeOnsetEligible
            )
            adaptiveLatestDetectorOutput = output
            // Candidate and onset times are session-timeline seconds; store them as session samples.
            // The candidate start is state, so the latest subframe decides it.
            adaptiveCandidateStartSample = output.candidateStartSeconds.map { Int(($0 * 16_000.0).rounded()) }
            // Only Silero votes (normal lock) and fresh whisper witnesses reach the endpoint. A
            // provisional candidate or bridge-only frame keeps its source range through retention.
            var evidence = Self.adaptiveEndpointVote(output)
            // A fresh confirmed whisper frame counts as strong only while the endpoint is still in onset.
            if evidence == .continuing, output.phase == .whisper, endpointOnsetPending {
                evidence = .strong
            }
            if Self.adaptiveEvidenceRank(evidence) > Self.adaptiveEvidenceRank(selected) {
                selected = evidence
            }
        }
        if adaptiveLatestDetectorOutput?.phase == .idle {
            // A rejected or finished candidate releases its protected window without marking speech.
            // Retention pins survive idle so they accumulate across idle frames; clearRetainedGap releases them.
            adaptiveProtectedSourceSpans.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
        }
        adaptiveSelectedEvidence = selected
        return selected
    }

    // Alternative onset callback contrast above the shadow floor. Per callback, open utterance only.
    private static let alternativeOnsetContrastDb = 10.0

    // Open-utterance rescue bounds. The margin matches the shadow peak-contrast gate; the window is 500 ms.
    private static let rescueMarginDb = 8.0
    private static let rescueSpreadDb = 5.0
    private static let rescueWindowSamples = 8_000
    private static let rescueHistoryCapacity = 64

    // A silent whisper callback may vote continuing while an open utterance is well above the shadow floor
    // and its level still varies. Only speechActive or endPending qualifies, never onsetPending. The vote is
    // never strong and still goes through qualification and the Test quiet veto. History is cleared on
    // idle, finalize, cap, reset, fallback, discontinuity and reanchor, which also abstains that callback.
    private func applyAdaptiveRescue(
        detected: VADEvidence,
        callbackDb: Double,
        startSamples: Int,
        endSamples: Int,
        shadow: VADGateOutput,
        utteranceOpen: Bool,
        withinUtteranceContext: Bool
    ) -> VADEvidence {
        guard utteranceOpen else {
            adaptiveRescueLevels.removeAll(keepingCapacity: true)
            adaptiveSelectedEvidence = detected
            return detected
        }
        let contiguous = adaptiveRescueLevels.last.map { $0.endSamples == startSamples } ?? true
        if !contiguous || shadow.didReanchor || !callbackDb.isFinite {
            adaptiveRescueLevels.removeAll(keepingCapacity: true)
        }
        if callbackDb.isFinite {
            if adaptiveRescueLevels.count >= Self.rescueHistoryCapacity {
                adaptiveRescueLevels.removeFirst()
            }
            adaptiveRescueLevels.append(AdaptiveRescueLevel(endSamples: endSamples, frameDb: callbackDb))
        }
        guard withinUtteranceContext,
              !shadow.didReanchor,
              callbackDb.isFinite,
              detected == .silence,
              shadow.evidence == .strong || shadow.evidence == .continuing,
              let floorDb = shadow.floorDb, floorDb.isFinite,
              callbackDb >= floorDb + Self.rescueMarginDb else {
            adaptiveSelectedEvidence = detected
            return detected
        }
        let windowStart = endSamples - Self.rescueWindowSamples
        var lowestDb = Double.infinity
        var highestDb = -Double.infinity
        for level in adaptiveRescueLevels where level.endSamples > windowStart && level.endSamples <= endSamples {
            lowestDb = min(lowestDb, level.frameDb)
            highestDb = max(highestDb, level.frameDb)
        }
        guard highestDb - lowestDb >= Self.rescueSpreadDb else {
            adaptiveSelectedEvidence = detected
            return detected
        }
        adaptiveRescueAttempted = true
        adaptiveSelectedEvidence = .continuing
        return .continuing
    }

    // Normal-lock output carries Silero evidence; whisper output votes only when the witness is fresh.
    private static func adaptiveEndpointVote(_ output: VADWhisperDetectorOutput) -> VADEvidence {
        if output.phase == .normal || output.freshVote {
            return output.selectedEvidence
        }
        return .silence
    }

    private static func adaptiveEvidenceRank(_ evidence: VADEvidence) -> Int {
        switch evidence {
        case .strong: return 3
        case .continuing: return 2
        case .ambiguous: return 1
        case .silence: return 0
        }
    }

    private func resetUtteranceLevelReference() {
        utteranceLevelReferenceDb = nil
        utteranceLevelMaximumDb = nil
        utteranceEstablishEvidenceSamples = 0
        utteranceEstablishmentWindowSamples = 0
        utteranceEstablishmentLevels.removeAll(keepingCapacity: true)
        utteranceReferenceEstablished = false
        utteranceLevelRaiseEvidenceSamples = 0
        utteranceLevelRaiseCandidateMaxDb = nil
    }

    private func trackIdleGapFrame(
        frameDb: Double,
        frameStartSamples: Int,
        frameLength: Int,
        output: VADGateOutput
    ) {
        guard telemetrySink != nil else { return }
        if idleGapRunSamples == 0 {
            idleGapStartSessionSamples = frameStartSamples
        }
        idleGapRunSamples += frameLength
        idleGapEndSessionSamples = frameStartSamples + frameLength
        guard let floorDb = output.floorDb else { return }

        if frameDb >= floorDb + SharedConfig.Defaults.streamVadIdleGapEvidenceAboveFloorDbDefault {
            idleGapEvidenceAboveFloor5Samples += frameLength
        }
        if let currentPeak = idleGapPeakLevelDb, frameDb <= currentPeak { return }
        idleGapPeakLevelDb = frameDb
        idleGapFloorDbAtPeak = floorDb
        idleGapStrongThresholdDbAtPeak = output.thresholdDb
        idleGapContinuationThresholdDbAtPeak = output.continuationThresholdDb
    }

    private func finishIdleGapRun() {
        defer { resetIdleGapRun() }
        let durationMs = Double(idleGapRunSamples) / 16.0
        guard durationMs >= SharedConfig.Defaults.streamVadIdleGapMinimumSecondsDefault * 1_000.0,
              let peakLevelDb = idleGapPeakLevelDb,
              let floorDbAtPeak = idleGapFloorDbAtPeak,
              peakLevelDb - floorDbAtPeak >= SharedConfig.Defaults.streamVadIdleGapPeakAboveFloorDbDefault,
              let strongThresholdDbAtPeak = idleGapStrongThresholdDbAtPeak,
              let continuationThresholdDbAtPeak = idleGapContinuationThresholdDbAtPeak else {
            return
        }

        let evidenceAboveFloor5Ms = Double(idleGapEvidenceAboveFloor5Samples) / 16.0
        telemetrySink?.event(VADTelemetryEvent(
            kind: .discard,
            reason: "idle_gap",
            timestampMs: Double(sessionElapsedSamples) / 16.0,
            wallTimestampMs: Date().timeIntervalSince1970 * 1_000.0,
            sourceStartSample: idleGapStartSessionSamples,
            sourceEndSample: idleGapEndSessionSamples,
            metadata: [
                "durationMs": durationMs,
                "peakLevelDbFS": peakLevelDb,
                "floorDbFSAtPeak": floorDbAtPeak,
                "strongThresholdDbFSAtPeak": strongThresholdDbAtPeak,
                "continuationThresholdDbFSAtPeak": continuationThresholdDbAtPeak,
                "evidenceAboveFloor5Ms": evidenceAboveFloor5Ms
            ]
        ))
        FileLogger.shared.debug(.audio, "Chunk splitter: reported never-onset idle gap",
                                payload: ["durationMs": durationMs,
                                          "peakLevelDbFS": peakLevelDb,
                                          "evidenceAboveFloor5Ms": evidenceAboveFloor5Ms])
    }

    private func resetIdleGapRun() {
        idleGapRunSamples = 0
        idleGapStartSessionSamples = nil
        idleGapEndSessionSamples = nil
        idleGapPeakLevelDb = nil
        idleGapFloorDbAtPeak = nil
        idleGapStrongThresholdDbAtPeak = nil
        idleGapContinuationThresholdDbAtPeak = nil
        idleGapEvidenceAboveFloor5Samples = 0
    }

    private func recordDiscard(
        samples: Int,
        reason: String,
        sourceStartSample: Int?,
        sourceEndSample: Int?,
        sourceSpans: [SourceSampleSpan]? = nil
    ) {
        if let sourceSpans, !sourceSpans.isEmpty {
            for span in sourceSpans {
                insertSourceSpan(span, to: &discardedSourceSpans)
            }
        } else if let sourceStartSample, let sourceEndSample, sourceEndSample > sourceStartSample {
            insertSourceSpan(
                SourceSampleSpan(startSample: sourceStartSample, endSample: sourceEndSample),
                to: &discardedSourceSpans
            )
        }
        telemetrySink?.event(VADTelemetryEvent(
            kind: .discard,
            samples: samples,
            reason: reason,
            timestampMs: Double(sessionElapsedSamples) / 16.0,
            wallTimestampMs: Date().timeIntervalSince1970 * 1_000.0,
            sourceStartSample: sourceStartSample,
            sourceEndSample: sourceEndSample
        ))
    }

    /// Process one frame into the continuous pending chunk buffer.
    func process(frame: [Float], frameLength: Int) -> VADEmission? {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }

        sessionElapsedSamples += frameLength
        let frameStartSamples = sessionElapsedSamples - frameLength
        let analysisFrame = analysisHpf?.process(frame) ?? frame
        let analysisRms = AudioMath.dcCorrectedRMS(analysisFrame)
        let frameDb = Double(AudioMath.dbFromRms(analysisRms))
        let adjacentStepDb = previousFrameDbForClassification.map { abs(frameDb - $0) }
        previousFrameDbForClassification = frameDb
        let previousGateEvidence = gate.snapshot.evidence
        lastFrameDb = frameDb
        pendingEmissionSummary = nil
        let frameDuration = Double(frameLength) / 16_000.0
        let previousEndpointState = endpoint.state
        // Per-callback: set only when the open-utterance rescue votes on this callback.
        adaptiveRescueAttempted = false
        let withinUtteranceContext = previousEndpointState == .speechActive
            || previousEndpointState == .endPending
        // Model evidence runs first. A classifier fault switches to DSP before this frame's
        // DSP measurements, so the failing frame is processed exactly once.
        var sileroDecision: SileroEvidenceDecision?
        var usesSileroEvidence = false
        if isClassifierEffective, let sileroClassifier {
            do {
                try sileroClassifier.append(samples: frame)
                for probability in sileroClassifier.takeNewProbabilities() {
                    sileroDecision = sileroEvidenceProcessor.consume(probability)
                }
                sileroDecision = sileroEvidenceProcessor.latestDecision
                usesSileroEvidence = true
            } catch {
                fallBackToDSP(error: error)
            }
        }
        let usesAdaptiveEvidence = usesSileroEvidence && (requestedVADSource == .adaptive || requestedVADSource == .test)

        // Adaptive measures 20 ms subframes; the stateful high-pass runs once per sample.
        let adaptiveSubframes: [AdaptiveSubframe]
        let highBandRms: Float
        if usesAdaptiveEvidence {
            let measured = measureAdaptiveSubframes(analysisFrame)
            adaptiveSubframes = measured.subframes
            highBandRms = measured.highBandRms
        } else {
            adaptiveSubframes = []
            highBandRms = whisperAnalysisHpf.rms(analysisFrame)
        }
        let highBandRatioDb = analysisRms > 1e-10
            ? Double(AudioMath.dbFromRms(highBandRms / analysisRms))
            : -100.0

        // The DSP gate runs as a shadow for Adaptive: its votes never count as evidence. Its floor
        // and strong or continuing vote only gate the alternative onset path (see alternativeOnsetEligible).
        let gateOutput: VADGateOutput?
        let output: VADGateOutput
        if usesAdaptiveEvidence {
            let shadow = gate.process(
                frameDb: frameDb,
                frameDuration: frameDuration,
                highBandRatioDb: highBandRatioDb,
                withinUtteranceContext: withinUtteranceContext
            )
            gateOutput = shadow
            adaptiveShadowOutput = shadow
            // Alternative onset is for cold starts only: the endpoint must be idle or hold a
            // provisional onset. Open utterances and endPending are excluded because the
            // detector's own whisperActive/candidate/preference guards cover them. The callback
            // must sit at least alternativeOnsetContrastDb above a finite shadow floor, and the
            // shadow must vote strong or continuing without a reanchor.
            let alternativeOnsetEligible = (previousEndpointState == .idle || previousEndpointState == .onsetPending)
                && !shadow.didReanchor
                && frameDb.isFinite
                && (shadow.evidence == .strong || shadow.evidence == .continuing)
                && (shadow.floorDb.map { $0.isFinite && frameDb >= $0 + Self.alternativeOnsetContrastDb } ?? false)
            let detected = runAdaptiveDetector(
                subframes: adaptiveSubframes,
                frameStartSamples: frameStartSamples,
                sileroEvidence: sileroDecision?.evidence,
                endpointActive: previousEndpointState != .idle,
                endpointOnsetPending: previousEndpointState == .onsetPending,
                floorDb: shadow.floorDb,
                alternativeOnsetEligible: alternativeOnsetEligible
            )
            let selected = applyAdaptiveRescue(
                detected: detected,
                callbackDb: frameDb,
                startSamples: frameStartSamples,
                endSamples: sessionElapsedSamples,
                shadow: shadow,
                utteranceOpen: previousEndpointState != .idle,
                withinUtteranceContext: withinUtteranceContext
            )
            output = sileroGateOutput(evidence: selected, floorDb: shadow.floorDb)
        } else if usesSileroEvidence {
            gateOutput = nil
            adaptiveShadowOutput = nil
            output = sileroGateOutput(evidence: sileroDecision?.evidence ?? .silence)
        } else {
            let dspOutput = gate.process(
                frameDb: frameDb,
                frameDuration: frameDuration,
                highBandRatioDb: highBandRatioDb,
                withinUtteranceContext: withinUtteranceContext
            )
            gateOutput = dspOutput
            adaptiveShadowOutput = nil
            output = dspOutput
        }
        // The gate owns floor tracking and boundary bookkeeping in DSP and Adaptive.
        // Silero bypasses it.
        if let gateOutput {
            if gateOutput.didCompletePriming {
                telemetrySink?.event(VADTelemetryEvent(
                    kind: .primingComplete,
                    reason: gateOutput.primingEndedAtCap ? "duration_cap" : "quiet_floor_seed",
                    totalMs: gateOutput.primingDurationSeconds * 1_000.0
                ))
            }
            primingComplete = primingComplete || gateOutput.didCompletePriming

            let reanchorEvent = gateOutput.didReanchor
            _ = gate.takePendingReanchorEvent()
            if reanchorEvent {
                telemetrySink?.event(VADTelemetryEvent(kind: .reanchor, reason: "floor_moved"))
                if previousEndpointState == .speechActive || previousEndpointState == .endPending {
                    sawReanchorDuringUtterance = true
                }
            }
        }

        let frameIsInPendingGap = !continuousCoverageEnabled
            && endpointMachineEnabled
            && (previousEndpointState == .idle || previousEndpointState == .onsetPending)
        if frameIsInPendingGap {
            appendRetainedGapFrame(
                frame,
                startSamples: frameStartSamples,
                evidence: gateOutput == nil
                    ? output.evidence
                    : (output.isSpeech || output.speechShaped ? .continuing : output.evidence),
                frameDb: frameDb,
                floorDb: output.floorDb
            )
            if usesAdaptiveEvidence {
                protectAdaptiveDecisionWindow(
                    frameStartSample: frameStartSamples,
                    frameEndSample: frameStartSamples + frameLength
                )
            }
        } else {
            if accumulatorSampleCount == 0 {
                chunkStartSessionSamples = frameStartSamples
            }
            appendAccumulator(frame, sourceStartSample: frameStartSamples)
            chunkEndSessionSamples = frameStartSamples + frameLength
            if endpointMachineEnabled {
                accumulatorContainsUtteranceSamples = true
            }
            trackAccumulatorSpeechEvidence(frameDb: frameDb, floorDb: output.floorDb, output: output)
            bufferHighWaterSamples = max(bufferHighWaterSamples, accumulatorSampleCount)
        }
        // Test counts speech after the quiet override, further below.
        if !continuousTestPolicy, output.isSpeech {
            speechSamples += frameLength
            contiguousTrailingSilenceSamples = 0
            contiguousTrailingSilenceMinimumDb = nil
            if continuousCoverageEnabled {
                continuousUtteranceOpen = true
            }
        }

        var decision: StreamingEndpointDecision = .none
        // Test only: shadow promotion marker for this frame ("start" or "hold"), nil when not promoted.
        var shadowPromotionMarker: String?
        var endpointEvidence = StreamingEndpointEvidence(rawValue: output.evidence.rawValue) ?? .silence
        // Preserve gate-classified duration separately from endpoint remaps.
        let classifiedEvidence = endpointEvidence
        var qualificationState: String? = gateOutput == nil
            ? nil
            : (utteranceRelativeResetEnabled ? "establishing" : "disabled")
        var decisionSilenceSamples = endpoint.accumulatedSilenceSamples
        var decisionAmbiguousCreditSamples = 0.0
        if endpointMachineEnabled {
            let previousState = previousEndpointState
            if gateOutput != nil {
                let flatTerminatorStateEligible = previousState == .speechActive
                    || (loudFlatTerminatorActive && previousState == .endPending)
                let isLoudFlatFrame = loudFlatTerminateEnabled
                    && output.isLoudRegime
                    && flatTerminatorStateEligible
                    && output.dynamicsSpreadDb.map { $0 < loudFlatSpreadDb } == true
                    && output.shortSpreadDb.map { $0 < loudFlatSpreadDb } == true
                if isLoudFlatFrame {
                    if !loudFlatTerminatorActive {
                        loudFlatStreakStartSeconds = loudFlatStreakStartSeconds
                            ?? Double(frameStartSamples) / 16_000.0
                        loudFlatStreakMs += frameDuration * 1_000.0
                        if loudFlatStreakMs >= loudFlatTerminateSeconds * 1_000.0 {
                            loudFlatTerminatorActive = true
                            if endpointEvidence != .silence {
                                telemetrySink?.event(VADTelemetryEvent(
                                    kind: .flatTerminate,
                                    samples: Int(loudFlatStreakMs * 16.0),
                                    reason: "flat_spread",
                                    startMs: (loudFlatStreakStartSeconds ?? 0) * 1_000.0,
                                    endMs: Double(sessionElapsedSamples) / 16.0,
                                    endpointState: previousState.rawValue
                                ))
                            }
                        }
                    }
                    if loudFlatTerminatorActive {
                        if previousState != .endPending || output.evidence != .strong {
                            endpointEvidence = .silence
                        }
                    }
                } else {
                    loudFlatStreakMs = 0
                    loudFlatStreakStartSeconds = nil
                    loudFlatTerminatorActive = false
                }

                // Keep gate/floor evidence level-based; shape only controls the endpoint silence clock.
                if output.speechShaped, endpointEvidence == .silence {
                    endpointEvidence = .continuing
                }

                // Bound wind suppression to one short strong edge after a non-strong frame.
                let isTransientStrongGust = previousState == .endPending
                    && output.evidence == .strong
                    && previousGateEvidence != .strong
                    && !output.speechShaped
                    && adjacentStepDb.map {
                        $0 >= VADThresholdGate.adaptiveEndPendingWindDispersionDb
                    } == true
                    && output.dynamicsSpreadDb.map {
                        $0 >= VADThresholdGate.adaptiveEndPendingWindDispersionDb
                    } == true
                    && output.shortSpreadDb.map { $0 >= gate.effectiveFlatSpreadDb } == true
                    && frameDuration <= Self.maximumStrongGustFrameDurationSeconds
                if isTransientStrongGust {
                    // Only the first short, abrupt strong edge is suppressed; a sustained run passes.
                    endpointEvidence = .silence
                } else if previousState == .endPending,
                   output.shortSpreadDb != nil,
                   output.dynamicsSpreadDb != nil,
                   !output.speechShaped,
                   (endpointEvidence == .continuing || endpointEvidence == .ambiguous) {
                    endpointEvidence = .silence
                }

                let qualification = qualifyEndpointEvidence(
                    endpointEvidence,
                    classifiedEvidence: classifiedEvidence,
                    frameDb: frameDb,
                    frameLength: frameLength,
                    frameDuration: frameDuration,
                    previousState: previousState
                )
                endpointEvidence = qualification.evidence
                qualificationState = qualification.state
            }

            if continuousTestPolicy {
                // The quiet reference ingests this frame before its decision. Window speech uses pre-override evidence.
                ingestPauseWindows(
                    frame: frame,
                    frameLength: frameLength,
                    frameStartSamples: frameStartSamples,
                    frameSpeech: endpointEvidence == .strong || endpointEvidence == .continuing
                )
                // Shadow promotion follows the window ingest, so window speech keeps the model vote.
                let promotion = promoteShadowEvidence(
                    evidence: endpointEvidence,
                    shadow: usesAdaptiveEvidence ? gateOutput : nil,
                    frameDb: frameDb,
                    frameLength: frameLength,
                    frameEnd: sessionElapsedSamples,
                    onsetEligible: endpoint.state == .idle || endpoint.state == .onsetPending
                )
                endpointEvidence = promotion.evidence
                shadowPromotionMarker = promotion.marker
                // A reliable quiet frame overrides non-strong evidence to silence. Strong speech always survives.
                if let quietThresholdDb = pauseQuietThresholdDb, frameDb <= quietThresholdDb, endpointEvidence != .strong {
                    endpointEvidence = .silence
                }
            }

            // Retention frames keep their vote (endpointEvidence is unchanged) but are excluded from
            // the trailing-silence run, so trim and stop cannot cut them.
            if endpointEvidence == .silence && adaptiveLatestDetectorOutput?.retentionEvidence != true {
                contiguousTrailingSilenceSamples += frameLength
                contiguousTrailingSilenceMinimumDb = min(
                    contiguousTrailingSilenceMinimumDb ?? frameDb,
                    frameDb
                )
                if let floorDb = output.floorDb {
                    let peakAboveFloorDb = frameDb - floorDb
                    if contiguousTrailingSilencePeakAboveFloorDb.map({ peakAboveFloorDb > $0 }) ?? true {
                        contiguousTrailingSilencePeakAboveFloorDb = peakAboveFloorDb
                    }
                }
            } else {
                contiguousTrailingSilenceSamples = 0
                contiguousTrailingSilenceMinimumDb = nil
                contiguousTrailingSilencePeakAboveFloorDb = nil
            }

            let silenceBeforeDecision = endpoint.accumulatedSilenceSamples
            decision = endpoint.process(evidence: endpointEvidence, durationSamples: frameLength)
            if loudFlatTerminatorActive && endpoint.state == .idle {
                loudFlatStreakMs = 0
                loudFlatStreakStartSeconds = nil
                loudFlatTerminatorActive = false
            }
            if case .finalizeUtterance = decision {
                decisionSilenceSamples = endpoint.lastDecisionSilenceSamples
                    ?? (silenceBeforeDecision + Double(frameLength))
                decisionAmbiguousCreditSamples = endpoint.lastDecisionAmbiguousCreditSamples ?? 0
            } else {
                decisionSilenceSamples = endpoint.accumulatedSilenceSamples
            }
            if previousState != endpoint.state {
                FileLogger.shared.debug(.audio, "Chunk splitter: \(previousState.rawValue) → \(endpoint.state.rawValue)")
            }
            if gateOutput != nil {
                gate.updateFloorTracking(
                    frameDb: frameDb,
                    duration: frameDuration,
                    machineIsIdle: previousState == .idle && endpoint.state == .idle,
                    machineIsEnding: previousState == .endPending || endpoint.state == .endPending
                )
            }

            if case .startUtterance = decision {
                utteranceQuietestStrongDb = nil
                silenceSamples = 0
            }
            if output.evidence == .strong, endpoint.state != .idle {
                utteranceQuietestStrongDb = min(utteranceQuietestStrongDb ?? frameDb, frameDb)
            }
        } else {
            if gateOutput != nil {
                gate.updateFloorTracking(
                    frameDb: frameDb,
                    duration: frameDuration,
                    machineIsIdle: accumulatorSampleCount == frameLength
                )
            }
            // Retention frames are pinned out of the trailing-silence run, so trim cannot cut them.
            // They still advance the endpoint silence counter, so finalization timing is unchanged.
            if continuousTestPolicy {
                ingestPauseWindows(
                    frame: frame,
                    frameLength: frameLength,
                    frameStartSamples: frameStartSamples,
                    frameSpeech: endpointEvidence == .strong || endpointEvidence == .continuing
                )
                let promotion = promoteShadowEvidence(
                    evidence: endpointEvidence,
                    shadow: usesAdaptiveEvidence ? gateOutput : nil,
                    frameDb: frameDb,
                    frameLength: frameLength,
                    frameEnd: sessionElapsedSamples,
                    onsetEligible: endpoint.state == .idle || endpoint.state == .onsetPending
                )
                endpointEvidence = promotion.evidence
                shadowPromotionMarker = promotion.marker
                if let quietThresholdDb = pauseQuietThresholdDb, frameDb <= quietThresholdDb, endpointEvidence != .strong {
                    endpointEvidence = .silence
                }
            } else if output.isSpeech {
                silenceSamples = 0
            } else {
                silenceSamples += frameLength
            }
            if output.isSpeech || adaptiveLatestDetectorOutput?.retentionEvidence == true {
                contiguousTrailingSilenceSamples = 0
                contiguousTrailingSilenceMinimumDb = nil
                contiguousTrailingSilencePeakAboveFloorDb = nil
            } else {
                contiguousTrailingSilenceSamples += frameLength
                contiguousTrailingSilenceMinimumDb = min(
                    contiguousTrailingSilenceMinimumDb ?? frameDb,
                    frameDb
                )
                if let floorDb = output.floorDb {
                    let peakAboveFloorDb = frameDb - floorDb
                    if contiguousTrailingSilencePeakAboveFloorDb.map({ peakAboveFloorDb > $0 }) ?? true {
                        contiguousTrailingSilencePeakAboveFloorDb = peakAboveFloorDb
                    }
                }
            }
            decisionSilenceSamples = Double(silenceSamples)
            if !continuousTestPolicy, silenceSamples >= silenceThresholdSamples {
                decision = .finalizeUtterance(kind: .endpoint)
                silenceSamples = 0
            }
        }

        // Test continuous coverage: speech and the silence run count post-override. The cap goes first,
        // then the decision opens or finalizes the utterance. A cap emission defers a same-frame finalize.
        // Adaptive has no block here: its onset logic runs below, and its cut is armed at finalize.
        var continuousEmission: VADEmission?
        if continuousTestPolicy {
            let frameIsSpeech = endpointEvidence == .strong || endpointEvidence == .continuing
            if frameIsSpeech {
                speechSamples += frameLength
                continuousSpeechSinceCut += frameLength
                continuousSilenceRunSamples = 0
            } else {
                continuousSilenceRunSamples += frameLength
            }
            continuousEmission = enforceContinuousCap()
            if endpointMachineEnabled {
                if case .startUtterance = decision {
                    continuousUtteranceOpen = true
                } else if case .finalizeUtterance = decision, continuousEmission == nil {
                    continuousEmission = continuousFinalizeUtterance(
                        previousEndpointState: previousEndpointState.rawValue
                    )
                }
            } else if frameIsSpeech {
                silenceSamples = 0
                continuousUtteranceOpen = true
            } else {
                silenceSamples += frameLength
                if continuousUtteranceOpen, silenceSamples >= silenceThresholdSamples, continuousEmission == nil {
                    continuousEmission = continuousFinalizeUtterance(previousEndpointState: endpoint.state.rawValue)
                }
            }
            // Quiet pause cut: only after activity and a full quiet run, and only when no cut has happened yet
            // in this frame. It does not consult the endpoint or the speech minimum.
            if continuousEmission == nil, pauseActivityEndSample != nil,
               pauseQuietRunSamples >= continuousQuietCutRunSamples {
                continuousEmission = continuousQuietPauseEmission()
            }
        }

        recordTelemetryFrame(
            output: output,
            sourceStartSample: frameStartSamples,
            sourceEndSample: sessionElapsedSamples,
            frameDuration: frameDuration,
            previousEndpointState: previousEndpointState,
            decision: decision,
            decisionSilenceSamples: Int(decisionSilenceSamples.rounded()),
            qualificationState: qualificationState,
            physicalTrailingSilenceSamples: contiguousTrailingSilenceSamples,
            sileroDecision: sileroDecision,
            usesSileroEvidence: usesSileroEvidence,
            effectiveEvidence: endpointEvidence,
            shadowPromotion: shadowPromotionMarker
        )
        if case .finalizeUtterance = decision {
            resetUtteranceLevelReference()
        } else if previousEndpointState == .onsetPending && endpoint.state == .idle {
            resetUtteranceLevelReference()
        }
        // Adaptive continuous coverage: a confirmed onset sends the armed prefix; the onset stays buffered.
        if continuousCoverageEnabled, !continuousTestPolicy {
            if endpointMachineEnabled {
                // The first idle->onsetPending frame starts the candidate. A rejection releases the
                // candidate only; an armed cut is never touched here.
                if previousEndpointState == .idle, endpoint.state == .onsetPending {
                    onsetPendingStartSample = frameStartSamples
                } else if previousEndpointState == .onsetPending, endpoint.state == .idle {
                    onsetPendingStartSample = nil
                    adaptiveCandidateStartSample = nil
                }
            }
            let isOnset: Bool
            let candidateStart: Int
            if endpointMachineEnabled {
                if case .startUtterance = decision {
                    isOnset = true
                } else {
                    isOnset = false
                }
                // A resumed onset starts at its tracked onsetPending frame; a direct onset at this frame.
                let trackedStart = previousEndpointState == .onsetPending ? onsetPendingStartSample : nil
                candidateStart = trackedStart ?? frameStartSamples
            } else {
                // Legacy clock: the first resumed speech frame is the onset.
                isOnset = output.isSpeech
                candidateStart = frameStartSamples
            }
            if isOnset {
                onsetPendingStartSample = nil
            }
            if isOnset, pendingCutSamples != nil {
                continuousEmission = splitContinuousAtOnset(candidateStartSample: candidateStart)
            }
        }
        if endpointMachineEnabled {
            if continuousTestPolicy,
               previousEndpointState == .onsetPending,
               endpoint.state == .idle {
                // A rejected onset releases its candidate; an open utterance is not touched.
                adaptiveCandidateStartSample = nil
            }
            if case .startUtterance = decision {
                if !continuousCoverageEnabled {
                    moveRetainedGapToAccumulator()
                    finishIdleGapRun()
                }
                accumulatorContainsUtteranceSamples = true
                telemetrySink?.event(VADTelemetryEvent(
                    kind: .startUtterance,
                    samples: accumulatorSampleCount
                ))
            } else if !continuousCoverageEnabled,
                      gateOutput != nil,
                      previousEndpointState == .idle,
                      endpoint.state == .idle {
                trackIdleGapFrame(
                    frameDb: frameDb,
                    frameStartSamples: frameStartSamples,
                    frameLength: frameLength,
                    output: output
                )
            }
        }

        if case .finalizeUtterance(let kind) = decision {
            if gateOutput != nil {
                gate.noteUtteranceEnded(
                    quietestStrongDb: utteranceQuietestStrongDb,
                    trailingSilenceDb: contiguousTrailingSilenceMinimumDb
                )
            }
            if sawReanchorDuringUtterance {
                FileLogger.shared.debug(.audio, "Chunk splitter kept utterance after mid-utterance re-anchor",
                                        payload: ["quietestStrongDb": utteranceQuietestStrongDb ?? NSNull(),
                                                  "floorDb": gate.snapshot.floorDb ?? NSNull()])
            }
            utteranceQuietestStrongDb = nil
            sawReanchorDuringUtterance = false
            if continuousTestPolicy {
                // The Test block above decides the cut, after the cap.
            } else if continuousCoverageEnabled {
                armContinuousCut(reason: kind.rawValue, previousEndpointState: previousEndpointState.rawValue)
            } else if accumulatorSampleCount < minChunkSamples || speechSamples < minSpeechSamples {
                telemetrySink?.event(VADTelemetryEvent(
                    kind: .outcome,
                    samples: accumulatorSampleCount,
                    reason: "below_minimums_held",
                    speechMs: Double(speechSamples) / 16.0,
                    totalMs: Double(accumulatorSampleCount) / 16.0,
                    endpointState: previousEndpointState.rawValue
                ))
                FileLogger.shared.info(.audio, "Chunk splitter: finalize held below minimum chunk gates",
                                       payload: ["sampleCount": accumulatorSampleCount,
                                                 "speechSamples": speechSamples])
            } else {
                let silenceMs = decisionSilenceSamples / 16.0
                let totalMs = Double(accumulatorSampleCount) / 16.0
                let speechMs = Double(speechSamples) / 16.0
                FileLogger.shared.info(.audio, "Chunk splitter: \(kind.rawValue) → emit",
                                       payload: ["silenceMs": silenceMs,
                                                 "totalMs": totalMs,
                                                 "speechMs": speechMs,
                                                 "sampleCount": accumulatorSampleCount])
                return emit(
                    reason: kind.rawValue,
                    silenceMs: silenceMs,
                    speechMs: speechMs,
                    endpointState: previousEndpointState.rawValue,
                    trimToPostRoll: true,
                    weightedSilenceCreditMs: decisionAmbiguousCreditSamples / 16.0,
                    physicalTrailingSilenceMs: Double(contiguousTrailingSilenceSamples) / 16.0
                )
            }
        }

        let retainedGapLimit = vadSilenceFilteringEnabled && endpointMachineEnabled
            && !accumulatorContainsUtteranceSamples
            ? max(maxNoiseSamples, vadSilenceFilteringPreRollSamples)
            : maxNoiseSamples
        if !continuousCoverageEnabled,
           endpointMachineEnabled,
           (endpoint.state == .idle || endpoint.state == .onsetPending),
           retainedGapBuffer.count > retainedGapLimit {
            if vadSilenceFilteringEnabled,
               !accumulatorContainsUtteranceSamples,
               !retainedGapHasLocalSpeechEvidence {
                filterRetainedGapToPreRollAndSpeechEvidence()
                if retainedGapBuffer.isEmpty {
                    clearRetainedGap()
                }
            } else if !retainedGapHasSpeechEvidence {
                // Undecided candidate evidence keeps the gap until its onset decision resolves. Retention
                // pins do not block shedding, so an overflowing idle gap stays bounded.
                if adaptiveProtectedSourceSpans.isEmpty {
                    shedRetainedGap()
                }
            } else {
                moveRetainedGapToAccumulator()
            }
        } else if !continuousCoverageEnabled,
                  !endpointMachineEnabled,
                  endpoint.state == .idle,
                  accumulatorSampleCount > maxNoiseSamples,
                  speechSamples < minimumVoiceEvidenceToRetainSamples,
                  !accumulatorHasPlausibleSpeech {
            recordDiscard(
                samples: accumulatorSampleCount,
                reason: "noise_guard",
                sourceStartSample: chunkStartSessionSamples,
                sourceEndSample: chunkEndSessionSamples,
                sourceSpans: accumulatorSourceSpans
            )
            clearAccumulator()
            chunkStartSessionSamples = nil
            speechSamples = 0
            silenceSamples = 0
            contiguousTrailingSilenceSamples = 0
            contiguousTrailingSilenceMinimumDb = nil
            contiguousTrailingSilencePeakAboveFloorDb = nil
            bufferHighWaterSamples = 0
            FileLogger.shared.debug(.audio, "Chunk splitter: shed voiceless pending audio")
            return nil
        }

        diagnosticElapsed += frameDuration
        if diagnosticElapsed >= 1.0 {
            diagnosticElapsed = 0
            if gateOutput != nil {
                let snapshot = gate.snapshot
                FileLogger.shared.debug(.audio, "Chunk splitter summary", payload: [
                    "state": endpoint.state.rawValue,
                    "floorDb": snapshot.floorDb ?? snapshot.thresholdDb,
                    "onsetDb": snapshot.thresholdDb,
                    "continueDb": snapshot.continuationThresholdDb,
                    "silenceDb": snapshot.silenceThresholdDb,
                    "noSilenceS": gate.secondsSinceSilenceEvidence,
                    "silenceMs": Double(endpoint.accumulatedSilenceSamples) / 16.0,
                    "resumeMs": Double(endpoint.resumeEvidenceSamples) / 16.0,
                    "bufferHighWaterSamples": bufferHighWaterSamples
                ])
            }
        }
        if continuousCoverageEnabled, !continuousTestPolicy, continuousEmission == nil {
            continuousEmission = enforceContinuousCap()
        }
        return continuousEmission
    }

    private var accumulatorSampleCount: Int {
        accumulator.count + spilledSampleCount
    }

    private func appendRetainedGapFrame(
        _ samples: [Float],
        startSamples: Int,
        evidence: VADEvidence,
        frameDb: Double,
        floorDb: Double?
    ) {
        if retainedGapBuffer.isEmpty {
            retainedGapStartSessionSamples = startSamples
        }
        retainedGapBuffer.append(contentsOf: samples)
        appendSourceSpan(
            SourceSampleSpan(startSample: startSamples, endSample: startSamples + samples.count),
            to: &retainedGapSourceSpans
        )
        if let floorDb {
            let peakAboveFloorDb = frameDb - floorDb
            if retainedGapPeakAboveFloorDb.map({ peakAboveFloorDb > $0 }) ?? true {
                retainedGapPeakAboveFloorDb = peakAboveFloorDb
            }
            if vadSilenceFilteringEnabled,
               peakAboveFloorDb >= SharedConfig.Defaults.streamVadGapSpeechPeakAboveFloorDbDefault {
                appendSourceSpan(
                    SourceSampleSpan(startSample: startSamples, endSample: startSamples + samples.count),
                    to: &retainedGapSpeechEvidenceSourceSpans
                )
            }
        }
        if evidence == .strong || evidence == .continuing {
            retainedGapEvidenceSamples += samples.count
            if vadSilenceFilteringEnabled {
                appendSourceSpan(
                    SourceSampleSpan(startSample: startSamples, endSample: startSamples + samples.count),
                    to: &retainedGapSpeechEvidenceSourceSpans
                )
            }
        }
        bufferHighWaterSamples = max(
            bufferHighWaterSamples,
            accumulatorSampleCount + retainedGapBuffer.count
        )
    }

    private var retainedGapHasSpeechEvidence: Bool {
        if retainedGapHasLocalSpeechEvidence { return true }
        // A held, VAD-accepted accumulator remains part of the un-emitted span.
        return accumulatorHasSpeechEvidence
    }

    private var retainedGapHasLocalSpeechEvidence: Bool {
        if retainedGapEvidenceSamples > 0 { return true }
        if vadSilenceFilteringEnabled && !retainedGapSpeechEvidenceSourceSpans.isEmpty { return true }
        if let retainedGapPeakAboveFloorDb,
           retainedGapPeakAboveFloorDb >= SharedConfig.Defaults.streamVadGapSpeechPeakAboveFloorDbDefault {
            return true
        }
        return false
    }

    private var accumulatorHasPlausibleSpeech: Bool {
        if accumulatorHasSpeechEvidence { return true }
        return accumulatorPeakAboveFloorDb.map {
            $0 >= SharedConfig.Defaults.streamVadGapSpeechPeakAboveFloorDbDefault
        } ?? false
    }

    private func trackAccumulatorSpeechEvidence(
        frameDb: Double,
        floorDb: Double?,
        output: VADGateOutput
    ) {
        accumulatorHasSpeechEvidence = accumulatorHasSpeechEvidence
            || output.evidence == .strong
            || output.evidence == .continuing
            || output.speechShaped
        if let floorDb {
            let peakAboveFloorDb = frameDb - floorDb
            if accumulatorPeakAboveFloorDb.map({ peakAboveFloorDb > $0 }) ?? true {
                accumulatorPeakAboveFloorDb = peakAboveFloorDb
            }
        }
    }

    private func moveRetainedGapToAccumulator(applySilenceFiltering: Bool = true) {
        guard !retainedGapBuffer.isEmpty else { return }
        if applySilenceFiltering,
           vadSilenceFilteringEnabled,
           endpointMachineEnabled,
           !accumulatorContainsUtteranceSamples {
            filterRetainedGapToPreRollAndSpeechEvidence()
        }
        guard !retainedGapBuffer.isEmpty else {
            clearRetainedGap()
            return
        }
        if accumulatorSampleCount == 0 {
            chunkStartSessionSamples = retainedGapStartSessionSamples
        }
        accumulatorHasSpeechEvidence = accumulatorHasSpeechEvidence
            || retainedGapEvidenceSamples > 0
            || (vadSilenceFilteringEnabled && !retainedGapSpeechEvidenceSourceSpans.isEmpty)
        if vadSilenceFilteringEnabled, let lastRetainedSpan = retainedGapSourceSpans.last {
            chunkEndSessionSamples = lastRetainedSpan.endSample
        } else if let retainedGapStartSessionSamples {
            chunkEndSessionSamples = retainedGapStartSessionSamples + retainedGapBuffer.count
        }
        let gapStartSample = retainedGapStartSessionSamples
            ?? (sessionElapsedSamples - retainedGapBuffer.count)
        appendAccumulator(
            retainedGapBuffer,
            sourceStartSample: gapStartSample,
            sourceSpans: retainedGapSourceSpans
        )
        clearRetainedGap()
        bufferHighWaterSamples = max(bufferHighWaterSamples, accumulatorSampleCount)
    }

    private func filterRetainedGapToPreRollAndSpeechEvidence() {
        // The retained source spans exclude the previous emission's trimmed tail before that
        // emission is recorded; later spans come only from the advancing session clock.
        let gapSourceSpans = retainedGapSourceSpans.isEmpty
            ? [SourceSampleSpan(
                startSample: retainedGapStartSessionSamples
                    ?? (sessionElapsedSamples - retainedGapBuffer.count),
                endSample: (retainedGapStartSessionSamples
                    ?? (sessionElapsedSamples - retainedGapBuffer.count)) + retainedGapBuffer.count
            )]
            : retainedGapSourceSpans
        let preRollStartOffset = max(0, retainedGapBuffer.count - vadSilenceFilteringPreRollSamples)
        var preRollSpans: [SourceSampleSpan] = []
        var bufferOffset = 0
        for span in gapSourceSpans {
            let spanBufferEnd = bufferOffset + span.sampleCount
            let retainedBufferStart = max(bufferOffset, preRollStartOffset)
            if retainedBufferStart < spanBufferEnd {
                let sourceStart = span.startSample + retainedBufferStart - bufferOffset
                preRollSpans.append(SourceSampleSpan(
                    startSample: sourceStart,
                    endSample: span.endSample
                ))
            }
            bufferOffset = spanBufferEnd
        }

        var evidenceSpans = retainedGapSpeechEvidenceSourceSpans
        if evidenceSpans.isEmpty,
           retainedGapPeakAboveFloorDb.map({
               $0 >= SharedConfig.Defaults.streamVadGapSpeechPeakAboveFloorDbDefault
           }) == true {
            // The retained post-roll tail has only aggregate peak evidence, so keep it whole.
            evidenceSpans = gapSourceSpans
        }
        // Protected spans are undecided, not speech, so they keep PCM without marking evidence.
        // Retention spans are pinned the same way, but they stay out of the evidence list.
        let keptSourceSpans = normalizedSourceSpans(
            preRollSpans + evidenceSpans + adaptiveProtectedSourceSpans + adaptiveRetentionSourceSpans
        )
        for span in gapSourceSpans {
            for filteredSpan in uncoveredSourceSpans(
                from: span.startSample,
                to: span.endSample,
                coveredBy: keptSourceSpans
            ) {
                appendSourceSpan(filteredSpan, to: &filteredSourceSpans)
            }
        }

        var sourceBufferOffset = 0
        var keptBufferOffset = 0
        for sourceSpan in gapSourceSpans {
            for keptSpan in keptSourceSpans {
                let keptStart = max(sourceSpan.startSample, keptSpan.startSample)
                let keptEnd = min(sourceSpan.endSample, keptSpan.endSample)
                guard keptEnd > keptStart else { continue }
                let sampleCount = keptEnd - keptStart
                let readOffset = sourceBufferOffset + keptStart - sourceSpan.startSample
                if readOffset != keptBufferOffset {
                    for sampleOffset in 0..<sampleCount {
                        retainedGapBuffer[keptBufferOffset + sampleOffset] =
                            retainedGapBuffer[readOffset + sampleOffset]
                    }
                }
                keptBufferOffset += sampleCount
            }
            sourceBufferOffset += sourceSpan.sampleCount
        }
        if keptBufferOffset < retainedGapBuffer.count {
            retainedGapBuffer.removeSubrange(keptBufferOffset..<retainedGapBuffer.count)
        }
        retainedGapSourceSpans = keptSourceSpans
        retainedGapSpeechEvidenceSourceSpans = intersectSourceSpans(
            evidenceSpans,
            with: keptSourceSpans
        )
        retainedGapEvidenceSamples = retainedGapSpeechEvidenceSourceSpans.reduce(0) {
            $0 + $1.sampleCount
        }
        retainedGapStartSessionSamples = keptSourceSpans.first?.startSample
        retainedGapPeakAboveFloorDb = nil
    }

    private func intersectSourceSpans(
        _ spans: [SourceSampleSpan],
        with coverage: [SourceSampleSpan]
    ) -> [SourceSampleSpan] {
        var intersections: [SourceSampleSpan] = []
        for span in spans {
            for coveredSpan in coverage {
                let startSample = max(span.startSample, coveredSpan.startSample)
                let endSample = min(span.endSample, coveredSpan.endSample)
                if endSample > startSample {
                    appendSourceSpan(
                        SourceSampleSpan(startSample: startSample, endSample: endSample),
                        to: &intersections
                    )
                }
            }
        }
        return normalizedSourceSpans(intersections)
    }

    // Undecided adaptive evidence keeps its source span from first candidate support through the onset
    // decision, so gap shedding and filtering cannot discard it. Leaving the candidate phase decides it:
    // a confirmed onset (whisper or normal) makes the span speech evidence, and a rejection (idle) has
    // already dropped it in runAdaptiveDetector.
    // Bridge frames (retention without a fresh witness) protect their own source range but do not
    // promote pending spans: only a fresh whisper witness or normal Silero lock confirms speech.
    private func protectAdaptiveDecisionWindow(frameStartSample: Int, frameEndSample endSample: Int) {
        guard let output = adaptiveLatestDetectorOutput else { return }
        if output.retentionEvidence {
            // Weak witness holds this frame's audio in every phase. It is not promoted to speech evidence.
            let startSample = max(frameStartSample, retainedGapStartSessionSamples ?? frameStartSample)
            if endSample > startSample {
                appendAdaptiveRetentionSpan(SourceSampleSpan(startSample: startSample, endSample: endSample))
            }
        }
        if output.phase == .normal || output.freshVote {
            if !adaptiveProtectedSourceSpans.isEmpty {
                promoteProtectedAdaptiveSpansToEvidence()
            }
        } else if output.phase == .candidate {
            guard let windowStart = adaptiveCandidateStartSample else { return }
            let startSample = max(windowStart, retainedGapStartSessionSamples ?? windowStart)
            guard endSample > startSample else { return }
            appendSourceSpan(
                SourceSampleSpan(startSample: startSample, endSample: endSample),
                to: &adaptiveProtectedSourceSpans
            )
        } else if output.retentionActive {
            let startSample = max(frameStartSample, retainedGapStartSessionSamples ?? frameStartSample)
            guard endSample > startSample else { return }
            appendSourceSpan(
                SourceSampleSpan(startSample: startSample, endSample: endSample),
                to: &adaptiveProtectedSourceSpans
            )
        }
    }

    // Retention spans are capped at one noise window. The oldest pins drop first, so a long
    // stationary noise run cannot pin a whole gap.
    private func appendAdaptiveRetentionSpan(_ span: SourceSampleSpan) {
        appendSourceSpan(span, to: &adaptiveRetentionSourceSpans)
        var excess = adaptiveRetentionSourceSpans.reduce(0) { $0 + ($1.endSample - $1.startSample) }
            - maxNoiseSamples
        while excess > 0, let oldest = adaptiveRetentionSourceSpans.first {
            let size = oldest.endSample - oldest.startSample
            if size <= excess {
                adaptiveRetentionSourceSpans.removeFirst()
                excess -= size
            } else {
                adaptiveRetentionSourceSpans[0] = SourceSampleSpan(
                    startSample: oldest.startSample + excess,
                    endSample: oldest.endSample
                )
                excess = 0
            }
        }
    }

    // Confirmed adaptive candidate audio is speech evidence when filtering keeps evidence spans. Without
    // filtering, the protected spans only held the gap; the confirming frames still count as evidence.
    private func promoteProtectedAdaptiveSpansToEvidence() {
        if vadSilenceFilteringEnabled {
            retainedGapSpeechEvidenceSourceSpans = normalizedSourceSpans(
                retainedGapSpeechEvidenceSourceSpans + adaptiveProtectedSourceSpans
            )
        }
        adaptiveProtectedSourceSpans.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
    }

    // Stop counts an unfinished adaptive candidate only when the detector accepts it under the
    // shorter resume criterion. Silence-only candidates never count as speech.
    private var adaptiveStopCandidateAccepted: Bool {
        adaptiveLatestDetectorOutput?.stopCandidateAccepted ?? false
    }

    // An accepted adaptive stop candidate trims silence from the detector's last support, not from
    // the DSP counter. Both clocks are session samples here. The min keeps this from trimming more
    // than the counter alone would, and the legacy path keeps the counter unchanged.
    private var stopTrailingSilenceSamples: Int {
        guard adaptiveStopCandidateAccepted,
              let lastSupportSeconds = adaptiveLatestDetectorOutput?.lastSupportSeconds,
              lastSupportSeconds.isFinite else {
            return contiguousTrailingSilenceSamples
        }
        let lastSupportSample = Int((lastSupportSeconds * 16_000.0).rounded())
        return min(contiguousTrailingSilenceSamples, max(0, sessionElapsedSamples - lastSupportSample))
    }

    private func clearRetainedGap() {
        retainedGapBuffer.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
        adaptiveProtectedSourceSpans.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
        adaptiveRetentionSourceSpans.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
        retainedGapSourceSpans.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
        retainedGapSpeechEvidenceSourceSpans.removeAll(keepingCapacity: !vadSilenceFilteringEnabled)
        retainedGapStartSessionSamples = nil
        retainedGapEvidenceSamples = 0
        retainedGapPeakAboveFloorDb = nil
    }

    private func shedRetainedGap() {
        let sampleCount = retainedGapBuffer.count
        let sourceStartSample = retainedGapStartSessionSamples
        let sourceEndSample = sourceStartSample.map { $0 + sampleCount }
        if vadSilenceFilteringEnabled,
           endpointMachineEnabled,
           !accumulatorContainsUtteranceSamples {
            for span in retainedGapSourceSpans {
                appendSourceSpan(span, to: &filteredSourceSpans)
            }
        } else {
            recordDiscard(
                samples: sampleCount,
                reason: "noise_guard",
                sourceStartSample: sourceStartSample,
                sourceEndSample: sourceEndSample,
                sourceSpans: retainedGapSourceSpans
            )
        }
        clearRetainedGap()
        if accumulatorSampleCount == 0 {
            chunkStartSessionSamples = nil
            chunkEndSessionSamples = nil
            accumulatorPeakAboveFloorDb = nil
            accumulatorHasSpeechEvidence = false
            speechSamples = 0
            silenceSamples = 0
            contiguousTrailingSilenceSamples = 0
            contiguousTrailingSilenceMinimumDb = nil
            contiguousTrailingSilencePeakAboveFloorDb = nil
            bufferHighWaterSamples = 0
        }
        FileLogger.shared.debug(.audio, "Chunk splitter: shed voiceless pending audio")
    }

    private func sampleData(_ samples: [Float]) -> Data {
        samples.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return Data() }
            return Data(bytes: baseAddress, count: buffer.count * MemoryLayout<Float>.size)
        }
    }

    private func restoreAccumulatorAfterSpillFailure() {
        guard let url = accumulatorSpillURL else { return }
        try? accumulatorSpillHandle?.close()
        accumulatorSpillHandle = nil
        do {
            let data = try Data(contentsOf: url)
            let restored = data.withUnsafeBytes { $0.bindMemory(to: Float.self) }
            accumulator.append(contentsOf: restored)
        } catch {
            removeLeadingSourceSamples(spilledSampleCount, from: &accumulatorSourceSpans)
            FileLogger.shared.error(.audio, "Chunk splitter spill restore failed; audio lost",
                                    payload: ["spilledSamples": spilledSampleCount])
            telemetrySink?.event(VADTelemetryEvent(
                kind: .spill,
                samples: spilledSampleCount,
                reason: "restore_failed"
            ))
        }
        try? FileManager.default.removeItem(at: url)
        accumulatorSpillURL = nil
        spilledSampleCount = 0
    }

    private func clearAccumulator() {
        try? accumulatorSpillHandle?.close()
        accumulatorSpillHandle = nil
        if let url = accumulatorSpillURL {
            try? FileManager.default.removeItem(at: url)
        }
        accumulatorSpillURL = nil
        spilledSampleCount = 0
        accumulator.removeAll(keepingCapacity: true)
        accumulatorSourceSpans.removeAll(keepingCapacity: true)
        accumulatorPeakAboveFloorDb = nil
        accumulatorHasSpeechEvidence = false
        accumulatorContainsUtteranceSamples = false
        chunkEndSessionSamples = nil
    }

    private func appendAccumulator(
        _ samples: [Float],
        sourceStartSample: Int,
        sourceSpans: [SourceSampleSpan]? = nil
    ) {
        let spansToAppend: [SourceSampleSpan]
        if let sourceSpans, !sourceSpans.isEmpty {
            spansToAppend = sourceSpans
        } else {
            spansToAppend = [SourceSampleSpan(
                startSample: sourceStartSample,
                endSample: sourceStartSample + samples.count
            )]
        }
        for span in spansToAppend {
            appendSourceSpan(span, to: &accumulatorSourceSpans)
        }
        if let handle = accumulatorSpillHandle {
            do {
                try handle.write(contentsOf: sampleData(samples))
                spilledSampleCount += samples.count
                telemetrySink?.event(VADTelemetryEvent(kind: .spill, samples: samples.count, reason: "append"))
                return
            } catch {
                restoreAccumulatorAfterSpillFailure()
                accumulator.append(contentsOf: samples)
                telemetrySink?.event(VADTelemetryEvent(kind: .spill, samples: samples.count, reason: "write_failed"))
                FileLogger.shared.warn(.audio, "Chunk splitter accumulator spill failed; retaining audio in memory")
                return
            }
        }
        accumulator.append(contentsOf: samples)
        guard accumulator.count > accumulatorSpillSamples else { return }
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SharedConfig.Defaults.appGroupId
        ) else {
            telemetrySink?.event(VADTelemetryEvent(kind: .spill, samples: accumulator.count, reason: "container_unavailable"))
            FileLogger.shared.warn(.audio, "Chunk splitter accumulator spill unavailable; retaining audio in memory")
            return
        }
        let url = container.appendingPathComponent("chunk-splitter-accumulator-\(UUID().uuidString).tmp")
        do {
            guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
                throw CocoaError(.fileWriteUnknown)
            }
            let handle = try FileHandle(forWritingTo: url)
            try handle.write(contentsOf: sampleData(accumulator))
            spilledSampleCount = accumulator.count
            telemetrySink?.event(VADTelemetryEvent(kind: .spill, samples: accumulator.count, reason: "created"))
            accumulator.removeAll(keepingCapacity: false)
            accumulatorSpillURL = url
            accumulatorSpillHandle = handle
        } catch {
            try? FileManager.default.removeItem(at: url)
            telemetrySink?.event(VADTelemetryEvent(kind: .spill, samples: accumulator.count, reason: "create_failed"))
            FileLogger.shared.warn(.audio, "Chunk splitter accumulator spill failed; retaining audio in memory")
        }
    }

    private func assembledAccumulator() -> [Float] {
        guard let url = accumulatorSpillURL else {
            return accumulator
        }
        try? accumulatorSpillHandle?.synchronize()
        try? accumulatorSpillHandle?.close()
        accumulatorSpillHandle = nil
        guard let data = try? Data(contentsOf: url) else { return accumulator }
        let spilled = data.withUnsafeBytes { $0.bindMemory(to: Float.self) }
        var samples: [Float] = []
        samples.reserveCapacity(spilled.count + accumulator.count)
        samples.append(contentsOf: spilled)
        samples.append(contentsOf: accumulator)
        return samples
    }

    private func appendSourceSpan(_ span: SourceSampleSpan, to spans: inout [SourceSampleSpan]) {
        guard span.endSample > span.startSample else { return }
        if let lastSpan = spans.last, span.startSample <= lastSpan.endSample {
            spans[spans.count - 1] = SourceSampleSpan(
                startSample: lastSpan.startSample,
                endSample: max(lastSpan.endSample, span.endSample)
            )
        } else {
            spans.append(span)
        }
    }

    private func normalizedSourceSpans(_ spans: [SourceSampleSpan]) -> [SourceSampleSpan] {
        var normalized: [SourceSampleSpan] = []
        for span in spans.sorted(by: { $0.startSample < $1.startSample }) {
            appendSourceSpan(span, to: &normalized)
        }
        return normalized
    }

    private func insertSourceSpan(_ span: SourceSampleSpan, to spans: inout [SourceSampleSpan]) {
        let normalized = normalizedSourceSpans(spans + [span])
        spans.removeAll(keepingCapacity: true)
        spans.append(contentsOf: normalized)
    }

    private func uncoveredSourceSpans(
        from startSample: Int,
        to endSample: Int,
        coveredBy coverage: [SourceSampleSpan]
    ) -> [SourceSampleSpan] {
        guard endSample > startSample else { return [] }
        var gaps: [SourceSampleSpan] = []
        var cursor = startSample
        for span in normalizedSourceSpans(coverage) {
            let clippedStart = max(startSample, span.startSample)
            let clippedEnd = min(endSample, span.endSample)
            guard clippedEnd > clippedStart else { continue }
            if clippedStart > cursor {
                gaps.append(SourceSampleSpan(startSample: cursor, endSample: clippedStart))
            }
            cursor = max(cursor, clippedEnd)
            if cursor >= endSample { break }
        }
        if cursor < endSample {
            gaps.append(SourceSampleSpan(startSample: cursor, endSample: endSample))
        }
        return gaps
    }

    private func removeTrailingSourceSamples(
        _ sampleCount: Int,
        from spans: inout [SourceSampleSpan]
    ) -> [SourceSampleSpan] {
        var remainingSamples = sampleCount
        var trailingSpans: [SourceSampleSpan] = []
        while remainingSamples > 0, let lastSpan = spans.last {
            let removedSamples = min(remainingSamples, lastSpan.sampleCount)
            trailingSpans.insert(
                SourceSampleSpan(
                    startSample: lastSpan.endSample - removedSamples,
                    endSample: lastSpan.endSample
                ),
                at: 0
            )
            if removedSamples == lastSpan.sampleCount {
                spans.removeLast()
            } else {
                spans[spans.count - 1] = SourceSampleSpan(
                    startSample: lastSpan.startSample,
                    endSample: lastSpan.endSample - removedSamples
                )
            }
            remainingSamples -= removedSamples
        }
        return trailingSpans
    }

    private func removeLeadingSourceSamples(
        _ sampleCount: Int,
        from spans: inout [SourceSampleSpan]
    ) {
        var remainingSamples = sampleCount
        while remainingSamples > 0, let firstSpan = spans.first {
            let removedSamples = min(remainingSamples, firstSpan.sampleCount)
            if removedSamples == firstSpan.sampleCount {
                spans.removeFirst()
            } else {
                spans[0] = SourceSampleSpan(
                    startSample: firstSpan.startSample + removedSamples,
                    endSample: firstSpan.endSample
                )
            }
            remainingSamples -= removedSamples
        }
    }

    /// Adaptive continuous coverage: true when converted audio is missing from the WAV, so disk recovery
    /// cannot deliver the tail. Stop must not report success then. Always false outside continuous coverage.
    func continuousWrittenShortfall(writtenSampleCount: Int) -> Bool {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        guard continuousCoverageEnabled else { return false }
        return min(max(0, writtenSampleCount), sessionElapsedSamples) < sessionElapsedSamples
    }

    func diskRecoverySpans(writtenSampleCount: Int) -> [SourceSampleSpan] {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }

        let writtenEndSample = min(max(0, writtenSampleCount), sessionElapsedSamples)
        guard writtenEndSample > 0 else { return [] }
        let watermark = min(sourcePositionWatermark, writtenEndSample)
        let emittedSpans = emittedSourceSpans.filter { $0.startSample < writtenEndSample }
        if continuousCoverageEnabled {
            // Continuous coverage: the unsent audio is the contiguous interval from the watermark through
            // the written end, with no trimming or filtering. Spill-failure drops are recorded as discards
            // and recovered from disk too. Chunks already sent are subtracted, so nothing is sent twice.
            var continuousCandidates = discardedSourceSpans.compactMap { span -> SourceSampleSpan? in
                let startSample = max(0, span.startSample)
                let endSample = min(writtenEndSample, span.endSample)
                guard endSample > startSample else { return nil }
                return SourceSampleSpan(startSample: startSample, endSample: endSample)
            }
            if watermark < writtenEndSample {
                continuousCandidates.append(SourceSampleSpan(startSample: watermark, endSample: writtenEndSample))
            }
            var continuousSpans: [SourceSampleSpan] = []
            for candidate in normalizedSourceSpans(continuousCandidates) {
                continuousSpans.append(contentsOf: uncoveredSourceSpans(
                    from: candidate.startSample,
                    to: candidate.endSample,
                    coveredBy: emittedSpans
                ))
            }
            return normalizedSourceSpans(continuousSpans)
        }
        let discardedSpans = discardedSourceSpans.compactMap { span -> SourceSampleSpan? in
            let startSample = max(0, span.startSample)
            let endSample = min(writtenEndSample, span.endSample)
            guard endSample > startSample else { return nil }
            return SourceSampleSpan(startSample: startSample, endSample: endSample)
        }
        let filteredSpans = filteredSourceSpans.compactMap { span -> SourceSampleSpan? in
            let startSample = max(0, span.startSample)
            let endSample = min(writtenEndSample, span.endSample)
            guard endSample > startSample else { return nil }
            return SourceSampleSpan(startSample: startSample, endSample: endSample)
        }
        let watermarkGaps = uncoveredSourceSpans(
            from: 0,
            to: watermark,
            coveredBy: emittedSpans + discardedSpans + filteredSpans
        )
        var candidates = watermarkGaps + discardedSpans
        if watermark < writtenEndSample {
            candidates.append(SourceSampleSpan(
                startSample: watermark,
                endSample: writtenEndSample
            ))
        }
        var recoverySpans: [SourceSampleSpan] = []
        for candidate in normalizedSourceSpans(candidates) {
            recoverySpans.append(contentsOf: uncoveredSourceSpans(
                from: candidate.startSample,
                to: candidate.endSample,
                coveredBy: emittedSpans + filteredSpans
            ))
        }
        return normalizedSourceSpans(recoverySpans)
    }

    func recordDiskRemainderEmission(_ span: SourceSampleSpan, pauseCut: PauseCutEvidence? = nil) -> UInt32 {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }

        let id = chunkId
        chunkId &+= 1
        insertSourceSpan(span, to: &emittedSourceSpans)
        sourcePositionWatermark = max(sourcePositionWatermark, span.endSample)
        let totalMs = Double(span.sampleCount) / 16.0
        pendingEmissionSummary = EmissionSummary(
            chunkId: id,
            reason: "disk_remainder",
            silenceMs: 0,
            totalMs: totalMs,
            speechMs: 0
        )
        telemetrySink?.event(VADTelemetryEvent(
            kind: .emit,
            chunkId: id,
            samples: span.sampleCount,
            reason: "disk_remainder",
            speechMs: 0,
            totalMs: totalMs,
            startMs: Double(span.startSample) / 16.0,
            endMs: Double(span.endSample) / 16.0,
            sourceStartSample: span.startSample,
            sourceEndSample: span.endSample,
            endpointState: "stop",
            metadata: pauseCut?.telemetryFields
        ))
        return id
    }

    /// Emit the retained accumulator, leaving post-roll-trimmed audio for the next span.
    func emit(
        reason: String,
        silenceMs: Double,
        speechMs: Double,
        endpointState: String,
        trimToPostRoll: Bool = false,
        trailingSilenceSamples: Int? = nil,
        weightedSilenceCreditMs: Double = 0,
        physicalTrailingSilenceMs: Double? = nil
    ) -> VADEmission {
        var snapshot = assembledAccumulator()
        let id = chunkId
        var sampleCount = accumulatorSampleCount
        let startSamples = chunkStartSessionSamples ?? (sessionElapsedSamples - sampleCount)
        var sourceEndSamples = chunkEndSessionSamples ?? sessionElapsedSamples
        var emissionSourceSpans = accumulatorSourceSpans
        var trimmedTrailingSilenceSamples = 0
        let unavailableSamples = max(0, sampleCount - snapshot.count)
        if unavailableSamples > 0 {
            removeLeadingSourceSamples(unavailableSamples, from: &emissionSourceSpans)
        }
        if trimToPostRoll {
            let trailingSamples = min(
                trailingSilenceSamples ?? contiguousTrailingSilenceSamples,
                sampleCount
            )
            let excessTrailingSamples = max(0, trailingSamples - postRollSamples)
            let retainedTailSamples = min(excessTrailingSamples, snapshot.count)
            if retainedTailSamples > 0 {
                trimmedTrailingSilenceSamples = retainedTailSamples
                let trimmedTail = Array(snapshot.suffix(retainedTailSamples))
                snapshot.removeLast(retainedTailSamples)
                sampleCount -= retainedTailSamples
                sourceEndSamples -= retainedTailSamples
                let retainedSourceSpans = removeTrailingSourceSamples(
                    retainedTailSamples,
                    from: &emissionSourceSpans
                )
                // Keep the post-roll-trimmed silence contiguous with the next chunk.
                retainedGapBuffer = trimmedTail
                retainedGapSourceSpans = retainedSourceSpans
                retainedGapStartSessionSamples = retainedSourceSpans.first?.startSample
                    ?? sourceEndSamples
                retainedGapEvidenceSamples = 0
                retainedGapPeakAboveFloorDb = contiguousTrailingSilencePeakAboveFloorDb
                retainedGapSpeechEvidenceSourceSpans = vadSilenceFilteringEnabled
                    && retainedGapPeakAboveFloorDb.map({
                        $0 >= SharedConfig.Defaults.streamVadGapSpeechPeakAboveFloorDbDefault
                    }) == true
                    ? retainedSourceSpans
                    : []
            }
        }
        for span in emissionSourceSpans {
            insertSourceSpan(span, to: &emittedSourceSpans)
            sourcePositionWatermark = max(sourcePositionWatermark, span.endSample)
        }
        let emittedTotalMs = Double(sampleCount) / 16.0
        let startMs = Double(startSamples) / 16.0
        let emittedPhysicalTrailingSilenceMs = physicalTrailingSilenceMs
            ?? Double(contiguousTrailingSilenceSamples) / 16.0
        // Preserve legacy count-based endMs; sourceEndSamples is gap-aware.
        let endMs = startMs + Double(sampleCount) / 16.0
        chunkId &+= 1
        pendingEmissionSummary = EmissionSummary(
            chunkId: id,
            reason: reason,
            silenceMs: silenceMs,
            totalMs: emittedTotalMs,
            speechMs: speechMs
        )
        clearAccumulator()
        resetAfterEmission()
        telemetrySink?.event(VADTelemetryEvent(
            kind: .emit,
            chunkId: id,
            samples: sampleCount,
            reason: reason,
            speechMs: speechMs,
            totalMs: emittedTotalMs,
            startMs: startMs,
            endMs: endMs,
            sourceStartSample: startSamples,
            sourceEndSample: sourceEndSamples,
            endpointState: endpointState,
            metadata: [
                "weightedSilenceCreditMs": weightedSilenceCreditMs,
                "physicalTrailingSilenceMs": emittedPhysicalTrailingSilenceMs
            ]
        ))
        if retainedGapBuffer.count > maxNoiseSamples, !retainedGapHasSpeechEvidence {
            if vadSilenceFilteringEnabled && endpointMachineEnabled {
                filterRetainedGapToPreRollAndSpeechEvidence()
                if retainedGapBuffer.isEmpty {
                    clearRetainedGap()
                }
            } else if adaptiveProtectedSourceSpans.isEmpty {
                shedRetainedGap()
            }
        }
        return VADEmission(
            chunkId: id,
            samples: snapshot,
            trimmedTrailingSilenceSamples: trimmedTrailingSilenceSamples
        )
    }

    /// Adaptive continuous coverage: a finalized utterance arms a cut at the start of its trailing
    /// silence instead of sending. Each open utterance arms once. Below the minimums the cut stays
    /// unarmed, so the utterance merges into the next one. Per-utterance counts reset either way.
    private func armContinuousCut(reason: String, previousEndpointState: String) {
        guard continuousUtteranceOpen else { return }
        continuousUtteranceOpen = false
        // The armed utterance has ended, so its rescue history ends with it.
        adaptiveRescueLevels.removeAll(keepingCapacity: true)
        let bufferedSamples = accumulatorSampleCount
        let utteranceSpeechSamples = speechSamples
        let eligible = bufferedSamples >= minChunkSamples && utteranceSpeechSamples >= minSpeechSamples
        let cursor = chunkStartSessionSamples ?? sessionElapsedSamples
        let pauseStart = min(
            max(cursor, sessionElapsedSamples - contiguousTrailingSilenceSamples),
            sessionElapsedSamples
        )
        speechSamples = 0
        silenceSamples = 0
        endpoint.reset()
        loudFlatStreakMs = 0
        loudFlatStreakStartSeconds = nil
        loudFlatTerminatorActive = false
        guard eligible else {
            telemetrySink?.event(VADTelemetryEvent(
                kind: .outcome,
                samples: bufferedSamples,
                reason: "below_minimums_merged",
                speechMs: Double(utteranceSpeechSamples) / 16.0,
                totalMs: Double(bufferedSamples) / 16.0,
                endpointState: previousEndpointState
            ))
            FileLogger.shared.debug(.audio, "Chunk splitter: \(reason) below minimum; merged into next utterance")
            return
        }
        pendingCutSamples = pauseStart
        pendingCutSpeechSamples = utteranceSpeechSamples
        FileLogger.shared.debug(.audio, "Chunk splitter: \(reason) → cut armed", payload: [
            "pauseStartSample": pauseStart,
            "bufferedSamples": bufferedSamples
        ])
    }

    /// Adaptive continuous coverage: a confirmed onset sends the armed prefix through the pause. The cut
    /// is `max(pauseStart, candidateStart - preRoll, unsent cursor)`, so the new side keeps its pre-roll
    /// and the onset frame stays buffered. A prefix below the minimum merges instead of cutting.
    private func splitContinuousAtOnset(candidateStartSample: Int) -> VADEmission? {
        guard let armed = pendingCutSamples, let startSample = chunkStartSessionSamples else { return nil }
        let armedSpeechSamples = pendingCutSpeechSamples
        let boundary = max(armed, candidateStartSample - vadSilenceFilteringPreRollSamples, startSample)
        let requestedSamples = boundary - startSample
        pendingCutSamples = nil
        // speechSamples already counts every resumed speech frame, the onset included, and stays with the
        // new utterance. A merged prefix adds its armed speech so the joined utterance meets the minimum.
        guard requestedSamples >= minChunkSamples else {
            speechSamples += armedSpeechSamples
            return nil
        }
        return emitContinuousPrefix(
            requestedSamples: requestedSamples,
            reason: "endpoint",
            silenceMs: Double(boundary - armed) / 16.0,
            speechMs: Double(armedSpeechSamples) / 16.0,
            endpointState: endpoint.state.rawValue
        )
    }

    /// Test continuous coverage: the quiet cut point for a finalize at the decision edge D. The chunk ends at
    /// D - 6400 (400 ms), and that 400 ms suffix is kept for the next chunk. The cut is legal only when the
    /// whole suffix is silence and the chunk keeps the minimum; otherwise nil, and the utterance merges.
    private func continuousQuietCutSample(cursor: Int) -> Int? {
        let quietSuffixSamples = 6_400
        let cut = sessionElapsedSamples - quietSuffixSamples
        guard continuousSilenceRunSamples >= quietSuffixSamples, cut - cursor >= minChunkSamples else {
            return nil
        }
        return cut
    }

    /// Test continuous coverage: a finalize sends now, cut at the quiet point, when the utterance has fresh
    /// confirmed speech and the minimums hold. Otherwise the pending PCM stays buffered and merges into what
    /// follows. Only an emission moves the cursor and resets the speech counts, so no PCM is lost on a merge.
    private func continuousFinalizeUtterance(previousEndpointState: String) -> VADEmission? {
        guard continuousUtteranceOpen else { return nil }
        continuousUtteranceOpen = false
        silenceSamples = 0
        // Finalize or merge ends this utterance's rescue history.
        adaptiveRescueLevels.removeAll(keepingCapacity: true)
        let cursor = chunkStartSessionSamples ?? sessionElapsedSamples
        let cutSample = continuousQuietCutSample(cursor: cursor)
        let freshSpeech = continuousSpeechSinceCut > 0
        let eligible = freshSpeech && speechSamples >= minSpeechSamples && cutSample != nil
        guard let cutSample, eligible else {
            let pendingSamples = sessionElapsedSamples - cursor
            telemetrySink?.event(VADTelemetryEvent(
                kind: .outcome,
                samples: pendingSamples,
                reason: freshSpeech ? "below_minimums_merged" : "no_speech_since_cut",
                speechMs: Double(speechSamples) / 16.0,
                totalMs: Double(pendingSamples) / 16.0,
                endpointState: previousEndpointState
            ))
            return nil
        }
        let emission = emitContinuousPrefix(
            requestedSamples: cutSample - cursor,
            reason: "endpoint",
            silenceMs: Double(continuousSilenceRunSamples) / 16.0,
            speechMs: Double(speechSamples) / 16.0,
            endpointState: endpoint.state.rawValue
        )
        speechSamples = 0
        continuousSpeechSinceCut = 0
        return emission
    }

    /// Adaptive continuous coverage: folds raw PCM into complete 320-sample RMS windows. Windows are aligned
    /// to session samples, so any callback partition of the same PCM yields the same flags.
    private func ingestPauseWindows(frame: [Float], frameLength: Int, frameStartSamples: Int, frameSpeech: Bool) {
        let count = min(frameLength, frame.count)
        var index = 0
        while index < count {
            let take = min(pauseWindowSamples - pauseWindowFill, count - index)
            var sumSquares = pauseWindowSumSquares
            for sampleIndex in index..<(index + take) {
                let value = Double(frame[sampleIndex])
                sumSquares += value * value
            }
            pauseWindowSumSquares = sumSquares
            pauseWindowFill += take
            if frameSpeech {
                pauseWindowSpeech = true
            }
            index += take
            if pauseWindowFill == pauseWindowSamples {
                // The window ends at this sample of the frame; the frame starts at its session sample.
                completePauseWindow(endSample: frameStartSamples + index)
            }
        }
    }

    /// Adaptive continuous coverage: completes one window. Its dBFS enters the ring, and the speech ring too when
    /// the window had speech. The quiet threshold is recomputed here; it alone drives the per-frame quiet override.
    private func completePauseWindow(endSample: Int) {
        let meanSquare = max(pauseWindowSumSquares / Double(pauseWindowSamples), pauseDbClampMeanSquare)
        let windowDb = 10 * log10(meanSquare)
        let slot = pauseWindowsCompleted % pauseRingWindowCount
        pauseWindowDb[slot] = windowDb
        pauseWindowEndSamples[slot] = endSample
        pauseLastWindowEndSample = endSample
        if pauseWindowSpeech {
            pauseSpeechDb[pauseSpeechCount % pauseSpeechRingWindowCount] = windowDb
            pauseSpeechCount += 1
        }
        pauseWindowsCompleted += 1
        pauseQuietThresholdDb = computePauseQuietThresholdDb()
        var windowClass = PauseWindowClass.unknown
        if continuousTestPolicy, let threshold = pauseQuietThresholdDb {
            if windowDb <= threshold {
                windowClass = .quiet
                pauseQuietRunSamples += pauseWindowSamples
            } else {
                windowClass = .active
                pauseQuietRunSamples = 0
                pauseActivityEndSample = endSample
            }
        } else {
            // Unknown breaks the quiet run and clears activity: an unclassified window cannot be the activity a cut needs.
            pauseQuietRunSamples = 0
            if continuousTestPolicy { pauseActivityEndSample = nil }
        }
        if continuousTestPolicy {
            appendPauseHistory(
                endSample: endSample,
                db: windowDb,
                windowClass: windowClass,
                thresholdDb: pauseQuietThresholdDb ?? 0
            )
        }
        pauseWindowFill = 0
        pauseWindowSumSquares = 0
        pauseWindowSpeech = false
    }

    /// Adaptive continuous coverage: clears the pause reference for a new session. Ring slots are read only
    /// after they are written in this session, so the rings need no clearing.
    private func resetPauseHistory() {
        pauseWindowsCompleted = 0
        pauseWindowFill = 0
        pauseWindowSumSquares = 0
        pauseWindowSpeech = false
        pauseSpeechCount = 0
        pauseQuietThresholdDb = nil
        pauseLastWindowEndSample = 0
        pauseQuietRunSamples = 0
        pauseActivityEndSample = nil
        pauseHistoryHead = 0
        pauseHistoryCount = 0
        continuousShadowRunSamples = 0
        continuousShadowRecentDb.removeAll(keepingCapacity: true)
        continuousShadowPromoting = false
        continuousRawSilenceRunSamples = 0
    }

    /// Test continuous coverage: appends one classified window to the stop-partition history. The ring keeps at most
    /// `pauseHistoryCapacity` windows, and windows older than the 60 s horizon are dropped from the oldest end.
    private func appendPauseHistory(endSample: Int, db: Double, windowClass: PauseWindowClass, thresholdDb: Double) {
        if pauseHistoryCount == pauseHistoryCapacity {
            pauseHistoryHead = (pauseHistoryHead + 1) % pauseHistoryCapacity
            pauseHistoryCount -= 1
        }
        let slot = (pauseHistoryHead + pauseHistoryCount) % pauseHistoryCapacity
        pauseHistoryEndSamples[slot] = endSample
        pauseHistoryDb[slot] = db
        pauseHistoryClasses[slot] = windowClass
        pauseHistoryThresholdDb[slot] = thresholdDb
        pauseHistoryCount += 1
        while pauseHistoryCount > 0, pauseHistoryEndSamples[pauseHistoryHead] <= endSample - stopPartitionHorizonSamples {
            pauseHistoryHead = (pauseHistoryHead + 1) % pauseHistoryCapacity
            pauseHistoryCount -= 1
        }
    }

    /// Test continuous coverage: drops history windows that end at or before `cut`. Those windows are sent, so the
    /// stop partition never considers them. The history is ordered by end sample, so only the oldest end is checked.
    private func dropPauseHistory(upTo cut: Int) {
        while pauseHistoryCount > 0, pauseHistoryEndSamples[pauseHistoryHead] <= cut {
            pauseHistoryHead = (pauseHistoryHead + 1) % pauseHistoryCapacity
            pauseHistoryCount -= 1
        }
    }

    /// Test continuous coverage: splits pending stop spans at quiet cuts. A cut needs a quiet run of at least 4.5 s
    /// inside one span, with an active window directly before and after it, all in saved evidence. The cut is the
    /// lowest-dB quiet window end in [D - 900 ms, D - 400 ms], where D is the run's end, and ties go to the latest.
    /// Pending audio of 5 s or less is not split. Returns the pieces in order and one evidence record per cut.
    func partitionPendingStopSpans(_ spans: [SourceSampleSpan]) -> (spans: [SourceSampleSpan], cuts: [PauseCutEvidence]) {
        let pendingSamples = spans.reduce(0) { $0 + $1.sampleCount }
        guard continuousTestPolicy, pendingSamples > stopPartitionMinPendingSamples else { return (spans, []) }
        var pieces: [SourceSampleSpan] = []
        var cuts: [PauseCutEvidence] = []
        for span in spans {
            var pieceStart = span.startSample
            // Saved windows wholly inside this span, oldest first.
            var inside: [PauseHistoryEntry] = []
            for ringIndex in 0..<pauseHistoryCount {
                let slot = (pauseHistoryHead + ringIndex) % pauseHistoryCapacity
                let endSample = pauseHistoryEndSamples[slot]
                guard endSample - pauseWindowSamples >= span.startSample, endSample <= span.endSample else { continue }
                inside.append(PauseHistoryEntry(
                    endSample: endSample,
                    db: pauseHistoryDb[slot],
                    windowClass: pauseHistoryClasses[slot],
                    thresholdDb: pauseHistoryThresholdDb[slot]
                ))
            }
            var index = 0
            while index < inside.count {
                guard inside[index].windowClass == .quiet else {
                    index += 1
                    continue
                }
                var last = index
                while last + 1 < inside.count,
                      inside[last + 1].windowClass == .quiet,
                      inside[last + 1].endSample == inside[last].endSample + pauseWindowSamples {
                    last += 1
                }
                let runStart = inside[index].endSample - pauseWindowSamples
                let runEnd = inside[last].endSample
                let activeBefore = index > 0
                    && inside[index - 1].windowClass == .active
                    && inside[index - 1].endSample == runStart
                let activeAfter = last + 1 < inside.count
                    && inside[last + 1].windowClass == .active
                    && inside[last + 1].endSample == runEnd + pauseWindowSamples
                if activeBefore, activeAfter, runEnd - runStart >= continuousQuietCutStopRunSamples {
                    var best: Int?
                    for candidate in index...last {
                        let window = inside[candidate]
                        guard window.endSample >= runEnd - continuousQuietCutLookbackSamples,
                              window.endSample <= runEnd - continuousQuietCutLeadSamples,
                              window.endSample > pieceStart else { continue }
                        // Oldest to newest, so an equal dB replaces the earlier window and the latest one wins.
                        if let current = best, window.db > inside[current].db { continue }
                        best = candidate
                    }
                    if let best {
                        let window = inside[best]
                        pieces.append(SourceSampleSpan(startSample: pieceStart, endSample: window.endSample))
                        cuts.append(PauseCutEvidence(
                            kind: "stop_quiet_pause",
                            decisionSample: runEnd,
                            cutSample: window.endSample,
                            windowDb: window.db,
                            thresholdDb: window.thresholdDb,
                            quietRunSamples: runEnd - runStart
                        ))
                        pieceStart = window.endSample
                    }
                }
                index = last + 1
            }
            if pieceStart < span.endSample {
                pieces.append(SourceSampleSpan(startSample: pieceStart, endSample: span.endSample))
            }
        }
        return cuts.isEmpty ? (spans, []) : (pieces, cuts)
    }

    /// Adaptive continuous coverage: the quiet floor is the 20th percentile of the window ring, and the speech
    /// level is the median of confirmed-speech windows. No quiet claim while warming up, with too few speech
    /// windows, or when the levels are less than 20 dB apart. Quiet means floor + 6 dB.
    private func computePauseQuietThresholdDb() -> Double? {
        let completed = pauseWindowsCompleted
        guard completed >= pauseWarmupWindowCount else { return nil }
        let speechCount = min(pauseSpeechCount, pauseSpeechRingWindowCount)
        guard speechCount >= pauseSpeechMinWindowCount else { return nil }
        let floorDb = pauseRingPercentileDb(
            pauseWindowDb,
            count: min(completed, pauseRingWindowCount),
            percentile: pauseFloorPercentile
        )
        let speechDb = pauseRingPercentileDb(pauseSpeechDb, count: speechCount, percentile: 0.5)
        guard speechDb - floorDb >= pauseMinSeparationDb else { return nil }
        return floorDb + pauseQuietMarginDb
    }

    /// Adaptive continuous coverage: returns the next cap that is still due after `process`, one emission
    /// per call. `nil` means nothing more is due. Each emitted prefix shrinks the buffer, so a caller
    /// loop terminates.
    func drainContinuousCap() -> VADEmission? {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        guard continuousCoverageEnabled else { return nil }
        return enforceContinuousCap()
    }

    /// Continuous coverage: bounds the buffered suffix at the cap. An armed pause is not a confirmed cut, so the
    /// cap never splits at it: exactly the cap is sent ("forced_cap"), and the stale cut marker is cleared. The
    /// endpoint and detector history are preserved.
    private func enforceContinuousCap() -> VADEmission? {
        let cap = maximumDiskRecoveryChunkSamples
        guard accumulatorSampleCount >= cap, chunkStartSessionSamples != nil else { return nil }
        // A forced cap split ends the rescue history without ending the endpoint state.
        adaptiveRescueLevels.removeAll(keepingCapacity: true)
        pendingCutSamples = nil
        // A forced cut resets the speech since the last cut, so the next ordinary cut needs fresh speech.
        continuousSpeechSinceCut = 0
        let speechMs = Double(speechSamples) / 16.0
        if !continuousSpillLost {
            // Latched sessions release the buffer without a send, so no cap split is logged for them.
            FileLogger.shared.warn(.audio, "Chunk splitter cap split at the buffer limit", payload: [
                "bufferedSamples": accumulatorSampleCount,
                "maximumSamples": cap
            ])
        }
        return emitContinuousPrefix(
            requestedSamples: cap,
            reason: "forced_cap",
            silenceMs: 0,
            speechMs: speechMs,
            endpointState: endpoint.state.rawValue
        )
    }

    /// Sends the leading `requestedSamples` of the contiguous accumulator as one chunk. The suffix stays
    /// buffered in source order. Endpoint, detector and utterance state are untouched, so a confirmed
    /// onset survives the send. Chunk IDs, spans, watermark and summaries move only on a real send.
    private func emitContinuousPrefix(
        requestedSamples: Int,
        reason: String,
        silenceMs: Double,
        speechMs: Double,
        endpointState: String,
        pauseCut: PauseCutEvidence? = nil
    ) -> VADEmission? {
        if continuousSpillLost {
            // Latched: older audio is unsent and only the WAV can deliver it, so nothing newer is handed off
            // ahead of it. The buffered copy is released; the unsent interval still covers it on disk.
            clearAccumulator()
            chunkStartSessionSamples = nil
            return nil
        }
        let bufferedCount = accumulatorSampleCount
        let snapshot = assembledAccumulator()
        guard snapshot.count == bufferedCount else {
            // Unreadable spill is dropped once, never retried: a retry would repeat on every frame while
            // the cap is exceeded. Nothing is handed off; the span is recorded as discarded and the session
            // latches live hand-off off, so later audio cannot reach the consumer before this span. WAV stop
            // recovers it from disk. It is never reported as delivered. Storage is released here.
            recordDiscard(
                samples: bufferedCount,
                reason: "restore_failed",
                sourceStartSample: chunkStartSessionSamples,
                sourceEndSample: chunkStartSessionSamples.map { $0 + bufferedCount },
                sourceSpans: accumulatorSourceSpans
            )
            continuousSpillLost = true
            FileLogger.shared.error(.audio, "Chunk splitter spill unreadable; buffered audio dropped",
                                    payload: ["bufferedSamples": bufferedCount])
            clearAccumulator()
            chunkStartSessionSamples = nil
            return nil
        }
        let count = min(requestedSamples, snapshot.count)
        guard count > 0, let startSample = chunkStartSessionSamples else { return nil }
        let suffixCount = snapshot.count - count
        let suffixStart = startSample + count
        var prefixSpans = accumulatorSourceSpans
        let suffixSpans = suffixCount > 0
            ? removeTrailingSourceSamples(suffixCount, from: &prefixSpans)
            : []
        let prefix = Array(snapshot.prefix(count))
        let suffix = Array(snapshot.suffix(suffixCount))
        let id = chunkId
        for span in prefixSpans {
            insertSourceSpan(span, to: &emittedSourceSpans)
            sourcePositionWatermark = max(sourcePositionWatermark, span.endSample)
        }
        let totalMs = Double(count) / 16.0
        chunkId &+= 1
        pendingEmissionSummary = EmissionSummary(
            chunkId: id,
            reason: reason,
            silenceMs: silenceMs,
            totalMs: totalMs,
            speechMs: speechMs
        )
        let keptChunkEnd = chunkEndSessionSamples
        let keptPeak = accumulatorPeakAboveFloorDb
        let keptHasSpeech = accumulatorHasSpeechEvidence
        let keptContainsUtterance = accumulatorContainsUtteranceSamples
        clearAccumulator()
        if suffixCount > 0 {
            appendAccumulator(suffix, sourceStartSample: suffixStart, sourceSpans: suffixSpans)
            chunkStartSessionSamples = suffixStart
            chunkEndSessionSamples = keptChunkEnd
            accumulatorPeakAboveFloorDb = keptPeak
            accumulatorHasSpeechEvidence = keptHasSpeech
            accumulatorContainsUtteranceSamples = keptContainsUtterance
        } else {
            chunkStartSessionSamples = nil
        }
        rebasePauseAfterCut(at: suffixStart)
        var metadata: [String: Any] = [
            "maximumSamples": Double(maximumDiskRecoveryChunkSamples),
            "bufferedSamples": Double(bufferedCount),
            "silenceMs": silenceMs
        ]
        if let pauseCut {
            // suffixStart is the cut: the prefix ends exactly at the cut window's end.
            metadata.merge(pauseCut.telemetryFields) { _, new in new }
        }
        telemetrySink?.event(VADTelemetryEvent(
            kind: .emit,
            chunkId: id,
            samples: count,
            reason: reason,
            speechMs: speechMs,
            totalMs: totalMs,
            startMs: Double(startSample) / 16.0,
            endMs: Double(suffixStart) / 16.0,
            sourceStartSample: startSample,
            sourceEndSample: suffixStart,
            endpointState: endpointState,
            metadata: metadata
        ))
        return VADEmission(chunkId: id, samples: prefix, trimmedTrailingSilenceSamples: 0)
    }

    /// Test continuous coverage: after a real cut at `cut`, the quiet run counts only completed quiet samples
    /// after the cut, and activity is cleared when its newest window ends at or before the cut.
    private func rebasePauseAfterCut(at cut: Int) {
        pauseQuietRunSamples = max(0, min(pauseQuietRunSamples, pauseLastWindowEndSample - cut))
        if let activityEnd = pauseActivityEndSample, activityEnd <= cut {
            pauseActivityEndSample = nil
        }
        dropPauseHistory(upTo: cut)
    }

    /// Test continuous coverage: the quiet-pause cut. It runs only after activity and 4.5 s of quiet, and it skips
    /// the speech minimum, fresh-speech gate, and endpoint state. The cut is the lowest-dB completed window end in
    /// [D - 900 ms, D - 400 ms] where D is the decision edge; ties go to the latest window. A quiet cut clears
    /// activity, so quiet alone never retriggers.
    private func continuousQuietPauseEmission() -> VADEmission? {
        guard let cursor = chunkStartSessionSamples,
              pauseQuietRunSamples >= continuousQuietCutRunSamples,
              let thresholdDb = pauseQuietThresholdDb else { return nil }
        let decisionEdge = sessionElapsedSamples
        let lowest = decisionEdge - continuousQuietCutLookbackSamples
        let highest = decisionEdge - continuousQuietCutLeadSamples
        // Windows end after the run's start, so every candidate is a completed quiet window of the current run.
        let quietRunStart = pauseLastWindowEndSample - pauseQuietRunSamples
        let newest = pauseWindowsCompleted - 1
        var best: (endSample: Int, db: Double)?
        // Oldest to newest, so an equal dB replaces the earlier window and the latest one wins.
        for offset in stride(from: min(pauseWindowsCompleted, pauseRingWindowCount) - 1, through: 0, by: -1) {
            let slot = (newest - offset) % pauseRingWindowCount
            let endSample = pauseWindowEndSamples[slot]
            guard endSample >= lowest, endSample <= highest,
                  endSample > quietRunStart, endSample > cursor else { continue }
            let db = pauseWindowDb[slot]
            if let current = best, db > current.db { continue }
            best = (endSample, db)
        }
        guard let best else { return nil }
        let cut = best.endSample
        let emission = emitContinuousPrefix(
            requestedSamples: cut - cursor,
            reason: "quiet_pause",
            silenceMs: Double(pauseQuietRunSamples) / 16.0,
            speechMs: Double(speechSamples) / 16.0,
            endpointState: endpoint.state.rawValue,
            pauseCut: PauseCutEvidence(
                kind: "quiet_pause",
                decisionSample: decisionEdge,
                cutSample: cut,
                windowDb: best.db,
                thresholdDb: thresholdDb,
                quietRunSamples: pauseQuietRunSamples
            )
        )
        guard emission != nil else { return nil }
        speechSamples = 0
        continuousSpeechSinceCut = 0
        pauseActivityEndSample = nil
        return emission
    }

    /// Test continuous coverage: promotes model silence to the shadow vote once the shadow run is established, the
    /// trailing 500 ms swings at least 5 dB, and the model has been silent for 8 s in a row ending at this frame.
    /// Promotion is onset-only: `onsetEligible` is true when the endpoint
    /// was idle or onsetPending before this frame, so a missed onset can open. Outside onset, adaptive rescue
    /// owns the decision and nothing is promoted. The shadow run, the raw silence run and the trailing ring update
    /// on every frame.
    /// Returns the effective evidence and the telemetry marker for this frame: "start" on the first frame of a
    /// promoted stretch, "hold" on later frames in it. Raw votes are not changed. A missed or unavailable shadow
    /// resets the shadow run.
    private func promoteShadowEvidence(
        evidence: StreamingEndpointEvidence,
        shadow: VADGateOutput?,
        frameDb: Double,
        frameLength: Int,
        frameEnd: Int,
        onsetEligible: Bool
    ) -> (evidence: StreamingEndpointEvidence, marker: String?) {
        continuousShadowRecentDb.append((endSample: frameEnd, db: frameDb))
        let windowStart = frameEnd - continuousShadowSwingWindowSamples
        continuousShadowRecentDb.removeAll { $0.endSample <= windowStart }

        var shadowStrong = false
        if let shadow, shadow.evidence == .strong || shadow.evidence == .continuing,
           let floorDb = shadow.floorDb, floorDb.isFinite, frameDb.isFinite,
           frameDb >= floorDb + continuousShadowMarginDb {
            shadowStrong = true
        }
        continuousShadowRunSamples = shadowStrong ? continuousShadowRunSamples + frameLength : 0
        let modelHeardSpeech = evidence == .strong || evidence == .continuing
        continuousRawSilenceRunSamples = modelHeardSpeech ? 0 : continuousRawSilenceRunSamples + frameLength

        var promoted = false
        if onsetEligible, shadowStrong, continuousShadowRunSamples >= continuousShadowRunMinSamples, evidence == .silence,
           continuousRawSilenceRunSamples >= continuousRawSilenceRunMinSamples {
            let dbs = continuousShadowRecentDb.map { $0.db }
            if let peak = dbs.max(), let trough = dbs.min(), peak - trough >= continuousShadowSwingDb {
                promoted = true
            }
        }
        let wasPromoting = continuousShadowPromoting
        continuousShadowPromoting = promoted
        guard promoted, let shadow, let shadowEvidence = StreamingEndpointEvidence(rawValue: shadow.evidence.rawValue) else {
            return (evidence, nil)
        }
        return (shadowEvidence, wasPromoting ? "hold" : "start")
    }

    private func resetAfterEmission() {
        contiguousTrailingSilenceSamples = 0
        contiguousTrailingSilenceMinimumDb = nil
        contiguousTrailingSilencePeakAboveFloorDb = nil
        chunkStartSessionSamples = nil
        silenceSamples = 0
        speechSamples = 0
        endpoint.reset()
        resetUtteranceLevelReference()
        sawReanchorDuringUtterance = false
        bufferHighWaterSamples = retainedGapBuffer.count
        utteranceQuietestStrongDb = nil
        loudFlatStreakMs = 0
        loudFlatStreakStartSeconds = nil
        loudFlatTerminatorActive = false
    }

    /// Finalize retained stop audio; the in-memory emission path keeps its 250 ms floor.
    func flush(
        emitAudio: Bool = true,
        trimTrailingSilence: Bool = false
    ) -> VADFlushResult {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        loudFlatStreakMs = 0
        loudFlatStreakStartSeconds = nil
        loudFlatTerminatorActive = false
        pendingCutSamples = nil
        continuousUtteranceOpen = false
        adaptiveRescueLevels.removeAll(keepingCapacity: true)
        continuousSpeechSinceCut = 0
        continuousSilenceRunSamples = 0
        let decisionTimeEndpointState = endpoint.state.rawValue
        let stopTailSnapshot = StopTailSnapshot(
            hasPendingSpeechEvidence: speechSamples > 0 || retainedGapHasSpeechEvidence
                || adaptiveStopCandidateAccepted,
            contiguousTrailingSilenceSamples: stopTrailingSilenceSamples,
            lastEmittedEndSample: sourcePositionWatermark,
            sessionEndSample: sessionElapsedSamples
        )
        moveRetainedGapToAccumulator(applySilenceFiltering: false)
        finishIdleGapRun()
        let stopWeightedSilenceCreditMs = endpoint.accumulatedAmbiguousCreditSamples / 16.0
        let stopPhysicalTrailingSilenceMs = Double(contiguousTrailingSilenceSamples) / 16.0
        _ = endpoint.forceFinalize(kind: .stop)
        resetUtteranceLevelReference()
        let sampleCount = accumulatorSampleCount
        let trailingSpeechMs = Double(speechSamples) / 16.0
        let startSamples = chunkStartSessionSamples ?? (sessionElapsedSamples - sampleCount)
        let sourceEndSamples = chunkEndSessionSamples ?? sessionElapsedSamples
        let startMs = Double(startSamples) / 16.0
        let endMs = startMs + Double(sampleCount) / 16.0
        let flushReason: String
        if accumulatorSampleCount == 0 {
            flushReason = primingComplete ? "empty" : "priming_window"
        } else if sampleCount < 250 * 16, !continuousCoverageEnabled {
            // Continuous coverage never drops a sub-250 ms tail, so it is not labelled tail_floor.
            flushReason = "tail_floor"
        } else {
            flushReason = "flush"
        }
        var stopTailMetrics = StopTailMetrics(
            action: trimTrailingSilence
                ? (stopTailSnapshot.hasPendingSpeechEvidence ? .trim : .suppress)
                : (vadSilenceFilteringEnabled
                    && endpointMachineEnabled
                    && !stopTailSnapshot.hasPendingSpeechEvidence
                    ? .suppress
                    : .passthrough),
            trimmedSamples: 0,
            suppressedSamples: 0
        )
        telemetrySink?.event(VADTelemetryEvent(
            kind: .stopFlush,
            samples: sampleCount,
            reason: flushReason,
            speechMs: trailingSpeechMs,
            totalMs: Double(sampleCount) / 16.0,
            startMs: sampleCount > 0 ? startMs : nil,
            endMs: endMs,
            timestampMs: Double(sessionElapsedSamples) / 16.0,
            wallTimestampMs: Date().timeIntervalSince1970 * 1_000.0,
            sourceStartSample: sampleCount > 0 ? startSamples : nil,
            sourceEndSample: sampleCount > 0 ? sourceEndSamples : nil,
            endpointState: decisionTimeEndpointState
        ))
        if !primingComplete, accumulatorSampleCount == 0 {
            return VADFlushResult(
                emission: nil,
                stopTailSnapshot: stopTailSnapshot,
                stopTailMetrics: stopTailMetrics
            )
        }
        guard accumulatorSampleCount > 0 else {
            return VADFlushResult(
                emission: nil,
                stopTailSnapshot: stopTailSnapshot,
                stopTailMetrics: stopTailMetrics
            )
        }
        if continuousCoverageEnabled {
            // Continuous coverage keeps the whole unsent suffix: no tail-floor drop, no stop-tail trim or
            // suppression. WAV stop recovers it from disk, so only storage is released here. Without a WAV
            // the suffix is emitted as one prefix, even below 250 ms. Storage is released on every path.
            var leadingEmissions: [VADEmission] = []
            var suffixEmission: VADEmission?
            if emitAudio && sampleCount > 0 {
                // Test continuous coverage: a no-WAV stop splits its single pending span at each quiet cut, which
                // is emitted in order with its own evidence. Only a contiguous pending span is split.
                if let pendingStart = chunkStartSessionSamples, accumulatorSourceSpans.count == 1,
                   accumulatorSourceSpans[0].startSample == pendingStart,
                   accumulatorSourceSpans[0].endSample == pendingStart + sampleCount {
                    let pendingSpan = SourceSampleSpan(startSample: pendingStart, endSample: pendingStart + sampleCount)
                    for cut in partitionPendingStopSpans([pendingSpan]).cuts {
                        guard let start = chunkStartSessionSamples else { break }
                        if let piece = emitContinuousPrefix(
                            requestedSamples: cut.cutSample - start,
                            reason: "flush",
                            silenceMs: stopPhysicalTrailingSilenceMs,
                            speechMs: trailingSpeechMs,
                            endpointState: decisionTimeEndpointState,
                            pauseCut: cut
                        ) {
                            leadingEmissions.append(piece)
                        }
                    }
                }
                // After any cut pieces above, only the remainder is left in the accumulator.
                suffixEmission = emitContinuousPrefix(
                    requestedSamples: accumulatorSampleCount,
                    reason: "flush",
                    silenceMs: stopPhysicalTrailingSilenceMs,
                    speechMs: trailingSpeechMs,
                    endpointState: decisionTimeEndpointState
                )
            }
            clearAccumulator()
            resetAfterEmission()
            return VADFlushResult(
                emission: suffixEmission,
                stopTailSnapshot: stopTailSnapshot,
                stopTailMetrics: StopTailMetrics(action: .passthrough, trimmedSamples: 0, suppressedSamples: 0),
                leadingEmissions: leadingEmissions
            )
        }
        // The memory path keeps its hallucination guard; disk recovery is not VAD-gated.
        guard sampleCount >= 250 * 16 else {
            if !emitAudio {
                clearAccumulator()
                resetAfterEmission()
                return VADFlushResult(
                    emission: nil,
                    stopTailSnapshot: stopTailSnapshot,
                    stopTailMetrics: stopTailMetrics
                )
            }
            recordDiscard(
                samples: sampleCount,
                reason: "tail_floor",
                sourceStartSample: startSamples,
                sourceEndSample: sourceEndSamples,
                sourceSpans: accumulatorSourceSpans
            )
            FileLogger.shared.debug(.audio, "Chunk splitter: flush dropped sub-250 ms tail",
                                    payload: ["sampleCount": sampleCount])
            clearAccumulator()
            chunkStartSessionSamples = nil
            speechSamples = 0
            silenceSamples = 0
            bufferHighWaterSamples = 0
            return VADFlushResult(
                emission: nil,
                stopTailSnapshot: stopTailSnapshot,
                stopTailMetrics: stopTailMetrics
            )
        }
        if emitAudio,
           (trimTrailingSilence || (vadSilenceFilteringEnabled && endpointMachineEnabled)),
           !stopTailSnapshot.hasPendingSpeechEvidence {
            stopTailMetrics = StopTailMetrics(
                action: .suppress,
                trimmedSamples: 0,
                suppressedSamples: sampleCount
            )
            clearAccumulator()
            resetAfterEmission()
            return VADFlushResult(
                emission: nil,
                stopTailSnapshot: stopTailSnapshot,
                stopTailMetrics: stopTailMetrics
            )
        }
        FileLogger.shared.info(
            .audio,
            emitAudio ? "Chunk splitter: stop → emit" : "Chunk splitter: stop → disk recovery",
            payload: ["count": accumulatorSampleCount]
        )
        if speechSamples > 0, !isSileroEffective {
            gate.noteUtteranceEnded(
                quietestStrongDb: utteranceQuietestStrongDb,
                trailingSilenceDb: contiguousTrailingSilenceMinimumDb
            )
        }
        guard emitAudio else {
            clearAccumulator()
            resetAfterEmission()
            return VADFlushResult(
                emission: nil,
                stopTailSnapshot: stopTailSnapshot,
                stopTailMetrics: stopTailMetrics
            )
        }
        let emission = emit(
            reason: "flush",
            silenceMs: Double(contiguousTrailingSilenceSamples) / 16.0,
            speechMs: Double(speechSamples) / 16.0,
            endpointState: decisionTimeEndpointState,
            trimToPostRoll: trimTrailingSilence && stopTailSnapshot.hasPendingSpeechEvidence,
            trailingSilenceSamples: stopTailSnapshot.contiguousTrailingSilenceSamples,
            weightedSilenceCreditMs: stopWeightedSilenceCreditMs,
            physicalTrailingSilenceMs: stopPhysicalTrailingSilenceMs
        )
        if trimTrailingSilence, stopTailSnapshot.hasPendingSpeechEvidence {
            stopTailMetrics = StopTailMetrics(
                action: .trim,
                trimmedSamples: emission.trimmedTrailingSilenceSamples,
                suppressedSamples: 0
            )
        }
        return VADFlushResult(
            emission: emission,
            stopTailSnapshot: stopTailSnapshot,
            stopTailMetrics: stopTailMetrics
        )
    }
}

// MARK: - Converter Holder (Thread-safe via internal lock)

/// Thread-safe holder for the shared `AVAudioConverter`, protected by
/// `os_unfair_lock`. Mirrors the `VADContext` locking pattern so the
/// converter can be read/written from `vadQueue` without actor-isolation
/// violations or data races against `teardownEngine()`.
private final class ConverterHolder: @unchecked Sendable {
    private var unfairLock = os_unfair_lock()
    private var converter: AVAudioConverter?

    /// Returns the existing converter if its input format matches
    /// `inputFormat`; otherwise builds a new `AVAudioConverter(from:to:)`,
    /// stores it, and returns it. Returns `nil` if construction fails.
    func getOrCreate(inputFormat: AVAudioFormat, outputFormat: AVAudioFormat) -> AVAudioConverter? {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        if let existing = converter, existing.inputFormat == inputFormat {
            return existing
        }
        guard let c = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            converter = nil
            return nil
        }
        converter = c
        return c
    }

    /// Returns the current converter's input format, or `nil` if no
    /// converter exists yet. Used only for diagnostic logging.
    func currentInputFormat() -> AVAudioFormat? {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        return converter?.inputFormat
    }

    /// Nils out the stored converter. Safe to call from any thread
    /// (including the actor's `teardownEngine()`).
    func invalidate() {
        os_unfair_lock_lock(&unfairLock)
        defer { os_unfair_lock_unlock(&unfairLock) }
        converter = nil
    }
}

// MARK: - Disk Writer Holder (access via vadQueue serialization)

/// Thread-safe holder for the WAV file writer used during streaming disk
/// recording. All access is from `vadQueue` (serial), so no lock is needed.
/// Writes every resampled buffer (including silence) to disk so the full
/// session is available for batch transcription if the stream fails.
/// On write error, logs once at `.error` and disables further writes;
/// the network streaming path is unaffected.
private final class DiskWriterHolder: @unchecked Sendable {
    private var audioFile: AVAudioFile?
    private var disabled = false
    private var onWriteFailure: (@Sendable () -> Void)?
    private(set) var writtenSampleCount = 0

    /// Opens a WAV file for writing with the given format settings.
    /// Returns `false` on failure (sets the disabled flag internally).
    func open(url: URL, settings: [String: Any], onWriteFailure: (@Sendable () -> Void)?) -> Bool {
        self.onWriteFailure = onWriteFailure
        writtenSampleCount = 0
        guard let file = try? AVAudioFile(forWriting: url, settings: settings) else {
            audioFile = nil
            disabled = true
            onWriteFailure?()
            return false
        }
        audioFile = file
        disabled = false
        return true
    }

    /// Writes one PCM buffer to disk. Safe to call from `vadQueue` only.
    /// On write error, logs once and disables all future writes.
    func write(from buffer: AVAudioPCMBuffer) {
        guard let file = audioFile, !disabled else { return }
        do {
            try file.write(from: buffer)
            writtenSampleCount += Int(buffer.frameLength)
        } catch {
            FileLogger.shared.error(.audio, "stream WAV write failed — disabling disk recording")
            disabled = true
            audioFile = nil
            onWriteFailure?()
        }
    }

    /// Closes the file (finalizes WAV header on dealloc). Safe to call
    /// multiple times. Call from `vadQueue` after `vad.flush()`.
    func close() {
        audioFile = nil
        disabled = true
        onWriteFailure = nil
    }
}

private struct DiskRecoverySummary {
    let sampleCount: Int
    let chunkCount: Int
    let completed: Bool
}

/// Test continuous coverage: one completed 320-sample window, classified once at ingestion against the threshold then
/// in effect. `unknown` means the reference was unreliable, so the window neither breaks nor establishes activity.
private enum PauseWindowClass: Equatable {
    case quiet
    case active
    case unknown
}

/// Test continuous coverage: one saved window in the stop-partition history, in plain scalars.
private struct PauseHistoryEntry {
    let endSample: Int
    let db: Double
    let windowClass: PauseWindowClass
    let thresholdDb: Double
}

/// Test continuous coverage: why a quiet cut was placed. The cut window's dB and the threshold it was classified
/// against are kept explicitly so telemetry can show the acoustic basis of each intervention.
private struct PauseCutEvidence {
    let kind: String
    let decisionSample: Int
    let cutSample: Int
    let windowDb: Double
    let thresholdDb: Double
    let quietRunSamples: Int

    /// Explicit telemetry fields for the emit event of the chunk that ends at `cutSample`.
    var telemetryFields: [String: Any] {
        [
            "cutKind": kind,
            "decisionSample": Double(decisionSample),
            "cutSample": Double(cutSample),
            "cutWindowDb": windowDb,
            "thresholdDb": thresholdDb,
            "quietRunSamples": Double(quietRunSamples),
            // Both pause cut kinds skip the speech minimum, so every cut carries this explicit bypass marker.
            "speechMinBypassed": true
        ]
    }
}

private struct StopQueueResult {
    let memoryEmission: VADEmission?
    /// Test continuous coverage, no-WAV stop: earlier pieces split at quiet cuts, delivered in order before `memoryEmission`.
    var memoryLeadingEmissions: [VADEmission] = []
    let recoverySpans: [SourceSampleSpan]
    /// Test continuous coverage, disk stop: quiet-cut evidence keyed by cut sample, for the chunk ending at that sample.
    var pauseCuts: [Int: PauseCutEvidence] = [:]
    let writtenSampleCount: Int
    let finalizeTelemetryAfterRecovery: Bool
    /// Adaptive continuous coverage: audio that no recovery path can deliver. Stop reports failure.
    let continuousIncomplete: Bool
}

private func adjustDiskRecoverySpansForStop(
    _ spans: [SourceSampleSpan],
    snapshot: StopTailSnapshot,
    enabled: Bool,
    suppressSpeechlessRemainder: Bool,
    writtenSampleCount: Int,
    postRollSamples: Int
) -> (spans: [SourceSampleSpan], metrics: StopTailMetrics) {
    guard enabled || (suppressSpeechlessRemainder && !snapshot.hasPendingSpeechEvidence) else {
        return (
            spans,
            StopTailMetrics(action: .passthrough, trimmedSamples: 0, suppressedSamples: 0)
        )
    }
    // The silence counter reaches session end, but the WAV may stop inside speech.
    if snapshot.hasPendingSpeechEvidence,
       writtenSampleCount < snapshot.sessionEndSample {
        return (
            spans,
            StopTailMetrics(action: .passthrough, trimmedSamples: 0, suppressedSamples: 0)
        )
    }

    let action: StopTailAction = snapshot.hasPendingSpeechEvidence ? .trim : .suppress
    let endSample = min(max(0, writtenSampleCount), snapshot.sessionEndSample)
    let trailingSamples = min(snapshot.contiguousTrailingSilenceSamples, endSample)
    let cutoffSample = snapshot.hasPendingSpeechEvidence
        ? endSample - max(0, trailingSamples - postRollSamples)
        : min(max(0, snapshot.lastEmittedEndSample), endSample)
    let samplesToRemove = endSample - cutoffSample
    guard samplesToRemove > 0 else {
        return (spans, StopTailMetrics(action: action, trimmedSamples: 0, suppressedSamples: 0))
    }

    var adjustedSpans: [SourceSampleSpan] = []
    var removedSamples = 0
    for span in spans {
        let spanEndSample = min(span.endSample, endSample)
        guard spanEndSample > span.startSample else { continue }

        let retainedEndSample = min(spanEndSample, cutoffSample)
        if retainedEndSample > span.startSample {
            adjustedSpans.append(SourceSampleSpan(
                startSample: span.startSample,
                endSample: retainedEndSample
            ))
        }
        removedSamples += max(0, spanEndSample - max(span.startSample, cutoffSample))
    }

    return (
        adjustedSpans,
        StopTailMetrics(
            action: action,
            trimmedSamples: action == .trim ? removedSamples : 0,
            suppressedSamples: action == .suppress ? removedSamples : 0
        )
    )
}

private let maximumDiskRecoveryChunkSamples = 60 * 16_000

// Adaptive continuous quiet reference: 20 ms windows of raw PCM summarized in dBFS in a 256-window ring.
// The floor is the 20th percentile of that ring; the speech level is the median of speech windows in a
// 64-window ring. Quiet means floor + 6 dB, and only when the ring is warm and the levels are 20 dB apart.
private let pauseWindowSamples = 320
private let pauseRingWindowCount = 256
private let pauseSpeechRingWindowCount = 64
private let pauseWarmupWindowCount = 50
private let pauseSpeechMinWindowCount = 8
private let pauseFloorPercentile = 0.2
private let pauseQuietMarginDb = 6.0
private let pauseMinSeparationDb = 20.0
// Silent windows clamp here instead of -Infinity: 10^(-120/10) is the mean-square floor.
private let pauseDbClampMeanSquare = pow(10.0, -120.0 / 10.0)
// Test continuous coverage. Shadow promotion: a run of shadow strong or continuing frames at least 8 dB above the
// shadow floor, 300 ms long, and a 500 ms trailing window that swings at least 5 dB, promotes model silence. The
// model must also have been silent for 8 s in a row ending at the promotion frame, so ordinary speech pauses
// and word repeats never promote.
// Quiet cut: 4.5 s of quiet after activity cuts at the lowest window end in [D - 900 ms, D - 400 ms].
private let continuousShadowRunMinSamples = 4_800
private let continuousShadowMarginDb = 8.0
private let continuousShadowSwingWindowSamples = 8_000
private let continuousShadowSwingDb = 5.0
private let continuousRawSilenceRunMinSamples = 128_000
private let continuousQuietCutRunSamples = 72_000
/// Test continuous coverage: the stop partition's quiet run minimum (4 s). Live cuts keep the 4.5 s run above.
private let continuousQuietCutStopRunSamples = 64_000
private let continuousQuietCutLookbackSamples = 14_400
private let continuousQuietCutLeadSamples = 6_400
// Stop partition history: 60 s of 320-sample windows, scalar-only (about 3000 entries across four arrays).
private let stopPartitionHorizonSamples = 60 * 16_000
// Stop partition applies only to pending audio longer than 5 s.
private let stopPartitionMinPendingSamples = 5 * 16_000
private let pauseHistoryCapacity = stopPartitionHorizonSamples / 320

/// Nearest-rank percentile of the first `count` ring entries, computed from a sorted copy.
private func pauseRingPercentileDb(_ ring: [Double], count: Int, percentile: Double) -> Double {
    let sorted = ring.prefix(count).sorted()
    let rank = max(1, Int((percentile * Double(count)).rounded(.up)))
    return sorted[rank - 1]
}

private func emitDiskRecoverySpans(
    from url: URL,
    spans: [SourceSampleSpan],
    pauseCuts: [Int: PauseCutEvidence],
    vad: VADContext,
    handler: @escaping StreamingAudioRecorder.ChunkHandler,
    beforeNextChunk: (@Sendable () async -> Bool)?
) async throws -> DiskRecoverySummary {
    let file = try AVAudioFile(forReading: url)
    guard file.processingFormat.sampleRate == 16_000,
          file.processingFormat.channelCount == 1,
          file.processingFormat.commonFormat == .pcmFormatFloat32 else {
        throw NSError(
            domain: "StreamingAudioRecorder.DiskRecovery",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Session WAV format does not match 16 kHz mono float32"]
        )
    }

    var recoveredSamples = 0
    var recoveredChunks = 0
    for span in spans {
        var cursor = span.startSample
        while cursor < span.endSample {
            if let beforeNextChunk {
                let mayContinue = await beforeNextChunk()
                guard mayContinue else {
                    return DiskRecoverySummary(
                        sampleCount: recoveredSamples,
                        chunkCount: recoveredChunks,
                        completed: false
                    )
                }
            }
            let frameCount = min(maximumDiskRecoveryChunkSamples, span.endSample - cursor)
            guard let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(frameCount)
            ) else {
                throw NSError(
                    domain: "StreamingAudioRecorder.DiskRecovery",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "Could not allocate session WAV recovery buffer"]
                )
            }
            file.framePosition = Int64(cursor)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(frameCount))
            let samplesRead = Int(buffer.frameLength)
            guard samplesRead > 0,
                  let channelSamples = buffer.floatChannelData?[0] else {
                throw NSError(
                    domain: "StreamingAudioRecorder.DiskRecovery",
                    code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "Session WAV ended before the confirmed sample count"]
                )
            }

            let samples = Array(UnsafeBufferPointer(start: channelSamples, count: samplesRead))
            if let beforeNextChunk {
                let mayContinue = await beforeNextChunk()
                guard mayContinue else {
                    return DiskRecoverySummary(
                        sampleCount: recoveredSamples,
                        chunkCount: recoveredChunks,
                        completed: false
                    )
                }
            }
            let chunkSpan = SourceSampleSpan(
                startSample: cursor,
                endSample: cursor + samplesRead
            )
            // A quiet cut ends its piece, so the piece's last chunk carries that cut's evidence.
            let chunkId = vad.recordDiskRemainderEmission(chunkSpan, pauseCut: pauseCuts[chunkSpan.endSample])
            handler(chunkId, samples)
            FileLogger.shared.debug(.audio, "Chunk splitter: disk remainder chunk",
                                    payload: ["chunkId": chunkId,
                                              "sampleCount": samplesRead])
            recoveredSamples += samplesRead
            recoveredChunks += 1
            cursor += samplesRead
        }
    }
    return DiskRecoverySummary(
        sampleCount: recoveredSamples,
        chunkCount: recoveredChunks,
        completed: true
    )
}

// MARK: - Stopped Flag (access via vadQueue serialization)

/// Lockless stopped flag for preventing orphaned tap callbacks after stop().
/// All access is from `vadQueue` (serial), so no lock is needed.
/// Set in stop()'s vadQueue.async block, read in processTapBuffer (also on vadQueue).
private final class StoppedFlag: @unchecked Sendable {
    private var stopped = false
    func set(_ value: Bool) { stopped = value }
    var isStopped: Bool { stopped }
}

// MARK: - Converter Accounting (access via vadQueue serialization)

/// Per-session converter accounting. Access is vadQueue-only, so no lock is needed.
private final class ConverterAccounting: @unchecked Sendable {
    var inputFramesTotal = 0
    var outputFramesTotal = 0
    var expectedOutputTotal = 0.0
    var debugLoggedBuffers = 0
}

// MARK: - Continuous Buffer IDs (access via vadQueue serialization)

/// Per-session IDs for converted buffers. Access is vadQueue-only, so no lock is needed.
private final class ContinuousBufferIDCounter: @unchecked Sendable {
    private var nextValue: UInt32 = 0

    func takeNext() -> UInt32 {
        defer { nextValue += 1 }
        return nextValue
    }
}

// MARK: - Streaming Audio Recorder

/// Captures microphone audio via `AVAudioEngine`, runs a level- and shape-based voice detector
/// state machine, and emits pause-bounded float32 PCM chunks via a callback.
///
/// Chunks are delivered as `[Float]` at 16 kHz mono, one chunk per detected
/// speech segment. The caller should forward them to a Whisper streaming server
/// (e.g. via WebSocket).
///
/// ## Thread safety
/// The audio-tap callback runs on a real-time audio thread. The callback is
/// minimal — it reads the buffer, copies samples, and dispatches all heavy
/// work (RMS, voice detection, chunk emission) to a dedicated serial `vadQueue`. Detector
/// state is protected internally by `os_unfair_lock`.
actor StreamingAudioRecorder {
    typealias ChunkHandler = @Sendable (UInt32, [Float]) -> Void
    typealias ContinuousBufferHandler = @Sendable (UInt32, [Float]) -> Void

    // MARK: - Private Properties

    private let engine = AVAudioEngine()
    private var isRecording = false
    /// True when the current session uses Test's fixed-pause cut policy (chunked dictation, no continuous-buffer
    /// consumer). Snapshotted once per `start` and cleared when a start fails; the sender reads it after `start`.
    private(set) var usesTestChunkPolicy = false
    private var sessionWAVURL: URL?
    private var onChunk: ChunkHandler?
    private var onChunkSplitterState: ((ChunkSplitterFrameState) -> Void)?

    /// Thread-safe holder for the lazy `AVAudioConverter`; access only
    /// through its lock-protected methods (never actor-isolated `var`).
    private let converterHolder = ConverterHolder()

    /// Thread-safe holder for the WAV disk writer; accessed only from
    /// `vadQueue` (serial) — no additional locking needed.
    private let diskWriter = DiskWriterHolder()

    /// Lockless stopped flag; set on vadQueue in stop(), read on vadQueue in processTapBuffer.
    private let stoppedFlag = StoppedFlag()

    /// Per-session converter accounting; accessed only from `vadQueue` (serial).
    private let accounting = ConverterAccounting()

    /// Tracks whether a tap is installed, enabling idempotent teardown.
    private var tapInstalled = false

    /// Route changes reset the voice detector baseline and analysis filter without touching
    /// the captured PCM stream.
    private var routeChangeObserver: NSObjectProtocol?

    /// Serial queue for audio processing off the real-time audio thread.
    private let vadQueue = DispatchQueue(label: "com.ritoras.chunk-splitter", qos: .userInitiated)

    /// Voice detector state machine; accessed only via `process()`/`flush()` which lock internally.
    private let vad: VADContext
    private let vadGateConfig: VADGateConfig
    private let trimTrailingSilenceOnStopEnabled: Bool
    private let vadSilenceFilteringEnabled: Bool
    private var telemetryFlushable: VADTelemetryFlushable?

    // MARK: - Initialization

    init() {
        let vadSource = SharedConfig.vadSource()
        // Test overrides the resolved pause at runtime only; the stored chunk-splitter setting is not rewritten.
        let pauseMs = vadSource == .test ? VADSource.testPauseMs : SharedConfig.chunkSplitterSilenceMs()
        let silenceSamples = Int(Double(pauseMs) * 16.0)
        let minSpeechSamples = Int(Double(SharedConfig.streamVadMinSpeechMs()) * 16.0)
        let minChunkSamples = Int(Double(SharedConfig.streamVadMinChunkMs()) * 16.0)
        let maxNoiseSamples = Int(SharedConfig.streamVadMaxNoiseSec() * 16000.0)
        let trimTrailingSilenceOnStopEnabled = SharedConfig.trimTrailingSilenceOnStopEnabled()
        let vadSilenceFilteringEnabled = SharedConfig.vadSilenceFilteringEnabled()
        let vadSilenceFilteringPreRollMs = min(
            1_000,
            max(0, SharedConfig.vadSilenceFilteringPreRollMs())
        )
        self.trimTrailingSilenceOnStopEnabled = trimTrailingSilenceOnStopEnabled
        self.vadSilenceFilteringEnabled = vadSilenceFilteringEnabled
        let sileroConfiguration = SharedConfig.sileroEvidenceConfiguration()
        let adaptiveThresholds = SharedConfig.streamVadAdaptiveThresholds()
        let endpointMachineEnabled = SharedConfig.streamEndpointMachineEnabled()
        let vadGateConfig = VADGateConfig(
            mode: SharedConfig.streamVadMode(),
            staticRms: SharedConfig.streamVadSpeechRms(),
            adaptiveDeltaDb: SharedConfig.streamVadAdaptiveDeltaDb(),
            adaptiveContinuationDeltaDb: SharedConfig.streamVadAdaptiveContinuationDeltaDb(),
            adaptiveAbsoluteSpeechFloorDb: SharedConfig.streamVadAbsoluteSpeechFloorDb(),
            adaptiveRiseSpeedMultiplier: 1.0,
            adaptiveSilenceDeltaDb: SharedConfig.streamVadAdaptiveSilenceDeltaDb(),
            ceilingMarginDb: SharedConfig.streamVadCeilingMarginDb(),
            adaptiveStaleFloorSeconds: SharedConfig.streamVadStaleFloorSeconds(),
            adaptiveFallTauSeconds: SharedConfig.streamVadFallTauSeconds(),
            adaptiveDynamicsEnabled: SharedConfig.streamVadDynamicsEnabled(),
            adaptiveDynamicsSpreadDb: SharedConfig.streamVadDynamicsSpreadDb(),
            adaptiveFlatSpreadDb: SharedConfig.streamVadFlatSpreadDb(),
            loudRegimeEnabled: SharedConfig.streamVadLoudRegimeEnabled(),
            loudRegimeEnterDb: SharedConfig.streamVadLoudFloorRegimeEnterDb(),
            loudRegimeExitDb: SharedConfig.streamVadLoudFloorRegimeExitDb(),
            loudRegimeEnterMs: SharedConfig.streamVadLoudRegimeEnterMs(),
            loudRegimeExitMs: SharedConfig.streamVadLoudRegimeExitMs(),
            loudStrongDeltaDb: SharedConfig.streamVadLoudStrongDeltaDb(),
            loudContinuationDeltaDb: SharedConfig.streamVadLoudContinuationDeltaDb(),
            loudSilenceDeltaDb: SharedConfig.streamVadLoudSilenceDeltaDb(),
            loudRiseDbPerSec: SharedConfig.streamVadLoudRiseDbPerSec(),
            loudDynamicsSpreadDb: SharedConfig.streamVadLoudDynamicsSpreadDb(),
            whisperHighBandRatioDb: SharedConfig.streamVadWhisperHighBandRatioDb()
        )
        self.vadGateConfig = vadGateConfig
        vad = VADContext(
            gateConfig: vadGateConfig,
            silenceThresholdSamples: silenceSamples,
            minSpeechSamples: minSpeechSamples,
            minChunkSamples: minChunkSamples,
            maxNoiseSamples: maxNoiseSamples,
            endpointMachineEnabled: endpointMachineEnabled,
            utteranceRelativeResetEnabled: SharedConfig.streamVadUtteranceRelativeResetEnabled(),
            adaptiveThresholds: adaptiveThresholds,
            loudFlatSpreadDb: SharedConfig.streamVadLoudFlatSpreadDb(),
            loudFlatTerminateSeconds: SharedConfig.streamVadLoudFlatTerminateSeconds(),
            loudFlatTerminateEnabled: SharedConfig.streamVadLoudFlatTerminateEnabled(),
            analysisHpfEnabled: SharedConfig.streamVadAnalysisHpfEnabled(),
            analysisHpfCutoffHz: SharedConfig.Defaults.streamVadHpfCutoffHzDefault,
            vadSource: vadSource,
            trimTrailingSilenceOnStopEnabled: trimTrailingSilenceOnStopEnabled,
            vadSilenceFilteringEnabled: vadSilenceFilteringEnabled,
            vadSilenceFilteringPreRollSamples: vadSilenceFilteringPreRollMs * 16,
            sileroConfiguration: sileroConfiguration
        )
    }

    // MARK: - Start

    /// Begins streaming audio capture.
    ///
    /// - Parameter onChunk: Called on vadQueue for each detected speech
    ///   segment. The first argument is a monotonically increasing chunk ID
    ///   (starting at 0); the second is float32 PCM samples at 16 kHz mono.
    /// - Parameter onContinuousBuffer: Optional callback called on vadQueue
    ///   for every converted 16 kHz mono buffer, including silence. Its IDs
    ///   increase from 0 for each recording session.
    /// - Parameter onChunkSplitterState: Called on vadQueue after each processed audio
    ///   frame with the current detector and endpoint state.
    /// - Parameter telemetry: Optional per-frame chunk splitter telemetry sink. Telemetry
    ///   callbacks run on vadQueue and are disabled when this is `nil`.
    /// - Throws: `AudioRecorder.AudioRecorderError.permissionDenied` or `.permissionNotRequested`
    ///   if mic access is unavailable; `AudioRecorder.AudioRecorderError.invalidSessionConfiguration`
    ///   if session setup fails; `StreamingRecorderError.engineStartFailed` if
    ///   the audio engine cannot start.
    func start(
        fileURL: URL? = nil,
        sessionID: UUID? = nil,
        onChunk: @escaping ChunkHandler,
        onContinuousBuffer: ContinuousBufferHandler? = nil,
        onChunkSplitterState: ((ChunkSplitterFrameState) -> Void)? = nil,
        telemetry: VADTelemetrySink? = nil,
        onRecordingWriteFailure: (@Sendable () -> Void)? = nil
    ) async throws {
        guard !isRecording else {
            throw StreamingRecorderError.alreadyStreaming
        }
        sessionWAVURL = nil

        // 1. Check microphone permission
        let permission = AVAudioApplication.shared.recordPermission
        switch permission {
        case .granted:
            break
        case .denied:
            throw AudioRecorder.AudioRecorderError.permissionDenied
        case .undetermined:
            throw AudioRecorder.AudioRecorderError.permissionNotRequested
        @unknown default:
            throw AudioRecorder.AudioRecorderError.permissionNotRequested
        }

        // 2. Configure audio session (must be before engine start)
        do {
            try AudioSession.configure()
        } catch {
            throw AudioRecorder.AudioRecorderError.invalidSessionConfiguration(error)
        }

        let vad = self.vad
        let vadQueue = self.vadQueue
        var startCompleted = false
        defer {
            if !startCompleted {
                teardownEngine()
                vadQueue.sync { vad.releaseSileroClassifier() }
                self.onChunk = nil
                self.onChunkSplitterState = nil
                usesTestChunkPolicy = false
                isRecording = false
                AudioSession.deactivate()
            }
        }

        self.onChunk = onChunk
        self.onChunkSplitterState = onChunkSplitterState
        self.telemetryFlushable = telemetry as? VADTelemetryFlushable
        // Session policy: requested Adaptive or Test streams without a continuous-buffer consumer.
        let continuousCoverage = (vad.requestedVADSource == .adaptive || vad.requestedVADSource == .test)
            && onContinuousBuffer == nil
        vad.configureContinuousCoverage(enabled: continuousCoverage)
        usesTestChunkPolicy = continuousCoverage && vad.requestedVADSource == .test
        vad.prepareForSession()
        vad.setTelemetrySink(telemetry)

        // 3. Build the 16 kHz mono target format (converter output)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16000,
            channels: 1,
            interleaved: false
        ) else {
            FileLogger.shared.logDurable(.error, .audio, "CRASH-PROOF: Could not create 16kHz mono float32 audio format",
                                         session: sessionID.map { .init(id: $0) })
            throw StreamingRecorderError.engineStartFailed(
                NSError(domain: "StreamingAudioRecorder", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Could not create 16kHz mono float32 audio format"])
            )
        }

        // Optionally open disk WAV writer for continuous recording
        if let wavURL = fileURL {
            if !diskWriter.open(url: wavURL, settings: targetFormat.settings, onWriteFailure: onRecordingWriteFailure) {
                FileLogger.shared.error(.audio, "stream WAV open failed — disk recording disabled")
            } else {
                sessionWAVURL = wavURL
            }
        }

        let inputNode = engine.inputNode

        // 4. Get the input node's NATIVE format
        let nativeFormat = inputNode.outputFormat(forBus: 0)
        guard nativeFormat.sampleRate > 0 else {
            FileLogger.shared.logDurable(.error, .audio, "CRASH-PROOF: Audio input unavailable (no microphone route)")
            throw StreamingRecorderError.engineStartFailed(
                NSError(domain: "StreamingAudioRecorder", code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "Audio input unavailable (no microphone route)"])
            )
        }
        guard nativeFormat.channelCount >= 1 else {
            FileLogger.shared.logDurable(.error, .audio, "CRASH-PROOF: Audio input has no channels")
            throw StreamingRecorderError.nativeFormatUnavailable(
                "Input node has \(nativeFormat.channelCount) channels"
            )
        }

        // Capture references for the closure (no actor self capture).
        let handler = onChunk
        let continuousBufferHandler = onContinuousBuffer
        let continuousBufferIDCounter = onContinuousBuffer.map { _ in ContinuousBufferIDCounter() }
        let stateHandler = onChunkSplitterState
        let telemetryFlushable = self.telemetryFlushable
        let converterHolder = self.converterHolder
        let diskWriter = self.diskWriter
        let stoppedFlag = self.stoppedFlag
        let accounting = self.accounting

        // 6. Install tap with NATIVE format (REMOVES the format-mismatch crash)
        let tapBlock: AVAudioNodeTapBlock = { buffer, _ in
            let frameLength = Int(buffer.frameLength)
            guard frameLength > 0,
                  let channelData = buffer.floatChannelData else {
                FileLogger.shared.debug(.audio, "tap callback: invalid buffer",
                                        payload: ["frameLength": frameLength,
                                                  "hasChannelData": buffer.floatChannelData != nil])
                return
            }

            // Capture the delivered buffer's format — this is the ground truth
            // for what the hardware actually delivered.
            let deliveredFormat = buffer.format
            let deliveredSampleRate = deliveredFormat.sampleRate
            let deliveredChannelCount = Int(deliveredFormat.channelCount)

            // A degenerate delivered format (sampleRate 0) would produce
            // NaN/Inf in the output capacity calculation — guard it out.
            guard deliveredSampleRate > 0 else { return }

            // Copy all channel samples into a flat array (bounded, acceptable on audio thread)
            var samples = [Float]()
            samples.reserveCapacity(frameLength * deliveredChannelCount)
            for ch in 0..<deliveredChannelCount {
                let ptr = UnsafeBufferPointer(start: channelData[ch], count: frameLength)
                samples.append(contentsOf: ptr)
            }

            // Dispatch ALL heavy work (resampling, RMS, VAD, emission) to the serial queue
            vadQueue.async {
                Self.processTapBuffer(
                    samples: samples,
                    frameLength: frameLength,
                    deliveredFormat: deliveredFormat,
                    deliveredSampleRate: deliveredSampleRate,
                    deliveredChannelCount: deliveredChannelCount,
                    converterHolder: converterHolder,
                    targetFormat: targetFormat,
                    vad: vad,
                    handler: handler,
                    continuousBufferHandler: continuousBufferHandler,
                    continuousBufferIDCounter: continuousBufferIDCounter,
                    stateHandler: stateHandler,
                    telemetryFlushable: telemetryFlushable,
                    diskWriter: diskWriter,
                    stoppedFlag: stoppedFlag,
                    accounting: accounting
                )
            }
        }
        inputNode.installTap(
            onBus: 0,
            bufferSize: 4096,
            format: nativeFormat,
            block: tapBlock
        )
        tapInstalled = true

        // 7. Prepare and start engine
        vad.resetAnalysisPath()
        engine.prepare()
        do {
            try engine.start()
        } catch {
            throw StreamingRecorderError.engineStartFailed(error)
        }

        vadQueue.sync {
            telemetryFlushable?.flush()
        }

        isRecording = true
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: nil
        ) { _ in
            vad.resetAfterRouteChange()
        }

        var startedPayload: [String: Any] = [
            "rms": vadGateConfig.staticRms,
            "mode": vadGateConfig.mode.rawValue,
            "silenceMs": vad.silenceThresholdSamples / 16,
            "minSpeechMs": SharedConfig.streamVadMinSpeechMs(),
            "minChunkMs": SharedConfig.streamVadMinChunkMs(),
            "maxNoiseSec": SharedConfig.streamVadMaxNoiseSec(),
            "analysisHpf": SharedConfig.streamVadAnalysisHpfEnabled(),
            "hpfCutoffHz": SharedConfig.Defaults.streamVadHpfCutoffHzDefault
        ]
        switch vadGateConfig.mode {
        case .staticMode:
            break
        case .adaptive:
            startedPayload["deltaDb"] = vadGateConfig.adaptiveDeltaDb
        }
        FileLogger.shared.info(.audio, "Started", payload: startedPayload,
                               session: sessionID.map { .init(id: $0) })
        startCompleted = true
    }

    // MARK: - Process Tap Buffer

    /// Processes one buffer of captured audio on the vadQueue: lazily builds or
    /// reuses an AVAudioConverter, resamples to 16 kHz mono, runs RMS + VAD,
    /// and emits chunks via the handler. This is a static method so the type
    /// checker can resolve it independently of the tap closure.
    private static func processTapBuffer(
        samples: [Float],
        frameLength: Int,
        deliveredFormat: AVAudioFormat,
        deliveredSampleRate: Double,
        deliveredChannelCount: Int,
        converterHolder: ConverterHolder,
        targetFormat: AVAudioFormat,
        vad: VADContext,
        handler: ChunkHandler,
        continuousBufferHandler: ContinuousBufferHandler?,
        continuousBufferIDCounter: ContinuousBufferIDCounter?,
        stateHandler: ((ChunkSplitterFrameState) -> Void)?,
        telemetryFlushable: VADTelemetryFlushable?,
        diskWriter: DiskWriterHolder,
        stoppedFlag: StoppedFlag,
        accounting: ConverterAccounting
    ) {
        // Discard any emission from a late tap callback that runs after stop() set the flag.
        guard !stoppedFlag.isStopped else { return }

        // --- Lazy converter construction / route-change rebuild ---
        // Log a warning if the format changed since the previous buffer.
        let oldFormat = converterHolder.currentInputFormat()
        guard let converter = converterHolder.getOrCreate(
            inputFormat: deliveredFormat,
            outputFormat: targetFormat
        ) else {
            FileLogger.shared.error(.audio,
                "Failed to build AVAudioConverter from delivered format \(deliveredFormat)")
            return
        }
        if oldFormat == nil {
            FileLogger.shared.info(.audio, "converter session formats",
                                   payload: ["nativeHz": Int(deliveredSampleRate),
                                             "nativeCh": deliveredChannelCount,
                                             "targetHz": 16000,
                                             "targetCh": 1])
        } else if let old = oldFormat, old != deliveredFormat {
            FileLogger.shared.info(.audio,
                "Format change detected — rebuilt converter",
                payload: ["old": "\(old)", "new": "\(deliveredFormat)"])
        }

        // Build input AVAudioPCMBuffer using the delivered format
        // (must be `isEqual:` to converter.inputFormat).
        guard let inputBuffer = AVAudioPCMBuffer(
            pcmFormat: deliveredFormat,
            frameCapacity: AVAudioFrameCount(frameLength)
        ) else {
            FileLogger.shared.error(.audio, "Failed to allocate converter input buffer")
            return
        }
        inputBuffer.frameLength = AVAudioFrameCount(frameLength)
        for ch in 0..<deliveredChannelCount {
            let offset = ch * frameLength
            let dst = inputBuffer.floatChannelData![ch]
            for i in 0..<frameLength {
                dst[i] = samples[offset + i]
            }
        }

        // Allocate output buffer in target format (16 kHz mono float32)
        let outputCapacity = AVAudioFrameCount(
            ceil(Double(frameLength) * 16000.0 / deliveredSampleRate) + 128
        )
        guard let outputBuffer = AVAudioPCMBuffer(
            pcmFormat: targetFormat,
            frameCapacity: outputCapacity
        ) else {
            FileLogger.shared.error(.audio, "Failed to allocate converter output buffer")
            return
        }

        // Convert native → 16 kHz mono using the block-based API
        // (the simple convert(to:from:) cannot perform sample-rate conversion,
        // per Apple's AVAudioConverter.h and TN3136).
        var convError: NSError?
        var consumed = false
        let inputBlock: AVAudioConverterInputBlock = { _, inStatus in
            if consumed {
                inStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inStatus.pointee = .haveData
            return inputBuffer
        }

        var drained = [Float]()
        drained.reserveCapacity(Int(outputCapacity))
        var iterations = 0
        var statusChars = ""
        let maxDrainIterations = 16

        drainLoop: while true {
            guard iterations < maxDrainIterations else {
                FileLogger.shared.warn(.audio, "converter drain hit iteration cap")
                break drainLoop
            }

            iterations += 1
            convError = nil
            let status = converter.convert(to: outputBuffer, error: &convError, withInputFrom: inputBlock)
            let n = Int(outputBuffer.frameLength)
            if n > 0 {
                // Write every converted buffer to disk (incl. silence) so the full
                // session is available for batch transcription if the stream fails.
                diskWriter.write(from: outputBuffer)

                // Copy before the next convert call overwrites the output buffer.
                let outputPtr = UnsafeBufferPointer(
                    start: outputBuffer.floatChannelData![0],
                    count: n
                )
                drained.append(contentsOf: outputPtr)
            }

            switch status {
            case .haveData:
                statusChars.append("H")
                continue drainLoop
            case .inputRanDry:
                statusChars.append("R")
                break drainLoop
            case .endOfStream:
                statusChars.append("S")
                FileLogger.shared.debug(.audio, "converter returned unexpected endOfStream")
                break drainLoop
            case .error:
                statusChars.append("E")
                let detail = convError.map { $0.localizedDescription } ?? "unknown error"
                FileLogger.shared.error(.audio, "Converter error: \(detail)")
                break drainLoop
            @unknown default:
                statusChars.append("X")
                FileLogger.shared.debug(.audio, "converter returned unknown status")
                break drainLoop
            }
        }

        guard !drained.isEmpty else { return }

        // This path deliberately precedes and does not consult VAD state: every
        // converted buffer, including silence, reaches the continuous consumer.
        if let continuousBufferHandler, let continuousBufferIDCounter {
            continuousBufferHandler(continuousBufferIDCounter.takeNext(), drained)
        }

        let expectedOutput = Double(frameLength) * 16000.0 / deliveredSampleRate
        accounting.inputFramesTotal += frameLength
        accounting.outputFramesTotal += drained.count
        accounting.expectedOutputTotal += expectedOutput

        if accounting.debugLoggedBuffers < 10 {
            accounting.debugLoggedBuffers += 1
            let inputChannelSamples = Array(samples.prefix(frameLength))
            FileLogger.shared.debug(.audio, "converter buffer accounting",
                                    payload: ["inFrames": frameLength,
                                              "outFrames": drained.count,
                                              "expected": Int(expectedOutput.rounded()),
                                              "iterations": iterations,
                                              "statuses": statusChars,
                                              "inRms": AudioMath.dcCorrectedRMS(inputChannelSamples),
                                              "outRms": AudioMath.dcCorrectedRMS(drained)])
        }

        // RMS computation (off audio thread) — DC-corrected (mean-subtracted),
        // matching the reference client: rms = sqrt(mean((s - mean(s))^2)).
        // VAD processing (locks internally via os_unfair_lock)
        // frameLength = post-conversion (16 kHz) — VAD tunables are in 16 kHz samples
        // Each emission takes its own summary before the next due cap is drained, so every emission
        // reports once, in order. `drainContinuousCap` is nil outside continuous coverage.
        var nextEmission = vad.process(frame: drained, frameLength: drained.count)
        telemetryFlushable?.flushIfNeeded()
        repeat {
            if let stateHandler = stateHandler {
                let emissionSummary = vad.takePendingEmissionSummary()
                stateHandler(vad.frameState(emissionSummary: emissionSummary))
            }

            // Emit chunk if ready (handler runs synchronously on vadQueue)
            if let emission = nextEmission {
                FileLogger.shared.debug(.audio, "Chunk splitter: emission",
                                        payload: ["chunkId": emission.chunkId,
                                                  "sampleCount": emission.samples.count])
                handler(emission.chunkId, emission.samples)
                nextEmission = vad.drainContinuousCap()
            }
        } while nextEmission != nil
    }

    // MARK: - Teardown

    /// Idempotent engine teardown: removes the tap (if installed) and stops the
    /// engine. Safe to call multiple times; `removeTap` does not raise an
    /// NSException when no tap is installed.
    private func teardownEngine() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        converterHolder.invalidate()
    }

    // MARK: - Stop

    func isCurrentlyRecording() -> Bool {
        isRecording
    }

    /// Stops streaming audio capture and flushes any in-progress accumulator
    /// as a final chunk. `false` indicates an incomplete requested disk recovery;
    /// the caller should use its existing stop-time failure handling.
    /// - Parameter recoverDiskRemainder: Disable stop-time audio delivery for
    ///   cancel/unified teardown.
    /// - Parameter beforeRecoveryChunk: Provides bounded producer backpressure;
    ///   `false` leaves the WAV remainder retained.
    @discardableResult
    func stop(
        recoverDiskRemainder: Bool = true,
        sessionID: UUID? = nil,
        beforeRecoveryChunk: (@Sendable () async -> Bool)? = nil
    ) async -> Bool {
        guard isRecording else { return true }
        isRecording = false

        if let observer = routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            routeChangeObserver = nil
        }

        // Tear down engine and tap idempotently
        teardownEngine()
        AudioSession.deactivate()

        // Flush any in-progress accumulator. Route through vadQueue so it
        // runs AFTER all pending process() blocks complete (serial ordering).
        let vadQueue = self.vadQueue
        let vad = self.vad
        let diskWriter = self.diskWriter
        let recoveryWAVURL = self.sessionWAVURL
        let chunkHandler = self.onChunk
        let stateHandler = self.onChunkSplitterState
        let stoppedFlag = self.stoppedFlag
        let accounting = self.accounting
        let telemetryFlushable = self.telemetryFlushable
        let trimStopTail = trimTrailingSilenceOnStopEnabled && recoverDiskRemainder
        let silenceFilteringEnabled = vadSilenceFilteringEnabled && vad.endpointMachineEnabled
        let result: StopQueueResult = await withCheckedContinuation { continuation in
            vadQueue.async {
                stoppedFlag.set(true)
                let shouldRecoverDisk = recoveryWAVURL != nil && recoverDiskRemainder
                let flushResult = vad.flush(
                    emitAudio: recoveryWAVURL == nil && recoverDiskRemainder,
                    trimTrailingSilence: trimStopTail
                )
                var recoverySpans: [SourceSampleSpan] = []
                var pauseCuts: [Int: PauseCutEvidence] = [:]
                var writtenSampleCount = 0
                var stopTailMetrics = flushResult.stopTailMetrics
                if let recoveryWAVURL {
                    vad.releaseSileroClassifier()
                    diskWriter.close()
                    writtenSampleCount = diskWriter.writtenSampleCount
                    if shouldRecoverDisk {
                        let unadjustedSpans = vad.diskRecoverySpans(
                            writtenSampleCount: writtenSampleCount
                        )
                        if vad.continuousCoverageEnabled {
                            // Continuous coverage: the unsent suffix is never trimmed or suppressed, so the
                            // spans pass through. flush already reported passthrough metrics. Pending audio
                            // longer than 5 s is split at quiet cuts, each piece keeps its own chunk.
                            let partition = vad.partitionPendingStopSpans(unadjustedSpans)
                            recoverySpans = partition.spans
                            pauseCuts = Dictionary(
                                partition.cuts.map { ($0.cutSample, $0) },
                                uniquingKeysWith: { _, new in new }
                            )
                        } else {
                            let adjustedRecovery = adjustDiskRecoverySpansForStop(
                                unadjustedSpans,
                                snapshot: flushResult.stopTailSnapshot,
                                enabled: trimStopTail,
                                suppressSpeechlessRemainder: silenceFilteringEnabled,
                                writtenSampleCount: writtenSampleCount,
                                postRollSamples: vad.postRollSamples
                            )
                            recoverySpans = adjustedRecovery.spans
                            stopTailMetrics = adjustedRecovery.metrics
                        }
                        if recoverySpans.isEmpty {
                            FileLogger.shared.info(.audio, "Chunk splitter: disk remainder recovery",
                                                   payload: ["writtenSamples": writtenSampleCount,
                                                             "requestedSamples": 0,
                                                             "recoveredSamples": 0,
                                                             "chunks": 0,
                                                             "spans": 0,
                                                             "completed": true],
                                                   session: sessionID.map { .init(id: $0) })
                        }
                    }
                }
                FileLogger.shared.info(.audio, "Chunk splitter: stop trailing-silence decision",
                                       payload: ["case": stopTailMetrics.action.rawValue,
                                                 "trimmedSamples": stopTailMetrics.trimmedSamples,
                                                 "suppressedSamples": stopTailMetrics.suppressedSamples],
                                       session: sessionID.map { .init(id: $0) })
                let finalizeTelemetryAfterRecovery = shouldRecoverDisk && !recoverySpans.isEmpty
                var continuousIncomplete = false
                if recoverDiskRemainder, vad.continuousCoverageEnabled {
                    // A spill loss is recoverable from the WAV, so only a no-WAV loss or a short WAV fails.
                    continuousIncomplete = recoveryWAVURL == nil
                        ? vad.continuousSpillLost
                        : vad.continuousWrittenShortfall(writtenSampleCount: writtenSampleCount)
                    if continuousIncomplete {
                        FileLogger.shared.error(.audio, "Continuous coverage incomplete at stop",
                                                payload: ["writtenSamples": writtenSampleCount,
                                                          "hasWAV": recoveryWAVURL != nil],
                                                session: sessionID.map { .init(id: $0) })
                    }
                }
                if !finalizeTelemetryAfterRecovery {
                    vad.endTelemetrySession()
                    telemetryFlushable?.flush()
                    if let stateHandler {
                        let emissionSummary = vad.takePendingEmissionSummary()
                        stateHandler(vad.frameState(emissionSummary: emissionSummary))
                    }
                    if recoveryWAVURL == nil {
                        vad.releaseSileroClassifier()
                        diskWriter.close()
                    }
                }
                let ratio = accounting.outputFramesTotal > 0
                    ? Double(accounting.inputFramesTotal) / Double(accounting.outputFramesTotal)
                    : 0.0
                let driftFrames = Int(Double(accounting.outputFramesTotal) - accounting.expectedOutputTotal)
                FileLogger.shared.info(.audio, "converter session accounting",
                                       payload: ["inFrames": accounting.inputFramesTotal,
                                                 "outFrames": accounting.outputFramesTotal,
                                                 "ratio": ratio,
                                                 "driftFrames": driftFrames,
                                                 "driftMs": Double(driftFrames) / 16.0],
                                       session: sessionID.map { .init(id: $0) })
                accounting.inputFramesTotal = 0
                accounting.outputFramesTotal = 0
                accounting.expectedOutputTotal = 0.0
                accounting.debugLoggedBuffers = 0
                continuation.resume(returning: StopQueueResult(
                    memoryEmission: flushResult.emission,
                    memoryLeadingEmissions: flushResult.leadingEmissions,
                    recoverySpans: recoverySpans,
                    pauseCuts: pauseCuts,
                    writtenSampleCount: writtenSampleCount,
                    finalizeTelemetryAfterRecovery: finalizeTelemetryAfterRecovery,
                    continuousIncomplete: continuousIncomplete
                ))
            }
        }

        var recoveryCompleted = !result.continuousIncomplete
        if result.finalizeTelemetryAfterRecovery {
            var recoverySummary = DiskRecoverySummary(sampleCount: 0, chunkCount: 0, completed: true)
            var recoveryFailed = false
            if let recoveryWAVURL, let chunkHandler {
                do {
                    recoverySummary = try await emitDiskRecoverySpans(
                        from: recoveryWAVURL,
                        spans: result.recoverySpans,
                        pauseCuts: result.pauseCuts,
                        vad: vad,
                        handler: chunkHandler,
                        beforeNextChunk: beforeRecoveryChunk
                    )
                } catch {
                    recoveryFailed = true
                    recoveryCompleted = false
                    recoverySummary = DiskRecoverySummary(
                        sampleCount: 0,
                        chunkCount: 0,
                        completed: false
                    )
                    let failure = error as NSError
                    FileLogger.shared.error(.audio, "Session WAV remainder recovery failed",
                                            payload: ["domain": failure.domain,
                                                      "code": failure.code],
                                            session: sessionID.map { .init(id: $0) })
                }
            } else {
                recoveryFailed = true
                recoveryCompleted = false
                FileLogger.shared.error(.audio, "Session WAV remainder has no chunk handler",
                                        session: sessionID.map { .init(id: $0) })
            }
            recoveryCompleted = recoveryCompleted && recoverySummary.completed
            var recoveryPayload: [String: Any] = [
                "writtenSamples": result.writtenSampleCount,
                "requestedSamples": result.recoverySpans.reduce(0) { $0 + $1.sampleCount },
                "spans": result.recoverySpans.count,
                "completed": recoverySummary.completed && !recoveryFailed
            ]
            if !recoveryFailed {
                recoveryPayload["recoveredSamples"] = recoverySummary.sampleCount
                recoveryPayload["chunks"] = recoverySummary.chunkCount
            }
            FileLogger.shared.info(.audio, "Chunk splitter: disk remainder recovery",
                                   payload: recoveryPayload, session: sessionID.map { .init(id: $0) })
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                vadQueue.async {
                    vad.endTelemetrySession()
                    telemetryFlushable?.flush()
                    if let stateHandler {
                        let emissionSummary = vad.takePendingEmissionSummary()
                        stateHandler(vad.frameState(emissionSummary: emissionSummary))
                    }
                    continuation.resume()
                }
            }
        }

        // Dispatch final chunk (synchronous call — stoppedFlag is already set). Split pieces go first, in order.
        if let chunkHandler {
            for emission in result.memoryLeadingEmissions {
                chunkHandler(emission.chunkId, emission.samples)
            }
            if let emission = result.memoryEmission {
                chunkHandler(emission.chunkId, emission.samples)
            }
        }

        vad.setTelemetrySink(nil)
        self.telemetryFlushable = nil
        sessionWAVURL = nil
        onChunk = nil
        onChunkSplitterState = nil

        FileLogger.shared.info(.audio, "Stopped", session: sessionID.map { .init(id: $0) })
        return recoveryCompleted
    }
}
