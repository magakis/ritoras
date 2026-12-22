import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  DEFAULT_SESSION_CONFIG,
  framesFromWav,
  normalizeConfig,
  replaySession,
  SHIPPING_SESSION_CONFIG,
} from '../bin/replay-vad.mjs';
import { recordedSileroDecision } from '../lib/silero-evidence.mjs';

const PAIRED_THRESHOLDS = { sileroStartThreshold: 0.45, sileroStopThreshold: 0.30 };

function pairedConfig(vadSource = 'test') {
  return { ...SHIPPING_SESSION_CONFIG, ...PAIRED_THRESHOLDS, vadSource };
}

function telemetryFrame(q, sourceStartSample, sourceEndSample, pair = { pr: 0.1, pm: 0.1 }) {
  return {
    t: 'f',
    q,
    dt: (sourceEndSample - sourceStartSample) / 16_000,
    sourceStartSample,
    sourceEndSample,
    ...pair,
  };
}

function tone(sampleCount, amplitude = 0.2) {
  return Float64Array.from({ length: sampleCount }, (_, index) => amplitude * Math.sin(index / 7));
}

function pairedSession(frames, config = pairedConfig()) {
  return { frames, events: [], config, configIsTelemetry: true };
}

describe('Recorded Silero decision replay', () => {
  it('classifies the recorded smoothed pm and ignores a disagreeing raw pr', () => {
    const quietSmoothed = recordedSileroDecision({ pr: 0.9, pm: 0.1 }, PAIRED_THRESHOLDS);
    const loudSmoothed = recordedSileroDecision({ pr: 0.1, pm: 0.9 }, PAIRED_THRESHOLDS);

    assert.equal(quietSmoothed.evidence, 'silence');
    assert.equal(quietSmoothed.smoothedProbability, 0.1);
    assert.equal(quietSmoothed.rawProbability, 0.9);
    assert.equal(loudSmoothed.evidence, 'strong');
  });

  it('applies the recorded start and stop thresholds inclusively', () => {
    const evidenceAt = pm => recordedSileroDecision({ pr: 0.5, pm }, PAIRED_THRESHOLDS).evidence;

    assert.equal(evidenceAt(0.45), 'strong');
    assert.equal(evidenceAt(0.44), 'continuing');
    assert.equal(evidenceAt(0.30), 'continuing');
    assert.equal(evidenceAt(0.29), 'silence');
  });

  it('refuses invalid recorded pairs instead of guessing', () => {
    for (const pair of [
      { pr: 0.2, pm: Number.NaN },
      { pr: 0.2, pm: 1.2 },
      { pr: -0.1, pm: 0.2 },
      { pr: undefined, pm: 0.2 },
      { pr: 0.2, pm: undefined },
    ]) {
      assert.equal(recordedSileroDecision(pair, PAIRED_THRESHOLDS), null, JSON.stringify(pair));
    }
  });
});

describe('Paired model WAV framing', () => {
  it('splits each callback into 320-sample slices with a remainder tail', () => {
    const wav = { sampleRate: 16_000, samples: tone(800) };
    const [frame] = framesFromWav(wav, [telemetryFrame(0, 0, 800)], { ...DEFAULT_SESSION_CONFIG, vadSource: 'test' });

    assert.deepEqual(frame.adaptiveSubframes.map(slice => slice.sampleCount), [320, 320, 160]);
  });

  it('adds no remainder slice when the callback is a multiple of 320 samples', () => {
    const wav = { sampleRate: 16_000, samples: tone(640) };
    const [frame] = framesFromWav(wav, [telemetryFrame(0, 0, 640)], { ...DEFAULT_SESSION_CONFIG, vadSource: 'adaptive' });

    assert.deepEqual(frame.adaptiveSubframes.map(slice => slice.sampleCount), [320, 320]);
  });

  it('keeps quiet PCM at the dB floor without NaN and keeps the raw samples', () => {
    const wav = { sampleRate: 16_000, samples: new Float64Array(640) };
    const [frame] = framesFromWav(wav, [telemetryFrame(0, 0, 640)], { ...DEFAULT_SESSION_CONFIG, vadSource: 'test' });

    assert.equal(frame.db, -100);
    assert.equal(frame.hbr, -100);
    assert.ok(frame.adaptiveSubframes.every(slice => slice.frameDb === -100 && slice.highBandRatioDb === -100));
    assert.equal(frame.rawSamples.length, 640);
    assert.ok(frame.rawSamples.every(sample => sample === 0));
  });

  it('adds no model-only fields to DSP frames', () => {
    const wav = { sampleRate: 16_000, samples: tone(800) };
    const [frame] = framesFromWav(wav, [telemetryFrame(0, 0, 800)], { ...DEFAULT_SESSION_CONFIG, vadSource: 'dsp' });

    assert.equal(frame.adaptiveSubframes, undefined);
    assert.equal(frame.rawSamples, undefined);
  });
});

describe('Paired model replay gate', () => {
  it('replays a complete Test session from its recorded decisions', () => {
    const wav = { sampleRate: 16_000, samples: tone(1600) };
    const session = pairedSession([
      telemetryFrame(0, 0, 800, { pr: 0.9, pm: 0.1 }),
      telemetryFrame(1, 800, 1600, { pr: 0.1, pm: 0.9 }),
    ]);

    const replay = replaySession(session, { ...pairedConfig() }, { fromWav: wav, compare: false });

    assert.notEqual(replay.status, 'unsupported_skipped');
    assert.equal(replay.frames.length, 2);
  });

  it('keeps the skip for each refusal case', () => {
    const wav = { sampleRate: 16_000, samples: tone(1600) };
    const refusals = [
      { name: 'an invalid pair', frames: [telemetryFrame(0, 0, 800), telemetryFrame(1, 800, 1600, { pr: 0.1, pm: 1.5 })], options: { fromWav: wav }, reason: /valid recorded Silero pair/ },
      { name: 'a source-range gap', frames: [telemetryFrame(0, 0, 800), telemetryFrame(1, 900, 1600)], options: { fromWav: wav }, reason: /contiguity/ },
      { name: 'no WAV audio', frames: [telemetryFrame(0, 0, 800), telemetryFrame(1, 800, 1600)], options: {}, reason: /--from-wav/ },
      { name: 'a WAV shorter than the ranges', frames: [telemetryFrame(0, 0, 800), telemetryFrame(1, 800, 2400)], options: { fromWav: wav }, reason: /shorter than/ },
    ];

    for (const refusal of refusals) {
      const replay = replaySession(pairedSession(refusal.frames), { ...pairedConfig() }, { compare: false, ...refusal.options });

      assert.equal(replay.status, 'unsupported_skipped', refusal.name);
      assert.match(replay.reason, refusal.reason, refusal.name);
      assert.match(replay.reason, /cannot be replayed by the DSP-only/, refusal.name);
    }
  });
});


function makeSession(config, frames) {
  return {
    frames,
    events: [],
    config,
    configIsTelemetry: false,
  };
}

describe('Silero VAD replay handling', () => {
  it('skips sessions configured for Silero and preserves its replay settings', () => {
    const config = {
      ...SHIPPING_SESSION_CONFIG,
      vadSource: 'silero',
      sileroStartThreshold: 0.80,
      sileroStopThreshold: 0.70,
      sileroSmoothingSteps: 1,
    };
    const session = makeSession(config, [{ t: 'f', q: 0, dt: 0.01, db: -80 }]);
    const normalized = normalizeConfig(config);

    assert.equal(normalized.config.vadSource, 'silero');
    assert.equal(normalized.config.sileroStartThreshold, 0.80);
    assert.equal(normalized.config.sileroStopThreshold, 0.70);
    assert.equal(normalized.config.sileroSmoothingSteps, 1);
    assert.equal(normalized.recorderConfig.vadSource, 'silero');
    assert.equal(normalized.recorderConfig.sileroStartThreshold, 0.80);
    assert.equal(normalized.recorderConfig.sileroStopThreshold, 0.70);
    assert.equal(normalized.recorderConfig.sileroSmoothingSteps, 1);

    const replay = replaySession(session, config, { compare: false });

    assert.equal(replay.status, 'unsupported_skipped');
    assert.match(replay.reason, /Silero-sourced sessions/);
  });

  it('skips sessions whose frames contain Silero probability telemetry', () => {
    const session = makeSession({ ...SHIPPING_SESSION_CONFIG }, [
      { t: 'f', q: 0, dt: 0.01, db: -80, pr: 0.50, pm: 0.50 },
    ]);

    const replay = replaySession(session, session.config, { compare: false });

    assert.equal(replay.status, 'unsupported_skipped');
    assert.match(replay.reason, /Silero-sourced sessions/);
  });

  it('replays a DSP session normally', () => {
    const config = { ...SHIPPING_SESSION_CONFIG, vadSource: 'dsp' };
    const session = makeSession(config, [{ t: 'f', q: 0, dt: 0.01, db: -80 }]);

    const replay = replaySession(session, config, { compare: false });

    assert.notEqual(replay.status, 'unsupported_skipped');
    assert.equal(replay.frames.length, 1);
    assert.ok(replay.metrics);
  });
});

describe('Adaptive VAD replay handling', () => {
  it('keeps adaptive as its own source and maps unknown sources to DSP', () => {
    const adaptive = normalizeConfig({ ...SHIPPING_SESSION_CONFIG, vadSource: 'adaptive' });
    const unknown = normalizeConfig({ ...SHIPPING_SESSION_CONFIG, vadSource: 'bogus' });

    assert.equal(adaptive.recorderConfig.vadSource, 'adaptive');
    assert.equal(unknown.recorderConfig.vadSource, 'dsp');
  });

  it('skips adaptive sessions even without Silero probability telemetry', () => {
    const config = { ...SHIPPING_SESSION_CONFIG, vadSource: 'adaptive' };
    const session = makeSession(config, [{ t: 'f', q: 0, dt: 0.01, db: -80 }]);

    const replay = replaySession(session, config, { compare: false });

    assert.equal(replay.status, 'unsupported_skipped');
    assert.match(replay.reason, /Adaptive-sourced sessions/);
  });

  it('skips sessions that fell back from adaptive to DSP instead of replaying them as DSP', () => {
    const config = {
      ...SHIPPING_SESSION_CONFIG,
      vadSource: 'adaptive',
      effectiveVADSource: 'adaptive_fallback_dsp',
    };
    const session = makeSession(config, [{ t: 'f', q: 0, dt: 0.01, db: -80 }]);

    const replay = replaySession(session, config, { compare: false });

    assert.equal(replay.status, 'unsupported_skipped');
    assert.match(replay.reason, /Adaptive-sourced sessions/);
  });
});
