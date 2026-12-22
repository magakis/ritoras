import {
  isSpeechShaped,
  makeVadGateConfig,
  VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB,
  VAD_LOUD_FLOOR_REGIME_DB,
  VAD_WHISPER_HPF_CUTOFF_HZ,
  VADThresholdGate,
  VADWhisperDetector,
} from './vad-gate.mjs';
import { StreamingEndpoint } from './streaming-endpoint.mjs';
import {
  IDLE_GAP_TELEMETRY_EVIDENCE_ABOVE_FLOOR_DB,
  IDLE_GAP_TELEMETRY_MIN_SECONDS,
  IDLE_GAP_TELEMETRY_PEAK_ABOVE_FLOOR_DB,
} from './vad-idle-gap.mjs';
import { SileroEvidenceProcessor, normalizeSileroEvidenceConfig } from './silero-evidence.mjs';

// Adaptive reads the callback as fixed ~20 ms acoustic slices (320 samples at 16 kHz).
// Like the Swift measureAdaptiveSubframes, full 320-sample slices are followed by one
// remainder slice; slices are never stretched to fill the callback evenly.
const ADAPTIVE_SUBFRAME_SAMPLES = 320;
// Per-callback combine rule: the strongest selected evidence across slices wins.
const ADAPTIVE_EVIDENCE_RANK = { silence: 0, continuing: 1, strong: 2 };
// Alternative onset callback contrast above the shadow floor. Mirrors Swift alternativeOnsetContrastDb.
const ALTERNATIVE_ONSET_CONTRAST_DB = 10;
// Open-utterance rescue bounds. Mirrors Swift applyAdaptiveRescue: margin matches peakContrastDb, window is 500 ms.
const RESCUE_MARGIN_DB = 8;
const RESCUE_SPREAD_DB = 5;
const RESCUE_WINDOW_SAMPLES = 8000;
const RESCUE_HISTORY_CAPACITY = 64;

function adaptiveSubframeSampleCounts(frameSamples) {
  const counts = [];
  let remaining = Math.max(0, Math.round(frameSamples));
  while (remaining > 0) {
    const count = Math.min(ADAPTIVE_SUBFRAME_SAMPLES, remaining);
    counts.push(count);
    remaining -= count;
  }
  return counts;
}

// This chunk splitter segments a continuous audio stream for streaming ASR.
// Optional VAD silence filtering applies only between chunks; pauses inside an
// open chunk remain untouched.

const DEFAULT_FRAME_MS = 10;
const DEFAULT_ENDPOINT_SILENCE_MS = 3000;
const DEFAULT_MAX_NOISE_SAMPLES = 6 * 16000;
const DEFAULT_HEAD_BUFFER_SAMPLES = 2500 * 16;
const MINIMUM_VOICE_EVIDENCE_SAMPLES = 100 * 16;
const GAP_SPEECH_PEAK_ABOVE_FLOOR_DB = 6;
const MAX_STRONG_GUST_FRAME_DURATION_S = 0.02;
const STOP_FLUSH_MINIMUM_SAMPLES = 250 * 16;
const MAX_DISK_RECOVERY_CHUNK_SAMPLES = 60 * 16_000;
// Adaptive continuous quiet reference (plan 2026-12-19 step 2): 20 ms windows of raw PCM summarized
// in dBFS in a 256-window ring. The quiet floor is the 20th percentile of that ring, and the speech
// level is the median of confirmed-speech windows in a 64-window ring. Quiet means floor + 6 dB, and
// only when the ring is warm and the two levels are at least 20 dB apart. Otherwise no quiet is claimed.
const PAUSE_WINDOW_SAMPLES = 320;
const PAUSE_RING_WINDOW_COUNT = 256;
const PAUSE_SPEECH_RING_WINDOW_COUNT = 64;
const PAUSE_WARMUP_WINDOW_COUNT = 50;
const PAUSE_SPEECH_MIN_WINDOW_COUNT = 8;
const PAUSE_FLOOR_PERCENTILE = 0.2;
const PAUSE_QUIET_MARGIN_DB = 6;
const PAUSE_MIN_SEPARATION_DB = 20;
// Silent windows clamp here instead of -Infinity: 10^(-120/10) is the mean-square floor.
const PAUSE_DB_CLAMP_MEAN_SQUARE = 10 ** (-120 / 10);
// Test policy timing (plan 2026-12-19 decision 11): one 16 kHz clock. A 2,400 ms pause ends the
// utterance; the final 400 ms (6,400 samples) stays buffered for the next chunk or stop.
const TEST_ENDPOINT_SILENCE_MS = 2400;
const TEST_RETAINED_SAMPLES = 400 * 16;
// Test acoustic cuts (plan 2026-12-22). Shadow promotion: consecutive shadow strong or continuing frames at
// least 8 dB above the shadow floor, lasting 300 ms, with a 5 dB peak-to-trough over the trailing 500 ms.
const TEST_SHADOW_MARGIN_DB = 8;
const TEST_SHADOW_RUN_SAMPLES = 300 * 16;
const TEST_SHADOW_PEAK_TO_TROUGH_DB = 5;
const TEST_SHADOW_TRAILING_SAMPLES = 500 * 16;
// Test only: consecutive model-silence samples before promotion. Mirrors continuousRawSilenceRunMinSamples (8 s).
const TEST_RAW_SILENCE_RUN_SAMPLES = 8000 * 16;
// Quiet cut: a quiet run of 4.5 s after activity cuts at the lowest quiet window ending in
// [anchor - 900 ms, anchor - 400 ms]. Stop partitions a pending span longer than 5 s at each quiet run of
// 4 s or more that is bracketed by activity.
const TEST_QUIET_CUT_RUN_SAMPLES = 4_500 * 16;
const TEST_QUIET_CUT_NEAR_SAMPLES = 900 * 16;
const TEST_QUIET_CUT_FAR_SAMPLES = 400 * 16;
const TEST_STOP_PARTITION_PENDING_SAMPLES = 5_000 * 16;
const TEST_STOP_QUIET_RUN_SAMPLES = 4_000 * 16;
const PAUSE_WINDOW_STATE_QUIET = 'quiet';
const PAUSE_WINDOW_STATE_ACTIVE = 'active';
const PAUSE_WINDOW_STATE_UNKNOWN = 'unknown';

// Nearest-rank percentile over the first `count` ring entries. Ring order does not matter because the
// values are sorted from a copy, so the result is the same as Swift's sort-based computation.
function pauseRingPercentileDb(ring, count, percentile) {
  const sorted = Float64Array.from(ring.subarray(0, count)).sort();
  const rank = Math.max(1, Math.ceil(percentile * count));
  return sorted[rank - 1];
}
const POST_FINALIZE_SOFT_LATCH_SUPPRESSION_SAMPLES = 700 * 16;
export const VAD_POST_ROLL_SAMPLES = 400 * 16;

function appendSourceSpan(spans, span) {
  if (span.endSample <= span.startSample) return;
  const lastSpan = spans.at(-1);
  if (lastSpan && span.startSample <= lastSpan.endSample) {
    lastSpan.endSample = Math.max(lastSpan.endSample, span.endSample);
  } else {
    spans.push({ ...span });
  }
}

function normalizeSourceSpans(spans) {
  const normalized = [];
  for (const span of [...spans].sort((left, right) => left.startSample - right.startSample)) {
    appendSourceSpan(normalized, span);
  }
  return normalized;
}

function insertSourceSpan(spans, span) {
  const normalized = normalizeSourceSpans([...spans, span]);
  spans.length = 0;
  for (const normalizedSpan of normalized) spans.push(normalizedSpan);
}

function uncoveredSourceSpans(startSample, endSample, coverage) {
  if (endSample <= startSample) return [];
  const gaps = [];
  let cursor = startSample;
  for (const span of normalizeSourceSpans(coverage)) {
    const clippedStart = Math.max(startSample, span.startSample);
    const clippedEnd = Math.min(endSample, span.endSample);
    if (clippedEnd <= clippedStart) continue;
    if (clippedStart > cursor) gaps.push({ startSample: cursor, endSample: clippedStart });
    cursor = Math.max(cursor, clippedEnd);
    if (cursor >= endSample) break;
  }
  if (cursor < endSample) gaps.push({ startSample: cursor, endSample });
  return gaps;
}

function removeTrailingSourceSamples(spans, sampleCount) {
  const remainingSpans = spans.map(span => ({ ...span }));
  let remainingSamples = sampleCount;
  const trailingSpans = [];
  while (remainingSamples > 0 && remainingSpans.length > 0) {
    const lastSpan = remainingSpans.at(-1);
    const removedSamples = Math.min(remainingSamples, lastSpan.endSample - lastSpan.startSample);
    trailingSpans.unshift({
      startSample: lastSpan.endSample - removedSamples,
      endSample: lastSpan.endSample,
    });
    if (removedSamples === lastSpan.endSample - lastSpan.startSample) {
      remainingSpans.pop();
    } else {
      lastSpan.endSample -= removedSamples;
    }
    remainingSamples -= removedSamples;
  }
  return { remainingSpans, trailingSpans };
}

function intersectSourceSpans(spans, coverage) {
  const intersections = [];
  for (const span of spans) {
    for (const coveredSpan of coverage) {
      const startSample = Math.max(span.startSample, coveredSpan.startSample);
      const endSample = Math.min(span.endSample, coveredSpan.endSample);
      if (endSample > startSample) appendSourceSpan(intersections, { startSample, endSample });
    }
  }
  return normalizeSourceSpans(intersections);
}

function adjustDiskRecoverySpansForStop(spans, snapshot, {
  enabled,
  suppressSpeechlessRemainder,
  writtenSampleCount,
  postRollSamples,
}) {
  // A shorter WAV extent can end inside speech even though the tail counter reaches stop.
  if ((!enabled && !(suppressSpeechlessRemainder && !snapshot.hasPendingSpeechEvidence))
    || (snapshot.hasPendingSpeechEvidence
    && writtenSampleCount < snapshot.sessionEndSample)) {
    return {
      spans,
      decision: { action: 'passthrough', trimmedSamples: 0, suppressedSamples: 0 },
    };
  }

  const action = snapshot.hasPendingSpeechEvidence ? 'trim' : 'suppress';
  const endSample = Math.min(Math.max(0, writtenSampleCount), snapshot.sessionEndSample);
  const trailingSamples = Math.min(snapshot.contiguousTrailingSilenceSamples, endSample);
  const cutoffSample = snapshot.hasPendingSpeechEvidence
    ? endSample - Math.max(0, trailingSamples - postRollSamples)
    : Math.min(Math.max(0, snapshot.lastEmittedEndSample), endSample);
  const samplesToRemove = endSample - cutoffSample;
  if (samplesToRemove === 0) {
    return { spans, decision: { action, trimmedSamples: 0, suppressedSamples: 0 } };
  }

  const adjustedSpans = [];
  let removedSamples = 0;
  for (const span of spans) {
    const spanEndSample = Math.min(span.endSample, endSample);
    if (spanEndSample <= span.startSample) continue;

    const retainedEndSample = Math.min(spanEndSample, cutoffSample);
    if (retainedEndSample > span.startSample) {
      adjustedSpans.push({ startSample: span.startSample, endSample: retainedEndSample });
    }
    removedSamples += Math.max(
      0,
      spanEndSample - Math.max(span.startSample, cutoffSample),
    );
  }

  return {
    spans: adjustedSpans,
    decision: {
      action,
      trimmedSamples: action === 'trim' ? removedSamples : 0,
      suppressedSamples: action === 'suppress' ? removedSamples : 0,
    },
  };
}

export function calculateSlowOnsetThreshold(floorDb, slowLevelDeltaDb, absoluteGuardDb) {
  return Math.max(floorDb + slowLevelDeltaDb, absoluteGuardDb);
}

function makeGate(partial = {}) {
  return new VADThresholdGate(makeVadGateConfig({
    mode: 'adaptive',
    ...partial,
  }));
}

function makeEndpoint(endpointSilenceMs = DEFAULT_ENDPOINT_SILENCE_MS, partial = {}) {
  return new StreamingEndpoint({ endpointSilenceMs, ...partial });
}

// Adaptive frames pass the shadow DSP floor so peak-above-floor bookkeeping (retained gap,
// trailing silence, accumulator) sees real levels, as Swift does. Silero frames pass null.
function makeSileroOutput(decision, floorDb = null) {
  const evidence = decision?.evidence ?? 'silence';
  return {
    isSpeech: evidence === 'strong' || evidence === 'continuing',
    evidence,
    speechShaped: false,
    thresholdDb: null,
    continuationThresholdDb: null,
    silenceThresholdDb: null,
    floorDb,
    floorConverged: false,
    dynamicsSpreadDb: null,
    shortSpreadDb: null,
    highBandRatioDb: null,
    isLoudRegime: false,
    didReanchor: false,
    didCompletePriming: false,
    primingDurationSeconds: 0,
    primingEndedAtCap: false,
  };
}

function clampFinite(value, fallback, minimum, maximum) {
  const finiteValue = Number.isFinite(value) ? value : fallback;
  return Math.min(maximum, Math.max(minimum, finiteValue));
}

function clampInteger(value, fallback, minimum, maximum) {
  return Math.trunc(clampFinite(value, fallback, minimum, maximum));
}

export function classifyEndPendingEvidence({
  endpointState,
  evidence,
  previousEvidence = null,
  speechShaped,
  shortSpreadDb,
  dynamicsSpreadDb,
  flatSpreadDb,
  adjacentStepDb = 0,
  accumulatedSilenceSamples,
  endpointSilenceSamples,
  ambiguousRescueSamples,
  rescueAwareWindowsEnabled,
  frameDuration = DEFAULT_FRAME_MS / 1000,
}) {
  if (endpointState !== 'endPending'
    || shortSpreadDb === null
    || shortSpreadDb === undefined
    || dynamicsSpreadDb === null
    || dynamicsSpreadDb === undefined) {
    return evidence;
  }

  const shapedEvidence = speechShaped ?? isSpeechShaped({
    dynamicsSpreadDb,
    shortSpreadDb,
    flatSpreadDb,
    adjacentStepDb,
  });
  if (evidence === 'strong') {
    // Only an unshaped edge that starts a short strong run is treated as a gust.
    const isolatedAbruptGust = !shapedEvidence
      && previousEvidence !== 'strong'
      && adjacentStepDb >= VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB
      && dynamicsSpreadDb >= VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB
      && shortSpreadDb >= flatSpreadDb
      && frameDuration <= MAX_STRONG_GUST_FRAME_DURATION_S;
    return isolatedAbruptGust ? 'silence' : evidence;
  }
  if ((evidence !== 'continuing' && evidence !== 'ambiguous') || shapedEvidence) {
    return evidence;
  }

  // Flat soft evidence may bank silence; the shared shape predicate above keeps
  // modulated soft evidence on the speech path. Preserve the existing wind filter
  // until the remaining silence is within one rescue window; after that,
  // continuing evidence must reach the endpoint as ambiguous or the widened
  // rescue threshold can never fire. The aperture is opt-in via sweep ratios;
  // legacy millisecond settings retain the original unconditional rewrite.
  if (!rescueAwareWindowsEnabled
    || endpointSilenceSamples - accumulatedSilenceSamples > ambiguousRescueSamples) {
    return 'silence';
  }

  return evidence === 'continuing' ? 'ambiguous' : evidence;
}

function decisionLabel(decision) {
  if (decision.type === 'finalizeUtterance') return `finalize_${decision.kind}`;
  if (decision.type === 'startUtterance') return 'start_utterance';
  if (decision.type === 'continueUtterance') return 'continue_utterance';
  return decision.type;
}

function makeSessionConfig(harness) {
  const gate = harness.gate;
  const endpoint = harness.endpoint.configuration;
  const config = {
    vadSource: harness.effectiveVADSource,
    sileroStartThreshold: harness.sileroConfiguration.startThreshold,
    sileroStopThreshold: harness.sileroConfiguration.stopThreshold,
    sileroSmoothingSteps: harness.sileroConfiguration.smoothingSteps,
    mode: gate.config.mode,
    strongDeltaDb: gate.effectiveAdaptiveDeltaDb,
    absoluteSpeechFloorDb: gate.effectiveAbsoluteSpeechFloorDb,
    continuationDeltaDb: gate.effectiveAdaptiveContinuationDeltaDb,
    silenceDeltaDb: gate.effectiveSilenceDeltaDb,
    dynamicsSpreadDb: gate.effectiveDynamicsSpreadDb,
    flatSpreadDb: gate.effectiveFlatSpreadDb,
    dynamicsEnabled: gate.config.adaptiveDynamicsEnabled,
    whisperHighPassCutoffHz: VAD_WHISPER_HPF_CUTOFF_HZ,
    whisperHighBandRatioDb: gate.effectiveWhisperHighBandRatioDb,
    whisperModulationSpreadDb: gate.config.whisperModulationSpreadDb,
    whisperContextMs: gate.config.whisperContextMs,
    gapSpeechPeakAboveFloorDb: GAP_SPEECH_PEAK_ABOVE_FLOOR_DB,
    idleGapMinSeconds: IDLE_GAP_TELEMETRY_MIN_SECONDS,
    idleGapPeakAboveFloorDb: IDLE_GAP_TELEMETRY_PEAK_ABOVE_FLOOR_DB,
    idleGapEvidenceAboveFloorDb: IDLE_GAP_TELEMETRY_EVIDENCE_ABOVE_FLOOR_DB,
    staleFloorSeconds: gate.effectiveStaleFloorSeconds,
    fallTauSeconds: gate.effectiveFallTauSeconds,
    riseMultiplier: gate.effectiveRiseSpeedMultiplier,
    endpointMachineEnabled: harness.endpointMachineEnabled,
    endpointOnsetMs: endpoint.onsetSamples / 16,
    endpointEndEvidenceMs: endpoint.endEvidenceSamples / 16,
    endpointSilenceMs: endpoint.endpointSilenceSamples / 16,
    endpointResumeMs: endpoint.resumeSamples / 16,
    endpointAmbiguousRescueMs: endpoint.ambiguousRescueSamples / 16,
    utteranceRelativeResetEnabled: harness.utteranceRelativeResetEnabled,
    utteranceResetMarginDb: harness.utteranceResetMarginDb,
    utteranceEstablishMs: harness.utteranceEstablishSamples / 16,
    utteranceLevelDescentDbPerSec: harness.utteranceLevelDescentDbPerSec,
    utteranceLevelDescentCapDb: harness.utteranceLevelDescentCapDb,
    utteranceLevelRaiseSustainMs: harness.utteranceLevelRaiseSustainSamples / 16,
    ambiguousDecayGraceMs: endpoint.ambiguousDecayGraceMs,
    ambiguousDecayRate: endpoint.ambiguousDecayRate,
    endpointPreRollMs: endpoint.preRollSamples / 16,
    sessionHeadBufferMs: harness.headBufferSamples / 16,
    silenceMs: harness.silenceThresholdSamples / 16,
    minSpeechMs: harness.minSpeechSamples / 16,
    minChunkMs: harness.minChunkSamples / 16,
    maxNoiseSec: harness.maxNoiseSamples / 16000,
    maxChunkMs: 0,
    splitSearchWindowMs: 0,
    minSilenceAtSplitMs: 0,
    postRollMs: harness.postRollSamples / 16,
    trimTrailingSilenceOnStopEnabled: harness.trimTrailingSilenceOnStopEnabled,
    vadSilenceFilteringEnabled: harness.vadSilenceFilteringEnabled,
    vadSilenceFilteringPreRollMs: harness.vadSilenceFilteringPreRollSamples / 16,
    analysisHpfEnabled: false,
    analysisHpfCutoffHz: 100,
    loudRegimeEnabled: gate.config.loudRegimeEnabled,
    loudRegimeEnterDb: gate.config.loudRegimeEnterDb,
    loudRegimeExitDb: gate.config.loudRegimeExitDb,
    loudRegimeEnterMs: gate.config.loudRegimeEnterMs,
    loudRegimeExitMs: gate.config.loudRegimeExitMs,
    loudStrongDeltaDb: gate.config.loudStrongDeltaDb,
    loudContinuationDeltaDb: gate.config.loudContinuationDeltaDb,
    loudSilenceDeltaDb: gate.config.loudSilenceDeltaDb,
    loudDynamicsSpreadDb: gate.config.loudDynamicsSpreadDb,
    loudRiseDbPerSec: gate.config.loudRiseDbPerSec,
    quietContinuationRiseCapDbPerSec: gate.config.quietContinuationRiseCapDbPerSec,
    loudLatchMs: harness.loudLatchMs,
    loudLatchAmbiguousEnabled: harness.loudLatchAmbiguousEnabled,
    loudLatchWitnessDb: harness.loudLatchWitnessDb,
    latchAmbiguousGraceMs: harness.latchAmbiguousGraceMs,
    dynamicsWitnessDb: harness.dynamicsWitnessDb,
    loudFlatTerminateEnabled: harness.loudFlatTerminateEnabled,
    loudFlatSpreadDb: harness.loudFlatSpreadDb,
    loudFlatTerminateSeconds: harness.loudFlatTerminateSeconds,
    loudFlatStreakMs: harness.flatFrameStreakMs,
    loudFlatTerminatorActive: harness.flatTerminatorActive,
    loudPreRollMs: harness.loudPreRollMs,
    quietLatchMs: harness.quietLatchMs,
    quietLatchWitnessDb: harness.quietLatchWitnessDb,
    quietLatchWitnessEnabled: harness.quietLatchWitnessEnabled,
    quietLatchDutyCycle: harness.quietLatchDutyCycle,
    quietLatchAmbiguousEnabled: harness.quietLatchAmbiguousEnabled,
    quietRiseCapAppliesToAmbiguous: harness.quietRiseCapAppliesToAmbiguous,
    quietRiseCapWitnessDb: harness.quietRiseCapWitnessDb,
    softOnsetPreRollMs: harness.softOnsetPreRollMs,
    softOnsetPreRollEnabled: harness.softOnsetPreRollEnabled,
  };
  return config;
}

function copyOptional(target, key, value) {
  if (value !== null && value !== undefined) target[key] = value;
}

export function makeRecorderHarness({
  frameMs = DEFAULT_FRAME_MS,
  endpointSilenceMs = DEFAULT_ENDPOINT_SILENCE_MS,
  endpointConfig = {},
  minChunkSamples = 0,
  minSpeechSamples = 0,
  headBufferSamples = DEFAULT_HEAD_BUFFER_SAMPLES,
  maxNoiseSamples = DEFAULT_MAX_NOISE_SAMPLES,
  endpointMachineEnabled = true,
  utteranceRelativeResetEnabled = true,
  // Replay-only counterfactual switch (default on). Off disables the open-utterance rescue; it is not a product setting.
  adaptiveRescueEnabled = true,
  // Replay-only counterfactual switch (default on). Off withholds alternative onset eligibility; it is not a product setting.
  alternativeOnsetEnabled = true,
  // Replay-only baseline switch (default on). Off restores the pre-acoustic Test policy: no shadow
  // promotion, no quiet cuts, no stop partition. It is not a product setting.
  testAcousticCutsEnabled = true,
  recorderConfig = {},
  gateConfig = {},
  diskRecovery = false,
  diskWriteFailureAfterSamples = null,
  onFrame,
  onEvent,
  onSlowOnsetDiagnostic,
} = {}) {
  const recorderFrameDuration = frameMs / 1000;
  const requestedVADSource = recorderConfig.vadSource === 'silero'
    ? 'silero'
    : recorderConfig.vadSource === 'adaptive' ? 'adaptive'
      : recorderConfig.vadSource === 'test' ? 'test' : 'dsp';
  const effectiveVADSource = requestedVADSource === 'silero'
    && recorderConfig.effectiveVADSource === 'silero_fallback_dsp'
    ? 'silero_fallback_dsp'
    : requestedVADSource === 'adaptive'
      && recorderConfig.effectiveVADSource === 'adaptive_fallback_dsp'
      ? 'adaptive_fallback_dsp'
      : requestedVADSource === 'test'
        && recorderConfig.effectiveVADSource === 'test_fallback_dsp'
        ? 'test_fallback_dsp'
        : requestedVADSource;
  const sileroConfiguration = normalizeSileroEvidenceConfig(recorderConfig);
  const featureEnabled = Boolean(utteranceRelativeResetEnabled && endpointMachineEnabled);
  const utteranceEstablishSamples = clampInteger(
    recorderConfig.utteranceEstablishMs,
    500,
    250,
    2_000,
  ) * 16;
  // Keep direct harness callers consistent with the replay config's effective dwell.
  const utteranceLevelRaiseSustainSamples = Math.min(
    clampInteger(recorderConfig.utteranceLevelRaiseSustainMs, 300, 100, 1_000) * 16,
    utteranceEstablishSamples,
  );
  const endpoint = makeEndpoint(endpointSilenceMs, {
    ...endpointConfig,
    ambiguousDecayEnabled: featureEnabled,
    // Test applies its pause after both the top-level and nested overrides. It is runtime-only:
    // silenceThresholdSamples and the exported clocks read the same endpoint configuration.
    ...(requestedVADSource === 'test' ? { endpointSilenceMs: TEST_ENDPOINT_SILENCE_MS } : {}),
  });
  const gate = makeGate(gateConfig);
  const harness = {
    requestedVADSource,
    effectiveVADSource,
    sileroConfiguration,
    sileroEvidenceProcessor: new SileroEvidenceProcessor(recorderConfig),
    latestSileroDecision: null,
    whisperDetector: new VADWhisperDetector(),
    adaptivePhase: 'idle',
    adaptiveShadowOutput: null,
    adaptiveStopCandidateAccepted: false,
    // Mirrors Swift adaptiveLatestDetectorOutput / adaptiveCandidateStartSample /
    // adaptiveProtectedSourceSpans: undecided candidate audio held out of shedding.
    adaptiveLatestDetectorOutput: null,
    adaptiveCandidateStartSample: null,
    adaptiveProtectedSourceSpans: [],
    // adaptiveRetentionSourceSpans: weak normal-lock audio. Pinned through trim, filter and stop,
    // but never speech evidence and never a vote.
    adaptiveRetentionSourceSpans: [],
    // Open-utterance rescue: capped callback levels since the utterance opened, and this callback's attempt.
    adaptiveRescueLevels: [],
    adaptiveRescueAttempted: false,
    adaptiveRescueEnabled,
    alternativeOnsetEnabled,
    gate,
    endpoint,
    endpointMachineEnabled,
    utteranceRelativeResetEnabled: featureEnabled,
    utteranceResetMarginDb: clampFinite(recorderConfig.utteranceResetMarginDb, 12, 6, 24),
    utteranceEstablishSamples,
    utteranceLevelDescentDbPerSec: clampFinite(
      recorderConfig.utteranceLevelDescentDbPerSec,
      1,
      0,
      3,
    ),
    utteranceLevelDescentCapDb: clampFinite(
      recorderConfig.utteranceLevelDescentCapDb,
      8,
      0,
      24,
    ),
    utteranceLevelRaiseSustainSamples,
    utteranceLevelReferenceDb: null,
    utteranceLevelMaximumDb: null,
    utteranceEstablishEvidenceSamples: 0,
    utteranceEstablishmentWindowSamples: 0,
    utteranceEstablishmentLevels: [],
    utteranceReferenceEstablished: false,
    utteranceLevelRaiseEvidenceSamples: 0,
    utteranceLevelRaiseCandidateMaxDb: null,
    silenceThresholdSamples: endpoint.configuration.endpointSilenceSamples,
    minChunkSamples,
    minSpeechSamples,
    headBufferSamples,
    postHeadPreRollSamples: 0,
    loudPreRollMs: recorderConfig.loudPreRollMs ?? endpoint.configuration.preRollSamples / 16,
    softOnsetPreRollMs: recorderConfig.softOnsetPreRollMs ?? 500,
    softOnsetPreRollEnabled: recorderConfig.softOnsetPreRollEnabled ?? false,
    loudLatchMs: recorderConfig.loudLatchMs ?? 400,
    loudLatchAmbiguousEnabled: recorderConfig.loudLatchAmbiguousEnabled ?? false,
    loudLatchWitnessDb: recorderConfig.loudLatchWitnessDb ?? 3,
    latchAmbiguousGraceMs: Math.max(0, recorderConfig.latchAmbiguousGraceMs ?? 0),
    dynamicsWitnessDb: recorderConfig.dynamicsWitnessDb ?? gate.effectiveDynamicsSpreadDb,
    latchAmbiguousGraceElapsedMs: 0,
    latchAmbiguousGraceExpired: false,
    lastLatchDynamicsWitnessTime: null,
    quietLatchMs: recorderConfig.quietLatchMs ?? 1000,
    quietLatchWitnessDb: recorderConfig.quietLatchWitnessDb ?? 3,
    quietLatchWitnessEnabled: recorderConfig.quietLatchWitnessEnabled ?? false,
    quietLatchDutyCycle: recorderConfig.quietLatchDutyCycle ?? 1,
    quietLatchAmbiguousEnabled: recorderConfig.quietLatchAmbiguousEnabled ?? false,
    slowOnsetEnabled: recorderConfig.slowOnsetEnabled ?? false,
    slowOnsetDeltaDb: recorderConfig.slowOnsetDeltaDb ?? 6,
    slowOnsetEvidenceMs: recorderConfig.slowOnsetEvidenceMs ?? 400,
    slowOnsetWindowSeconds: recorderConfig.slowOnsetWindowSeconds ?? 1.5,
    quietRiseCapAppliesToAmbiguous: recorderConfig.quietRiseCapAppliesToAmbiguous ?? false,
    quietRiseCapWitnessDb: recorderConfig.quietRiseCapWitnessDb ?? 3,
    loudFlatTerminateEnabled: recorderConfig.loudFlatTerminateEnabled ?? false,
    loudFlatSpreadDb: recorderConfig.loudFlatSpreadDb ?? 2.5,
    loudFlatTerminateSeconds: recorderConfig.loudFlatTerminateSeconds ?? 3,
    flatFrameStreakMs: 0,
    flatFrameStreakStartTime: null,
    flatTerminatorActive: false,
    terminatorActivationCount: 0,
    latchMissingDynamicsWitnessCount: 0,
    maxNoiseSamples,
    spillThresholdSamples: recorderConfig.spillThresholdSamples ?? 1_048_576,
    spilledSampleCount: 0,
    spillOccurred: false,
    postRollSamples: recorderConfig.postRollSamples ?? VAD_POST_ROLL_SAMPLES,
    trimTrailingSilenceOnStopEnabled: recorderConfig.trimTrailingSilenceOnStopEnabled === true,
    vadSilenceFilteringEnabled: endpointMachineEnabled
      && recorderConfig.vadSilenceFilteringEnabled === true,
    vadSilenceFilteringPreRollSamples: Math.round(clampFinite(
      recorderConfig.vadSilenceFilteringPreRollMs,
      500,
      0,
      1_000,
    ) * 16),
    lastStopTailDecision: null,
    contiguousTrailingSilenceSamples: 0,
    contiguousTrailingSilenceMinimumDb: null,
    contiguousTrailingSilencePeakAboveFloorDb: null,
    postFinalizeSoftLatchSuppressionSamplesRemaining: 0,
    chunkCount: 0,
    emittedSampleCount: 0,
    diskRecoveryEnabled: Boolean(diskRecovery),
    diskWrittenSampleCount: 0,
    diskWriteFailureAfterSamples: Number.isFinite(diskWriteFailureAfterSamples)
      ? Math.max(0, Math.trunc(diskWriteFailureAfterSamples))
      : null,
    emittedSourceSpans: [],
    discardedSourceSpans: [],
    accumulatorSourceSpans: [],
    retainedGapSourceSpans: [],
    retainedGapSpeechEvidenceSourceSpans: [],
    filteredSourceSpans: [],
    sourcePositionWatermark: 0,
    nextChunkId: 0,
    idleGapRunSamples: 0,
    idleGapStartSessionSamples: null,
    idleGapEndSessionSamples: null,
    idleGapPeakLevelDb: null,
    idleGapFloorDbAtPeak: null,
    idleGapStrongThresholdDbAtPeak: null,
    idleGapContinuationThresholdDbAtPeak: null,
    idleGapEvidenceAboveFloor5Samples: 0,
    frameSequence: 0,
    reanchorEventCount: 0,
    utteranceQuietestStrongDb: null,
    accumulatorSamples: 0,
    accumulatorPeakAboveFloorDb: null,
    accumulatorHasSpeechEvidence: false,
    accumulatorContainsUtteranceSamples: false,
    chunkStartSessionSamples: null,
    chunkEndSessionSamples: null,
    retainedGapSamples: 0,
    retainedGapStartSessionSamples: null,
    retainedGapEvidenceSamples: 0,
    retainedGapPeakAboveFloorDb: null,
    retentionShedCount: 0,
    shedSampleCount: 0,
    tailFloorSampleCount: 0,
    sessionElapsedSamples: 0,
    // Each harness models a fresh session; Swift re-arms headBuffer in setTelemetrySink at session begin.
    headSamples: 0,
    headLive: true,
    headPrependedAtOnset: null,
    headSlices: [],
    speechSamples: 0,
    silenceSamples: 0,
    emittedTotalMs: null,
    noteUtteranceEndedValues: [],
    previousProcessedFrameDb: null,
    sustainedContinuingMs: 0,
    streakStartFloorDb: null,
    streakPeakDb: null,
    sustainedContinuingOnsetLatched: false,
    streakSawDynamics: false,
    quietLatchRisingEdgeAtSessionSamples: null,
    latchWitnessRejectionCounted: false,
    quietLatchHistory: [],
    slowOnsetHistory: [],
    slowOnsetTriggerTime: null,
    quietLatchCandidateStartTime: null,
    quietLatchStartFloorDb: null,
    quietLatchCoverageMs: 0,
    sawReanchorDuringUtterance: false,
    primingComplete: effectiveVADSource === 'silero'
      || effectiveVADSource === 'adaptive'
      || effectiveVADSource === 'test'
      || gate.snapshot.floorDb === null,
    sessionConfig: null,
    // Continuous Adaptive coverage (plan 2026-12-18). Requested Adaptive only, including fallback
    // to DSP. One contiguous pending interval [continuousNextUnsent, sessionElapsedSamples) is
    // delivered in source order; no accumulator, shedding, trim or filtering runs on this path.
    // Adaptive and Test both get continuous chunk coverage. Their cut policies are separate: the
    // Adaptive armed-cut state below is HEAD's, and the Test state after it is staged.
    continuousCoverageEnabled: requestedVADSource === 'adaptive' || requestedVADSource === 'test',
    continuousTestPolicy: requestedVADSource === 'test',
    continuousNextUnsent: 0,
    // Adaptive only: armed-pause state from ed297c2.
    continuousCutArmed: false,
    continuousCutSample: null,
    continuousCutKind: null,
    // Speech of the armed utterance, saved at arming. Valid only while continuousCutArmed is set.
    continuousCutSpeechSamples: 0,
    continuousCandidateStart: null,
    continuousUtteranceOpen: false,
    // Confirmed speech since the last emitted cut. Gates ordinary cuts. Only an emission resets it,
    // so merged material keeps its speech and a fresh cut needs fresh speech.
    continuousSpeechSinceCut: 0,
    // Quiet reference: complete 320-sample windows as dBFS in a bounded ring, plus the confirmed-speech
    // windows that give the speech level.
    pauseWindowDb: new Float64Array(PAUSE_RING_WINDOW_COUNT),
    pauseWindowsCompleted: 0,
    pauseWindowSumSquares: 0,
    pauseWindowFill: 0,
    pauseWindowSpeech: false,
    pauseSpeechDb: new Float64Array(PAUSE_SPEECH_RING_WINDOW_COUNT),
    pauseSpeechCount: 0,
    // Frame dBFS at or below this threshold is quiet. Null while the reference is unreliable.
    pauseQuietThresholdDb: null,
    // Samples of trailing silence evidence since the last speech frame. Finalize reads it to place its cut.
    continuousSilenceRunSamples: 0,
    // Set per frame when reliable quiet overrode the frame's evidence to silence.
    continuousQuietFrame: false,
    // Test acoustic state. The window log holds completed windows since the cursor, as
    // { end, db, state }, so the quiet search and the stop partition read only pending evidence.
    // Test policy only: Adaptive and the other sources never run the acoustic cuts.
    testAcousticCutsEnabled: testAcousticCutsEnabled && requestedVADSource === 'test',
    continuousWindowLog: [],
    // Contiguous quiet samples ending at the newest completed window. Unknown windows reset it.
    pauseQuietRunSamples: 0,
    // Set by a completed active window (known threshold, above quiet). Cleared by a quiet cut.
    pauseActivityEstablished: false,
    continuousShadowPromoting: false,
    frameShadowPromotion: null,
    // Consecutive shadow strong or continuing frames at least 8 dB above the shadow floor.
    continuousShadowRunSamples: 0,
    // Frame dBs for the trailing 500 ms peak-to-trough check: { endSample, db }.
    continuousShadowRecentDb: [],
    // Test only: consecutive model-silence samples, before promotion. Mirrors continuousRawSilenceRunSamples in Swift.
    continuousRawSilenceRunSamples: 0,

    emitEvent(event) {
      if (typeof onEvent === 'function') onEvent(event);
    },

    appendAccumulatorSourceSpan(startSample, endSample) {
      appendSourceSpan(this.accumulatorSourceSpans, { startSample, endSample });
    },

    recordEmission(event, sourceSpans) {
      this.chunkCount += 1;
      this.emittedSampleCount += event.n;
      for (const span of sourceSpans) {
        insertSourceSpan(this.emittedSourceSpans, span);
        this.sourcePositionWatermark = Math.max(this.sourcePositionWatermark, span.endSample);
      }
      this.emitEvent(event);
    },

    diskRecoverySpans() {
      const writtenEndSample = Math.min(this.diskWrittenSampleCount, this.sessionElapsedSamples);
      if (writtenEndSample <= 0) return [];
      const watermark = Math.min(this.sourcePositionWatermark, writtenEndSample);
      const emittedSpans = this.emittedSourceSpans.filter(
        span => span.startSample < writtenEndSample,
      );
      const discardedSpans = this.discardedSourceSpans.flatMap(span => {
        const startSample = Math.max(0, span.startSample);
        const endSample = Math.min(writtenEndSample, span.endSample);
        return endSample > startSample ? [{ startSample, endSample }] : [];
      });
      const filteredSpans = this.filteredSourceSpans.flatMap(span => {
        const startSample = Math.max(0, span.startSample);
        const endSample = Math.min(writtenEndSample, span.endSample);
        return endSample > startSample ? [{ startSample, endSample }] : [];
      });
      const watermarkGaps = uncoveredSourceSpans(
        0,
        watermark,
        [...emittedSpans, ...discardedSpans, ...filteredSpans],
      );
      const candidates = [...watermarkGaps, ...discardedSpans];
      if (watermark < writtenEndSample) {
        candidates.push({ startSample: watermark, endSample: writtenEndSample });
      }
      const recoverySpans = [];
      for (const candidate of normalizeSourceSpans(candidates)) {
        recoverySpans.push(...uncoveredSourceSpans(
          candidate.startSample,
          candidate.endSample,
          [...emittedSpans, ...filteredSpans],
        ));
      }
      return normalizeSourceSpans(recoverySpans);
    },

    emitDiskRemainder(stopSnapshot) {
      const recovery = adjustDiskRecoverySpansForStop(this.diskRecoverySpans(), stopSnapshot, {
        enabled: this.trimTrailingSilenceOnStopEnabled,
        suppressSpeechlessRemainder: this.vadSilenceFilteringEnabled
          && this.endpointMachineEnabled,
        writtenSampleCount: this.diskWrittenSampleCount,
        postRollSamples: this.postRollSamples,
      });
      const { spans } = recovery;
      this.lastStopTailDecision = recovery.decision;
      for (const span of spans) {
        let cursor = span.startSample;
        while (cursor < span.endSample) {
          const samples = Math.min(MAX_DISK_RECOVERY_CHUNK_SAMPLES, span.endSample - cursor);
          const chunkSpan = { startSample: cursor, endSample: cursor + samples };
          const chunkId = this.nextChunkId;
          this.nextChunkId += 1;
          this.recordEmission({
            t: 'ev',
            k: 'emit',
            id: chunkId,
            n: samples,
            r: 'disk_remainder',
            sm: 0,
            tm: samples / 16,
            s0: cursor / 16,
            s1: (cursor + samples) / 16,
            sourceStartSample: cursor,
            sourceEndSample: cursor + samples,
            es: 'stop',
          }, [chunkSpan]);
          cursor += samples;
        }
      }
      return spans;
    },

    // Emits [startSample, endSample) as contiguous chunks capped at MAX_DISK_RECOVERY_CHUNK_SAMPLES
    // and advances the continuous cursor. Empty or backwards ranges emit nothing.
    // Test only: pauseCut carries the cut evidence for quiet_pause and stop_quiet_pause cuts, flattened to the
    // same keys as Swift PauseCutEvidence.telemetryFields. Every pause cut sets speechMinBypassed.
    continuousEmitRange(startSample, endSample, reason, {
      stop = false,
      speechMs = 0,
      silenceMs = null,
      pauseCut = null,
    } = {}) {
      // A forced cap split ends the rescue history without ending the endpoint state (Swift enforceContinuousCap).
      if (reason === 'forced_cap') this.clearAdaptiveRescueHistory();
      if (endSample <= startSample) return;
      let cursor = startSample;
      while (cursor < endSample) {
        const samples = Math.min(MAX_DISK_RECOVERY_CHUNK_SAMPLES, endSample - cursor);
        const chunkId = this.nextChunkId;
        this.nextChunkId += 1;
        this.recordEmission({
          t: 'ev',
          k: 'emit',
          id: chunkId,
          n: samples,
          r: reason,
          sm: speechMs,
          tm: samples / 16,
          s0: cursor / 16,
          s1: (cursor + samples) / 16,
          sourceStartSample: cursor,
          sourceEndSample: cursor + samples,
          // Test only: silence run behind the cut and the emission time on the session clock.
          ...(silenceMs === null ? {} : { silenceMs }),
          ...(this.continuousTestPolicy ? { emittedAtSample: this.sessionElapsedSamples } : {}),
          ...(stop ? { es: 'stop' } : {}),
          ...(pauseCut === null ? {} : {
            cutKind: pauseCut.kind,
            decisionSample: pauseCut.decisionSample,
            cutSample: pauseCut.cutSample,
            cutWindowDb: pauseCut.windowDb,
            thresholdDb: pauseCut.thresholdDb,
            quietRunSamples: pauseCut.quietRunSamples,
            speechMinBypassed: true,
          }),
        }, [{ startSample: cursor, endSample: cursor + samples }]);
        cursor += samples;
      }
      this.continuousNextUnsent = endSample;
      // Test only: any emitted cut ends the activity, so quiet alone never retriggers a quiet cut. Windows at
      // or before the cursor can no longer be candidates, so the log drops them.
      if (this.testAcousticCutsEnabled) {
        this.pauseActivityEstablished = false;
        let drop = 0;
        while (drop < this.continuousWindowLog.length && this.continuousWindowLog[drop].end <= endSample) drop += 1;
        if (drop > 0) this.continuousWindowLog.splice(0, drop);
      }
    },

    // Adaptive only (ed297c2): start of the trailing silence run, clamped to the pending interval.
    // The armed cut is recorded here at finalize, so confirmation can only move the boundary later.
    continuousPauseStart() {
      const next = this.continuousNextUnsent;
      return Math.min(
        Math.max(next, this.sessionElapsedSamples - this.contiguousTrailingSilenceSamples),
        this.sessionElapsedSamples,
      );
    },

    // Adaptive only (ed297c2): finalize (or a pause, endpoint machine off) arms a cut once per open
    // utterance and never sends. Minima gate only the arming: below them the utterance merges into
    // the next one. An earlier armed pause is kept, since it still bounds the next onset.
    continuousArmCut(kind, previousState) {
      if (kind === 'endpoint') {
        this.postFinalizeSoftLatchSuppressionSamplesRemaining = POST_FINALIZE_SOFT_LATCH_SUPPRESSION_SAMPLES;
      }
      if (!this.continuousUtteranceOpen) return;
      this.continuousUtteranceOpen = false;
      this.clearAdaptiveRescueHistory();
      const pendingSamples = this.sessionElapsedSamples - this.continuousNextUnsent;
      const eligible = pendingSamples >= this.minChunkSamples
        && this.speechSamples >= this.minSpeechSamples;
      if (eligible) {
        if (!this.continuousCutArmed) {
          this.continuousCutArmed = true;
          this.continuousCutKind = kind;
          this.continuousCutSample = this.continuousPauseStart();
          this.continuousCutSpeechSamples = this.speechSamples;
        }
      } else {
        this.emitEvent({
          t: 'ev',
          k: 'outcome',
          n: pendingSamples,
          r: 'below_minimums_merged',
          sm: this.speechSamples / 16,
          tm: pendingSamples / 16,
          es: previousState,
        });
      }
      this.speechSamples = 0;
      this.silenceSamples = 0;
    },

    // Adaptive only (ed297c2): the first idle→onsetPending frame is the candidate start.
    continuousBeginCandidate(frameStartSamples) {
      this.continuousCandidateStart = frameStartSamples;
    },

    // Adaptive only (ed297c2): a false start drops only the candidate. The armed cut survives.
    continuousRejectCandidate() {
      this.continuousCandidateStart = null;
    },

    // Adaptive only (ed297c2).
    continuousClearCut() {
      this.continuousCutArmed = false;
      this.continuousCutKind = null;
      this.continuousCutSample = null;
    },

    // Adaptive only (ed297c2): a confirmed onset sends the armed prefix through the pause. The cut is
    // max(armed pause, candidateStart - preRoll, unsent cursor). A prefix below the minimum merges.
    continuousConfirmStart(frameStartSamples, frameSamples) {
      const candidateStart = this.continuousCandidateStart ?? frameStartSamples;
      this.continuousCandidateStart = null;
      this.continuousUtteranceOpen = true;
      if (!this.continuousCutArmed) return;
      const armed = this.continuousCutSample;
      const armedSpeechSamples = this.continuousCutSpeechSamples;
      this.continuousClearCut();
      const next = this.continuousNextUnsent;
      const boundary = Math.max(
        armed,
        candidateStart - this.vadSilenceFilteringPreRollSamples,
        next,
      );
      // speechSamples already counts every resumed speech frame, the onset included, and stays with the
      // new utterance. A merged prefix adds its armed speech so the joined utterance meets the minimum.
      if (boundary - next < this.minChunkSamples) {
        this.speechSamples += armedSpeechSamples;
        return;
      }
      this.continuousEmitRange(next, boundary, 'endpoint', {
        speechMs: armedSpeechSamples / 16,
      });
    },

    // Test only: finalize cut at decision sample D. Sends [cursor, D - 6,400) and leaves
    // [D - 6,400, D) buffered. The suffix must be a legal quiet run, meaning the silence run since
    // the last speech frame covers all of it. Returns null when no legal cut exists, so the caller
    // merges. A cut at D is never substituted.
    continuousQuietCutSample() {
      const cut = this.sessionElapsedSamples - TEST_RETAINED_SAMPLES;
      if (this.continuousSilenceRunSamples < TEST_RETAINED_SAMPLES) return null;
      if (cut <= this.continuousNextUnsent) return null;
      if (cut - this.continuousNextUnsent < this.minChunkSamples) return null;
      return cut;
    },

    // Finalize sends now when the utterance has fresh confirmed speech and the minimums hold. Otherwise
    // the pending PCM stays buffered and merges into what follows. Only an emission moves the cursor
    // and resets the speech count, so no PCM is lost on a merge.
    continuousFinalizeUtterance(kind, previousState) {
      if (kind === 'endpoint') {
        this.postFinalizeSoftLatchSuppressionSamplesRemaining = POST_FINALIZE_SOFT_LATCH_SUPPRESSION_SAMPLES;
      }
      if (!this.continuousUtteranceOpen) return;
      this.continuousUtteranceOpen = false;
      this.silenceSamples = 0;
      // Finalize or merge ends this utterance's rescue history.
      this.clearAdaptiveRescueHistory();
      const next = this.continuousNextUnsent;
      const cutSample = this.continuousQuietCutSample();
      const freshSpeech = this.continuousSpeechSinceCut > 0;
      // continuousQuietCutSample already holds the minimums and the legal suffix; null means no cut.
      const eligible = freshSpeech
        && this.speechSamples >= this.minSpeechSamples
        && cutSample !== null;
      if (!eligible) {
        // Merge: the cursor, the PCM and the utterance's speech count all stay for what follows.
        const pendingSamples = this.sessionElapsedSamples - next;
        this.emitEvent({
          t: 'ev',
          k: 'outcome',
          n: pendingSamples,
          r: freshSpeech ? 'below_minimums_merged' : 'no_speech_since_cut',
          sm: this.speechSamples / 16,
          tm: pendingSamples / 16,
          es: previousState,
        });
        return;
      }
      this.continuousEmitRange(next, cutSample, 'endpoint', {
        speechMs: this.speechSamples / 16,
        silenceMs: this.continuousSilenceRunSamples / 16,
      });
      this.speechSamples = 0;
      this.continuousSpeechSinceCut = 0;
    },

    // Adds one frame's raw PCM to the window ring. Windows are counted from session start, so any
    // callback partition of the same PCM produces the same windows. A window is speech when any frame
    // that contributes to it had speech evidence before the quiet override.
    ingestPauseWindows(rawSamples, frameSamples, frameSpeech) {
      const count = Math.min(frameSamples, rawSamples.length);
      let index = 0;
      while (index < count) {
        const take = Math.min(PAUSE_WINDOW_SAMPLES - this.pauseWindowFill, count - index);
        let sumSquares = this.pauseWindowSumSquares;
        for (let sample = index; sample < index + take; sample += 1) {
          sumSquares += rawSamples[sample] * rawSamples[sample];
        }
        this.pauseWindowSumSquares = sumSquares;
        this.pauseWindowFill += take;
        if (frameSpeech) this.pauseWindowSpeech = true;
        index += take;
        if (this.pauseWindowFill === PAUSE_WINDOW_SAMPLES) {
          this.completePauseWindow();
        }
      }
    },

    // Completes one window: its dBFS goes into the ring (and the speech ring when speech), and the quiet
    // threshold is recomputed. The threshold alone drives the per-frame quiet override.
    completePauseWindow() {
      const meanSquare = Math.max(
        this.pauseWindowSumSquares / PAUSE_WINDOW_SAMPLES,
        PAUSE_DB_CLAMP_MEAN_SQUARE,
      );
      const windowDb = 10 * Math.log10(meanSquare);
      const slot = this.pauseWindowsCompleted % PAUSE_RING_WINDOW_COUNT;
      this.pauseWindowDb[slot] = windowDb;
      if (this.pauseWindowSpeech) {
        this.pauseSpeechDb[this.pauseSpeechCount % PAUSE_SPEECH_RING_WINDOW_COUNT] = windowDb;
        this.pauseSpeechCount += 1;
      }
      this.pauseWindowsCompleted += 1;
      this.pauseQuietThresholdDb = this.computePauseQuietThresholdDb();
      if (this.testAcousticCutsEnabled) this.recordPauseWindowState(windowDb);
      this.pauseWindowFill = 0;
      this.pauseWindowSumSquares = 0;
      this.pauseWindowSpeech = false;
    },

    // Test only: classifies a completed window against the quiet threshold, independent of endpoint votes.
    // Unknown breaks the quiet run and clears activity, so an unclassified window cannot be the activity a cut
    // needs. Windows count from session start, so this window ends at pauseWindowsCompleted * 320 and the log is
    // in sample order. Each entry keeps the threshold it was classified against (0 while unknown).
    recordPauseWindowState(windowDb) {
      const threshold = this.pauseQuietThresholdDb;
      const end = this.pauseWindowsCompleted * PAUSE_WINDOW_SAMPLES;
      let state = PAUSE_WINDOW_STATE_UNKNOWN;
      if (threshold !== null) {
        state = windowDb <= threshold ? PAUSE_WINDOW_STATE_QUIET : PAUSE_WINDOW_STATE_ACTIVE;
      }
      this.continuousWindowLog.push({ end, db: windowDb, state, threshold: threshold ?? 0 });
      if (state === PAUSE_WINDOW_STATE_QUIET) {
        this.pauseQuietRunSamples += PAUSE_WINDOW_SAMPLES;
      } else {
        this.pauseQuietRunSamples = 0;
      }
      if (state === PAUSE_WINDOW_STATE_ACTIVE) this.pauseActivityEstablished = true;
      if (state === PAUSE_WINDOW_STATE_UNKNOWN) this.pauseActivityEstablished = false;
    },

    // Test only: stop partitions a pending span longer than 5 s at each quiet run of 4 s or more that is
    // bracketed by activity inside the span. Each cut uses the quiet search anchored at the resumed activity
    // start. Only completed windows up to writableEnd count, so the search never splits a leading or trailing
    // edge and never invents samples. The remaining tail is emitted by the caller and may be short.
    continuousStopPartition(writableEnd) {
      if (!this.testAcousticCutsEnabled) return;
      while (writableEnd - this.continuousNextUnsent > TEST_STOP_PARTITION_PENDING_SAMPLES) {
        const found = this.findStopPartitionCut(writableEnd);
        if (found === null) return;
        const { cutWindow, decisionSample, quietRunSamples } = found;
        // Stop pieces share the stop flush reason: disk_remainder when disk recovery is on, else flush.
        this.continuousEmitRange(this.continuousNextUnsent, cutWindow.end,
          this.diskRecoveryEnabled ? 'disk_remainder' : 'flush', {
            stop: true,
            pauseCut: {
              kind: 'stop_quiet_pause',
              decisionSample,
              cutSample: cutWindow.end,
              windowDb: cutWindow.db,
              thresholdDb: cutWindow.threshold,
              quietRunSamples,
            },
          });
      }
    },

    // Test only: the first stop cut, as { cutWindow, decisionSample, quietRunSamples }, or null. A run
    // qualifies only when activity sits immediately before it and the quiet run before the resumed activity
    // lasts 4 s or more (stop minimum). Unknown breaks the run and clears activity, so activity must be
    // adjacent to the quiet run.
    findStopPartitionCut(writableEnd) {
      const start = this.continuousNextUnsent;
      let sawActivity = false;
      let quietRun = 0;
      for (const entry of this.continuousWindowLog) {
        if (entry.end <= start || entry.end > writableEnd) continue;
        if (entry.state === PAUSE_WINDOW_STATE_QUIET) {
          quietRun += PAUSE_WINDOW_SAMPLES;
        } else if (entry.state === PAUSE_WINDOW_STATE_ACTIVE) {
          if (sawActivity && quietRun >= TEST_STOP_QUIET_RUN_SAMPLES) {
            const decisionSample = entry.end - PAUSE_WINDOW_SAMPLES;
            const cutWindow = this.pickQuietCutWindow(decisionSample);
            if (cutWindow !== null) return { cutWindow, decisionSample, quietRunSamples: quietRun };
          }
          sawActivity = true;
          quietRun = 0;
        } else {
          sawActivity = false;
          quietRun = 0;
        }
      }
      return null;
    },

    // Test only: the quiet window to cut at, for an anchor sample (decision D or resumed activity start).
    // Candidates are completed quiet windows ending in [anchor - 900 ms, anchor - 400 ms], beyond the
    // cursor. The lowest dB wins and the latest window wins ties. Returns the window log entry, or null.
    pickQuietCutWindow(anchorSample) {
      const next = this.continuousNextUnsent;
      const low = anchorSample - TEST_QUIET_CUT_NEAR_SAMPLES;
      const high = anchorSample - TEST_QUIET_CUT_FAR_SAMPLES;
      let best = null;
      for (const entry of this.continuousWindowLog) {
        if (entry.end < low || entry.end > high || entry.end <= next) continue;
        if (entry.state !== PAUSE_WINDOW_STATE_QUIET) continue;
        if (best === null || entry.db < best.db || (entry.db === best.db && entry.end > best.end)) {
          best = entry;
        }
      }
      return best;
    },

    // Test only: a quiet run of 4.5 s after activity cuts at the quiet window nearest D - 400 ms. The cut
    // needs no minimums, applies with the endpoint idle or off, and never fires on quiet alone: a cut clears
    // activity, and the retained suffix (still quiet) rebases the run.
    continuousQuietCut() {
      if (!this.testAcousticCutsEnabled || !this.pauseActivityEstablished) return false;
      if (this.pauseQuietRunSamples < TEST_QUIET_CUT_RUN_SAMPLES) return false;
      const decision = this.sessionElapsedSamples;
      const cutWindow = this.pickQuietCutWindow(decision);
      if (cutWindow === null) return false;
      const cut = cutWindow.end;
      // Pre-rebase run length, as Swift reports it in the cut evidence and the silence run.
      const quietRunSamples = this.pauseQuietRunSamples;
      this.continuousEmitRange(this.continuousNextUnsent, cut, 'quiet_pause', {
        speechMs: this.speechSamples / 16,
        silenceMs: quietRunSamples / 16,
        pauseCut: {
          kind: 'quiet_pause',
          decisionSample: decision,
          cutSample: cut,
          windowDb: cutWindow.db,
          thresholdDb: this.pauseQuietThresholdDb,
          quietRunSamples,
        },
      });
      this.speechSamples = 0;
      this.continuousSpeechSinceCut = 0;
      this.pauseActivityEstablished = false;
      // Rebase: the retained suffix counts only completed quiet samples after the cut (Swift rebasePauseAfterCut).
      const lastWindowEnd = this.pauseWindowsCompleted * PAUSE_WINDOW_SAMPLES;
      this.pauseQuietRunSamples = Math.max(0, Math.min(quietRunSamples, lastWindowEnd - cut));
      return true;
    },

    // Test only: shadow promotion. Counts consecutive frames whose shadow vote is strong or continuing and at
    // least 8 dB above the shadow floor. Establishes when the run reaches 300 ms with a 5 dB peak-to-trough
    // over the trailing 500 ms. Promotion is onset-only: onsetEligible is true when the endpoint was idle or
    // onsetPending before this frame, so only a missed onset can open. Outside onset, adaptive rescue owns the
    // decision and nothing is promoted. The run and the trailing ring update on every frame. Returns the shadow
    // vote when promoted, else null. Model silence takes that vote; raw votes are never rewritten. Sets
    // continuousShadowPromoting and frameShadowPromotion ("start" on the first promoted frame, "hold" after,
    // null otherwise).
    updateShadowPromotion(frameDb, frameSamples, shadowOutput, onsetEligible, evidenceSilence, modelHeardSpeech) {
      const end = this.sessionElapsedSamples;
      this.continuousShadowRecentDb.push({ endSample: end, db: frameDb });
      const trailingStart = end - TEST_SHADOW_TRAILING_SAMPLES;
      while (this.continuousShadowRecentDb.length > 0
        && this.continuousShadowRecentDb[0].endSample <= trailingStart) {
        this.continuousShadowRecentDb.shift();
      }
      const shadowVote = shadowOutput?.evidence ?? null;
      const floorDb = shadowOutput?.floorDb ?? null;
      const qualifies = (shadowVote === 'strong' || shadowVote === 'continuing')
        && floorDb !== null
        && frameDb - floorDb >= TEST_SHADOW_MARGIN_DB;
      this.continuousShadowRunSamples = qualifies ? this.continuousShadowRunSamples + frameSamples : 0;
      // Model speech resets the raw silence run. Endpoint and cut resets never touch it.
      this.continuousRawSilenceRunSamples = modelHeardSpeech
        ? 0
        : this.continuousRawSilenceRunSamples + frameSamples;
      let established = this.continuousShadowRunSamples >= TEST_SHADOW_RUN_SAMPLES;
      if (established) {
        let peak = -Infinity;
        let trough = Infinity;
        for (const entry of this.continuousShadowRecentDb) {
          peak = Math.max(peak, entry.db);
          trough = Math.min(trough, entry.db);
        }
        established = peak - trough >= TEST_SHADOW_PEAK_TO_TROUGH_DB;
      }
      // Swift requires the endpoint evidence to be silence this frame: only model silence is replaced.
      const rawSilenceSustained = this.continuousRawSilenceRunSamples >= TEST_RAW_SILENCE_RUN_SAMPLES;
      const promoted = onsetEligible && evidenceSilence && established && shadowVote !== null && rawSilenceSustained;
      if (promoted) {
        this.frameShadowPromotion = this.continuousShadowPromoting ? 'hold' : 'start';
        this.continuousShadowPromoting = true;
        return shadowVote;
      }
      this.frameShadowPromotion = null;
      this.continuousShadowPromoting = false;
      return null;
    },

    // Floor is the 20th percentile of the window ring; speech level is the median of confirmed-speech
    // windows. No quiet claim while warming up, with too few speech windows, or when the levels are
    // less than 20 dB apart. Quiet means floor + 6 dB.
    computePauseQuietThresholdDb() {
      const completed = this.pauseWindowsCompleted;
      if (completed < PAUSE_WARMUP_WINDOW_COUNT) return null;
      const speechCount = Math.min(this.pauseSpeechCount, PAUSE_SPEECH_RING_WINDOW_COUNT);
      if (speechCount < PAUSE_SPEECH_MIN_WINDOW_COUNT) return null;
      const floorDb = pauseRingPercentileDb(
        this.pauseWindowDb,
        Math.min(completed, PAUSE_RING_WINDOW_COUNT),
        PAUSE_FLOOR_PERCENTILE,
      );
      const speechDb = pauseRingPercentileDb(this.pauseSpeechDb, speechCount, 0.5);
      if (speechDb - floorDb < PAUSE_MIN_SEPARATION_DB) return null;
      return floorDb + PAUSE_QUIET_MARGIN_DB;
    },

    // Opens the utterance for the endpoint's startUtterance, or for the first speech frame with the
    // endpoint machine off. Opening sends nothing; the cut is decided at finalize.
    continuousOpenUtterance() {
      this.continuousUtteranceOpen = true;
    },

    // Bounds pending PCM at the cap. Every forced cut is exactly MAX_DISK_RECOVERY_CHUNK_SAMPLES and
    // drains until the pending span is below the cap. A forced cut resets the speech since the last cut,
    // so the next ordinary cut needs fresh speech.
    continuousApplyCap() {
      if (!this.continuousTestPolicy) {
        // Adaptive (HEAD ed297c2): a candidate below the cursor is rejected first. A forced cap clears
        // the armed cut unconditionally, so no stale pause survives.
        if (this.continuousCandidateStart !== null
          && this.continuousCandidateStart < this.continuousNextUnsent) {
          this.continuousRejectCandidate();
        }
        while (this.sessionElapsedSamples - this.continuousNextUnsent >= MAX_DISK_RECOVERY_CHUNK_SAMPLES) {
          const next = this.continuousNextUnsent;
          this.continuousEmitRange(next, next + MAX_DISK_RECOVERY_CHUNK_SAMPLES, 'forced_cap', {
            speechMs: this.speechSamples / 16,
          });
          this.continuousClearCut();
          if (this.continuousCandidateStart !== null
            && this.continuousCandidateStart < this.continuousNextUnsent) {
            this.continuousRejectCandidate();
          }
        }
        return;
      }
      // Test: returns whether any cap chunk was emitted, so the caller can skip a same-frame finalize.
      let emitted = false;
      while (this.sessionElapsedSamples - this.continuousNextUnsent >= MAX_DISK_RECOVERY_CHUNK_SAMPLES) {
        const next = this.continuousNextUnsent;
        this.continuousEmitRange(next, next + MAX_DISK_RECOVERY_CHUNK_SAMPLES, 'forced_cap', {
          speechMs: this.speechSamples / 16,
        });
        this.continuousSpeechSinceCut = 0;
        emitted = true;
      }
      return emitted;
    },

    // Adaptive keeps HEAD (ed297c2): candidate, then armed cut, then cap last.
    // Test: cap first, then the endpoint decision or, with the endpoint machine off, the speech and
    // silence clock.
    continuousAdvance({ decision, previousState, frameStartSamples, frameSamples, output, speech }) {
      if (!this.continuousTestPolicy) {
        if (this.endpointMachineEnabled) {
          if (previousState === 'idle' && this.endpoint.state === 'onsetPending') {
            this.continuousBeginCandidate(frameStartSamples);
          } else if (previousState === 'onsetPending' && this.endpoint.state === 'idle'
            && decision.type !== 'startUtterance') {
            this.continuousRejectCandidate();
          }
          if (decision.type === 'startUtterance') {
            this.continuousConfirmStart(frameStartSamples, frameSamples);
          } else if (decision.type === 'finalizeUtterance') {
            this.continuousArmCut(decision.kind, previousState);
          }
        } else if (output.isSpeech) {
          // Endpoint machine off: the first resumed speech frame is the onset.
          this.silenceSamples = 0;
          if (!this.continuousUtteranceOpen) {
            this.continuousConfirmStart(frameStartSamples, frameSamples);
          }
        } else {
          this.silenceSamples += frameSamples;
          if (this.continuousUtteranceOpen && this.silenceSamples >= this.silenceThresholdSamples) {
            this.continuousArmCut('pause', this.endpoint.state);
          }
        }
        this.continuousApplyCap();
        return;
      }
      // A cap emission on this frame defers the finalize: the decision is dropped, as in Swift's
      // continuousEmission == nil guards. The silence clock still counts the frame.
      const capEmitted = this.continuousApplyCap();
      const cursorBeforeFinalize = this.continuousNextUnsent;
      if (this.endpointMachineEnabled) {
        if (decision.type === 'startUtterance') {
          this.continuousOpenUtterance();
        } else if (decision.type === 'finalizeUtterance' && !capEmitted) {
          this.continuousFinalizeUtterance(decision.kind, previousState);
        }
      } else if (speech) {
        // Endpoint machine off: the first resumed speech frame opens the utterance.
        this.silenceSamples = 0;
        this.continuousOpenUtterance();
      } else {
        this.silenceSamples += frameSamples;
        if (this.continuousUtteranceOpen && this.silenceSamples >= this.silenceThresholdSamples && !capEmitted) {
          this.continuousFinalizeUtterance('pause', this.endpoint.state);
        }
      }
      // Priority: 60 s cap, then the normal finalize, then the quiet cut. Only an emission moves the cursor,
      // so a merged finalize leaves the quiet cut available on this same frame.
      const finalizeEmitted = this.continuousNextUnsent !== cursorBeforeFinalize;
      if (!capEmitted && !finalizeEmitted) this.continuousQuietCut();
    },

    // Stop drains the cursor to the writable end. WAV stops only count what is on disk.
    continuousFlush() {
      const decisionTimeEndpointState = this.endpoint.state;
      if (this.endpointMachineEnabled) this.endpoint.forceFinalize('stop');
      this.resetUtteranceLevelReference();
      const startSample = this.continuousNextUnsent;
      const writableEnd = this.diskRecoveryEnabled
        ? Math.min(this.sessionElapsedSamples, this.diskWrittenSampleCount)
        : this.sessionElapsedSamples;
      const pendingSamples = Math.max(0, writableEnd - startSample);
      this.emitEvent({
        t: 'ev',
        k: 'stop_flush',
        n: pendingSamples,
        r: pendingSamples === 0 ? 'empty' : 'flush',
        tm: pendingSamples / 16,
        ...(pendingSamples > 0 ? {
          s0: startSample / 16,
          s1: writableEnd / 16,
          sourceStartSample: startSample,
          sourceEndSample: writableEnd,
        } : {}),
        timestampMs: this.sessionElapsedSamples / 16,
        es: decisionTimeEndpointState,
      });
      this.lastStopTailDecision = { action: 'passthrough', trimmedSamples: 0, suppressedSamples: 0 };
      // Test only: long pending spans are partitioned at quiet runs before the tail is emitted.
      if (this.continuousTestPolicy) this.continuousStopPartition(writableEnd);
      // WAV stops report what they recover from disk; without disk the stop is a plain flush.
      this.continuousEmitRange(
        this.continuousNextUnsent,
        writableEnd,
        this.diskRecoveryEnabled ? 'disk_remainder' : 'flush',
        { stop: true },
      );
      this.clearAdaptiveRescueHistory();
      if (this.continuousTestPolicy) {
        this.continuousUtteranceOpen = false;
        this.continuousSpeechSinceCut = 0;
        this.continuousSilenceRunSamples = 0;
        this.silenceSamples = 0;
      } else {
        // Adaptive (HEAD ed297c2): flush clears the armed cut and the candidate.
        this.continuousClearCut();
        this.continuousCandidateStart = null;
        this.continuousUtteranceOpen = false;
        this.silenceSamples = 0;
      }
    },

    clearDiskFlushAccumulator() {
      this.accumulatorSamples = 0;
      this.accumulatorSourceSpans.length = 0;
      this.accumulatorPeakAboveFloorDb = null;
      this.accumulatorHasSpeechEvidence = false;
      this.accumulatorContainsUtteranceSamples = false;
      this.chunkStartSessionSamples = null;
      this.chunkEndSessionSamples = null;
      this.speechSamples = 0;
      this.silenceSamples = 0;
      this.contiguousTrailingSilenceSamples = 0;
      this.contiguousTrailingSilenceMinimumDb = null;
      this.spilledSampleCount = 0;
      this.headLive = false;
      this.headSamples = 0;
      this.utteranceQuietestStrongDb = null;
      this.sustainedContinuingMs = 0;
      this.streakStartFloorDb = null;
      this.streakPeakDb = null;
      this.sustainedContinuingOnsetLatched = false;
      this.streakSawDynamics = false;
      this.quietLatchRisingEdgeAtSessionSamples = null;
      this.quietLatchRisingEdgeSeen = false;
    },

    resetAfterRouteChange() {
      this.gate.resetFloorAfterRouteChange();
      this.sileroEvidenceProcessor.reset();
      this.latestSileroDecision = null;
      this.whisperDetector.reset();
      this.adaptivePhase = 'idle';
      this.adaptiveStopCandidateAccepted = false;
      this.resetAdaptiveFrameState();
      this.resetUtteranceLevelReference();
      this.primingComplete = this.isModelBacked()
        || this.gate.snapshot.floorDb === null;
      this.contiguousTrailingSilenceSamples = 0;
      this.contiguousTrailingSilenceMinimumDb = null;
      this.contiguousTrailingSilencePeakAboveFloorDb = null;
      this.postFinalizeSoftLatchSuppressionSamplesRemaining = 0;
      this.previousProcessedFrameDb = null;
      this.quietLatchRisingEdgeAtSessionSamples = null;
      this.quietLatchRisingEdgeSeen = false;
      // Route change invalidates onset candidates only; PCM, the cursor and the armed pause are untouched.
      this.continuousCandidateStart = null;
    },

    resetUtteranceLevelReference() {
      this.utteranceLevelReferenceDb = null;
      this.utteranceLevelMaximumDb = null;
      this.utteranceEstablishEvidenceSamples = 0;
      this.utteranceEstablishmentWindowSamples = 0;
      this.utteranceEstablishmentLevels.length = 0;
      this.utteranceReferenceEstablished = false;
      this.utteranceLevelRaiseEvidenceSamples = 0;
      this.utteranceLevelRaiseCandidateMaxDb = null;
    },

    qualifyEndpointEvidence(
      evidence,
      classifiedEvidence,
      frameDb,
      frameSamples,
      frameDuration,
      previousState,
    ) {
      if (!this.utteranceRelativeResetEnabled) return { evidence, state: 'disabled' };

      // Keep gate-classified duration separate from endpoint remaps.
      let qualifiedEvidence = evidence;
      let qualificationState = this.utteranceReferenceEstablished ? 'established' : 'establishing';
      if ((evidence === 'strong' || evidence === 'continuing')
        && this.utteranceReferenceEstablished
        && this.utteranceLevelReferenceDb - frameDb > this.utteranceResetMarginDb) {
        qualifiedEvidence = 'ambiguous';
        qualificationState = 'stripped';
      }

      if (classifiedEvidence !== 'strong' && classifiedEvidence !== 'continuing') {
        this.utteranceLevelRaiseEvidenceSamples = 0;
        this.utteranceLevelRaiseCandidateMaxDb = null;
      }
      this.updateUtteranceLevelReference(
        classifiedEvidence,
        evidence,
        frameDb,
        frameSamples,
        frameDuration,
        previousState,
      );
      if (qualificationState !== 'stripped') {
        qualificationState = this.utteranceReferenceEstablished ? 'established' : 'establishing';
      }
      return { evidence: qualifiedEvidence, state: qualificationState };
    },

    updateUtteranceLevelReference(
      classifiedEvidence,
      endpointEvidence,
      frameDb,
      frameSamples,
      frameDuration,
      previousState,
    ) {
      if (classifiedEvidence !== 'strong' && classifiedEvidence !== 'continuing') return;

      if (!this.utteranceReferenceEstablished) {
        if (previousState === 'idle' && endpointEvidence !== 'strong') return;
        const windowSamplesToAdd = this.utteranceEstablishEvidenceSamples
          < this.utteranceEstablishSamples
          ? Math.min(
            frameSamples,
            this.utteranceEstablishSamples - this.utteranceEstablishEvidenceSamples,
          )
          : frameSamples;
        this.utteranceEstablishEvidenceSamples += frameSamples;
        if (windowSamplesToAdd > 0) {
          this.utteranceEstablishmentLevels.push({
            frameDb,
            samples: windowSamplesToAdd,
          });
          this.utteranceEstablishmentWindowSamples += windowSamplesToAdd;
          this.trimUtteranceEstablishmentWindow();
        }
        if (this.utteranceEstablishEvidenceSamples < this.utteranceEstablishSamples) return;
        const sustainedLevelDb = this.sustainedEstablishmentLevelDb();
        if (sustainedLevelDb === null) return;
        this.utteranceLevelMaximumDb = sustainedLevelDb;
        this.utteranceLevelReferenceDb = sustainedLevelDb;
        this.utteranceReferenceEstablished = true;
        this.utteranceEstablishmentWindowSamples = 0;
        this.utteranceEstablishmentLevels.length = 0;
        this.utteranceLevelRaiseEvidenceSamples = 0;
        this.utteranceLevelRaiseCandidateMaxDb = null;
        return;
      }

      const previousReferenceDb = this.utteranceLevelReferenceDb;
      // Only establishment and sustained raises can move the descent floor.
      const minimumReferenceDb = this.utteranceLevelMaximumDb - this.utteranceLevelDescentCapDb;
      const descendedReferenceDb = Math.max(
        minimumReferenceDb,
        previousReferenceDb - this.utteranceLevelDescentDbPerSec * frameDuration,
      );
      this.utteranceLevelReferenceDb = descendedReferenceDb;
      if (frameDb <= previousReferenceDb) {
        this.utteranceLevelRaiseEvidenceSamples = 0;
        this.utteranceLevelRaiseCandidateMaxDb = null;
        return;
      }

      this.utteranceLevelRaiseEvidenceSamples += frameSamples;
      this.utteranceLevelRaiseCandidateMaxDb = Math.max(
        this.utteranceLevelRaiseCandidateMaxDb ?? frameDb,
        frameDb,
      );
      if (this.utteranceLevelRaiseEvidenceSamples < this.utteranceLevelRaiseSustainSamples) return;

      const raisedReferenceDb = this.utteranceLevelRaiseCandidateMaxDb;
      this.utteranceLevelMaximumDb = Math.max(this.utteranceLevelMaximumDb, raisedReferenceDb);
      this.utteranceLevelReferenceDb = Math.max(descendedReferenceDb, raisedReferenceDb);
      this.utteranceLevelRaiseEvidenceSamples = 0;
      this.utteranceLevelRaiseCandidateMaxDb = null;
    },

    trimUtteranceEstablishmentWindow() {
      while (this.utteranceEstablishmentWindowSamples > this.utteranceEstablishSamples
        && this.utteranceEstablishmentLevels.length > 0) {
        const firstSample = this.utteranceEstablishmentLevels[0];
        const excessSamples = this.utteranceEstablishmentWindowSamples
          - this.utteranceEstablishSamples;
        if (firstSample.samples <= excessSamples) {
          this.utteranceEstablishmentWindowSamples -= firstSample.samples;
          this.utteranceEstablishmentLevels.shift();
        } else {
          firstSample.samples -= excessSamples;
          this.utteranceEstablishmentWindowSamples -= excessSamples;
        }
      }
    },

    sustainedEstablishmentLevelDb() {
      let classifiedSamples = 0;
      // A startup crest with less than the raise dwell cannot define the seed.
      const strongestLevels = [...this.utteranceEstablishmentLevels]
        .sort((left, right) => right.frameDb - left.frameDb);
      for (const sample of strongestLevels) {
        classifiedSamples += sample.samples;
        if (classifiedSamples >= this.utteranceLevelRaiseSustainSamples) {
          return sample.frameDb;
        }
      }
      return null;
    },

    recordFrame(
      output,
      previousState,
      decision,
      decisionSilenceSamples,
      frameDb,
      frameDuration,
      qualificationState,
      physicalTrailingSilenceSamples,
    ) {
      const sourceStartSample = this.sessionElapsedSamples - Math.round(frameDuration * 16000);
      const record = this.isModelBacked()
        ? {
          t: 'f',
          q: this.frameSequence,
          sourceStartSample,
          sourceEndSample: this.sessionElapsedSamples,
          dt: frameDuration,
          db: frameDb,
          e: output.evidence,
          sp: output.isSpeech,
          ps: previousState,
          es: this.endpoint.state,
          d: decisionLabel(decision),
          ss: decisionSilenceSamples,
          us: this.endpoint.utteranceDurationSamples,
          ar: this.endpoint.lastDecisionAmbiguousRunSamples
            ?? this.endpoint.ambiguousRunSamples,
          ac: this.endpoint.lastDecisionAmbiguousFrameCreditSamples
            ?? this.endpoint.lastFrameAmbiguousCreditSamples,
          wc: this.endpoint.lastDecisionAmbiguousCreditSamples
            ?? this.endpoint.accumulatedAmbiguousCreditSamples,
          ts: physicalTrailingSilenceSamples,
        }
        : {
          t: 'f',
          q: this.frameSequence,
          sourceStartSample,
          sourceEndSample: this.sessionElapsedSamples,
          dt: frameDuration,
          db: frameDb,
          e: output.evidence,
          sp: output.isSpeech,
          th: output.thresholdDb,
          ct: output.continuationThresholdDb,
          st: output.silenceThresholdDb,
          ps: previousState,
          es: this.endpoint.state,
          d: decisionLabel(decision),
          ss: decisionSilenceSamples,
          us: this.endpoint.utteranceDurationSamples,
          ls: this.sustainedContinuingMs,
          ll: this.sustainedContinuingOnsetLatched,
          uq: qualificationState,
          ar: this.endpoint.lastDecisionAmbiguousRunSamples
            ?? this.endpoint.ambiguousRunSamples,
          ac: this.endpoint.lastDecisionAmbiguousFrameCreditSamples
            ?? this.endpoint.lastFrameAmbiguousCreditSamples,
          wc: this.endpoint.lastDecisionAmbiguousCreditSamples
            ?? this.endpoint.accumulatedAmbiguousCreditSamples,
          ts: physicalTrailingSilenceSamples,
        };
      if (this.isModelBacked()) {
        copyOptional(record, 'pr', this.latestSileroDecision?.rawProbability);
        copyOptional(record, 'pm', this.latestSileroDecision?.smoothedProbability);
        if (this.isAdaptiveEvidenceSource()) {
          // Mirrors VADTelemetryFrame's adaptive fields. The shadow DSP output is present on
          // every Adaptive frame; the phase comes from the latest whisper subframe.
          const shadowFloorDb = this.adaptiveShadowOutput?.floorDb;
          if (Number.isFinite(shadowFloorDb)) record.sfl = shadowFloorDb;
          copyOptional(record, 'se', this.adaptiveShadowOutput?.evidence);
          copyOptional(record, 'ap', this.adaptivePhase);
          const supportSeconds = this.adaptiveLatestDetectorOutput?.supportSeconds;
          if (Number.isFinite(supportSeconds)) record.as = supportSeconds;
          copyOptional(record, 'acs', this.adaptiveCandidateStartSample);
          // Set only when the open-utterance rescue voted on this callback; never emitted otherwise.
          if (this.adaptiveRescueAttempted) record.wcHold = true;
        }
      } else {
        copyOptional(record, 'fl', output.floorDb);
        copyOptional(record, 'ur', this.utteranceLevelReferenceDb);
        record.fc = output.floorConverged;
        copyOptional(record, 'dy', output.dynamicsSpreadDb);
        record.sh = output.speechShaped;
        copyOptional(record, 'sdy', output.shortSpreadDb);
        copyOptional(record, 'hbr', output.highBandRatioDb);
        if (output.isLoudRegime) record.lr = true;
      }
      // Test only: the promotion marker belongs to this frame only (Swift shadowPromotion telemetry).
      if (this.frameShadowPromotion !== null) {
        record.shadowPromotion = this.frameShadowPromotion;
        this.frameShadowPromotion = null;
      }
      this.frameSequence += 1;
      if (typeof onFrame === 'function') onFrame(record);
      return record;
    },

    seedChunkFromPreRoll(frameSamples, output, softOnset = false) {
      if (this.retainedGapSamples > 0) {
        const previousAccumulatorSamples = this.accumulatorSamples;
        this.moveRetainedGapToAccumulator();
        this.headPrependedAtOnset = this.accumulatorSamples - previousAccumulatorSamples;
        this.postHeadPreRollSamples = 0;
        return true;
      }
      if (this.accumulatorSamples > 0) return false;

      if (this.headLive) {
        const trimmedSamples = this.headTrimSamples();
        this.accumulatorSamples = this.headSamples - trimmedSamples;
        this.headPrependedAtOnset = this.accumulatorSamples;
        this.chunkStartSessionSamples = this.sessionElapsedSamples
          - this.headSamples + trimmedSamples;
        this.chunkEndSessionSamples = this.sessionElapsedSamples;
        this.appendAccumulatorSourceSpan(
          this.chunkStartSessionSamples,
          this.chunkStartSessionSamples + this.accumulatorSamples,
        );
      } else {
        let requestedPreRollMs = output.isLoudRegime
          ? Math.max(this.endpoint.configuration.preRollSamples / 16, this.loudPreRollMs)
          : this.endpoint.configuration.preRollSamples / 16;
        if (softOnset && this.softOnsetPreRollEnabled) {
          requestedPreRollMs = Math.max(requestedPreRollMs, this.softOnsetPreRollMs);
        }
        const requestedPreRollSamples = Math.round(requestedPreRollMs * 16);
        const preRollSamples = Math.min(requestedPreRollSamples, this.postHeadPreRollSamples);
        this.accumulatorSamples = preRollSamples;
        this.chunkStartSessionSamples = this.sessionElapsedSamples - frameSamples - preRollSamples;
        this.chunkEndSessionSamples = this.sessionElapsedSamples;
        if (preRollSamples > 0) {
          this.appendAccumulatorSourceSpan(
            this.chunkStartSessionSamples,
            this.chunkStartSessionSamples + preRollSamples,
          );
        }
        this.postHeadPreRollSamples = 0;
      }
      return false;
    },

    appendRetainedGap(frameSamples, frameStartSamples, evidence, frameDb, floorDb) {
      if (this.retainedGapSamples === 0) {
        this.retainedGapStartSessionSamples = frameStartSamples;
      }
      this.retainedGapSamples += frameSamples;
      const sourceSpan = {
        startSample: frameStartSamples,
        endSample: frameStartSamples + frameSamples,
      };
      appendSourceSpan(this.retainedGapSourceSpans, sourceSpan);
      let peakAboveFloorDb = null;
      if (floorDb !== null && floorDb !== undefined) {
        peakAboveFloorDb = frameDb - floorDb;
        if (this.retainedGapPeakAboveFloorDb === null
          || peakAboveFloorDb > this.retainedGapPeakAboveFloorDb) {
          this.retainedGapPeakAboveFloorDb = peakAboveFloorDb;
        }
      }
      if (this.vadSilenceFilteringEnabled
        && (evidence === 'strong' || evidence === 'continuing'
          || (peakAboveFloorDb !== null
            && peakAboveFloorDb >= GAP_SPEECH_PEAK_ABOVE_FLOOR_DB))) {
        appendSourceSpan(this.retainedGapSpeechEvidenceSourceSpans, sourceSpan);
      }
      if (evidence === 'strong' || evidence === 'continuing') {
        this.retainedGapEvidenceSamples += frameSamples;
      }
    },

    moveRetainedGapToAccumulator({ applySilenceFiltering = true } = {}) {
      if (this.retainedGapSamples === 0) return false;
      if (applySilenceFiltering
        && this.vadSilenceFilteringEnabled
        && this.endpointMachineEnabled
        && !this.accumulatorContainsUtteranceSamples) {
        this.filterRetainedGapToPreRollAndSpeechEvidence();
      }
      if (this.retainedGapSamples === 0) {
        this.clearRetainedGap();
        return false;
      }
      if (this.accumulatorSamples === 0) {
        this.chunkStartSessionSamples = this.retainedGapStartSessionSamples;
      }
      this.accumulatorHasSpeechEvidence ||= this.retainedGapEvidenceSamples > 0
        || (this.vadSilenceFilteringEnabled
          && this.retainedGapSpeechEvidenceSourceSpans.length > 0);
      const lastRetainedSpan = this.retainedGapSourceSpans.at(-1);
      this.chunkEndSessionSamples = this.vadSilenceFilteringEnabled && lastRetainedSpan
        ? lastRetainedSpan.endSample
        : this.retainedGapStartSessionSamples + this.retainedGapSamples;
      const gapSourceSpans = this.retainedGapSourceSpans.length > 0
        ? this.retainedGapSourceSpans
        : [{
          startSample: this.retainedGapStartSessionSamples,
          endSample: this.retainedGapStartSessionSamples + this.retainedGapSamples,
        }];
      for (const span of gapSourceSpans) {
        this.appendAccumulatorSourceSpan(span.startSample, span.endSample);
      }
      this.accumulatorSamples += this.retainedGapSamples;
      this.clearRetainedGap();
      return true;
    },

    filterRetainedGapToPreRollAndSpeechEvidence() {
      const gapSourceSpans = this.retainedGapSourceSpans.length > 0
        ? this.retainedGapSourceSpans
        : [{
          startSample: this.retainedGapStartSessionSamples,
          endSample: this.retainedGapStartSessionSamples + this.retainedGapSamples,
        }];
      const preRollStartOffset = Math.max(
        0,
        this.retainedGapSamples - this.vadSilenceFilteringPreRollSamples,
      );
      const preRollSpans = [];
      let bufferOffset = 0;
      for (const span of gapSourceSpans) {
        const spanBufferEnd = bufferOffset + span.endSample - span.startSample;
        const retainedBufferStart = Math.max(bufferOffset, preRollStartOffset);
        if (retainedBufferStart < spanBufferEnd) {
          preRollSpans.push({
            startSample: span.startSample + retainedBufferStart - bufferOffset,
            endSample: span.endSample,
          });
        }
        bufferOffset = spanBufferEnd;
      }

      let evidenceSpans = this.retainedGapSpeechEvidenceSourceSpans;
      if (evidenceSpans.length === 0
        && this.retainedGapPeakAboveFloorDb !== null
        && this.retainedGapPeakAboveFloorDb >= GAP_SPEECH_PEAK_ABOVE_FLOOR_DB) {
        // The retained post-roll tail has only aggregate peak evidence, so keep it whole.
        evidenceSpans = gapSourceSpans;
      }
      // Protected spans are undecided, not speech: they keep PCM without marking evidence.
      // Retention spans are pinned like protected spans, and they stay out of the evidence list.
      const keptSourceSpans = normalizeSourceSpans([
        ...preRollSpans,
        ...evidenceSpans,
        ...this.adaptiveProtectedSourceSpans,
        ...this.adaptiveRetentionSourceSpans,
      ]);
      for (const span of gapSourceSpans) {
        for (const filteredSpan of uncoveredSourceSpans(
          span.startSample,
          span.endSample,
          keptSourceSpans,
        )) {
          appendSourceSpan(this.filteredSourceSpans, filteredSpan);
        }
      }
      this.retainedGapSamples = keptSourceSpans.reduce(
        (total, span) => total + span.endSample - span.startSample,
        0,
      );
      this.retainedGapSourceSpans = keptSourceSpans;
      this.retainedGapSpeechEvidenceSourceSpans = intersectSourceSpans(
        evidenceSpans,
        keptSourceSpans,
      );
      this.retainedGapEvidenceSamples = this.retainedGapSpeechEvidenceSourceSpans.reduce(
        (total, span) => total + span.endSample - span.startSample,
        0,
      );
      this.retainedGapStartSessionSamples = keptSourceSpans[0]?.startSample ?? null;
      this.retainedGapPeakAboveFloorDb = null;
    },

    clearRetainedGap() {
      this.retainedGapSamples = 0;
      this.retainedGapStartSessionSamples = null;
      this.retainedGapSourceSpans.length = 0;
      this.retainedGapSpeechEvidenceSourceSpans.length = 0;
      this.adaptiveProtectedSourceSpans.length = 0;
      this.adaptiveRetentionSourceSpans.length = 0;
      this.retainedGapEvidenceSamples = 0;
      this.retainedGapPeakAboveFloorDb = null;
    },

    // Mirrors Swift protectAdaptiveDecisionWindow. Bridge frames (retention without a fresh
    // witness) protect their own source range but never promote pending spans. Only a fresh
    // whisper witness or normal Silero lock confirms speech.
    // Retention spans are capped at one noise window. The oldest pins drop first, so a long
    // stationary noise run cannot pin a whole gap.
    appendAdaptiveRetentionSpan(span) {
      const spans = this.adaptiveRetentionSourceSpans;
      appendSourceSpan(spans, span);
      let excess = spans.reduce((total, s) => total + s.endSample - s.startSample, 0)
        - this.maxNoiseSamples;
      while (excess > 0 && spans.length > 0) {
        const oldest = spans[0];
        const size = oldest.endSample - oldest.startSample;
        if (size <= excess) {
          spans.shift();
          excess -= size;
        } else {
          spans[0] = { startSample: oldest.startSample + excess, endSample: oldest.endSample };
          excess = 0;
        }
      }
    },

    protectAdaptiveDecisionWindow(frameStartSample, throughSample) {
      const output = this.adaptiveLatestDetectorOutput;
      if (!output) return;
      if (output.retentionEvidence) {
        // Weak witness holds this frame's audio in every phase. It is not promoted to speech evidence.
        const startSample = Math.max(frameStartSample, this.retainedGapStartSessionSamples ?? frameStartSample);
        if (throughSample > startSample) {
          this.appendAdaptiveRetentionSpan({ startSample, endSample: throughSample });
        }
      }
      if (output.phase === 'normal' || output.freshVote) {
        if (this.adaptiveProtectedSourceSpans.length > 0) {
          this.promoteProtectedAdaptiveSpansToEvidence();
        }
      } else if (output.phase === 'candidate') {
        if (this.adaptiveCandidateStartSample === null) return;
        const windowStart = this.adaptiveCandidateStartSample;
        const startSample = Math.max(windowStart, this.retainedGapStartSessionSamples ?? windowStart);
        if (throughSample <= startSample) return;
        appendSourceSpan(this.adaptiveProtectedSourceSpans, { startSample, endSample: throughSample });
      } else if (output.retentionActive) {
        const startSample = Math.max(frameStartSample, this.retainedGapStartSessionSamples ?? frameStartSample);
        if (throughSample <= startSample) return;
        appendSourceSpan(this.adaptiveProtectedSourceSpans, { startSample, endSample: throughSample });
      }
    },

    // Mirrors Swift promoteProtectedAdaptiveSpansToEvidence: with filtering enabled the confirmed
    // span becomes speech evidence; without filtering it only stops holding the gap.
    promoteProtectedAdaptiveSpansToEvidence() {
      if (this.vadSilenceFilteringEnabled) {
        this.retainedGapSpeechEvidenceSourceSpans = normalizeSourceSpans([
          ...this.retainedGapSpeechEvidenceSourceSpans,
          ...this.adaptiveProtectedSourceSpans,
        ]);
      }
      this.adaptiveProtectedSourceSpans.length = 0;
    },

    // Mirrors Swift resetAdaptiveDetector for the frame-level adaptive state.
    resetAdaptiveFrameState() {
      this.clearAdaptiveRescueHistory();
      this.adaptiveRescueAttempted = false;
      this.adaptiveLatestDetectorOutput = null;
      this.adaptiveCandidateStartSample = null;
      this.adaptiveProtectedSourceSpans.length = 0;
      this.adaptiveRetentionSourceSpans.length = 0;
    },

    retainedGapHasSpeechEvidence() {
      if (this.retainedGapHasLocalSpeechEvidence()) return true;
      return this.accumulatorHasSpeechEvidence;
    },

    retainedGapHasLocalSpeechEvidence() {
      if (this.retainedGapEvidenceSamples > 0) return true;
      if (this.vadSilenceFilteringEnabled
        && this.retainedGapSpeechEvidenceSourceSpans.length > 0) return true;
      if (this.retainedGapPeakAboveFloorDb !== null
        && this.retainedGapPeakAboveFloorDb >= GAP_SPEECH_PEAK_ABOVE_FLOOR_DB) return true;
      return false;
    },

    accumulatorHasPlausibleSpeech() {
      if (this.accumulatorHasSpeechEvidence) return true;
      return this.accumulatorPeakAboveFloorDb !== null
        && this.accumulatorPeakAboveFloorDb >= GAP_SPEECH_PEAK_ABOVE_FLOOR_DB;
    },

    trackAccumulatorSpeechEvidence(output, frameDb) {
      this.accumulatorHasSpeechEvidence ||= output.evidence === 'strong'
        || output.evidence === 'continuing'
        || output.speechShaped;
      if (output.floorDb !== null && output.floorDb !== undefined) {
        const peakAboveFloorDb = frameDb - output.floorDb;
        if (this.accumulatorPeakAboveFloorDb === null
          || peakAboveFloorDb > this.accumulatorPeakAboveFloorDb) {
          this.accumulatorPeakAboveFloorDb = peakAboveFloorDb;
        }
      }
    },

    shedRetainedGap() {
      const sampleCount = this.retainedGapSamples;
      this.retentionShedCount += 1;
      this.shedSampleCount += sampleCount;
      const discardedSpans = this.retainedGapSourceSpans.length > 0
        ? this.retainedGapSourceSpans
        : [{
          startSample: this.retainedGapStartSessionSamples,
          endSample: this.retainedGapStartSessionSamples + sampleCount,
        }];
      const filteringGap = this.vadSilenceFilteringEnabled
        && this.endpointMachineEnabled
        && !this.accumulatorContainsUtteranceSamples;
      for (const span of discardedSpans) {
        appendSourceSpan(
          filteringGap ? this.filteredSourceSpans : this.discardedSourceSpans,
          span,
        );
      }
      this.emitEvent({
        t: 'ev',
        k: 'discard',
        n: sampleCount,
        r: 'noise_guard',
        timestampMs: this.sessionElapsedSamples / 16,
        sourceStartSample: this.retainedGapStartSessionSamples,
        sourceEndSample: this.retainedGapStartSessionSamples + sampleCount,
      });
      this.clearRetainedGap();
      this.headSamples = 0;
      this.headSlices.length = 0;
      this.postHeadPreRollSamples = 0;
      if (this.accumulatorSamples === 0) {
        this.chunkStartSessionSamples = null;
        this.chunkEndSessionSamples = null;
        this.accumulatorPeakAboveFloorDb = null;
        this.accumulatorHasSpeechEvidence = false;
        this.speechSamples = 0;
        this.silenceSamples = 0;
        this.contiguousTrailingSilenceSamples = 0;
        this.contiguousTrailingSilenceMinimumDb = null;
        this.contiguousTrailingSilencePeakAboveFloorDb = null;
      }
    },

    manageRetainedGapOverflow() {
      const filterEligible = this.vadSilenceFilteringEnabled
        && this.endpointMachineEnabled
        && !this.accumulatorContainsUtteranceSamples;
      const retainedGapLimit = filterEligible
        ? Math.max(this.maxNoiseSamples, this.vadSilenceFilteringPreRollSamples)
        : this.maxNoiseSamples;
      if (this.retainedGapSamples <= retainedGapLimit
        || (this.endpoint.state !== 'idle' && this.endpoint.state !== 'onsetPending')) {
        return;
      }
      if (filterEligible && !this.retainedGapHasLocalSpeechEvidence()) {
        // Protected adaptive spans survive the filter, so pending audio is kept.
        this.filterRetainedGapToPreRollAndSpeechEvidence();
        if (this.retainedGapSamples === 0) this.clearRetainedGap();
      } else if (!this.retainedGapHasSpeechEvidence()) {
        // Undecided candidate evidence keeps the gap until its onset decision resolves. Retention
        // pins do not block shedding, so an overflowing idle gap stays bounded.
        if (this.adaptiveProtectedSourceSpans.length === 0) {
          this.shedRetainedGap();
        }
      } else {
        this.moveRetainedGapToAccumulator();
      }
    },

    // Test shares Adaptive's Silero + whisper evidence. Its fallback changes only the evidence source.
    isModelBacked() {
      return this.effectiveVADSource === 'silero'
        || this.effectiveVADSource === 'adaptive'
        || this.effectiveVADSource === 'test';
    },

    // True while the whisper evidence path runs: requested Adaptive or Test, before any model fault.
    isAdaptiveEvidenceSource() {
      return this.effectiveVADSource === 'adaptive' || this.effectiveVADSource === 'test';
    },

    // Shared by Adaptive and Test: both sources use the whisper phase machine.
    adaptiveDecisionPending() {
      return (this.effectiveVADSource === 'adaptive' || this.effectiveVADSource === 'test')
        && (this.adaptivePhase === 'candidate' || this.adaptivePhase === 'whisper');
    },

    // Model fault: the evidence falls back to DSP. Test keeps its requested policy, clock and cursor.
    fallBackAdaptiveToDsp() {
      const testSource = this.effectiveVADSource === 'test';
      this.effectiveVADSource = testSource ? 'test_fallback_dsp' : 'adaptive_fallback_dsp';
      this.whisperDetector.reset();
      this.adaptivePhase = 'idle';
      this.adaptiveStopCandidateAccepted = false;
      this.resetAdaptiveFrameState();
      this.latestSileroDecision = null;
      this.emitEvent({
        t: 'ev',
        k: testSource ? 'test_model_error' : 'adaptive_fallback_dsp',
        r: 'model_fault',
        tm: this.sessionElapsedSamples / 16,
      });
    },

    // Feeds every ~20 ms slice of one callback through the pure whisper detector. The
    // latest smoothed Silero evidence applies to all slices; the strongest slice wins.
    processAdaptiveCallback({
      frameStartSamples,
      frameSamples,
      frameDb,
      highBandRatioDb,
      adaptiveSubframes,
      floorDb,
      shadowEvidence,
      didReanchor,
    }) {
      this.adaptiveRescueAttempted = false;
      const defaultCounts = adaptiveSubframeSampleCounts(frameSamples);
      const slices = Array.isArray(adaptiveSubframes) && adaptiveSubframes.length > 0
        ? adaptiveSubframes
        : defaultCounts.map(sampleCount => ({ sampleCount, frameDb, highBandRatioDb }));
      const sileroEvidence = this.latestSileroDecision?.evidence ?? null;
      // Mirrors Swift previousEndpointState != .idle, so onsetPending counts as active.
      const endpointActive = this.endpoint.state !== 'idle';
      const endpointOnsetPending = this.endpoint.state === 'onsetPending';
      // Alternative onset eligibility mirrors Swift runAdaptiveDetector's caller: cold start only
      // (idle or onsetPending), no reanchor, shadow strong or continuing, and a callback level at
      // least ALTERNATIVE_ONSET_CONTRAST_DB above a finite shadow floor.
      const alternativeOnsetEligible = this.alternativeOnsetEnabled
        && (this.endpoint.state === 'idle' || this.endpoint.state === 'onsetPending')
        && !didReanchor
        && Number.isFinite(frameDb)
        && (shadowEvidence === 'strong' || shadowEvidence === 'continuing')
        && Number.isFinite(floorDb)
        && frameDb >= floorDb + ALTERNATIVE_ONSET_CONTRAST_DB;
      let selected = 'silence';
      let lastOutput = null;
      let sliceStart = frameStartSamples;
      for (let index = 0; index < slices.length; index += 1) {
        const slice = slices[index];
        const sampleCount = Number.isFinite(slice.sampleCount)
          ? slice.sampleCount
          : (defaultCounts[index] ?? 0);
        lastOutput = this.whisperDetector.process({
          sourceOffsetSeconds: sliceStart / 16000,
          durationSeconds: sampleCount / 16000,
          frameDb: slice.frameDb,
          highBandRatioDb: slice.highBandRatioDb,
          sileroEvidence,
          endpointActive,
          floorDb,
          alternativeOnsetEligible,
        });
        sliceStart += sampleCount;
        // Mirrors Swift adaptiveEndpointVote: only Silero (normal lock) and fresh whisper witnesses vote.
        let evidence = lastOutput.phase === 'normal' || lastOutput.freshVote
          ? lastOutput.selectedEvidence
          : 'silence';
        if (evidence === 'continuing' && lastOutput.phase === 'whisper' && endpointOnsetPending) {
          evidence = 'strong';
        }
        if (ADAPTIVE_EVIDENCE_RANK[evidence] > ADAPTIVE_EVIDENCE_RANK[selected]) {
          selected = evidence;
        }
      }
      this.adaptivePhase = lastOutput.phase;
      this.adaptiveStopCandidateAccepted = lastOutput.stopCandidateAccepted;
      this.adaptiveLatestDetectorOutput = lastOutput;
      // Candidate start is state: the latest subframe decides it. Idle releases the protected window
      // without marking speech (Swift runAdaptiveDetector). Retention pins survive idle, so they
      // accumulate across idle frames; clearRetainedGap releases them.
      this.adaptiveCandidateStartSample = lastOutput.candidateStartSeconds === null
        ? null
        : Math.round(lastOutput.candidateStartSeconds * 16000);
      if (lastOutput.phase === 'idle') {
        this.adaptiveProtectedSourceSpans.length = 0;
      }
      // The rescue applies to the callback's selected vote, so qualification and the Test quiet veto still run.
      // Eligibility mirrors Swift withinUtteranceContext: speechActive or endPending, never onsetPending.
      const rescueEligible = this.endpoint.state === 'speechActive' || this.endpoint.state === 'endPending';
      return this.applyAdaptiveRescue({
        detected: selected,
        callbackDb: frameDb,
        startSamples: frameStartSamples,
        endSamples: frameStartSamples + frameSamples,
        shadowEvidence,
        shadowFloorDb: floorDb,
        didReanchor,
        utteranceOpen: endpointActive,
        rescueEligible,
      });
    },

    // Mirrors Swift applyAdaptiveRescue. A silent whisper callback votes 'continuing' (never 'strong') when
    // the open utterance is well above the shadow floor and its callback levels still vary in the window.
    // History is capped, scalar-only, and cleared on idle, discontinuity, reanchor (which also abstains).
    applyAdaptiveRescue({
      detected,
      callbackDb,
      startSamples,
      endSamples,
      shadowEvidence,
      shadowFloorDb,
      didReanchor,
      utteranceOpen,
      rescueEligible,
    }) {
      const history = this.adaptiveRescueLevels;
      if (!utteranceOpen || !this.adaptiveRescueEnabled) {
        history.length = 0;
        return detected;
      }
      const last = history[history.length - 1];
      if ((last !== undefined && last.endSamples !== startSamples)
        || didReanchor
        || !Number.isFinite(callbackDb)) {
        history.length = 0;
      }
      if (Number.isFinite(callbackDb)) {
        if (history.length >= RESCUE_HISTORY_CAPACITY) history.shift();
        history.push({ endSamples, frameDb: callbackDb });
      }
      if (!rescueEligible || didReanchor || !Number.isFinite(callbackDb) || detected !== 'silence') {
        return detected;
      }
      if (shadowEvidence !== 'strong' && shadowEvidence !== 'continuing') return detected;
      if (!Number.isFinite(shadowFloorDb) || callbackDb < shadowFloorDb + RESCUE_MARGIN_DB) return detected;
      const windowStart = endSamples - RESCUE_WINDOW_SAMPLES;
      let lowestDb = Infinity;
      let highestDb = -Infinity;
      for (const level of history) {
        if (level.endSamples > windowStart && level.endSamples <= endSamples) {
          lowestDb = Math.min(lowestDb, level.frameDb);
          highestDb = Math.max(highestDb, level.frameDb);
        }
      }
      if (highestDb - lowestDb < RESCUE_SPREAD_DB) return detected;
      this.adaptiveRescueAttempted = true;
      return 'continuing';
    },

    clearAdaptiveRescueHistory() {
      this.adaptiveRescueLevels.length = 0;
    },

    drive(frameDb, frameDuration = recorderFrameDuration, {
      highBandRatioDb = null,
      sileroProbability = null,
      sileroProbabilities = [],
      // Replay-only: an already-classified recorded decision (see recordedSileroDecision). It is
      // used as the callback's model verdict without smoothing, so it cannot be combined with raw
      // probabilities.
      sileroDecision = null,
      adaptiveSubframes = null,
      // Raw normalized PCM for this frame. Synthetic fixtures without it use constant amplitude at
      // the frame's dB, so each window's mean square equals the frame's linear energy.
      rawSamples = null,
    } = {}) {
      const frameSamples = Math.round(frameDuration * 16000);
      const frameStartSamples = this.sessionElapsedSamples;
      const previousState = this.endpoint.state;
      const previousFrameDb = this.previousProcessedFrameDb;
      const previousGateEvidence = this.gate.snapshot.evidence;
      const probabilities = Array.isArray(sileroProbabilities)
        ? [...sileroProbabilities]
        : [];
      if (sileroProbability !== null && sileroProbability !== undefined) {
        probabilities.push(sileroProbability);
      }
      const hasRecordedDecision = sileroDecision !== null && sileroDecision !== undefined;
      if (hasRecordedDecision) {
        if (probabilities.length > 0) {
          throw new Error('sileroDecision is mutually exclusive with raw Silero probabilities');
        }
        if (!this.isModelBacked()) {
          throw new Error('sileroDecision requires a model-backed VAD source');
        }
        if (!['silence', 'continuing', 'strong'].includes(sileroDecision.evidence)) {
          throw new Error(`sileroDecision has unknown evidence: ${sileroDecision.evidence}`);
        }
      }
      // A non-finite probability is a model fault. Adaptive falls back before this frame
      // is consumed, so the frame reaches the DSP gate exactly once.
      if (this.isAdaptiveEvidenceSource()
        && probabilities.some(probability => !Number.isFinite(probability))) {
        this.fallBackAdaptiveToDsp();
      }
      if (hasRecordedDecision) {
        this.latestSileroDecision = sileroDecision;
      } else if (this.isModelBacked()) {
        this.latestSileroDecision = this.sileroEvidenceProcessor.consumeMany(probabilities);
      }
      // Adaptive and Test run the DSP gate as a shadow first, as Swift does. It owns priming and floor
      // tracking, and its finite floor feeds the whisper detector. Its votes never count as evidence;
      // its floor and strong or continuing vote only gate the alternative onset path.
      let shadowOutput = null;
      if (this.isAdaptiveEvidenceSource()) {
        shadowOutput = this.gate.process(frameDb, frameDuration, {
          highBandRatioDb,
          withinUtteranceContext: previousState === 'speechActive' || previousState === 'endPending',
        });
      }
      let adaptiveEvidence = null;
      if (this.isAdaptiveEvidenceSource()) {
        adaptiveEvidence = this.processAdaptiveCallback({
          frameStartSamples,
          frameSamples,
          frameDb,
          highBandRatioDb,
          adaptiveSubframes,
          floorDb: shadowOutput.floorDb,
          shadowEvidence: shadowOutput.evidence,
          didReanchor: shadowOutput.didReanchor,
        });
      }
      const adjacentStepDb = previousFrameDb === null
        ? null
        : Math.abs(frameDb - previousFrameDb);
      this.previousProcessedFrameDb = frameDb;
      const hasRisingEdgeWitness = previousFrameDb !== null
        && frameDb - previousFrameDb >= this.gate.effectiveFlatSpreadDb;
      this.sessionElapsedSamples += frameSamples;
      if (this.diskRecoveryEnabled) {
        const remainingWritableSamples = this.diskWriteFailureAfterSamples === null
          ? frameSamples
          : Math.max(0, this.diskWriteFailureAfterSamples - this.diskWrittenSampleCount);
        this.diskWrittenSampleCount += Math.min(frameSamples, remainingWritableSamples);
      }
      this.slowOnsetTriggerTime = null;
      const primingWasComplete = this.primingComplete;
      // Silero bypasses the gate entirely.
      this.adaptiveShadowOutput = shadowOutput;
      const output = this.isModelBacked()
        ? makeSileroOutput(this.isAdaptiveEvidenceSource()
          ? { evidence: adaptiveEvidence }
          : this.latestSileroDecision, shadowOutput?.floorDb ?? null)
        : this.gate.process(frameDb, frameDuration, {
          highBandRatioDb,
          withinUtteranceContext: previousState === 'speechActive' || previousState === 'endPending',
        });
      const gateOutput = this.isModelBacked() ? shadowOutput : output;
      const completedPrimingNow = Boolean(gateOutput?.didCompletePriming);
      this.primingComplete ||= completedPrimingNow;
      if (completedPrimingNow) {
        this.emitEvent({
          t: 'ev',
          k: 'priming_complete',
          r: gateOutput.primingEndedAtCap ? 'duration_cap' : 'quiet_floor_seed',
          tm: gateOutput.primingDurationSeconds * 1000,
        });
      }
      if (!primingWasComplete && !this.headLive) {
        this.postHeadPreRollSamples = Math.min(
          this.endpoint.configuration.preRollSamples,
          this.postHeadPreRollSamples + frameSamples,
        );
      }
      if (this.endpointMachineEnabled && this.headLive) {
        this.headSamples = Math.min(
          this.headSamples + frameSamples,
          this.headBufferSamples,
        );
        this.headSlices.push({
          sampleCount: frameSamples,
          frameDb,
          silenceThresholdDb: output.silenceThresholdDb,
        });
        let excessSamples = this.headSlices.reduce((total, slice) => total + slice.sampleCount, 0)
          - this.headSamples;
        while (excessSamples > 0 && this.headSlices.length > 0) {
          if (this.headSlices[0].sampleCount <= excessSamples) {
            excessSamples -= this.headSlices.shift().sampleCount;
          } else {
            this.headSlices[0].sampleCount -= excessSamples;
            excessSamples = 0;
          }
        }
      }
      // Swift drains the gate's reanchor flag whenever a gate output exists: DSP, and the
      // Adaptive shadow gate. Only Silero bypasses the gate.
      const reanchorEvent = this.effectiveVADSource === 'silero'
        ? false
        : this.gate.takePendingReanchorEvent();
      const endpointWasIdle = previousState === 'idle';
      const frameWasInRetainedGap = this.endpointMachineEnabled
        && (previousState === 'idle' || previousState === 'onsetPending');
      // Cool off only fallback promotion; raw strong evidence still reaches the endpoint.
      const suppressPostFinalizeSoftLatch = this.postFinalizeSoftLatchSuppressionSamplesRemaining > 0;
      if (suppressPostFinalizeSoftLatch) {
        this.postFinalizeSoftLatchSuppressionSamplesRemaining = Math.max(
          0,
          this.postFinalizeSoftLatchSuppressionSamplesRemaining - frameSamples,
        );
        this.sustainedContinuingMs = 0;
        this.streakStartFloorDb = null;
        this.streakPeakDb = null;
        this.streakSawDynamics = false;
        this.quietLatchRisingEdgeAtSessionSamples = null;
        this.quietLatchRisingEdgeSeen = false;
        this.sustainedContinuingOnsetLatched = false;
        this.latchAmbiguousGraceElapsedMs = 0;
        this.latchAmbiguousGraceExpired = false;
        this.lastLatchDynamicsWitnessTime = null;
      }
      const slowEvidenceBeforeMs = this.slowOnsetHistory.reduce(
        (total, frame) => total + frame.end - frame.start,
        0,
      ) * 1000;
      const slowThresholdFloorTermDb = output.floorDb === null
        ? null
        : output.floorDb + this.slowOnsetDeltaDb;
      const slowThresholdGuardDb = this.gate.effectiveAbsoluteSpeechFloorDb;
      const slowThresholdDb = output.floorDb === null
        ? null
        : calculateSlowOnsetThreshold(
          output.floorDb,
          this.slowOnsetDeltaDb,
          slowThresholdGuardDb,
        );
      const slowOnsetQualifies = this.slowOnsetEnabled
        && this.endpointMachineEnabled
        && this.primingComplete
        && endpointWasIdle
        && output.floorDb !== null
        && frameDb >= slowThresholdDb;
      if (reanchorEvent) this.reanchorEventCount += 1;

      if (reanchorEvent
        && (previousState === 'speechActive' || previousState === 'endPending')) {
        this.sawReanchorDuringUtterance = true;
      }

      const adaptivePath = output.floorDb !== null;
      const quietWitnessMode = this.quietLatchWitnessEnabled && !output.isLoudRegime;
      if (this.quietLatchWitnessEnabled && !quietWitnessMode) this.resetQuietLatchWindow();
      const frameTime = this.sessionElapsedSamples / 16000;
      if (endpointWasIdle
        && output.floorConverged
        && output.dynamicsSpreadDb !== null
        && output.dynamicsSpreadDb >= this.dynamicsWitnessDb) {
        this.lastLatchDynamicsWitnessTime = frameTime;
      }
      if (suppressPostFinalizeSoftLatch) this.lastLatchDynamicsWitnessTime = null;
      const hasRecentDynamicsWitness = this.lastLatchDynamicsWitnessTime !== null
        && (frameTime - this.lastLatchDynamicsWitnessTime) * 1000 <= 500;
      const ambiguousEvidence = output.evidence === 'ambiguous';
      const legacyAmbiguousStreak = this.loudLatchAmbiguousEnabled && ambiguousEvidence;
      const ambiguousGraceStreak = ambiguousEvidence
        && this.latchAmbiguousGraceMs > 0
        && output.floorConverged
        && hasRecentDynamicsWitness
        && !this.latchAmbiguousGraceExpired
        && this.latchAmbiguousGraceElapsedMs + frameDuration * 1000
          <= this.latchAmbiguousGraceMs;
      const ambiguousGraceFrame = ambiguousGraceStreak && !legacyAmbiguousStreak;
      const eligibleStreak = !suppressPostFinalizeSoftLatch
        && (output.evidence === 'continuing'
          || legacyAmbiguousStreak
          || ambiguousGraceStreak);
      if (suppressPostFinalizeSoftLatch
        || !endpointWasIdle
        || !adaptivePath
        || output.evidence === 'silence') {
        this.quietLatchRisingEdgeAtSessionSamples = null;
        this.quietLatchRisingEdgeSeen = false;
      } else if (hasRisingEdgeWitness) {
        this.quietLatchRisingEdgeAtSessionSamples = this.sessionElapsedSamples;
      }
      const quietWitnessEvidenceEligible = output.evidence === 'continuing'
        || (this.quietLatchAmbiguousEnabled && ambiguousEvidence);
      const quietLatchStreakEligible = quietWitnessMode
        ? quietWitnessEvidenceEligible
        : eligibleStreak;
      if (quietLatchStreakEligible && endpointWasIdle) {
        const startsQuietLatchStreak = quietWitnessMode
          ? this.quietLatchCandidateStartTime === null
          : this.sustainedContinuingMs === 0;
        const hadImmediateRisingEdge = this.quietLatchRisingEdgeAtSessionSamples === frameStartSamples;
        if (startsQuietLatchStreak) {
          this.quietLatchRisingEdgeSeen = hasRisingEdgeWitness || hadImmediateRisingEdge;
          this.quietLatchRisingEdgeAtSessionSamples = null;
        } else if (hasRisingEdgeWitness) {
          this.quietLatchRisingEdgeSeen = true;
          this.quietLatchRisingEdgeAtSessionSamples = null;
        }
      } else if (!quietWitnessMode && !this.sustainedContinuingOnsetLatched) {
        this.quietLatchRisingEdgeSeen = false;
      }
      if (output.evidence === 'continuing') {
        this.latchAmbiguousGraceElapsedMs = 0;
        this.latchAmbiguousGraceExpired = false;
      } else if (ambiguousEvidence && this.latchAmbiguousGraceMs > 0
        && !legacyAmbiguousStreak) {
        if (ambiguousGraceFrame) {
          this.latchAmbiguousGraceElapsedMs += frameDuration * 1000;
        } else if (this.sustainedContinuingMs > 0 || this.streakStartFloorDb !== null) {
          this.latchAmbiguousGraceElapsedMs = 0;
          this.latchAmbiguousGraceExpired = true;
        } else {
          this.latchAmbiguousGraceElapsedMs = 0;
        }
      } else if (!ambiguousEvidence) {
        this.latchAmbiguousGraceElapsedMs = 0;
        this.latchAmbiguousGraceExpired = false;
      }
      if (suppressPostFinalizeSoftLatch) {
        this.latchAmbiguousGraceElapsedMs = 0;
        this.latchAmbiguousGraceExpired = false;
      }
      if (quietWitnessMode) {
        if (suppressPostFinalizeSoftLatch) this.resetQuietLatchWindow();
        else this.updateQuietWitnessStreak(output, frameDb, frameDuration, endpointWasIdle);
      } else if (adaptivePath && eligibleStreak && endpointWasIdle) {
        if (this.sustainedContinuingMs === 0) {
          this.streakStartFloorDb = this.gate.snapshot.floorDb;
          this.streakPeakDb = frameDb;
          this.latchWitnessRejectionCounted = false;
        } else {
          this.streakPeakDb = Math.max(this.streakPeakDb ?? frameDb, frameDb);
        }
        this.sustainedContinuingMs += frameDuration * 1000;
        if ((output.dynamicsSpreadDb ?? 0) >= this.loudLatchWitnessDb) {
          this.streakSawDynamics = true;
        }
      } else if (!this.sustainedContinuingOnsetLatched) {
        this.sustainedContinuingMs = 0;
        this.streakStartFloorDb = null;
        this.streakPeakDb = null;
        this.streakSawDynamics = false;
      }

      const quietRegimeEvidence = output.floorDb !== null
        && output.floorDb < VAD_LOUD_FLOOR_REGIME_DB
        && ((output.dynamicsSpreadDb ?? 0) >= this.gate.effectiveFlatSpreadDb
          || frameDb >= output.continuationThresholdDb + 3);
      const quietRegimeFloorStable = output.floorDb !== null
        && this.streakStartFloorDb !== null
        && output.floorDb <= this.streakStartFloorDb;
      const quietLatchQualified = quietWitnessMode
        && this.quietLatchRisingEdgeSeen
        && this.quietLatchStreakQualified(
          output,
          quietRegimeEvidence,
          quietRegimeFloorStable,
        );
      const loudLatchQualified = output.isLoudRegime
        && this.sustainedContinuingMs >= this.loudLatchMs
        && this.streakSawDynamics;
      const latchAcceptsAmbiguous = legacyAmbiguousStreak || ambiguousGraceStreak;
      const latchEligibleEvidence = !suppressPostFinalizeSoftLatch
        && (output.evidence === 'continuing'
          || (ambiguousEvidence && latchAcceptsAmbiguous));
      if (adaptivePath
        && output.floorConverged
        && latchEligibleEvidence
        && endpointWasIdle
        && (quietLatchQualified || loudLatchQualified)) {
        this.sustainedContinuingOnsetLatched = true;
      }
      if (output.isLoudRegime
        && this.sustainedContinuingMs >= this.loudLatchMs
        && !this.streakSawDynamics
        && !this.latchWitnessRejectionCounted) {
        this.latchMissingDynamicsWitnessCount += 1;
        this.latchWitnessRejectionCounted = true;
      }
      const endpointInOnsetLimb = endpointWasIdle || previousState === 'onsetPending';
      if (this.sustainedContinuingOnsetLatched
        && (!adaptivePath
          || !endpointInOnsetLimb
          || (ambiguousEvidence && !latchAcceptsAmbiguous)
          || output.evidence === 'silence')) {
        this.sustainedContinuingOnsetLatched = false;
        this.sustainedContinuingMs = 0;
        this.streakStartFloorDb = null;
        this.streakPeakDb = null;
        this.streakSawDynamics = false;
        this.quietLatchRisingEdgeAtSessionSamples = null;
        this.quietLatchRisingEdgeSeen = false;
      }
      const latchedContinuingOnset = this.sustainedContinuingOnsetLatched
        && latchEligibleEvidence
        && endpointInOnsetLimb;
      let endpointEvidence = adaptivePath
        && latchedContinuingOnset
        ? 'strong'
        : output.evidence;
      const slowOnsetTriggered = !this.isModelBacked()
        && this.updateSlowOnsetEvidence(frameDb, output.floorDb, frameDuration);
      const slowEvidenceAfterMs = this.slowOnsetHistory.reduce(
        (total, frame) => total + frame.end - frame.start,
        0,
      ) * 1000;
      const slowOnsetAccumulatorBeforeMs = this.accumulatorSamples / 16;
      const flatTerminatorStateEligible = previousState === 'speechActive'
        || (this.flatTerminatorActive && previousState === 'endPending');
      const flat = this.loudFlatTerminateEnabled
        && output.isLoudRegime
        && flatTerminatorStateEligible
        && output.dynamicsSpreadDb !== null
          && output.shortSpreadDb !== null
          && output.dynamicsSpreadDb < this.loudFlatSpreadDb
          && output.shortSpreadDb < this.loudFlatSpreadDb;
      if (flat) {
        if (!this.flatTerminatorActive) {
          this.flatFrameStreakStartTime ??= (this.sessionElapsedSamples - frameSamples) / 16000;
          this.flatFrameStreakMs += frameDuration * 1000;
          if (this.flatFrameStreakMs >= this.loudFlatTerminateSeconds * 1000) {
            this.flatTerminatorActive = true;
            if (endpointEvidence !== 'silence') {
              this.terminatorActivationCount += 1;
              this.emitEvent({
                t: 'ev',
                k: 'flat_terminate',
                n: Math.round(this.flatFrameStreakMs * 16),
                r: 'flat_spread',
                startTime: this.flatFrameStreakStartTime,
                time: this.sessionElapsedSamples / 16000,
              });
            }
          }
        }
        if (this.flatTerminatorActive
          && (previousState !== 'endPending' || output.evidence !== 'strong')) {
          endpointEvidence = 'silence';
        }
      } else {
        this.flatFrameStreakMs = 0;
        this.flatFrameStreakStartTime = null;
        this.flatTerminatorActive = false;
      }
      // Keep gate/floor evidence level-based; shape only controls the endpoint silence clock.
      if (output.speechShaped && endpointEvidence === 'silence') {
        endpointEvidence = 'continuing';
      }
      if (!this.isModelBacked()) {
        endpointEvidence = classifyEndPendingEvidence({
          endpointState: previousState,
          evidence: endpointEvidence,
          previousEvidence: previousGateEvidence,
          speechShaped: output.speechShaped,
          shortSpreadDb: output.shortSpreadDb,
          dynamicsSpreadDb: output.dynamicsSpreadDb,
          adjacentStepDb,
          flatSpreadDb: this.gate.effectiveFlatSpreadDb,
          accumulatedSilenceSamples: this.endpoint.accumulatedSilenceSamples,
          endpointSilenceSamples: this.endpoint.configuration.endpointSilenceSamples,
          ambiguousRescueSamples: this.endpoint.configuration.ambiguousRescueSamples,
          rescueAwareWindowsEnabled:
            this.endpoint.configuration.resumeToEndpointSilenceRatio !== undefined
            || this.endpoint.configuration.ambiguousRescueToEndpointSilenceRatio !== undefined,
          frameDuration,
        });
      }
      // Mirrors Swift: qualification runs whenever a gate output exists. That is DSP, and Adaptive/Test
      // through their shadow DSP gate. Silero-only has no gate output, so it is skipped with state null.
      let qualificationState = gateOutput === null
        ? null
        : this.utteranceRelativeResetEnabled ? 'establishing' : 'disabled';
      if (this.endpointMachineEnabled && gateOutput !== null) {
        const qualification = this.qualifyEndpointEvidence(
          endpointEvidence,
          output.evidence,
          frameDb,
          frameSamples,
          frameDuration,
          previousState,
        );
        endpointEvidence = qualification.evidence;
        qualificationState = qualification.state;
      }
      if (this.continuousTestPolicy) {
        // Test only: window speech uses evidence before promotion and the quiet override, as Swift captures it.
        const preOverrideSpeech = endpointEvidence === 'strong' || endpointEvidence === 'continuing';
        // Test only: the quiet reference ingests this frame's PCM before the decision, so the frame is
        // part of the reference it is judged against.
        const pcm = rawSamples ?? new Float64Array(frameSamples).fill(10 ** (frameDb / 20));
        this.ingestPauseWindows(pcm, frameSamples, preOverrideSpeech);
        // Test only: shadow promotion runs before the quiet override and endpoint consumption. It replaces
        // model silence with the shadow vote only while the model is live, and only at onset (endpoint idle or
        // onsetPending before this frame). Raw votes are never rewritten.
        this.frameShadowPromotion = null;
        if (this.testAcousticCutsEnabled && this.isModelBacked()) {
          const onsetEligible = previousState === 'idle' || previousState === 'onsetPending';
          const promotedVote = this.updateShadowPromotion(
            frameDb,
            frameSamples,
            shadowOutput,
            onsetEligible,
            endpointEvidence === 'silence',
            preOverrideSpeech,
          );
          if (promotedVote !== null) endpointEvidence = promotedVote;
        }
        // Reliable quiet overrides non-strong evidence to silence. Strong speech always survives.
        this.continuousQuietFrame = this.pauseQuietThresholdDb !== null
          && frameDb <= this.pauseQuietThresholdDb
          && endpointEvidence !== 'strong';
        if (this.continuousQuietFrame) endpointEvidence = 'silence';
      }
      // Test counts speech and the trailing silence run from post-override evidence. Adaptive and the
      // other sources keep HEAD's output.isSpeech.
      const frameIsSpeech = this.continuousTestPolicy
        ? endpointEvidence === 'strong' || endpointEvidence === 'continuing'
        : output.isSpeech;
      if (frameIsSpeech) this.speechSamples += frameSamples;
      if (this.continuousTestPolicy) {
        if (frameIsSpeech) {
          this.continuousSpeechSinceCut += frameSamples;
          this.continuousSilenceRunSamples = 0;
        } else {
          // Every non-speech frame extends the run since the last speech frame, ambiguous ones included.
          this.continuousSilenceRunSamples += frameSamples;
        }
      }
      if (this.endpointMachineEnabled) {
        // Retention frames keep their vote (endpointEvidence is unchanged) but are excluded from
        // the trailing-silence run, so trim and stop cannot cut them.
        const isTrailingSilence = endpointEvidence === 'silence'
          && this.adaptiveLatestDetectorOutput?.retentionEvidence !== true;
        this.contiguousTrailingSilenceSamples = isTrailingSilence
          ? this.contiguousTrailingSilenceSamples + frameSamples
          : 0;
        this.contiguousTrailingSilenceMinimumDb = isTrailingSilence
          ? Math.min(this.contiguousTrailingSilenceMinimumDb ?? frameDb, frameDb)
          : null;
        if (isTrailingSilence) {
          if (output.floorDb !== null && output.floorDb !== undefined) {
            const peakAboveFloorDb = frameDb - output.floorDb;
            if (this.contiguousTrailingSilencePeakAboveFloorDb === null
              || peakAboveFloorDb > this.contiguousTrailingSilencePeakAboveFloorDb) {
              this.contiguousTrailingSilencePeakAboveFloorDb = peakAboveFloorDb;
            }
          }
        } else {
          this.contiguousTrailingSilencePeakAboveFloorDb = null;
        }
      } else {
        // Retention frames are pinned: they reset the trailing-silence run, so trim cannot cut them.
        const isTrailingSilence = !output.isSpeech
          && this.adaptiveLatestDetectorOutput?.retentionEvidence !== true;
        this.contiguousTrailingSilenceSamples = isTrailingSilence
          ? this.contiguousTrailingSilenceSamples + frameSamples
          : 0;
        this.contiguousTrailingSilenceMinimumDb = isTrailingSilence
          ? Math.min(this.contiguousTrailingSilenceMinimumDb ?? frameDb, frameDb)
          : null;
        if (isTrailingSilence) {
          if (output.floorDb !== null && output.floorDb !== undefined) {
            const peakAboveFloorDb = frameDb - output.floorDb;
            if (this.contiguousTrailingSilencePeakAboveFloorDb === null
              || peakAboveFloorDb > this.contiguousTrailingSilencePeakAboveFloorDb) {
              this.contiguousTrailingSilencePeakAboveFloorDb = peakAboveFloorDb;
            }
          }
        } else {
          this.contiguousTrailingSilencePeakAboveFloorDb = null;
        }
      }

      let decision = { type: 'none' };
      let discarded = false;
      let decisionSilenceSamples = this.silenceSamples;
      let decisionAmbiguousCreditSamples = 0;
      if (this.endpointMachineEnabled) {
        const silenceBeforeDecision = this.endpoint.accumulatedSilenceSamples;
        if (slowOnsetTriggered) {
          const remainingOnsetSamples = Math.max(
            0,
            this.endpoint.configuration.onsetSamples - this.endpoint.onsetEvidenceSamples,
          );
          decision = this.endpoint.process('strong', remainingOnsetSamples);
          this.emitEvent({
            t: 'ev',
            k: 'slow_onset',
            n: Math.round(this.slowOnsetEvidenceMs * 16),
            r: 'cumulative_level',
            time: this.slowOnsetTriggerTime,
          });
        } else {
          decision = this.endpoint.process(endpointEvidence, frameSamples);
        }
        if (this.flatTerminatorActive && this.endpoint.state === 'idle') {
          this.flatFrameStreakMs = 0;
          this.flatFrameStreakStartTime = null;
          this.flatTerminatorActive = false;
        }
        if (decision.type === 'finalizeUtterance') {
          decisionSilenceSamples = this.endpoint.lastDecisionSilenceSamples
            ?? silenceBeforeDecision + (endpointEvidence === 'silence' ? frameSamples : 0);
          decisionAmbiguousCreditSamples = this.endpoint.lastDecisionAmbiguousCreditSamples ?? 0;
        } else {
          decisionSilenceSamples = this.endpoint.accumulatedSilenceSamples;
        }
        if (frameWasInRetainedGap && !this.continuousCoverageEnabled) {
          this.appendRetainedGap(
            frameSamples,
            frameStartSamples,
            this.isModelBacked()
              ? output.evidence
              : output.isSpeech || output.speechShaped ? 'continuing' : output.evidence,
            frameDb,
            output.floorDb,
          );
          if (this.isAdaptiveEvidenceSource()) {
            // Swift protects the candidate window right after appending the gap frame.
            this.protectAdaptiveDecisionWindow(frameStartSamples, frameStartSamples + frameSamples);
          }
          this.manageRetainedGapOverflow();
        }
        // Prevent the adaptive floor from chasing evidence held for a slow onset.
        // Swift updates floor tracking whenever a gate output exists (DSP and Adaptive).
        if (this.effectiveVADSource !== 'silero') {
          this.gate.updateFloorTracking(
            frameDb,
            frameDuration,
            previousState === 'idle'
              && this.endpoint.state === 'idle'
              && this.slowOnsetHistory.length === 0,
            previousState === 'endPending' || this.endpoint.state === 'endPending',
            this.quietRiseCapAppliesToAmbiguous,
            this.quietRiseCapWitnessDb,
          );
        }

        const synthesizedStartNow = !this.continuousCoverageEnabled
          && completedPrimingNow
          && this.accumulatorSamples === 0
          && (this.endpoint.state !== 'idle' || decision.type === 'finalizeUtterance');
        if (synthesizedStartNow) {
          this.seedChunkFromPreRoll(frameSamples, output,
            latchedContinuingOnset && !output.isLoudRegime);
        }
        if (!this.continuousCoverageEnabled && decision.type === 'startUtterance' && this.primingComplete) {
          this.utteranceQuietestStrongDb = null;
          if (slowOnsetTriggered) {
            this.speechSamples += Math.round(this.slowOnsetEvidenceMs * 16);
          }
          const softOnset = this.quietLatchWitnessEnabled
            && latchedContinuingOnset
            && !output.isLoudRegime;
          const seededFromGap = this.seedChunkFromPreRoll(frameSamples, output, softOnset);
          this.accumulatorContainsUtteranceSamples = true;
          if (!this.headLive && !seededFromGap) {
            this.accumulatorSamples += frameSamples;
            this.appendAccumulatorSourceSpan(frameStartSamples, this.sessionElapsedSamples);
            this.chunkEndSessionSamples = this.sessionElapsedSamples;
          }
          this.trackAccumulatorSpeechEvidence(output, frameDb);
          this.sustainedContinuingMs = 0;
          this.streakStartFloorDb = null;
          this.streakPeakDb = null;
          this.streakSawDynamics = false;
          this.sustainedContinuingOnsetLatched = false;
          this.latchAmbiguousGraceElapsedMs = 0;
          this.latchAmbiguousGraceExpired = false;
          this.lastLatchDynamicsWitnessTime = null;
          this.resetQuietLatchWindow();
          this.silenceSamples = 0;
        } else if (!this.continuousCoverageEnabled && this.primingComplete && (decision.type === 'continueUtterance'
          || decision.type === 'finalizeUtterance')) {
          if (!synthesizedStartNow) {
            this.accumulatorSamples += frameSamples;
            this.appendAccumulatorSourceSpan(frameStartSamples, this.sessionElapsedSamples);
            this.chunkEndSessionSamples = this.sessionElapsedSamples;
          }
          this.accumulatorContainsUtteranceSamples = true;
          this.trackAccumulatorSpeechEvidence(output, frameDb);
        }
        if (adaptivePath && output.evidence === 'strong' && this.endpoint.state !== 'idle') {
          this.utteranceQuietestStrongDb = Math.min(
            this.utteranceQuietestStrongDb ?? frameDb,
            frameDb,
          );
        }
      } else if (this.continuousCoverageEnabled) {
        // Continuous coverage keeps floor tracking on the endpoint-off path; PCM goes to the cursor.
        if (this.effectiveVADSource !== 'silero') {
          this.gate.updateFloorTracking(
            frameDb,
            frameDuration,
            !this.continuousUtteranceOpen,
            false,
            this.quietRiseCapAppliesToAmbiguous,
            this.quietRiseCapWitnessDb,
          );
        }
      } else {
        if (this.effectiveVADSource !== 'silero') {
          this.gate.updateFloorTracking(
            frameDb,
            frameDuration,
            this.accumulatorSamples === 0,
            false,
            this.quietRiseCapAppliesToAmbiguous,
            this.quietRiseCapWitnessDb,
          );
        }
        if (this.accumulatorSamples === 0) {
          this.chunkStartSessionSamples = this.sessionElapsedSamples - frameSamples;
        }
        this.accumulatorSamples += frameSamples;
        this.appendAccumulatorSourceSpan(frameStartSamples, this.sessionElapsedSamples);
        this.chunkEndSessionSamples = this.sessionElapsedSamples;
        this.trackAccumulatorSpeechEvidence(output, frameDb);
        if (output.isSpeech) {
          this.silenceSamples = 0;
        } else {
          this.silenceSamples += frameSamples;
        }
        decisionSilenceSamples = this.silenceSamples;
        if (this.silenceSamples >= this.silenceThresholdSamples
          && this.accumulatorSamples >= this.minChunkSamples
          && this.speechSamples >= this.minSpeechSamples) {
          decision = { type: 'finalizeUtterance', kind: 'pause' };
        } else if (this.speechSamples < MINIMUM_VOICE_EVIDENCE_SAMPLES
          && this.accumulatorSamples > this.maxNoiseSamples
          && !this.accumulatorHasPlausibleSpeech()) {
          discarded = true;
          this.emitEvent({
            t: 'ev',
            k: 'discard',
            n: this.accumulatorSamples,
            r: 'noise_guard',
            timestampMs: this.sessionElapsedSamples / 16,
            sourceStartSample: this.chunkStartSessionSamples,
            sourceEndSample: this.chunkEndSessionSamples,
          });
          for (const span of this.accumulatorSourceSpans) {
            appendSourceSpan(this.discardedSourceSpans, span);
          }
          this.accumulatorSamples = 0;
          this.accumulatorSourceSpans.length = 0;
          this.accumulatorPeakAboveFloorDb = null;
          this.accumulatorHasSpeechEvidence = false;
          this.accumulatorContainsUtteranceSamples = false;
          this.chunkStartSessionSamples = null;
          this.chunkEndSessionSamples = null;
          this.speechSamples = 0;
          this.silenceSamples = 0;
        }
      }

      if (this.continuousCoverageEnabled) {
        this.continuousAdvance({
          decision,
          previousState,
          frameStartSamples,
          frameSamples,
          output,
          speech: frameIsSpeech,
        });
      }
      const frameRecord = this.recordFrame(
        output,
        previousState,
        this.endpointMachineEnabled ? decision : { type: 'none' },
        Math.round(decisionSilenceSamples),
        frameDb,
        frameDuration,
        qualificationState,
        this.contiguousTrailingSilenceSamples,
      );
      if (decision.type === 'finalizeUtterance'
        || (previousState === 'onsetPending' && this.endpoint.state === 'idle')) {
        this.resetUtteranceLevelReference();
      }
      if (decision.type === 'startUtterance') {
        this.finishIdleGapRun();
      } else if (!this.isModelBacked()
        && this.endpointMachineEnabled
        && previousState === 'idle'
        && this.endpoint.state === 'idle') {
        this.trackIdleGapFrame(frameDb, frameSamples, output);
      }
      const slowOnsetDiagnostic = {
        enabled: this.slowOnsetEnabled,
        endpointMachineEnabled: this.endpointMachineEnabled,
        floorDb: output.floorDb,
        floorThresholdDb: slowThresholdFloorTermDb,
        guardThresholdDb: slowThresholdGuardDb,
        thresholdDb: slowThresholdDb,
        qualifies: slowOnsetQualifies,
        evidenceBeforeMs: slowEvidenceBeforeMs,
        evidenceAfterMs: slowEvidenceAfterMs,
        windowOccupancyMs: slowEvidenceAfterMs,
        triggered: slowOnsetTriggered,
        triggerTime: this.slowOnsetTriggerTime,
        endpointStateBefore: previousState,
        endpointStateAfter: this.endpoint.state,
        decision: decision.type,
        accumulatorBeforeMs: slowOnsetAccumulatorBeforeMs,
        accumulatorAfterMs: this.accumulatorSamples / 16,
        reason: !this.slowOnsetEnabled
          ? 'tier_disabled'
          : !this.endpointMachineEnabled
            ? 'endpoint_machine_disabled'
            : !this.primingComplete
              ? 'priming_incomplete'
            : output.floorDb === null
              ? 'floor_unavailable'
              : !endpointWasIdle
                ? 'endpoint_not_idle'
                : slowOnsetTriggered
                  ? decision.type === 'startUtterance' ? 'trigger_accepted' : 'endpoint_ignored_trigger'
                  : !slowOnsetQualifies && slowEvidenceAfterMs < slowEvidenceBeforeMs
                    ? 'window_evicted_evidence'
                    : slowOnsetQualifies ? 'evidence_accumulating' : 'below_threshold',
      };
      if (!this.isModelBacked()
        && typeof onSlowOnsetDiagnostic === 'function') {
        onSlowOnsetDiagnostic({
          frame: frameRecord,
          time: this.sessionElapsedSamples / 16000,
          db: frameDb,
          dt: frameDuration,
          diagnostic: slowOnsetDiagnostic,
        });
      }

      if (decision.type === 'startUtterance' && this.primingComplete) {
        this.emitEvent({
          t: 'ev',
          k: 'start_utterance',
          n: this.accumulatorSamples,
          ...(slowOnsetTriggered ? { time: this.slowOnsetTriggerTime } : {}),
          ...(this.quietLatchWitnessEnabled
            && latchedContinuingOnset
            && !output.isLoudRegime ? { softOnset: true } : {}),
        });
      }

      if (decision.type === 'finalizeUtterance' && !this.continuousCoverageEnabled) {
        if (decision.kind === 'endpoint') {
          this.postFinalizeSoftLatchSuppressionSamplesRemaining = POST_FINALIZE_SOFT_LATCH_SUPPRESSION_SAMPLES;
        }
        if (!this.primingComplete && this.accumulatorSamples === 0) {
          this.emitEvent({ t: 'ev', k: 'discard', r: 'priming_window' });
          this.noteUtteranceEndedValues.push(this.utteranceQuietestStrongDb);
          if (!this.isModelBacked()) {
            this.gate.noteUtteranceEnded(
              this.utteranceQuietestStrongDb,
              this.contiguousTrailingSilenceMinimumDb,
            );
          }
          this.utteranceQuietestStrongDb = null;
          this.speechSamples = 0;
          return { output, decision, frameRecord: null, discarded: true };
        }
        const rawTotalSamples = this.accumulatorSamples;
        this.lastUntrimmedEmitSampleCount = rawTotalSamples;
        const trailingSilenceSamples = Math.min(this.contiguousTrailingSilenceSamples, rawTotalSamples);
        const trimsPostRoll = decision.type === 'finalizeUtterance' && decision.kind !== 'stop';
        const totalSamples = trimsPostRoll
          ? rawTotalSamples - Math.max(0, trailingSilenceSamples - this.postRollSamples)
          : rawTotalSamples;
        const trimmedTailSamples = rawTotalSamples - totalSamples;
        this.emittedTotalMs = totalSamples / 16;
        const speechMs = this.speechSamples / 16;
        if (this.accumulatorSamples < this.minChunkSamples
          || this.speechSamples < this.minSpeechSamples) {
          // Swift keeps a below-minimum endpoint accumulator for later continuation or stop flush.
          this.emitEvent({
            t: 'ev',
            k: 'outcome',
            n: this.accumulatorSamples,
            r: 'below_minimums_held',
            sm: speechMs,
            tm: this.accumulatorSamples / 16,
            es: previousState,
          });
          this.sawReanchorDuringUtterance = false;
        } else {
          const reason = decision.kind;
          const chunkId = this.nextChunkId;
          const emissionStartSamples = this.chunkStartSessionSamples
            ?? (this.sessionElapsedSamples - rawTotalSamples);
          const sourceEndSamples = (this.chunkEndSessionSamples ?? this.sessionElapsedSamples)
            - trimmedTailSamples;
          this.nextChunkId += 1;
          const { remainingSpans: emissionSourceSpans, trailingSpans } = removeTrailingSourceSamples(
            this.accumulatorSourceSpans,
            trimmedTailSamples,
          );
          this.noteUtteranceEndedValues.push(this.utteranceQuietestStrongDb);
          if (!this.isModelBacked()) {
            this.gate.noteUtteranceEnded(
              this.utteranceQuietestStrongDb,
              this.contiguousTrailingSilenceMinimumDb,
            );
          }
          this.recordEmission({
            t: 'ev',
            k: 'emit',
            id: chunkId,
            n: totalSamples,
            r: reason,
            sm: speechMs,
            tm: this.emittedTotalMs,
            s0: emissionStartSamples / 16,
            s1: (emissionStartSamples + totalSamples) / 16,
            sourceStartSample: emissionStartSamples,
            sourceEndSample: sourceEndSamples,
            es: previousState,
            weightedSilenceCreditMs: decisionAmbiguousCreditSamples / 16,
            physicalTrailingSilenceMs: this.contiguousTrailingSilenceSamples / 16,
          }, emissionSourceSpans);
          // Swift keeps the adaptive pins across emit (clearAccumulator does not touch them), so
          // carry them past the clear. The trimmed tail's protected audio then survives into the
          // next gap through filterRetainedGapToPreRollAndSpeechEvidence.
          const carriedProtectedSpans = this.adaptiveProtectedSourceSpans.map(span => ({ ...span }));
          const carriedRetentionSpans = this.adaptiveRetentionSourceSpans.map(span => ({ ...span }));
          this.clearRetainedGap();
          this.adaptiveProtectedSourceSpans.push(...carriedProtectedSpans);
          this.adaptiveRetentionSourceSpans.push(...carriedRetentionSpans);
          // Clear the emitted chunk before overflow can promote its trimmed tail.
          this.accumulatorSamples = 0;
          this.accumulatorSourceSpans.length = 0;
          this.accumulatorPeakAboveFloorDb = null;
          this.accumulatorHasSpeechEvidence = false;
          this.accumulatorContainsUtteranceSamples = false;
          this.chunkStartSessionSamples = null;
          this.chunkEndSessionSamples = null;
          this.speechSamples = 0;
          this.silenceSamples = 0;
          if (trimmedTailSamples > 0) {
            // Keep the post-roll-trimmed silence contiguous with the next chunk.
            this.retainedGapSamples = trimmedTailSamples;
            this.retainedGapSourceSpans = trailingSpans;
            this.retainedGapStartSessionSamples = trailingSpans[0]?.startSample ?? sourceEndSamples;
            this.retainedGapPeakAboveFloorDb = this.contiguousTrailingSilencePeakAboveFloorDb;
            this.retainedGapSpeechEvidenceSourceSpans = this.vadSilenceFilteringEnabled
              && this.retainedGapPeakAboveFloorDb !== null
              && this.retainedGapPeakAboveFloorDb >= GAP_SPEECH_PEAK_ABOVE_FLOOR_DB
              ? trailingSpans
              : [];
            this.manageRetainedGapOverflow();
          }
          this.headLive = false;
          this.headSamples = 0;
          this.postHeadPreRollSamples = 0;
          this.utteranceQuietestStrongDb = null;
          this.sawReanchorDuringUtterance = false;
          this.sustainedContinuingMs = 0;
          this.streakStartFloorDb = null;
           this.streakPeakDb = null;
           this.streakSawDynamics = false;
          this.sustainedContinuingOnsetLatched = false;
          this.resetQuietLatchWindow();
        }
      }

      if (primingWasComplete && !this.headLive && decision.type !== 'startUtterance') {
        if (decision.type === 'finalizeUtterance' || discarded) {
          this.postHeadPreRollSamples = 0;
        } else if (previousState === 'idle' || previousState === 'onsetPending') {
          const capacity = Math.max(
            this.endpoint.configuration.preRollSamples,
            Math.round(this.loudPreRollMs * 16),
            Math.round(this.softOnsetPreRollMs * 16),
          );
          this.postHeadPreRollSamples = Math.min(
            capacity,
            this.postHeadPreRollSamples + frameSamples,
          );
        } else {
          this.postHeadPreRollSamples = 0;
        }
      }

      this.spilledSampleCount = Math.max(0, this.accumulatorSamples - this.spillThresholdSamples);
      this.spillOccurred ||= this.spilledSampleCount > 0;

      return {
        output,
        decision,
        endpointEvidence,
        reanchorEvent,
        discarded,
        latchedContinuingOnset,
        frameRecord,
        slowOnsetDiagnostic,
      };
    },

    resetQuietLatchWindow() {
      this.quietLatchHistory.length = 0;
      this.quietLatchCandidateStartTime = null;
      this.quietLatchStartFloorDb = null;
      this.quietLatchCoverageMs = 0;
      this.quietLatchRisingEdgeAtSessionSamples = null;
      this.quietLatchRisingEdgeSeen = false;
    },

    trackIdleGapFrame(frameDb, frameSamples, output) {
      if (typeof onEvent !== 'function') return;
      if (this.idleGapRunSamples === 0) {
        this.idleGapStartSessionSamples = this.sessionElapsedSamples - frameSamples;
      }
      this.idleGapRunSamples += frameSamples;
      this.idleGapEndSessionSamples = this.sessionElapsedSamples;
      if (output.floorDb === null) return;
      if (frameDb >= output.floorDb + IDLE_GAP_TELEMETRY_EVIDENCE_ABOVE_FLOOR_DB) {
        this.idleGapEvidenceAboveFloor5Samples += frameSamples;
      }
      if (this.idleGapPeakLevelDb !== null && frameDb <= this.idleGapPeakLevelDb) return;
      this.idleGapPeakLevelDb = frameDb;
      this.idleGapFloorDbAtPeak = output.floorDb;
      this.idleGapStrongThresholdDbAtPeak = output.thresholdDb;
      this.idleGapContinuationThresholdDbAtPeak = output.continuationThresholdDb;
    },

    finishIdleGapRun() {
      const durationMs = this.idleGapRunSamples / 16;
      const peakAboveFloorDb = this.idleGapPeakLevelDb === null
        || this.idleGapFloorDbAtPeak === null
        ? null
        : this.idleGapPeakLevelDb - this.idleGapFloorDbAtPeak;
      if (typeof onEvent === 'function'
        && durationMs >= IDLE_GAP_TELEMETRY_MIN_SECONDS * 1000
        && peakAboveFloorDb >= IDLE_GAP_TELEMETRY_PEAK_ABOVE_FLOOR_DB) {
        this.emitEvent({
          t: 'ev',
          k: 'discard',
          r: 'idle_gap',
          timestampMs: this.sessionElapsedSamples / 16,
          sourceStartSample: this.idleGapStartSessionSamples,
          sourceEndSample: this.idleGapEndSessionSamples,
          durationMs,
          peakLevelDbFS: this.idleGapPeakLevelDb,
          floorDbFSAtPeak: this.idleGapFloorDbAtPeak,
          strongThresholdDbFSAtPeak: this.idleGapStrongThresholdDbAtPeak,
          continuationThresholdDbFSAtPeak: this.idleGapContinuationThresholdDbAtPeak,
          evidenceAboveFloor5Ms: this.idleGapEvidenceAboveFloor5Samples / 16,
        });
      }
      this.idleGapRunSamples = 0;
      this.idleGapStartSessionSamples = null;
      this.idleGapEndSessionSamples = null;
      this.idleGapPeakLevelDb = null;
      this.idleGapFloorDbAtPeak = null;
      this.idleGapStrongThresholdDbAtPeak = null;
      this.idleGapContinuationThresholdDbAtPeak = null;
      this.idleGapEvidenceAboveFloor5Samples = 0;
    },

    updateSlowOnsetEvidence(frameDb, floorDb, frameDuration) {
      if (!this.slowOnsetEnabled
        || !this.endpointMachineEnabled
        || !this.primingComplete
        || floorDb === null
        || this.endpoint.state !== 'idle') {
        this.slowOnsetHistory.length = 0;
        return false;
      }

      const end = this.sessionElapsedSamples / 16000;
      const start = end - frameDuration;
      const requiredDb = calculateSlowOnsetThreshold(
        floorDb,
        this.slowOnsetDeltaDb,
        this.gate.effectiveAbsoluteSpeechFloorDb,
      );
      if (frameDb >= requiredDb) this.slowOnsetHistory.push({ start, end });

      const cutoff = end - this.slowOnsetWindowSeconds;
      while (this.slowOnsetHistory.length > 0
        && this.slowOnsetHistory[0].end <= cutoff) {
        this.slowOnsetHistory.shift();
      }
      if (this.slowOnsetHistory.length > 0
        && this.slowOnsetHistory[0].start < cutoff) {
        this.slowOnsetHistory[0].start = cutoff;
      }

      const evidenceSeconds = this.slowOnsetHistory.reduce(
        (total, frame) => total + frame.end - frame.start,
        0,
      );
      if (evidenceSeconds * 1000 + 1e-6 < this.slowOnsetEvidenceMs) return false;
      const evidenceOvershootSeconds = Math.max(
        0,
        evidenceSeconds - this.slowOnsetEvidenceMs / 1000,
      );
      this.slowOnsetTriggerTime = end - evidenceOvershootSeconds;
      this.slowOnsetHistory.length = 0;
      return true;
    },

    updateQuietWitnessStreak(output, frameDb, frameDuration, endpointWasIdle) {
      const eligible = output.evidence === 'continuing'
        || (this.quietLatchAmbiguousEnabled && output.evidence === 'ambiguous');
      if (!endpointWasIdle || output.floorDb === null) {
        if (!this.sustainedContinuingOnsetLatched) this.resetQuietLatchWindow();
        return;
      }

      const end = this.sessionElapsedSamples / 16000;
      const start = end - frameDuration;
      if (this.quietLatchCandidateStartTime === null && eligible) {
        this.quietLatchCandidateStartTime = start;
        this.quietLatchStartFloorDb = output.floorDb;
      }
      if (this.quietLatchCandidateStartTime === null) {
        this.sustainedContinuingMs = 0;
        this.streakStartFloorDb = null;
        this.streakPeakDb = null;
        this.streakSawDynamics = false;
        return;
      }

      this.quietLatchHistory.push({
        start,
        end,
        eligible,
        frameDb,
        floorDb: output.floorDb,
        dynamicsSpreadDb: output.dynamicsSpreadDb,
      });
      const windowSeconds = Math.max(0, this.quietLatchMs) / 1000;
      const cutoff = end - windowSeconds;
      while (this.quietLatchHistory.length > 0
        && this.quietLatchHistory[0].end <= cutoff) {
        this.quietLatchHistory.shift();
      }
      if (this.quietLatchHistory.length > 0
        && this.quietLatchHistory[0].start < cutoff) {
        this.quietLatchHistory[0].start = cutoff;
      }

      const eligibleFrames = this.quietLatchHistory.filter(frame => frame.eligible);
      if (eligibleFrames.length === 0) {
        this.resetQuietLatchWindow();
        this.sustainedContinuingMs = 0;
        this.streakStartFloorDb = null;
        this.streakPeakDb = null;
        this.streakSawDynamics = false;
        return;
      }
      if (output.floorDb - this.quietLatchStartFloorDb > 2) {
        this.resetQuietLatchWindow();
        this.sustainedContinuingMs = 0;
        this.streakStartFloorDb = null;
        this.streakPeakDb = null;
        this.streakSawDynamics = false;
        if (eligible) this.updateQuietWitnessStreak(output, frameDb, frameDuration, endpointWasIdle);
        return;
      }

      this.quietLatchCoverageMs = eligibleFrames.reduce(
        (total, frame) => total + (frame.end - frame.start) * 1000,
        0,
      );
      this.sustainedContinuingMs = Math.min(
        Math.max(0, this.quietLatchMs),
        (end - this.quietLatchCandidateStartTime) * 1000,
      );
      this.streakStartFloorDb = this.quietLatchStartFloorDb;
      this.streakPeakDb = Math.max(...eligibleFrames.map(frame => frame.frameDb));
      this.streakSawDynamics = eligibleFrames.some(frame => (
        (frame.dynamicsSpreadDb ?? 0) >= this.quietLatchWitnessDb
      ));
    },

    quietLatchStreakQualified(output, legacyEvidence, floorStable) {
      const windowMs = Math.max(0, this.quietLatchMs);
      const dutyCycle = Math.min(1, Math.max(0, this.quietLatchDutyCycle));
      const eligible = output.evidence === 'continuing'
        || (this.quietLatchAmbiguousEnabled && output.evidence === 'ambiguous');
      return eligible
        && output.floorConverged
        && !output.isLoudRegime
        && floorStable
        && this.sustainedContinuingMs >= windowMs
        && this.quietLatchCoverageMs >= dutyCycle * windowMs
        && (legacyEvidence || this.streakSawDynamics);
    },

    headTrimSamples() {
      const protectedSamples = 500 * 16;
      const maximumTrimSamples = Math.max(0, this.headSamples - protectedSamples);
      let trimmedSamples = 0;
      for (const slice of this.headSlices) {
        if (trimmedSamples + slice.sampleCount > maximumTrimSamples
          || slice.silenceThresholdDb === null
          || slice.silenceThresholdDb === undefined
          || slice.frameDb >= slice.silenceThresholdDb) break;
        trimmedSamples += slice.sampleCount;
      }
      return trimmedSamples;
    },

    // An accepted adaptive stop candidate trims silence from the detector's last support, not from
    // the DSP counter. Both clocks are session samples here. The min keeps this from trimming more
    // than the counter alone would, and the legacy path keeps the counter unchanged.
    stopTrailingSilenceSamples() {
      const lastSupportSeconds = this.adaptiveLatestDetectorOutput?.lastSupportSeconds;
      if (!this.adaptiveStopCandidateAccepted || !Number.isFinite(lastSupportSeconds)) {
        return this.contiguousTrailingSilenceSamples;
      }
      const lastSupportSample = Math.round(lastSupportSeconds * 16000);
      return Math.min(
        this.contiguousTrailingSilenceSamples,
        Math.max(0, this.sessionElapsedSamples - lastSupportSample),
      );
    },

    flush() {
      if (this.continuousCoverageEnabled) {
        this.continuousFlush();
        return { type: 'none' };
      }
      this.previousProcessedFrameDb = null;
      this.quietLatchRisingEdgeAtSessionSamples = null;
      this.quietLatchRisingEdgeSeen = false;
      const stopSnapshot = {
        // An unfinished adaptive candidate counts only under the shorter resume criterion.
        hasPendingSpeechEvidence: this.speechSamples > 0 || this.retainedGapHasSpeechEvidence()
          || this.adaptiveStopCandidateAccepted,
        contiguousTrailingSilenceSamples: this.stopTrailingSilenceSamples(),
        lastEmittedEndSample: this.sourcePositionWatermark,
        sessionEndSample: this.sessionElapsedSamples,
      };
      this.lastStopTailDecision = {
        action: stopSnapshot.hasPendingSpeechEvidence
          ? this.trimTrailingSilenceOnStopEnabled ? 'trim' : 'passthrough'
          : this.trimTrailingSilenceOnStopEnabled
            || (this.vadSilenceFilteringEnabled && this.endpointMachineEnabled)
            ? 'suppress'
            : 'passthrough',
        trimmedSamples: 0,
        suppressedSamples: 0,
      };
      this.moveRetainedGapToAccumulator({ applySilenceFiltering: false });
      this.finishIdleGapRun();
      const stopWeightedSilenceCreditMs = this.endpoint.accumulatedAmbiguousCreditSamples / 16;
      const stopPhysicalTrailingSilenceMs = this.contiguousTrailingSilenceSamples / 16;
      const sampleCount = this.accumulatorSamples;
      const speechMs = this.speechSamples / 16;
      const decisionTimeEndpointState = this.endpoint.state;
      const startMs = (this.chunkStartSessionSamples
        ?? (this.sessionElapsedSamples - sampleCount)) / 16;
      const endMs = startMs + sampleCount / 16;
      const sourceStartSample = this.chunkStartSessionSamples
        ?? (this.sessionElapsedSamples - sampleCount);
      const sourceEndSample = this.chunkEndSessionSamples ?? this.sessionElapsedSamples;
      const reason = sampleCount === 0
        ? (this.primingComplete ? 'empty' : 'priming_window')
        : sampleCount < STOP_FLUSH_MINIMUM_SAMPLES ? 'tail_floor' : 'flush';
      if (this.endpointMachineEnabled) this.endpoint.forceFinalize('stop');
      this.resetUtteranceLevelReference();
      this.emitEvent({
        t: 'ev',
        k: 'stop_flush',
        n: sampleCount,
        r: reason,
        sm: speechMs,
        tm: sampleCount / 16,
        ...(sampleCount > 0 ? { s0: startMs } : {}),
        s1: endMs,
        timestampMs: this.sessionElapsedSamples / 16,
        ...(sampleCount > 0 ? { sourceStartSample, sourceEndSample } : {}),
        es: decisionTimeEndpointState,
      });
      if (!this.primingComplete && sampleCount === 0) {
        if (this.diskRecoveryEnabled) this.emitDiskRemainder(stopSnapshot);
        return { type: 'none' };
      }
      if (sampleCount === 0) {
        if (this.diskRecoveryEnabled) this.emitDiskRemainder(stopSnapshot);
        return { type: 'none' };
      }
      // Sub-250 ms cannot contain an intelligible word, so the tail floor
      // prevents hallucinated tokens.
      if (sampleCount < STOP_FLUSH_MINIMUM_SAMPLES) {
        if (this.diskRecoveryEnabled) {
          this.clearDiskFlushAccumulator();
          this.emitDiskRemainder(stopSnapshot);
          return { type: 'none' };
        }
        this.tailFloorSampleCount += sampleCount;
        this.emitEvent({
          t: 'ev',
          k: 'discard',
          n: sampleCount,
          r: 'tail_floor',
          timestampMs: this.sessionElapsedSamples / 16,
          sourceStartSample,
          sourceEndSample,
        });
        for (const span of this.accumulatorSourceSpans) {
          appendSourceSpan(this.discardedSourceSpans, span);
        }
        this.accumulatorSamples = 0;
        this.accumulatorSourceSpans.length = 0;
        this.accumulatorPeakAboveFloorDb = null;
        this.accumulatorHasSpeechEvidence = false;
        this.accumulatorContainsUtteranceSamples = false;
        this.chunkStartSessionSamples = null;
        this.chunkEndSessionSamples = null;
        this.speechSamples = 0;
        this.silenceSamples = 0;
        this.contiguousTrailingSilenceSamples = 0;
        this.contiguousTrailingSilenceMinimumDb = null;
        return { type: 'none' };
      }
      this.emittedTotalMs = sampleCount / 16;
      if (this.speechSamples > 0) {
        this.noteUtteranceEndedValues.push(this.utteranceQuietestStrongDb);
        if (!this.isModelBacked()) {
          this.gate.noteUtteranceEnded(
            this.utteranceQuietestStrongDb,
            this.contiguousTrailingSilenceMinimumDb,
          );
        }
      }
      if (this.diskRecoveryEnabled) {
        this.clearDiskFlushAccumulator();
        this.emitDiskRemainder(stopSnapshot);
        return { type: 'none' };
      }
      if ((this.trimTrailingSilenceOnStopEnabled
        || (this.vadSilenceFilteringEnabled && this.endpointMachineEnabled))
        && !stopSnapshot.hasPendingSpeechEvidence) {
        this.lastStopTailDecision = {
          action: 'suppress',
          trimmedSamples: 0,
          suppressedSamples: sampleCount,
        };
        this.clearDiskFlushAccumulator();
        return { type: 'none' };
      }

      const trailingSamples = Math.min(
        stopSnapshot.contiguousTrailingSilenceSamples,
        sampleCount,
      );
      const trimmedTailSamples = this.trimTrailingSilenceOnStopEnabled
        && stopSnapshot.hasPendingSpeechEvidence
        ? Math.max(0, trailingSamples - this.postRollSamples)
        : 0;
      const emissionSamples = sampleCount - trimmedTailSamples;
      const emissionSourceEndSample = sourceEndSample - trimmedTailSamples;
      const { remainingSpans, trailingSpans } = removeTrailingSourceSamples(
        this.accumulatorSourceSpans,
        trimmedTailSamples,
      );
      this.emittedTotalMs = emissionSamples / 16;
      if (this.trimTrailingSilenceOnStopEnabled && stopSnapshot.hasPendingSpeechEvidence) {
        this.lastStopTailDecision = {
          action: 'trim',
          trimmedSamples: trimmedTailSamples,
          suppressedSamples: 0,
        };
      }
      const chunkId = this.nextChunkId;
      this.nextChunkId += 1;
      this.recordEmission({
        t: 'ev',
        k: 'emit',
        id: chunkId,
        n: emissionSamples,
        r: 'flush',
        sm: speechMs,
        tm: emissionSamples / 16,
        s0: startMs,
        s1: trimmedTailSamples > 0
          ? (sourceStartSample + emissionSamples) / 16
          : endMs,
        sourceStartSample,
        sourceEndSample: emissionSourceEndSample,
        es: decisionTimeEndpointState,
        weightedSilenceCreditMs: stopWeightedSilenceCreditMs,
        physicalTrailingSilenceMs: stopPhysicalTrailingSilenceMs,
      }, remainingSpans);
      this.headLive = false;
      this.headSamples = 0;
      this.clearRetainedGap();
      this.accumulatorSamples = 0;
      this.accumulatorSourceSpans.length = 0;
      this.accumulatorPeakAboveFloorDb = null;
      this.accumulatorHasSpeechEvidence = false;
      this.accumulatorContainsUtteranceSamples = false;
      this.chunkStartSessionSamples = null;
      this.chunkEndSessionSamples = null;
      this.speechSamples = 0;
      this.silenceSamples = 0;
      this.utteranceQuietestStrongDb = null;
      this.sustainedContinuingMs = 0;
      this.streakStartFloorDb = null;
      this.streakPeakDb = null;
      this.sustainedContinuingOnsetLatched = false;
      this.streakSawDynamics = false;
      this.quietLatchRisingEdgeAtSessionSamples = null;
      this.quietLatchRisingEdgeSeen = false;
      if (trimmedTailSamples > 0) {
        this.retainedGapSamples = trimmedTailSamples;
        this.retainedGapSourceSpans = trailingSpans;
        this.retainedGapStartSessionSamples = trailingSpans[0]?.startSample
          ?? emissionSourceEndSample;
        this.retainedGapPeakAboveFloorDb = this.contiguousTrailingSilencePeakAboveFloorDb;
        this.retainedGapSpeechEvidenceSourceSpans = this.vadSilenceFilteringEnabled
          && this.retainedGapPeakAboveFloorDb !== null
          && this.retainedGapPeakAboveFloorDb >= GAP_SPEECH_PEAK_ABOVE_FLOOR_DB
          ? trailingSpans
          : [];
        this.manageRetainedGapOverflow();
      }
      return { type: 'finalizeUtterance', kind: 'stop' };
    },

    end({ flush = false } = {}) {
      if (flush) this.flush();
      this.resetUtteranceLevelReference();
      this.emitEvent({ t: 'ev', k: 'session_end' });
    },
  };
  harness.sessionConfig = makeSessionConfig(harness);
  harness.emitEvent({ t: 'ev', k: 'session_start', c: harness.sessionConfig });
  return harness;
}
