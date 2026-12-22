// Pure-logic JS mirror of VADMode, VADGateConfig, VADGateOutput, and
// VADThresholdGate in shared/VADGate.swift, plus AudioMath in
// shared/AudioMath.swift. Kept in sync per AGENTS.md → Test policy.

const VAD_CONTINUATION_DELTA_DB = 6.0;
export const VAD_STATIC_CONTINUATION_OFFSET_DB = 4.0;
export const VAD_STATIC_SILENCE_OFFSET_DB = 6.0;
export const VAD_ELEVATED_RISE_DB_PER_SECOND = 12.0;
export const VAD_SPEECH_CEILING_MARGIN_DB = 8.0;
const VAD_SPEECH_CEILING_QUALIFICATION_MARGIN_DB = 2.0;
const VAD_COLD_START_SPEECH_SHAPE_MARGIN_DB = 2.0;
// Keep the end-floor correction bounded until the residual post-finalize bump decays.
const VAD_UTTERANCE_END_FLOOR_RESEED_MAX_DROP_DB = 4.0;
const VAD_UTTERANCE_END_FLOOR_RISE_HOLD_S = 1.2;
export const VAD_ADAPTIVE_MIN_REFINEMENT_DURATION_S = 1.0;
export const VAD_ADAPTIVE_COLD_START_GRACE_S = 0.4;
export const VAD_ADAPTIVE_PRIMING_MAX_S = 0.45;
export const VAD_ADAPTIVE_PRIMING_QUIET_S = 0.10;
export const VAD_ADAPTIVE_COLD_START_DISPERSION_WINDOW_S = 0.4;
const VAD_SPEECH_SHAPE_WINDOW_S = 0.1;
export const VAD_ADAPTIVE_ROLLING_WINDOW_DURATION_S = 3.0;
export const VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY = 256;
export const VAD_FLOOR_MIN_DB = -80;
export const VAD_FLOOR_MAX_DB = -20;
export const VAD_ADAPTIVE_ROLLING_PERCENTILE = 0.1;
export const VAD_ADAPTIVE_FLOOR_MOVEMENT_EPSILON_DB = 1e-6;
export const VAD_ABSOLUTE_SPEECH_FLOOR_DB = -50;
export const VAD_LOUD_FLOOR_REGIME_DB = -35;
export const VAD_ADAPTIVE_RISE_MULTIPLIER_MIN = 0.5;
export const VAD_ADAPTIVE_RISE_MULTIPLIER_MAX = 4.0;
export const VAD_ADAPTIVE_STRONG_DELTA_DB_MIN = 3.0;
export const VAD_ADAPTIVE_STRONG_DELTA_DB_MAX = 24.0;
export const VAD_ADAPTIVE_CONTINUATION_DELTA_DB_MIN = 2.0;
export const VAD_ADAPTIVE_SILENCE_DELTA_DB_MIN = 1.0;
export const VAD_ADAPTIVE_SILENCE_DELTA_DB_MAX = 5.0;
export const VAD_ADAPTIVE_STALE_FLOOR_SECONDS_MIN = 0.5;
export const VAD_ADAPTIVE_STALE_FLOOR_SECONDS_MAX = 10.0;
export const VAD_ADAPTIVE_FALL_TAU_SECONDS_MIN = 0.2;
export const VAD_ADAPTIVE_FALL_TAU_SECONDS_MAX = 2.0;
export const VAD_ADAPTIVE_DYNAMICS_SPREAD_DB_MIN = 6.0;
export const VAD_ADAPTIVE_DYNAMICS_SPREAD_DB_MAX = 24.0;
export const VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB = 6.0;
export const VAD_ADAPTIVE_FLAT_SPREAD_DB_MIN = 3.0;
export const VAD_ADAPTIVE_FLAT_SPREAD_DB_MAX = 8.0;
export const VAD_ADAPTIVE_IMPLAUSIBLE_SPEECH_S = 8.0;
export const VAD_WHISPER_HPF_CUTOFF_HZ = 1800.0;
export const VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT = -8.0;
export const VAD_WHISPER_MODULATION_SPREAD_DB = 2.5;
export const VAD_WHISPER_CONTEXT_MS = 150;
const TIME_BOUNDARY_EPSILON_S = 1e-9;

function clamp(value, lower, upper) {
  return Math.min(Math.max(value, lower), upper);
}

// Gradual spread is speech-shaped; abrupt spread remains eligible as a gust.
export function isSpeechShaped({
  dynamicsSpreadDb,
  shortSpreadDb,
  flatSpreadDb,
  adjacentStepDb = 0,
  allowWindBoundaryStep = false,
}) {
  // Quiet frames keep the strict wind boundary; other evidence accepts exactly 6 dB.
  const stepIsWithinSpeechBoundary = allowWindBoundaryStep
    ? adjacentStepDb <= VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB
    : adjacentStepDb < VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB;
  return Number.isFinite(dynamicsSpreadDb)
    && Number.isFinite(shortSpreadDb)
    && Number.isFinite(adjacentStepDb)
    && stepIsWithinSpeechBoundary
    && (dynamicsSpreadDb >= VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB
      || shortSpreadDb >= flatSpreadDb);
}

export function dbFromRms(rms) {
  const result = 20 * Math.log10(Math.max(rms, 1e-10));
  return Math.max(result, -100);
}

export function rmsFromDb(db) {
  return 10 ** (db / 20);
}

export function highBandRatioDb(highBandRms, totalRms) {
  if (!Number.isFinite(totalRms) || totalRms <= 1e-10) return -100;
  return dbFromRms(highBandRms / totalRms);
}

export class VADHighBandRatioAnalyzer {
  constructor({ cutoffHz = VAD_WHISPER_HPF_CUTOFF_HZ, sampleRate = 16000 } = {}) {
    const cutoff = Math.max(0, cutoffHz);
    const rc = cutoff > 0 ? 1 / (2 * Math.PI * cutoff) : Number.MAX_VALUE;
    const dt = 1 / sampleRate;
    this.alpha = rc / (rc + dt);
    this.previousInput = null;
    this.previousOutput = 0;
  }

  process(samples, totalRms) {
    let sumSquares = 0;
    for (const sample of samples) {
      let filtered;
      if (this.previousInput === null) {
        this.previousInput = sample;
        filtered = 0;
      } else {
        filtered = this.alpha * (this.previousOutput + sample - this.previousInput);
        this.previousInput = sample;
        this.previousOutput = filtered;
      }
      sumSquares += filtered * filtered;
    }
    const highBandRms = samples.length === 0 ? 0 : Math.sqrt(sumSquares / samples.length);
    return highBandRatioDb(highBandRms, totalRms);
  }

  reset() {
    this.previousInput = null;
    this.previousOutput = 0;
  }
}

export function makeVadGateConfig(partial = {}) {
  return {
    mode: 'static',
    staticRms: 0.025,
    adaptiveDeltaDb: 7.0,
    adaptiveContinuationDeltaDb: 4.0,
    adaptiveAbsoluteSpeechFloorDb: VAD_ABSOLUTE_SPEECH_FLOOR_DB,
    adaptiveRiseSpeedMultiplier: 1.0,
    adaptiveSilenceDeltaDb: 3.0,
    ceilingMarginDb: VAD_SPEECH_CEILING_MARGIN_DB,
    adaptiveStaleFloorSeconds: 1.5,
    adaptiveFallTauSeconds: 0.5,
    adaptiveDynamicsEnabled: true,
    adaptiveDynamicsSpreadDb: 9.0,
    adaptiveFlatSpreadDb: 5.0,
    loudRegimeEnabled: true,
    loudRegimeEnterDb: -35,
    loudRegimeExitDb: -38,
    loudRegimeEnterMs: 300,
    loudRegimeExitMs: 1000,
    loudStrongDeltaDb: 7,
    loudContinuationDeltaDb: 3,
    loudSilenceDeltaDb: 2,
    loudDynamicsSpreadDb: 9,
    loudRiseDbPerSec: 12,
    primingMaximumSeconds: VAD_ADAPTIVE_PRIMING_MAX_S,
    primingQuietSeedSeconds: VAD_ADAPTIVE_PRIMING_QUIET_S,
    quietContinuationRiseCapDbPerSec: 12,
    whisperHighBandRatioDb: VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT,
    whisperModulationSpreadDb: VAD_WHISPER_MODULATION_SPREAD_DB,
    whisperContextMs: VAD_WHISPER_CONTEXT_MS,
    ...(partial ?? {}),
  };
}

// Adaptive whisper evidence. Mirrors VADWhisperDetector in shared/VADGate.swift.
// Keeps scalar supported frames only (no PCM). The high-band ratio is not a per-frame
// gate: a frame needs only the floor below. The window must show spectral shape that
// varies: a high-band frame at or above the threshold, a high-band spread of at least
// VAD_WHISPER_SPECTRAL_SPREAD_DB, and a level spread of at least VAD_WHISPER_LEVEL_SPREAD_DB.
// High band on every modulated frame is not required.
export const VAD_WHISPER_LEVEL_MIN_DB = -85;
export const VAD_WHISPER_LEVEL_MAX_DB = -40;
export const VAD_WHISPER_HIGH_BAND_FLOOR_BELOW_THRESHOLD_DB = 10.0;
export const VAD_WHISPER_SPECTRAL_SPREAD_DB = 6.0;
export const VAD_WHISPER_LEVEL_SPREAD_DB = 8.0;
export const VAD_WHISPER_WINDOW_S = 0.32;
export const VAD_WHISPER_ONSET_SUPPORT_S = 0.16;
export const VAD_WHISPER_RESUME_SUPPORT_S = 0.10;
export const VAD_WHISPER_MIN_LEG_S = 0.04;
export const VAD_WHISPER_MIN_LEGS = 2;
export const VAD_WHISPER_ONSET_CONFIRM_S = 0.20;
export const VAD_WHISPER_PREFERENCE_EXPIRY_S = 5.0;
// Alternative onset (default-off per callback). Mirrors Swift VADWhisperDetector: a contiguous
// supported run of this length confirms in the same callback with a relaxed high-band spread.
export const VAD_WHISPER_ALTERNATIVE_ONSET_SUPPORT_S = 0.16;
export const VAD_WHISPER_ALTERNATIVE_SPECTRAL_SPREAD_DB = 4.0;
// With a supplied floor, the ceiling gate is replaced by a joint witness: elevated samples
// sit at least PEAK_CONTRAST_DB above the floor. LOW_EVIDENCE_HANDOFF_S is the uninterrupted
// low-Silero time a locked normal run needs before it may hand off to whisper.
export const VAD_WHISPER_PEAK_CONTRAST_DB = 8.0;
export const VAD_WHISPER_LOW_EVIDENCE_HANDOFF_S = 0.20;
// Weak retention witness for normal lock: changing spectral shape with the envelope above the
// floor. It needs neither crest lobes nor a confirmed onset, and it never casts a vote.
export const VAD_WHISPER_RETENTION_SUPPORT_S = 0.08;
export const VAD_WHISPER_RETENTION_FLOOR_MARGIN_DB = 4.0;
export const VAD_WHISPER_MAX_ENTRIES = 512;
const WHISPER_TIME_EPSILON_S = 1e-9;

// Counts completed legs (swings of at least spreadDb after a run of at least
// VAD_WHISPER_MIN_LEG_S). Returns the count and the start of the newest counted reversal.
function whisperModulationLegs(entries, spreadDb) {
  let legs = 0;
  let lastLegSeconds = null;
  let hasPivot = false;
  let pivotDb = 0;
  let pivotStart = 0;
  let runDb = 0;
  let runStart = 0;
  let direction = 0;
  for (const entry of entries) {
    if (!hasPivot) {
      hasPivot = true;
      pivotDb = entry.db;
      pivotStart = entry.startSeconds;
      runDb = entry.db;
      runStart = entry.startSeconds;
      continue;
    }
    if (direction === 0) {
      if (entry.db - pivotDb >= spreadDb) direction = 1;
      else if (pivotDb - entry.db >= spreadDb) direction = -1;
      if (direction !== 0) {
        runDb = entry.db;
        runStart = entry.startSeconds;
      }
      continue;
    }
    if (direction * (entry.db - runDb) > 0) {
      runDb = entry.db;
      runStart = entry.startSeconds;
      continue;
    }
    if (direction * (runDb - entry.db) >= spreadDb) {
      if (runStart - pivotStart >= VAD_WHISPER_MIN_LEG_S - WHISPER_TIME_EPSILON_S) {
        legs += 1;
        lastLegSeconds = entry.startSeconds;
      }
      pivotDb = runDb;
      pivotStart = runStart;
      direction = -direction;
      runDb = entry.db;
      runStart = entry.startSeconds;
    }
  }
  return { legs, lastLegSeconds };
}

export class VADWhisperDetector {
  constructor({
    whisperHighBandRatioDb = VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT,
    whisperModulationSpreadDb = VAD_WHISPER_MODULATION_SPREAD_DB,
    whisperContextSeconds = VAD_WHISPER_CONTEXT_MS / 1000,
  } = {}) {
    this.highBandRatioThresholdDb = whisperHighBandRatioDb;
    this.modulationSpreadDb = whisperModulationSpreadDb;
    this.bridgeSeconds = whisperContextSeconds;
    this.resetState();
  }

  reset() {
    this.resetState();
  }

  resetState() {
    this.entries = [];
    this.lastEndSeconds = null;
    this.lastSupportSeconds = null;
    this.latestEvidence = 'silence';
    this.candidate = null;
    this.normalLocked = false;
    this.whisperActive = false;
    this.preferenceActive = false;
    this.lastWitnessSeconds = null;
    this.windowFloorDb = null;
    this.lowEvidenceSinceSeconds = null;
  }

  process({
    sourceOffsetSeconds,
    durationSeconds,
    frameDb,
    highBandRatioDb,
    sileroEvidence = null,
    endpointActive = false,
    floorDb = null,
    alternativeOnsetEligible = false,
  }) {
    if (!Number.isFinite(sourceOffsetSeconds) || !Number.isFinite(durationSeconds) || durationSeconds <= 0) {
      this.resetState();
      return this.output('silence', false, null);
    }
    const start = sourceOffsetSeconds;
    const end = start + durationSeconds;
    if (this.lastEndSeconds !== null && Math.abs(start - this.lastEndSeconds) > WHISPER_TIME_EPSILON_S) {
      this.resetState();
    }
    this.lastEndSeconds = end;
    if (sileroEvidence !== null) this.latestEvidence = sileroEvidence;

    // A finite floor replaces the fixed ceiling with the relative joint witness. A missing
    // or nonfinite floor keeps the conservative fixed ceiling. Switching between the two
    // modes drops the window, so the gates never mix.
    const relativeFloor = Number.isFinite(floorDb) ? floorDb : null;
    if ((this.windowFloorDb === null) !== (relativeFloor === null)) {
      this.entries = [];
      this.candidate = null;
      this.whisperActive = false;
    }
    this.windowFloorDb = relativeFloor;

    const highBandFloorDb = this.highBandRatioThresholdDb - VAD_WHISPER_HIGH_BAND_FLOOR_BELOW_THRESHOLD_DB;
    const levelAccepted = Number.isFinite(frameDb) && frameDb >= VAD_WHISPER_LEVEL_MIN_DB
      && (relativeFloor !== null || frameDb <= VAD_WHISPER_LEVEL_MAX_DB);
    const supported = levelAccepted && Number.isFinite(highBandRatioDb)
      && highBandRatioDb >= highBandFloorDb;
    if (supported) {
      this.entries.push({ startSeconds: start, endSeconds: end, db: frameDb, hbrDb: highBandRatioDb });
      this.lastSupportSeconds = end;
    }
    this.pruneEntries(end);

    // Strong Silero locks normal speech and clears competing whisper state at once.
    if (this.latestEvidence === 'strong') {
      this.normalLocked = true;
      this.preferenceActive = false;
      this.enterNormalLocked();
      return this.output(this.latestEvidence, supported, null);
    }
    // Idle endpoints release the lock, which covers failed normal onsets.
    if (this.normalLocked && !endpointActive) {
      this.normalLocked = false;
    }
    if (this.normalLocked) {
      // Low Silero while locked: only time and structure since confidence fell count.
      // A handoff needs that low run to last LOW_EVIDENCE_HANDOFF_S and a fresh confirmed
      // witness. Transient dips, missing updates and bridge-only frames cannot unlock.
      const since = this.lowEvidenceSinceSeconds ?? start;
      this.lowEvidenceSinceSeconds = since;
      const handoffWitness = this.isWitness(supported, end, VAD_WHISPER_ONSET_SUPPORT_S);
      if (handoffWitness && end - since >= VAD_WHISPER_LOW_EVIDENCE_HANDOFF_S - WHISPER_TIME_EPSILON_S) {
        this.normalLocked = false;
        this.lowEvidenceSinceSeconds = null;
        this.candidate = null;
        this.whisperActive = true;
        this.preferenceActive = true;
        this.lastWitnessSeconds = end;
        const contiguousStart = this.contiguousStart();
        const onset = Math.max(since, contiguousStart ?? since);
        return this.output('strong', supported, onset, true);
      }
      return this.output(this.latestEvidence, supported, null);
    }
    this.lowEvidenceSinceSeconds = null;

    if (!this.whisperActive && this.preferenceActive && this.lastWitnessSeconds !== null
      && end - this.lastWitnessSeconds > VAD_WHISPER_PREFERENCE_EXPIRY_S) {
      this.preferenceActive = false;
    }

    const required = this.preferenceActive ? VAD_WHISPER_RESUME_SUPPORT_S : VAD_WHISPER_ONSET_SUPPORT_S;
    let witness = this.isWitness(supported, end, required);
    let selected = 'silence';
    let confirmedOnset = null;
    let alternativeConfirmed = false;

    if (this.whisperActive) {
      if (witness) this.lastWitnessSeconds = end;
      if (this.lastWitnessSeconds !== null && end - this.lastWitnessSeconds <= this.bridgeSeconds + WHISPER_TIME_EPSILON_S) {
        selected = 'continuing';
      } else {
        this.whisperActive = false;
      }
    } else {
      // A candidate carried from an earlier callback blocks the alternative path.
      const hadCandidateBefore = this.candidate !== null;
      if (this.candidate !== null) {
        const gapEnd = witness ? start : end;
        if (gapEnd - this.candidate.lastSupportSeconds > this.bridgeSeconds + WHISPER_TIME_EPSILON_S) {
          // Failed onset: drop stale history, keep only this frame, grant no credit.
          this.candidate = null;
          this.entries = supported ? [{ startSeconds: start, endSeconds: end, db: frameDb, hbrDb: highBandRatioDb }] : [];
          witness = false;
        }
      }
      if (witness) {
        if (this.candidate !== null) {
          this.candidate.lastSupportSeconds = end;
        } else {
          const contiguousStart = this.contiguousStart();
          if (contiguousStart !== null) {
            this.candidate = { startSeconds: contiguousStart, lastSupportSeconds: end };
          }
        }
        this.lastWitnessSeconds = end;
      }
      if (this.candidate !== null && witness
        && this.candidate.lastSupportSeconds - this.candidate.startSeconds >= VAD_WHISPER_ONSET_CONFIRM_S - WHISPER_TIME_EPSILON_S) {
        confirmedOnset = this.candidate.startSeconds;
        this.whisperActive = true;
        this.preferenceActive = true;
        this.candidate = null;
        selected = 'strong';
      } else if (this.candidate !== null) {
        selected = 'silence';
      }
      // Alternative onset: after the original path, only for a cold onset (no preference resume,
      // no candidate carried in). Confirms now or not at all, so no weaker pending candidate survives.
      if (confirmedOnset === null && !hadCandidateBefore && !this.preferenceActive && alternativeOnsetEligible && supported
        && relativeFloor !== null) {
        const alternativeStart = this.alternativeOnsetStart(relativeFloor, end);
        if (alternativeStart !== null) {
          this.candidate = null;
          confirmedOnset = alternativeStart;
          this.whisperActive = true;
          this.preferenceActive = true;
          this.lastWitnessSeconds = end;
          alternativeConfirmed = true;
          selected = 'strong';
        }
      }
    }
    // A vote needs a confirmed onset or a witnessed continuation. A provisional candidate
    // keeps its range through retention and casts no speech vote.
    const freshVote = (witness || alternativeConfirmed) && (selected === 'strong' || selected === 'continuing');
    return this.output(selected, supported, confirmedOnset, freshVote);
  }

  pruneEntries(now) {
    const cutoff = now - VAD_WHISPER_WINDOW_S;
    let expired = 0;
    while (expired < this.entries.length && this.entries[expired].endSeconds <= cutoff) expired += 1;
    if (expired > 0) this.entries.splice(0, expired);
    if (this.entries.length > VAD_WHISPER_MAX_ENTRIES) {
      this.entries.splice(0, this.entries.length - VAD_WHISPER_MAX_ENTRIES);
    }
  }

  stats() {
    let support = 0;
    for (const entry of this.entries) support += entry.endSeconds - entry.startSeconds;
    const { legs, lastLegSeconds } = whisperModulationLegs(this.entries, this.modulationSpreadDb);
    return { support, legs, lastLegSeconds, shapeVaried: this.shapeVaried() };
  }

  // Variable spectral shape over the window: some supported frame reaches the whisper
  // high-band threshold, the window's high-band ratio spans at least the spectral spread,
  // and its level spans at least the level spread. Noise windows stay under the level spread.
  shapeVaried() {
    if (this.windowFloorDb !== null) return this.relativeShapeVaried(this.windowFloorDb);
    let maxHbr = -Infinity;
    let minHbr = Infinity;
    let maxDb = -Infinity;
    let minDb = Infinity;
    for (const entry of this.entries) {
      maxHbr = Math.max(maxHbr, entry.hbrDb);
      minHbr = Math.min(minHbr, entry.hbrDb);
      maxDb = Math.max(maxDb, entry.db);
      minDb = Math.min(minDb, entry.db);
    }
    return maxHbr >= this.highBandRatioThresholdDb - WHISPER_TIME_EPSILON_S
      && maxHbr - minHbr >= VAD_WHISPER_SPECTRAL_SPREAD_DB - WHISPER_TIME_EPSILON_S
      && maxDb - minDb >= VAD_WHISPER_LEVEL_SPREAD_DB - WHISPER_TIME_EPSILON_S;
  }

  // Relative witness used when a floor is supplied. The window must reach PEAK_CONTRAST_DB
  // above the floor with a LEVEL_SPREAD_DB spread. Crest samples sit within LEVEL_SPREAD_DB of
  // the window peak and above the floor, so a trough below the peak separates lobes even
  // when speech never drops back to the floor. At least MIN_LEGS crest lobes of MIN_LEG_S
  // must exist, an elevated sample must reach the high-band threshold, and the lobes' mean
  // high-band ratios must differ by SPECTRAL_SPREAD_DB. Flat spectra, identical periodic
  // cycles and isolated impulses leave too few or too similar lobes.
  relativeShapeVaried(floor, spectralSpreadDb = VAD_WHISPER_SPECTRAL_SPREAD_DB) {
    let maxDb = -Infinity;
    let minDb = Infinity;
    for (const entry of this.entries) {
      maxDb = Math.max(maxDb, entry.db);
      minDb = Math.min(minDb, entry.db);
    }
    if (!(maxDb - floor >= VAD_WHISPER_PEAK_CONTRAST_DB - WHISPER_TIME_EPSILON_S
      && maxDb - minDb >= VAD_WHISPER_LEVEL_SPREAD_DB - WHISPER_TIME_EPSILON_S)) {
      return false;
    }

    const elevatedDb = floor + VAD_WHISPER_PEAK_CONTRAST_DB;
    const crestDb = Math.max(elevatedDb, maxDb - VAD_WHISPER_LEVEL_SPREAD_DB);
    let lobeCount = 0;
    let lobeMinHbr = Infinity;
    let lobeMaxHbr = -Infinity;
    let maxElevatedHbr = -Infinity;
    let runSeconds = 0;
    let runWeightedHbr = 0;
    const closeRun = () => {
      if (runSeconds >= VAD_WHISPER_MIN_LEG_S - WHISPER_TIME_EPSILON_S) {
        const meanHbr = runWeightedHbr / runSeconds;
        lobeCount += 1;
        lobeMinHbr = Math.min(lobeMinHbr, meanHbr);
        lobeMaxHbr = Math.max(lobeMaxHbr, meanHbr);
      }
      runSeconds = 0;
      runWeightedHbr = 0;
    };
    for (const entry of this.entries) {
      if (entry.db >= elevatedDb - WHISPER_TIME_EPSILON_S) {
        maxElevatedHbr = Math.max(maxElevatedHbr, entry.hbrDb);
      }
      if (entry.db >= crestDb - WHISPER_TIME_EPSILON_S) {
        const duration = entry.endSeconds - entry.startSeconds;
        runSeconds += duration;
        runWeightedHbr += entry.hbrDb * duration;
      } else {
        closeRun();
      }
    }
    closeRun();
    return maxElevatedHbr >= this.highBandRatioThresholdDb - WHISPER_TIME_EPSILON_S
      && lobeCount >= VAD_WHISPER_MIN_LEGS
      && lobeMaxHbr - lobeMinHbr >= spectralSpreadDb - WHISPER_TIME_EPSILON_S;
  }

  // Alternative onset start. The newest frame must be supported and its contiguous run must span
  // the alternative support. The window still needs MIN_LEGS modulation legs with the newest leg
  // inside the bridge, plus the relative shape at the relaxed spread. Returns the backdated run
  // start, or null when any part fails.
  alternativeOnsetStart(floor, end) {
    const newest = this.entries[this.entries.length - 1];
    if (!newest || Math.abs(newest.endSeconds - end) > WHISPER_TIME_EPSILON_S) return null;
    const start = this.contiguousStart();
    if (start === null || end - start < VAD_WHISPER_ALTERNATIVE_ONSET_SUPPORT_S - WHISPER_TIME_EPSILON_S) return null;
    const { legs, lastLegSeconds } = whisperModulationLegs(this.entries, this.modulationSpreadDb);
    if (legs < VAD_WHISPER_MIN_LEGS || lastLegSeconds === null) return null;
    if (end - lastLegSeconds > this.bridgeSeconds + WHISPER_TIME_EPSILON_S) return null;
    if (!this.relativeShapeVaried(floor, VAD_WHISPER_ALTERNATIVE_SPECTRAL_SPREAD_DB)) return null;
    return start;
  }

  isWitness(supported, end, required) {
    if (!supported) return false;
    const stats = this.stats();
    return stats.support >= required - WHISPER_TIME_EPSILON_S
      && stats.legs >= VAD_WHISPER_MIN_LEGS
      && stats.shapeVaried
      && stats.lastLegSeconds !== null
      && end - stats.lastLegSeconds <= this.bridgeSeconds + WHISPER_TIME_EPSILON_S;
  }

  // Retention-only witness for normal lock. The current frame must be supported and the window
  // must hold enough support and a high-band spread. With a floor, the envelope must also rise
  // above it. No crest lobes or strong high-band frame are needed. Used only to hold source audio.
  retentionWitness(supported) {
    if (!supported) return false;
    let support = 0;
    let maxHbr = -Infinity;
    let minHbr = Infinity;
    let maxDb = -Infinity;
    for (const entry of this.entries) {
      support += entry.endSeconds - entry.startSeconds;
      maxHbr = Math.max(maxHbr, entry.hbrDb);
      minHbr = Math.min(minHbr, entry.hbrDb);
      maxDb = Math.max(maxDb, entry.db);
    }
    if (support < VAD_WHISPER_RETENTION_SUPPORT_S - WHISPER_TIME_EPSILON_S) return false;
    // Entries already sit above the high-band floor, so the weak witness needs only their spread,
    // not the strong high-band threshold.
    if (!(maxHbr - minHbr >= VAD_WHISPER_SPECTRAL_SPREAD_DB - WHISPER_TIME_EPSILON_S)) return false;
    if (this.windowFloorDb !== null) {
      return maxDb - this.windowFloorDb >= VAD_WHISPER_RETENTION_FLOOR_MARGIN_DB - WHISPER_TIME_EPSILON_S;
    }
    return true;
  }

  contiguousStart() {
    if (this.entries.length === 0) return null;
    let index = this.entries.length - 1;
    let startSeconds = this.entries[index].startSeconds;
    while (index > 0) {
      const previous = this.entries[index - 1];
      if (this.entries[index].startSeconds - previous.endSeconds > this.bridgeSeconds + WHISPER_TIME_EPSILON_S) break;
      startSeconds = previous.startSeconds;
      index -= 1;
    }
    return startSeconds;
  }

  enterNormalLocked() {
    this.candidate = null;
    this.whisperActive = false;
    this.lowEvidenceSinceSeconds = null;
    this.entries = [];
  }

  output(selected, supported, confirmedOnset, freshVote = false) {
    const stats = this.stats();
    const end = this.lastEndSeconds ?? 0;
    let phase = 'idle';
    if (this.normalLocked) phase = 'normal';
    else if (this.whisperActive) phase = 'whisper';
    else if (this.candidate !== null) phase = 'candidate';
    let stopCandidateAccepted = false;
    if (this.candidate !== null && !this.normalLocked) {
      stopCandidateAccepted = end - this.candidate.lastSupportSeconds <= this.bridgeSeconds + WHISPER_TIME_EPSILON_S
        && stats.support >= VAD_WHISPER_RESUME_SUPPORT_S - WHISPER_TIME_EPSILON_S
        && stats.legs >= VAD_WHISPER_MIN_LEGS
        && stats.shapeVaried
        && stats.lastLegSeconds !== null
        && end - stats.lastLegSeconds <= this.bridgeSeconds + WHISPER_TIME_EPSILON_S;
    }
    return {
      phase,
      selectedEvidence: selected,
      supported,
      candidateStartSeconds: this.candidate?.startSeconds ?? null,
      lastSupportSeconds: this.lastSupportSeconds,
      confirmedOnsetStartSeconds: confirmedOnset,
      stopCandidateAccepted,
      whisperPreferenceActive: this.preferenceActive,
      supportSeconds: stats.support,
      modulationLegs: stats.legs,
      freshVote: freshVote && !this.normalLocked,
      retentionActive: !this.normalLocked && (this.whisperActive || this.candidate !== null),
      // Any phase. Holds source audio like retention, but never casts a vote.
      retentionEvidence: this.retentionWitness(supported),
    };
  }
}

export class VADThresholdGate {
  constructor(config) {
    this.config = makeVadGateConfig(config);
    this.effectiveAdaptiveDeltaDb = clamp(
      this.config.adaptiveDeltaDb,
      VAD_ADAPTIVE_STRONG_DELTA_DB_MIN,
      VAD_ADAPTIVE_STRONG_DELTA_DB_MAX,
    );
    this.effectiveAdaptiveContinuationDeltaDb = clamp(
      this.config.adaptiveContinuationDeltaDb,
      VAD_ADAPTIVE_CONTINUATION_DELTA_DB_MIN,
      this.effectiveAdaptiveDeltaDb - 1,
    );
    this.effectiveAbsoluteSpeechFloorDb = clamp(
      this.config.adaptiveAbsoluteSpeechFloorDb,
      VAD_FLOOR_MIN_DB,
      -30,
    );
    this.effectiveCeilingMarginDb = clamp(this.config.ceilingMarginDb, 0, 24);
    this.effectiveSilenceDeltaDb = clamp(
      this.config.adaptiveSilenceDeltaDb,
      VAD_ADAPTIVE_SILENCE_DELTA_DB_MIN,
      Math.min(5, this.effectiveAdaptiveContinuationDeltaDb - 1),
    );
    this.effectiveRiseSpeedMultiplier = clamp(
      this.config.adaptiveRiseSpeedMultiplier,
      VAD_ADAPTIVE_RISE_MULTIPLIER_MIN,
      VAD_ADAPTIVE_RISE_MULTIPLIER_MAX,
    );
    this.effectiveStaleFloorSeconds = clamp(
      this.config.adaptiveStaleFloorSeconds,
      VAD_ADAPTIVE_STALE_FLOOR_SECONDS_MIN,
      VAD_ADAPTIVE_STALE_FLOOR_SECONDS_MAX,
    ) / this.effectiveRiseSpeedMultiplier;
    this.effectiveFallTauSeconds = clamp(
      this.config.adaptiveFallTauSeconds,
      VAD_ADAPTIVE_FALL_TAU_SECONDS_MIN,
      VAD_ADAPTIVE_FALL_TAU_SECONDS_MAX,
    );
    this.effectiveDynamicsSpreadDb = clamp(
      this.config.adaptiveDynamicsSpreadDb,
      VAD_ADAPTIVE_DYNAMICS_SPREAD_DB_MIN,
      VAD_ADAPTIVE_DYNAMICS_SPREAD_DB_MAX,
    );
    this.effectiveFlatSpreadDb = clamp(
      this.config.adaptiveFlatSpreadDb,
      VAD_ADAPTIVE_FLAT_SPREAD_DB_MIN,
      VAD_ADAPTIVE_FLAT_SPREAD_DB_MAX,
    );
    this.effectiveWhisperHighBandRatioDb = clamp(this.config.whisperHighBandRatioDb, -30, 0);
    this.behaviorMode = this.config.mode;
    this.adaptiveRefinementElapsed = 0;
    this.adaptivePrimingElapsed = 0;
    this.adaptivePrimingQuietElapsed = 0;
    this.adaptivePrimed = this.config.mode !== 'adaptive';
    this.adaptiveRefinementComplete = this.config.mode !== 'adaptive';
    this.coldStartSpeechShapedNow = false;
    this.coldStartConverged = false;
    this.floorDb = this.config.mode === 'adaptive' ? VAD_FLOOR_MIN_DB : null;
    this.thresholdDb = this.config.mode === 'adaptive'
      ? Math.max(
        VAD_FLOOR_MIN_DB + this.effectiveAdaptiveDeltaDb,
        this.effectiveAbsoluteSpeechFloorDb,
      )
      : dbFromRms(this.config.staticRms);
    this.pendingReanchorEvent = false;
    this.hasLoggedReanchorRefusal = false;
    this.hasRefusedReanchorSinceLastAcceptance = false;
    this.elapsedSinceSilenceEvidence = 0;
    this.speechCeilingDb = null;
    this.utteranceSpeechLevelDb = null;
    this.adaptiveRollingDbs = Array(VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY).fill(0);
    this.adaptiveRollingDurations = Array(VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY).fill(0);
    this.adaptiveRollingFloorEligible = Array(VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY).fill(false);
    this.adaptiveRollingWriteIndex = 0;
    this.adaptiveRollingCount = 0;
    this.adaptiveRollingElapsed = 0;
    this.adaptiveRollingPercentileCache = null;
    this.adaptiveSignalPercentileCache = null;
    this.adaptiveSignalFallbackActive = false;
    this.implausibleSpeechFallbackActive = false;
    this.implausibleFallbackSuspendsSpeechCeiling = false;
    this.floorRiseAppliedThisFrameDb = 0;
    this.floorMovementAppliedThisFrame = false;
    this.floorRiseSuppressionRemainingSeconds = 0;
    this.lastKnownMachineIsIdle = true;
    this.isLoudRegime = false;
    this.loudEnterElapsed = 0;
    this.loudExitElapsed = 0;
    this.frameHighBandRatioDb = null;
    this.frameWithinUtteranceContext = false;
    this.whisperSpeechContextRemainingSeconds = 0;
    this.whisperModulationObserved = false;
    this.lastOutput = {
      isSpeech: false,
      evidence: 'silence',
      speechShaped: false,
      thresholdDb: this.thresholdDb,
      continuationThresholdDb: this.config.mode === 'adaptive'
        ? Math.max(
          VAD_FLOOR_MIN_DB + this.effectiveAdaptiveContinuationDeltaDb,
          this.effectiveAbsoluteSpeechFloorDb,
        )
        : this.thresholdDb - VAD_STATIC_CONTINUATION_OFFSET_DB,
      silenceThresholdDb: this.config.mode === 'adaptive'
        ? VAD_FLOOR_MIN_DB + this.effectiveSilenceDeltaDb
        : this.thresholdDb - VAD_STATIC_SILENCE_OFFSET_DB,
      floorDb: this.floorDb,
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

  process(frameDb, frameDuration, {
    highBandRatioDb: frameHighBandRatioDb = null,
    withinUtteranceContext = false,
  } = {}) {
    this.floorRiseAppliedThisFrameDb = 0;
    this.floorMovementAppliedThisFrame = false;
    this.frameHighBandRatioDb = Number.isFinite(frameHighBandRatioDb)
      ? frameHighBandRatioDb
      : null;
    this.frameWithinUtteranceContext = withinUtteranceContext;
    this.whisperModulationObserved = false;
    let output;
    switch (this.behaviorMode) {
      case 'static':
        output = this.processStatic(frameDb, frameDuration);
        break;
      case 'adaptive':
        output = this.processAdaptive(frameDb, frameDuration);
        break;
      default:
        output = this.processStatic(frameDb, frameDuration);
        break;
    }
    this.whisperSpeechContextRemainingSeconds = this.whisperModulationObserved
      ? this.config.whisperContextMs / 1000
      : Math.max(0, this.whisperSpeechContextRemainingSeconds - Math.max(0, frameDuration));
    return output;
  }

  get snapshot() {
    return { ...this.lastOutput };
  }

  get secondsSinceSilenceEvidence() {
    return this.elapsedSinceSilenceEvidence;
  }

  takePendingReanchorEvent() {
    const event = this.pendingReanchorEvent;
    this.pendingReanchorEvent = false;
    return event;
  }

  noteUtteranceEnded(quietestStrongDb, trailingSilenceDb = null) {
    if (this.behaviorMode !== 'adaptive') return;
    if (this.floorDb !== null
      && quietestStrongDb !== null
      && quietestStrongDb !== undefined
      && quietestStrongDb >= this.floorDb
        + this.effectiveAdaptiveDeltaDb
        + VAD_SPEECH_CEILING_QUALIFICATION_MARGIN_DB) {
      this.speechCeilingDb = Math.min(this.speechCeilingDb ?? quietestStrongDb, quietestStrongDb);
    }
    if (this.floorDb !== null && Number.isFinite(trailingSilenceDb)) {
      if (this.speechCeilingDb === null) {
        const lowestAllowedFloor = Math.max(
          VAD_FLOOR_MIN_DB,
          this.floorDb - VAD_UTTERANCE_END_FLOOR_RESEED_MAX_DROP_DB,
        );
        const reseededFloor = Math.min(
          this.floorDb,
          Math.max(lowestAllowedFloor, this.clampFloor(trailingSilenceDb)),
        );
        if (reseededFloor < this.floorDb) {
          this.floorDb = reseededFloor;
          this.floorRiseSuppressionRemainingSeconds = VAD_UTTERANCE_END_FLOOR_RISE_HOLD_S;
        } else {
          this.floorRiseSuppressionRemainingSeconds = 0;
        }
      } else {
        // Preserve headroom: a deeper floor could promote ambient evidence to strong.
        this.floorRiseSuppressionRemainingSeconds = 0;
      }
    } else {
      this.floorRiseSuppressionRemainingSeconds = 0;
    }
    this.utteranceSpeechLevelDb = null;
    this.implausibleSpeechFallbackActive = false;
    this.implausibleFallbackSuspendsSpeechCeiling = false;
    this.resetAdaptiveRollingWindow();
  }

  processStatic(frameDb, frameDuration) {
    this.appendAdaptiveRollingFrame(frameDb, frameDuration);
    const levels = this.classify(
      frameDb,
      this.thresholdDb,
      this.thresholdDb - VAD_STATIC_CONTINUATION_OFFSET_DB,
      this.thresholdDb - VAD_STATIC_SILENCE_OFFSET_DB,
    );
    return this.emit({
      ...levels,
      isSpeech: levels.evidence === 'strong',
      speechShaped: levels.speechShaped,
      thresholdDb: levels.strongThresholdDb,
      floorDb: null,
    });
  }

  processAdaptive(frameDb, frameDuration) {
    let didReanchor = false;
    this.appendAdaptiveRollingFrame(frameDb, frameDuration);
    const rollingPercentile = this.adaptiveSignalPercentile();
    this.adaptiveSignalPercentileCache = rollingPercentile;
    const windowMax = this.adaptiveRollingMaxDb(VAD_ADAPTIVE_COLD_START_DISPERSION_WINDOW_S);
    const dispersionDb = (windowMax ?? frameDb) - (rollingPercentile ?? frameDb);
    const shortSpreadDb = this.config.adaptiveDynamicsEnabled
      ? (windowMax ?? frameDb)
        - (this.adaptiveRollingMinDb(VAD_ADAPTIVE_COLD_START_DISPERSION_WINDOW_S) ?? frameDb)
      : null;
    const adjacentStepDb = this.adaptiveRollingAdjacentStepDb();
    if (!this.adaptiveRefinementComplete) {
      return this.processAdaptiveRefinement(
        frameDb,
        frameDuration,
        rollingPercentile,
        dispersionDb,
        shortSpreadDb,
      );
    }

    if (this.floorDb === null) {
      this.floorDb = VAD_FLOOR_MIN_DB;
      this.adaptiveRefinementComplete = false;
      this.adaptiveRefinementElapsed = 0;
      this.coldStartSpeechShapedNow = false;
      this.coldStartConverged = false;
      return this.processAdaptiveRefinement(
        frameDb,
        frameDuration,
        rollingPercentile,
        dispersionDb,
        shortSpreadDb,
      );
    }

    const thresholds = this.adaptiveThresholds(this.floorDb);
    let levels = this.classify(
      frameDb,
      thresholds.strongThresholdDb,
      thresholds.continuationThresholdDb,
      thresholds.silenceThresholdDb,
      this.config.adaptiveDynamicsEnabled ? dispersionDb : null,
      shortSpreadDb,
      adjacentStepDb,
    );
    if (levels.evidence === 'silence' && frameDuration > 0) {
      this.markLatestAdaptiveRollingFrameAsFloorEligible();
    }
    this.adaptiveRollingPercentileCache = this.adaptiveRollingPercentile();
    if (levels.evidence === 'silence') {
      this.elapsedSinceSilenceEvidence = 0;
      this.implausibleSpeechFallbackActive = false;
      this.implausibleFallbackSuspendsSpeechCeiling = false;
    } else {
      this.elapsedSinceSilenceEvidence += Math.max(0, frameDuration);
      const elapsedSinceSilenceEvidence = this.elapsedSinceSilenceEvidence
        + TIME_BOUNDARY_EPSILON_S;
      const viaIdle = this.lastKnownMachineIsIdle
        && elapsedSinceSilenceEvidence >= this.effectiveStaleFloorSeconds;
      const flatSignal = dispersionDb < this.effectiveFlatSpreadDb
        && (shortSpreadDb === null || shortSpreadDb < this.effectiveFlatSpreadDb);
      const viaStuckRun = !this.lastKnownMachineIsIdle
        && elapsedSinceSilenceEvidence >= VAD_ADAPTIVE_IMPLAUSIBLE_SPEECH_S
        && flatSignal;
      const wasImplausibleSpeechFallbackActive = this.implausibleSpeechFallbackActive;
      if (!viaStuckRun) {
        if (wasImplausibleSpeechFallbackActive) this.elapsedSinceSilenceEvidence = 0;
        this.implausibleSpeechFallbackActive = false;
        this.implausibleFallbackSuspendsSpeechCeiling = false;
      }
      const floorAtInitClamp = this.floorDb <= VAD_FLOOR_MIN_DB
        + VAD_ADAPTIVE_FLOOR_MOVEMENT_EPSILON_DB;
      if (floorAtInitClamp || viaIdle || (viaStuckRun && !wasImplausibleSpeechFallbackActive)) {
        const target = this.adaptiveRollingPercentileCache
          ?? this.adaptiveSignalPercentileCache;
        if (target !== null) {
          const usesSignalFallback = this.adaptiveRollingPercentileCache === null;
          const maximumReanchorFloor = VAD_FLOOR_MAX_DB - this.effectiveAdaptiveDeltaDb;
          if (viaStuckRun && usesSignalFallback && target > maximumReanchorFloor) {
            if (!wasImplausibleSpeechFallbackActive) {
              this.elapsedSinceSilenceEvidence = 0;
              this.implausibleSpeechFallbackActive = false;
              this.implausibleFallbackSuspendsSpeechCeiling = false;
            }
            this.hasRefusedReanchorSinceLastAcceptance = true;
            if (!this.hasLoggedReanchorRefusal) this.hasLoggedReanchorRefusal = true;
          } else {
            if (viaStuckRun) this.implausibleSpeechFallbackActive = true;
            if (!viaStuckRun) this.elapsedSinceSilenceEvidence = 0;
            const fallbackSpeechIsPlausible = this.utteranceSpeechLevelDb === null
              ? false
              : target >= this.utteranceSpeechLevelDb - this.effectiveDynamicsSpreadDb;
            this.implausibleFallbackSuspendsSpeechCeiling = viaStuckRun
              && usesSignalFallback
              && !fallbackSpeechIsPlausible;
            if (this.implausibleFallbackSuspendsSpeechCeiling) {
              this.speechCeilingDb = null;
              this.utteranceSpeechLevelDb = null;
            }
            const reanchoredFloor = this.speechCeilingDb === null
              ? this.clampFloor(target)
              : this.clampFloor(this.implausibleFallbackSuspendsSpeechCeiling
                ? target
                : Math.min(target, this.speechCeilingDb - this.effectiveCeilingMarginDb));
            if (reanchoredFloor <= maximumReanchorFloor) {
              const currentFloor = this.floorDb;
              this.updateFloor(
                reanchoredFloor,
                frameDuration,
                this.maximumFloorRiseDbPerSecond,
                !this.implausibleFallbackSuspendsSpeechCeiling,
              );
              const appliedFloor = this.floorDb;
              const floorMoved = Math.abs(appliedFloor - currentFloor)
                > VAD_ADAPTIVE_FLOOR_MOVEMENT_EPSILON_DB;
              if (floorMoved && !this.hasRefusedReanchorSinceLastAcceptance) {
                this.pendingReanchorEvent = true;
                didReanchor = true;
              }
              this.adaptiveSignalFallbackActive ||= usesSignalFallback;
              this.hasRefusedReanchorSinceLastAcceptance = false;
              const thresholds = this.adaptiveThresholds(appliedFloor);
              levels = this.classify(
                frameDb,
                thresholds.strongThresholdDb,
                thresholds.continuationThresholdDb,
                thresholds.silenceThresholdDb,
                this.config.adaptiveDynamicsEnabled ? dispersionDb : null,
                shortSpreadDb,
                adjacentStepDb,
              );
              if (levels.evidence === 'silence' && frameDuration > 0) {
                this.elapsedSinceSilenceEvidence = 0;
                this.implausibleSpeechFallbackActive = false;
                this.implausibleFallbackSuspendsSpeechCeiling = false;
                this.markLatestAdaptiveRollingFrameAsFloorEligible();
                this.adaptiveRollingPercentileCache = this.adaptiveRollingPercentile();
              }
            } else {
              this.hasRefusedReanchorSinceLastAcceptance = true;
              if (!this.hasLoggedReanchorRefusal) this.hasLoggedReanchorRefusal = true;
            }
          }
        }
      }
    }
    const evidence = this.dynamicsGatedEvidence(levels.evidence, dispersionDb);
    const { didCompletePriming, primingEndedAtCap } = this.updatePriming(
      frameDb,
      levels.strongThresholdDb,
      frameDuration,
    );
    return this.emit({
      ...levels,
      evidence,
      isSpeech: evidence === 'strong' || evidence === 'continuing',
      speechShaped: levels.speechShaped,
      thresholdDb: levels.strongThresholdDb,
      floorDb: this.floorDb,
      floorConverged: this.coldStartConverged,
      dynamicsSpreadDb: this.config.adaptiveDynamicsEnabled ? dispersionDb : null,
      shortSpreadDb,
      didReanchor,
      didCompletePriming,
      primingDurationSeconds: this.adaptivePrimingElapsed,
      primingEndedAtCap: didCompletePriming
        && this.adaptivePrimingQuietElapsed < this.config.primingQuietSeedSeconds,
    });
  }

  processAdaptiveRefinement(frameDb, frameDuration, signalPercentile, dispersionDb, shortSpreadDb) {
    this.adaptiveRefinementElapsed += Math.max(0, frameDuration);
    if (this.floorDb === null) {
      this.floorDb = VAD_FLOOR_MIN_DB;
    }

    const initialThresholds = this.adaptiveThresholds(this.floorDb);
    const initialLevels = this.classify(
      frameDb,
      initialThresholds.strongThresholdDb,
      initialThresholds.continuationThresholdDb,
      initialThresholds.silenceThresholdDb,
      this.config.adaptiveDynamicsEnabled ? dispersionDb : null,
      shortSpreadDb,
      this.adaptiveRollingAdjacentStepDb(),
    );
    if (initialLevels.evidence === 'silence' && frameDuration > 0) {
      this.markLatestAdaptiveRollingFrameAsFloorEligible();
    }
    const rollingFloorPercentile = this.adaptiveRollingPercentile();
    this.adaptiveRollingPercentileCache = rollingFloorPercentile;
    const seedTarget = rollingFloorPercentile ?? signalPercentile;

    const shapedThresholdDb = this.config.adaptiveDynamicsEnabled
      ? this.effectiveDynamicsSpreadDb
      : this.effectiveAdaptiveDeltaDb + VAD_COLD_START_SPEECH_SHAPE_MARGIN_DB;
    this.coldStartSpeechShapedNow = dispersionDb >= shapedThresholdDb;

    if (this.adaptiveRefinementElapsed >= VAD_ADAPTIVE_COLD_START_GRACE_S
      && seedTarget !== null) {
      this.updateFloor(seedTarget, frameDuration, this.maximumFloorRiseDbPerSecond);
      this.adaptiveSignalFallbackActive ||= rollingFloorPercentile === null;
      if (!this.coldStartConverged) {
        this.coldStartConverged = true;
      }
    }
    this.adaptiveRefinementComplete = this.coldStartConverged;

    const currentFloor = this.floorDb ?? VAD_FLOOR_MIN_DB;
    const thresholds = this.adaptiveThresholds(currentFloor);
    const adjacentStepDb = this.adaptiveRollingAdjacentStepDb();
    const levels = this.classify(
      frameDb,
      thresholds.strongThresholdDb,
      thresholds.continuationThresholdDb,
      thresholds.silenceThresholdDb,
      this.config.adaptiveDynamicsEnabled ? dispersionDb : null,
      shortSpreadDb,
      adjacentStepDb,
    );
    if (levels.evidence === 'silence' && frameDuration > 0) {
      this.markLatestAdaptiveRollingFrameAsFloorEligible();
      this.adaptiveRollingPercentileCache = this.adaptiveRollingPercentile();
    }
    const evidence = this.dynamicsGatedEvidence(
      levels.evidence,
      shortSpreadDb ?? dispersionDb,
    );
    const isSpeech = evidence === 'strong' || evidence === 'continuing';
    const { didCompletePriming, primingEndedAtCap } = this.updatePriming(
      frameDb,
      levels.strongThresholdDb,
      frameDuration,
    );
    return this.emit({
      ...levels,
      evidence,
      isSpeech,
      speechShaped: levels.speechShaped,
      thresholdDb: levels.strongThresholdDb,
      continuationThresholdDb: levels.continuationThresholdDb,
      silenceThresholdDb: levels.silenceThresholdDb,
      floorDb: currentFloor,
      floorConverged: this.coldStartConverged,
      dynamicsSpreadDb: this.config.adaptiveDynamicsEnabled ? dispersionDb : null,
      shortSpreadDb,
      didCompletePriming,
      primingDurationSeconds: this.adaptivePrimingElapsed,
      primingEndedAtCap,
    });
  }

  updatePriming(frameDb, strongThresholdDb, frameDuration) {
    if (this.behaviorMode !== 'adaptive' || this.adaptivePrimed) {
      return { didCompletePriming: false, primingEndedAtCap: false };
    }
    const duration = Math.max(0, frameDuration);
    this.adaptivePrimingElapsed = Math.min(
      this.config.primingMaximumSeconds,
      this.adaptivePrimingElapsed + duration,
    );
    if (this.coldStartConverged && frameDb < strongThresholdDb) {
      this.adaptivePrimingQuietElapsed += duration;
    } else {
      this.adaptivePrimingQuietElapsed = 0;
    }
    const endedAtCap = this.adaptivePrimingElapsed + TIME_BOUNDARY_EPSILON_S
      >= this.config.primingMaximumSeconds;
    if (this.adaptivePrimingQuietElapsed < this.config.primingQuietSeedSeconds && !endedAtCap) {
      return { didCompletePriming: false, primingEndedAtCap: false };
    }
    this.adaptivePrimed = true;
    return {
      didCompletePriming: true,
      primingEndedAtCap: endedAtCap
        && this.adaptivePrimingQuietElapsed < this.config.primingQuietSeedSeconds,
    };
  }

  dynamicsGatedEvidence(evidence, dispersionDb) {
    const spread = this.isLoudRegime
      ? Math.max(0, this.config.loudDynamicsSpreadDb)
      : this.effectiveDynamicsSpreadDb;
    if (this.config.adaptiveDynamicsEnabled
      && evidence === 'strong'
      && spread > 0
      && dispersionDb < spread) {
      return 'continuing';
    }
    return evidence;
  }

  updateFloorTracking(frameDb, duration, machineIsIdle = true, machineIsEnding = false,
    quietRiseCapAppliesToAmbiguous = false, quietRiseCapWitnessDb = 3) {
    const wasMachineIsIdle = this.lastKnownMachineIsIdle;
    const floorMovementAlreadyApplied = this.floorMovementAppliedThisFrame;
    this.floorMovementAppliedThisFrame = false;
    this.lastKnownMachineIsIdle = machineIsIdle;
    if (this.config.loudRegimeEnabled && this.floorDb !== null) {
      if (this.floorDb >= this.config.loudRegimeEnterDb) {
        this.loudEnterElapsed += Math.max(0, duration);
        this.loudExitElapsed = 0;
        if (this.loudEnterElapsed * 1000 >= this.config.loudRegimeEnterMs) this.isLoudRegime = true;
      } else if (this.floorDb <= this.config.loudRegimeExitDb) {
        this.loudEnterElapsed = 0;
        if (machineIsIdle) {
          this.loudExitElapsed += Math.max(0, duration);
          if (this.loudExitElapsed * 1000 >= this.config.loudRegimeExitMs) this.isLoudRegime = false;
        } else this.loudExitElapsed = 0;
      } else {
        this.loudEnterElapsed = 0;
        this.loudExitElapsed = 0;
      }
    }
    if (this.behaviorMode !== 'adaptive') return;
    const hasSpeechLikeEvidence = this.lastOutput.evidence === 'strong'
      || this.lastOutput.evidence === 'continuing';
    const tracksUtteranceSpeechLevel = this.frameWithinUtteranceContext
      && hasSpeechLikeEvidence
      && !this.implausibleSpeechFallbackActive;
    if (!tracksUtteranceSpeechLevel && (machineIsIdle || wasMachineIsIdle)) {
      this.utteranceSpeechLevelDb = null;
    }
    const priorSpeechLevelDb = this.utteranceSpeechLevelDb;
    const speechLevelIsPlausible = priorSpeechLevelDb === null
      || frameDb >= priorSpeechLevelDb - this.effectiveDynamicsSpreadDb;
    if (tracksUtteranceSpeechLevel && speechLevelIsPlausible) {
      if (wasMachineIsIdle) this.utteranceSpeechLevelDb = null;
      // Reject abrupt lower-level bursts; keep the quietest plausible speech sample as the ceiling.
      const speechLevel = Math.min(this.utteranceSpeechLevelDb ?? frameDb, frameDb);
      this.utteranceSpeechLevelDb = speechLevel;
      this.speechCeilingDb = Math.min(this.speechCeilingDb ?? speechLevel, speechLevel);
    }
    if (this.floorDb === null) return;
    if (!this.adaptiveRefinementComplete) return;
    // Match the Swift hold while the recorder is idle after an utterance ends.
    const suppressReseededFloorRise = machineIsIdle
      && this.floorRiseSuppressionRemainingSeconds > 0;
    if (suppressReseededFloorRise) {
      this.floorRiseSuppressionRemainingSeconds = Math.max(
        0,
        this.floorRiseSuppressionRemainingSeconds - Math.max(0, duration),
      );
    }
    let riseCap;
    switch (this.lastOutput.evidence) {
      case 'strong':
        riseCap = 0;
        break;
      case 'continuing':
        if (!machineIsIdle) {
          riseCap = 0;
        } else if (this.isLoudRegime) {
          riseCap = this.config.loudRiseDbPerSec * this.effectiveRiseSpeedMultiplier;
        } else if ((this.lastOutput.dynamicsSpreadDb ?? -Infinity) >= quietRiseCapWitnessDb) {
          riseCap = this.config.quietContinuationRiseCapDbPerSec
            * this.effectiveRiseSpeedMultiplier;
        } else {
          riseCap = VAD_ELEVATED_RISE_DB_PER_SECOND * this.effectiveRiseSpeedMultiplier;
        }
        break;
      case 'ambiguous':
      case 'silence':
        if (!machineIsIdle) {
          riseCap = 0;
        } else if (this.isLoudRegime) {
          riseCap = this.config.loudRiseDbPerSec * this.effectiveRiseSpeedMultiplier;
        } else if (this.lastOutput.evidence === 'ambiguous'
          && quietRiseCapAppliesToAmbiguous
          && (this.lastOutput.dynamicsSpreadDb ?? -Infinity) >= quietRiseCapWitnessDb) {
          riseCap = this.config.quietContinuationRiseCapDbPerSec
            * this.effectiveRiseSpeedMultiplier;
        } else {
          riseCap = VAD_ELEVATED_RISE_DB_PER_SECOND * this.effectiveRiseSpeedMultiplier;
        }
        break;
      default:
        riseCap = machineIsIdle
          ? VAD_ELEVATED_RISE_DB_PER_SECOND * this.effectiveRiseSpeedMultiplier
          : 0;
        break;
    }
    if (suppressReseededFloorRise) riseCap = 0;
    if (machineIsIdle && !tracksUtteranceSpeechLevel && this.speechCeilingDb !== null) {
      const decayedCeilingDb = this.speechCeilingDb
        + VAD_ELEVATED_RISE_DB_PER_SECOND
          * this.effectiveRiseSpeedMultiplier
          * Math.max(0, duration);
      const clampBound = decayedCeilingDb - this.effectiveCeilingMarginDb;
      this.speechCeilingDb = clampBound > VAD_FLOOR_MAX_DB
        ? null
        : decayedCeilingDb;
    }
    if (!this.implausibleFallbackSuspendsSpeechCeiling && this.enforceSpeechCeiling()) {
      this.refreshAdaptiveOutput();
    }
    if (floorMovementAlreadyApplied) return;
    if (this.implausibleSpeechFallbackActive
      && !machineIsEnding
      && (this.adaptiveRollingPercentileCache ?? this.adaptiveSignalPercentileCache) !== null) {
      const fallbackTarget = this.adaptiveRollingPercentileCache
        ?? this.adaptiveSignalPercentileCache;
      const maximumFallbackTarget = VAD_FLOOR_MAX_DB - this.effectiveAdaptiveDeltaDb;
      if (fallbackTarget > maximumFallbackTarget) {
        this.hasRefusedReanchorSinceLastAcceptance = true;
        return;
      }
      this.updateFloor(
        fallbackTarget,
        duration,
        this.maximumFloorRiseDbPerSecond,
        !this.implausibleFallbackSuspendsSpeechCeiling,
      );
      this.hasRefusedReanchorSinceLastAcceptance = false;
      this.refreshAdaptiveOutput();
      return;
    }
    if (machineIsEnding
      && !suppressReseededFloorRise
      && this.lastOutput.shortSpreadDb !== null
      && this.lastOutput.dynamicsSpreadDb !== null
      && this.lastOutput.shortSpreadDb < this.effectiveFlatSpreadDb
      && this.lastOutput.dynamicsSpreadDb < VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB
      && this.lastOutput.evidence !== 'strong'
      && this.adaptiveRollingPercentileCache !== null) {
      this.updateFloor(
        this.adaptiveRollingPercentileCache,
        duration,
        this.maximumFloorRiseDbPerSecond,
      );
      this.refreshAdaptiveOutput();
      return;
    }
    if (riseCap === 0 && this.adaptiveRollingPercentileAtLeast(this.floorDb)) return;
    const target = this.adaptiveRollingPercentileCache
      ?? (this.adaptiveSignalFallbackActive && machineIsIdle && !machineIsEnding
        ? this.adaptiveSignalPercentileCache
        : null);
    if (target === null) return;
    riseCap = Math.min(riseCap, this.maximumFloorRiseDbPerSecond);
    this.updateFloor(target, duration, riseCap);
    this.refreshAdaptiveOutput();
  }

  resetFloorAfterRouteChange() {
    this.whisperSpeechContextRemainingSeconds = 0;
    if (this.config.mode !== 'adaptive') return;
    this.behaviorMode = 'adaptive';
    this.adaptiveRefinementElapsed = 0;
    this.adaptivePrimingElapsed = 0;
    this.adaptivePrimingQuietElapsed = 0;
    this.adaptivePrimed = false;
    this.adaptiveRefinementComplete = false;
    this.coldStartSpeechShapedNow = false;
    this.coldStartConverged = false;
    this.floorDb = VAD_FLOOR_MIN_DB;
    const resetAdaptiveThresholds = this.adaptiveThresholds(VAD_FLOOR_MIN_DB);
    this.thresholdDb = resetAdaptiveThresholds.strongThresholdDb;
    this.elapsedSinceSilenceEvidence = 0;
    this.pendingReanchorEvent = false;
    this.hasRefusedReanchorSinceLastAcceptance = false;
    this.speechCeilingDb = null;
    this.utteranceSpeechLevelDb = null;
    this.adaptiveSignalFallbackActive = false;
    this.implausibleSpeechFallbackActive = false;
    this.implausibleFallbackSuspendsSpeechCeiling = false;
    this.floorRiseAppliedThisFrameDb = 0;
    this.floorMovementAppliedThisFrame = false;
    this.floorRiseSuppressionRemainingSeconds = 0;
    this.resetAdaptiveRollingWindow();
    this.lastOutput = {
      isSpeech: false,
      evidence: 'silence',
      speechShaped: false,
      thresholdDb: this.thresholdDb,
      continuationThresholdDb: resetAdaptiveThresholds.continuationThresholdDb,
      silenceThresholdDb: resetAdaptiveThresholds.silenceThresholdDb,
      floorDb: this.floorDb,
      floorConverged: false,
      dynamicsSpreadDb: null,
      shortSpreadDb: null,
      highBandRatioDb: null,
      didReanchor: false,
      didCompletePriming: false,
      primingDurationSeconds: 0,
      primingEndedAtCap: false,
    };
  }

  updateFloor(targetDb, frameDuration, maximumRiseDbPerSecond, enforceSpeechCeiling = true) {
    let floor = this.floorDb;
    const previousFloor = floor;
    if (targetDb > floor) {
      const maximumRiseDb = Math.max(0, maximumRiseDbPerSecond) * Math.max(0, frameDuration);
      const availableRiseDb = Math.max(0, maximumRiseDb - this.floorRiseAppliedThisFrameDb);
      const appliedRiseDb = Math.min(targetDb - floor, availableRiseDb);
      floor += appliedRiseDb;
      this.floorRiseAppliedThisFrameDb += appliedRiseDb;
    } else {
      floor += (1 - Math.exp(-frameDuration / this.effectiveFallTauSeconds))
        * (targetDb - floor);
    }
    if (enforceSpeechCeiling && this.speechCeilingDb !== null) {
      floor = Math.min(floor, this.speechCeilingDb - this.effectiveCeilingMarginDb);
    }
    this.floorDb = this.clampFloor(floor);
    if (Math.abs(this.floorDb - previousFloor) > VAD_ADAPTIVE_FLOOR_MOVEMENT_EPSILON_DB) {
      this.floorMovementAppliedThisFrame = true;
    }
  }

  get maximumFloorRiseDbPerSecond() {
    return VAD_ELEVATED_RISE_DB_PER_SECOND * this.effectiveRiseSpeedMultiplier;
  }

  enforceSpeechCeiling() {
    if (this.floorDb === null || this.speechCeilingDb === null) return false;
    const ceilingBoundDb = this.speechCeilingDb - this.effectiveCeilingMarginDb;
    if (this.floorDb <= ceilingBoundDb) return false;
    this.floorDb = this.clampFloor(ceilingBoundDb);
    this.floorMovementAppliedThisFrame = true;
    return true;
  }

  appendAdaptiveRollingFrame(db, duration) {
    if (duration <= 0) return;
    if (this.adaptiveRollingCount === VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) {
      const oldestIndex = (this.adaptiveRollingWriteIndex - this.adaptiveRollingCount
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      this.adaptiveRollingElapsed -= this.adaptiveRollingDurations[oldestIndex];
    } else {
      this.adaptiveRollingCount += 1;
    }

    this.adaptiveRollingDbs[this.adaptiveRollingWriteIndex] = db;
    this.adaptiveRollingDurations[this.adaptiveRollingWriteIndex] = duration;
    this.adaptiveRollingFloorEligible[this.adaptiveRollingWriteIndex] = false;
    this.adaptiveRollingWriteIndex = (this.adaptiveRollingWriteIndex + 1)
      % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
    this.adaptiveRollingElapsed += duration;

    while (this.adaptiveRollingCount > 0
      && this.adaptiveRollingElapsed > VAD_ADAPTIVE_ROLLING_WINDOW_DURATION_S) {
      const oldestIndex = (this.adaptiveRollingWriteIndex - this.adaptiveRollingCount
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      this.adaptiveRollingElapsed -= this.adaptiveRollingDurations[oldestIndex];
      this.adaptiveRollingCount -= 1;
    }
  }

  markLatestAdaptiveRollingFrameAsFloorEligible() {
    if (this.adaptiveRollingCount === 0) return;
    const latestIndex = (this.adaptiveRollingWriteIndex - 1
      + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
    this.adaptiveRollingFloorEligible[latestIndex] = true;
  }

  resetAdaptiveRollingWindow() {
    this.adaptiveRollingWriteIndex = 0;
    this.adaptiveRollingCount = 0;
    this.adaptiveRollingElapsed = 0;
    this.adaptiveRollingPercentileCache = null;
    this.adaptiveSignalPercentileCache = null;
  }

  adaptiveSignalPercentile() {
    if (this.adaptiveRollingCount === 0) return null;
    const values = [];
    for (let offset = 0; offset < this.adaptiveRollingCount; offset++) {
      const index = (this.adaptiveRollingWriteIndex - this.adaptiveRollingCount + offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      values.push(this.adaptiveRollingDbs[index]);
    }
    return this.percentile(values, VAD_ADAPTIVE_ROLLING_PERCENTILE);
  }

  adaptiveRollingPercentile() {
    if (this.adaptiveRollingCount === 0) return null;
    const values = [];
    for (let offset = 0; offset < this.adaptiveRollingCount; offset++) {
      const index = (this.adaptiveRollingWriteIndex - this.adaptiveRollingCount + offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      if (this.adaptiveRollingFloorEligible[index]) {
        values.push(this.adaptiveRollingDbs[index]);
      }
    }
    return values.length === 0
      ? null
      : this.percentile(values, VAD_ADAPTIVE_ROLLING_PERCENTILE);
  }

  adaptiveRollingMaxDb(coverSeconds) {
    if (this.adaptiveRollingCount === 0) return null;
    let maximum = -Infinity;
    let coveredSeconds = 0;
    for (let offset = 0; offset < this.adaptiveRollingCount; offset++) {
      const index = (this.adaptiveRollingWriteIndex - 1 - offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      maximum = Math.max(maximum, this.adaptiveRollingDbs[index]);
      coveredSeconds += this.adaptiveRollingDurations[index];
      if (coveredSeconds > coverSeconds) break;
    }
    return maximum;
  }

  adaptiveRollingMinDb(coverSeconds) {
    if (this.adaptiveRollingCount === 0) return null;
    let minimum = Infinity;
    let coveredSeconds = 0;
    for (let offset = 0; offset < this.adaptiveRollingCount; offset++) {
      const index = (this.adaptiveRollingWriteIndex - 1 - offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      minimum = Math.min(minimum, this.adaptiveRollingDbs[index]);
      coveredSeconds += this.adaptiveRollingDurations[index];
      if (coveredSeconds > coverSeconds) break;
    }
    return minimum;
  }

  adaptiveRollingAdjacentStepDb() {
    if (this.adaptiveRollingCount < 2) return null;
    const currentIndex = (this.adaptiveRollingWriteIndex - 1
      + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
    const previousIndex = (this.adaptiveRollingWriteIndex - 2
      + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
    return Math.abs(this.adaptiveRollingDbs[currentIndex] - this.adaptiveRollingDbs[previousIndex]);
  }

  adaptiveQuietShapeSpreads(silenceThresholdDb) {
    if (this.adaptiveRollingCount === 0) {
      return { dynamicsSpreadDb: null, shortSpreadDb: null, adjacentStepDb: null };
    }
    const quietValues = [];
    let adjacentStepDb = null;
    let newerFrameDb = null;
    let coveredSeconds = 0;
    for (let offset = 0; offset < this.adaptiveRollingCount; offset += 1) {
      const index = (this.adaptiveRollingWriteIndex - 1 - offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      const frameDb = this.adaptiveRollingDbs[index];
      if (frameDb >= silenceThresholdDb) break;
      if (newerFrameDb !== null) {
        const stepDb = Math.abs(newerFrameDb - frameDb);
        if (adjacentStepDb === null) adjacentStepDb = stepDb;
        // Do not let modulation before an abrupt transition keep settled quiet speech-shaped.
        if (stepDb >= VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB) break;
      }
      quietValues.push(frameDb);
      newerFrameDb = frameDb;
      coveredSeconds += this.adaptiveRollingDurations[index];
      if (coveredSeconds > VAD_SPEECH_SHAPE_WINDOW_S) break;
    }
    if (quietValues.length === 0) {
      return { dynamicsSpreadDb: null, shortSpreadDb: null, adjacentStepDb: null };
    }
    const maximum = Math.max(...quietValues);
    const minimum = Math.min(...quietValues);
    return {
      dynamicsSpreadDb: maximum - this.percentile(quietValues, VAD_ADAPTIVE_ROLLING_PERCENTILE),
      shortSpreadDb: maximum - minimum,
      adjacentStepDb,
    };
  }

  adaptiveRollingPercentileAtLeast(floorDb) {
    let eligibleCount = 0;
    for (let offset = 0; offset < this.adaptiveRollingCount; offset++) {
      const index = (this.adaptiveRollingWriteIndex - this.adaptiveRollingCount + offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      if (this.adaptiveRollingFloorEligible[index]) eligibleCount += 1;
    }
    if (eligibleCount === 0) return false;

    const position = VAD_ADAPTIVE_ROLLING_PERCENTILE * (eligibleCount - 1);
    const lowerIndex = Math.floor(position);
    const upperIndex = Math.min(lowerIndex + 1, eligibleCount - 1);
    let belowCount = 0;
    let maximumBelow = -Infinity;
    let minimumAtOrAbove = Infinity;

    for (let offset = 0; offset < this.adaptiveRollingCount; offset++) {
      const index = (this.adaptiveRollingWriteIndex - this.adaptiveRollingCount + offset
        + VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY) % VAD_ADAPTIVE_ROLLING_WINDOW_CAPACITY;
      if (!this.adaptiveRollingFloorEligible[index]) continue;
      const value = this.adaptiveRollingDbs[index];
      if (value < floorDb) {
        belowCount += 1;
        maximumBelow = Math.max(maximumBelow, value);
      } else {
        minimumAtOrAbove = Math.min(minimumAtOrAbove, value);
      }
    }

    if (belowCount <= lowerIndex) return true;
    if (belowCount > upperIndex) return false;
    if (upperIndex === lowerIndex) return false;
    const fraction = position - lowerIndex;
    return maximumBelow + fraction * (minimumAtOrAbove - maximumBelow) >= floorDb;
  }

  percentile(values, percentile) {
    const sortedValues = [...values].sort((a, b) => a - b);
    if (sortedValues.length === 0) return 0;
    if (sortedValues.length === 1) return sortedValues[0];
    const position = percentile * (sortedValues.length - 1);
    const lowerIndex = Math.floor(position);
    const upperIndex = Math.min(lowerIndex + 1, sortedValues.length - 1);
    const fraction = position - lowerIndex;
    return sortedValues[lowerIndex]
      + fraction * (sortedValues[upperIndex] - sortedValues[lowerIndex]);
  }

  refreshAdaptiveOutput() {
    const thresholds = this.adaptiveThresholds(this.floorDb);
    this.lastOutput = {
      ...this.lastOutput,
      thresholdDb: thresholds.strongThresholdDb,
      continuationThresholdDb: thresholds.continuationThresholdDb,
      silenceThresholdDb: thresholds.silenceThresholdDb,
      floorDb: this.floorDb,
      floorConverged: this.coldStartConverged,
      dynamicsSpreadDb: this.lastOutput.dynamicsSpreadDb,
      shortSpreadDb: this.lastOutput.shortSpreadDb,
      highBandRatioDb: this.lastOutput.highBandRatioDb,
      isLoudRegime: this.isLoudRegime,
      didReanchor: false,
      didCompletePriming: false,
      primingDurationSeconds: this.adaptivePrimingElapsed,
      primingEndedAtCap: false,
    };
  }

  adaptiveThresholds(floorDb) {
    if (this.isLoudRegime) {
      const strongDelta = Math.min(this.effectiveAdaptiveDeltaDb, this.config.loudStrongDeltaDb);
      const continuationDelta = Math.min(
        this.effectiveAdaptiveContinuationDeltaDb,
        this.config.loudContinuationDeltaDb,
      );
      const silenceDelta = Math.min(this.effectiveSilenceDeltaDb, this.config.loudSilenceDeltaDb);
      const strongThresholdDb = Math.max(floorDb + strongDelta, this.effectiveAbsoluteSpeechFloorDb);
      const continuationThresholdDb = Math.min(
        Math.max(floorDb + continuationDelta, this.effectiveAbsoluteSpeechFloorDb),
        strongThresholdDb - 1,
      );
      return {
        strongThresholdDb,
        continuationThresholdDb,
        silenceThresholdDb: Math.min(floorDb + silenceDelta, 5, continuationThresholdDb - 1),
      };
    }
    return {
      strongThresholdDb: Math.max(
        floorDb + this.effectiveAdaptiveDeltaDb,
        this.effectiveAbsoluteSpeechFloorDb,
      ),
      continuationThresholdDb: Math.max(
        floorDb + this.effectiveAdaptiveContinuationDeltaDb,
        this.effectiveAbsoluteSpeechFloorDb,
      ),
      silenceThresholdDb: floorDb + this.effectiveSilenceDeltaDb,
    };
  }

  classify(
    frameDb,
    strongThresholdDb,
    continuationThresholdDb,
    silenceThresholdDb,
    dynamicsSpreadDb = null,
    shortSpreadDb = null,
    adjacentStepDb = null,
  ) {
    let evidence;
    let speechShaped;
    this.whisperModulationObserved = false;
    if (frameDb >= strongThresholdDb) {
      evidence = 'strong';
      speechShaped = isSpeechShaped({
        dynamicsSpreadDb,
        shortSpreadDb,
        flatSpreadDb: this.effectiveFlatSpreadDb,
        adjacentStepDb,
        allowWindBoundaryStep: true,
      });
    } else if (frameDb >= continuationThresholdDb) {
      evidence = 'continuing';
      speechShaped = isSpeechShaped({
        dynamicsSpreadDb,
        shortSpreadDb,
        flatSpreadDb: this.effectiveFlatSpreadDb,
        adjacentStepDb,
        allowWindBoundaryStep: true,
      });
    } else if (frameDb < silenceThresholdDb) {
      const quietShapeSpreads = this.adaptiveQuietShapeSpreads(silenceThresholdDb);
      const temporalShape = isSpeechShaped({
        dynamicsSpreadDb: quietShapeSpreads.dynamicsSpreadDb,
        shortSpreadDb: quietShapeSpreads.shortSpreadDb,
        flatSpreadDb: this.effectiveFlatSpreadDb,
        adjacentStepDb: quietShapeSpreads.adjacentStepDb,
      });
      const highBandWhisper = this.frameHighBandRatioDb !== null
        && this.frameHighBandRatioDb >= this.effectiveWhisperHighBandRatioDb;
      const modulatedWhisper = highBandWhisper
        && (quietShapeSpreads.shortSpreadDb ?? 0) >= this.config.whisperModulationSpreadDb
        && (quietShapeSpreads.adjacentStepDb ?? Infinity)
          < VAD_ADAPTIVE_END_PENDING_WIND_DISPERSION_DB;
      this.whisperModulationObserved = modulatedWhisper;
      // Carry a syllabic HF witness briefly across valleys, not across steady hiss.
      const recentWhisperContext = highBandWhisper
        && this.frameWithinUtteranceContext
        && this.whisperSpeechContextRemainingSeconds > 0;
      speechShaped = temporalShape || modulatedWhisper || recentWhisperContext;
      evidence = 'silence';
    } else {
      evidence = 'ambiguous';
      speechShaped = isSpeechShaped({
        dynamicsSpreadDb,
        shortSpreadDb,
        flatSpreadDb: this.effectiveFlatSpreadDb,
        adjacentStepDb,
        allowWindBoundaryStep: true,
      });
    }
    return {
      evidence,
      speechShaped,
      strongThresholdDb,
      continuationThresholdDb,
      silenceThresholdDb,
    };
  }

  clampFloor(floor) {
    return Math.min(Math.max(floor, VAD_FLOOR_MIN_DB), VAD_FLOOR_MAX_DB);
  }

  emit({
    evidence,
    isSpeech,
    thresholdDb,
    strongThresholdDb,
    continuationThresholdDb,
    silenceThresholdDb,
    floorDb,
    floorConverged = false,
    dynamicsSpreadDb = null,
    shortSpreadDb = null,
    speechShaped = false,
    isLoudRegime = this.isLoudRegime,
    didReanchor = false,
    didCompletePriming = false,
    primingDurationSeconds = 0,
    primingEndedAtCap = false,
  }) {
    this.lastOutput = {
      isSpeech,
      evidence,
      thresholdDb: thresholdDb ?? strongThresholdDb,
      continuationThresholdDb,
      silenceThresholdDb,
      floorDb,
      floorConverged,
      dynamicsSpreadDb,
      shortSpreadDb,
      highBandRatioDb: this.frameHighBandRatioDb,
      speechShaped,
      isLoudRegime,
      didReanchor,
      didCompletePriming,
      primingDurationSeconds,
      primingEndedAtCap,
    };
    return { ...this.lastOutput };
  }
}
