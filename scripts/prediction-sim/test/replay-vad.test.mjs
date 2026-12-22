import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { makeRecorderHarness } from '../lib/recorder-sim.mjs';
import {
  computeLabelMetrics,
  compareDecisionParity,
  decodeWav,
  dcCorrectedRMS,
  dbFromSamples,
  expandSweep,
  parseSession,
  parseArgs,
  normalizeConfig,
  SHIPPING_SESSION_CONFIG,
  replaySession,
} from '../bin/replay-vad.mjs';
import { dbFromRms } from '../lib/vad-gate.mjs';

function serializeRecords(records) {
  return `${records.map(record => JSON.stringify(record)).join('\n')}\n`;
}

function collectSession(frameDbs, options = {}) {
  const records = [];
  const harness = makeRecorderHarness({
    gateConfig: { mode: 'static', staticRms: 0.025 },
    endpointConfig: {
      onsetMs: 70,
      endEvidenceMs: 100,
      endpointSilenceMs: 300,
      resumeMs: 120,
      ambiguousRescueMs: 320,
    },
    ...options,
    onFrame: record => records.push(record),
    onEvent: record => records.push(record),
  });
  for (const db of frameDbs) harness.drive(db);
  harness.end();
  return parseSession(serializeRecords(records));
}

function makeWav({ audioFormat, channels, sampleRate = 16000, samples }) {
  const bitsPerSample = audioFormat === 3 ? 32 : 16;
  const bytesPerSample = bitsPerSample / 8;
  const blockAlign = channels * bytesPerSample;
  const data = Buffer.alloc(samples.length * blockAlign);
  samples.forEach((frame, frameIndex) => {
    const values = Array.isArray(frame) ? frame : Array(channels).fill(frame);
    for (let channel = 0; channel < channels; channel += 1) {
      const offset = frameIndex * blockAlign + channel * bytesPerSample;
      if (audioFormat === 3) data.writeFloatLE(values[channel], offset);
      else data.writeInt16LE(Math.round(values[channel] * 32768), offset);
    }
  });
  const fmt = Buffer.alloc(16);
  fmt.writeUInt16LE(audioFormat, 0);
  fmt.writeUInt16LE(channels, 2);
  fmt.writeUInt32LE(sampleRate, 4);
  fmt.writeUInt32LE(sampleRate * blockAlign, 8);
  fmt.writeUInt16LE(blockAlign, 12);
  fmt.writeUInt16LE(bitsPerSample, 14);
  const header = Buffer.alloc(12);
  header.write('RIFF', 0, 4, 'ascii');
  header.write('WAVE', 8, 4, 'ascii');
  const fmtHeader = Buffer.alloc(8);
  fmtHeader.write('fmt ', 0, 4, 'ascii');
  fmtHeader.writeUInt32LE(fmt.length, 4);
  const dataHeader = Buffer.alloc(8);
  dataHeader.write('data', 0, 4, 'ascii');
  dataHeader.writeUInt32LE(data.length, 4);
  const result = Buffer.concat([header, fmtHeader, fmt, dataHeader, data]);
  result.writeUInt32LE(result.length - 8, 4);
  return result;
}

describe('VAD replay', () => {
  it('keeps an explicit endpoint silence override ahead of the default alias', () => {
    const session = parseSession(serializeRecords([{
      t: 'ev',
      k: 'session_start',
      c: { mode: 'adaptive', endpointSilenceMs: 1900 },
    }]));

    assert.equal(session.config.endpointSilenceMs, 1900);
    assert.equal(session.config.silenceMs, 1900);
    assert.equal(normalizeConfig(session.config).config.endpointSilenceMs, 1900);
    assert.equal(normalizeConfig({ silenceMs: 450 }).config.endpointSilenceMs, 450);
  });

  it('flags default-based replay when session telemetry has no effective config', () => {
    const session = parseSession(serializeRecords([
      { t: 'f', q: 0, dt: 0.01, db: -80 },
    ]));
    const replay = replaySession(session, session.config);

    assert.equal(session.configIsTelemetry, false);
    assert.ok(replay.decisionParity.knownDivergences.some(item => (
      item.reason.includes('lacks effective VAD configuration')
    )));
  });

  it('clamps reset and decay knobs through the replay configuration path', () => {
    const normalized = normalizeConfig({
      ...SHIPPING_SESSION_CONFIG,
      utteranceRelativeResetEnabled: true,
      utteranceResetMarginDb: 30,
      utteranceEstablishMs: 10,
      utteranceLevelDescentDbPerSec: 4,
      utteranceLevelDescentCapDb: 30,
      utteranceLevelRaiseSustainMs: 2_000,
      endpointAmbiguousRescueMs: 500,
      ambiguousDecayGraceMs: 50,
      ambiguousDecayRate: 1.5,
    });

    assert.equal(normalized.config.utteranceRelativeResetEnabled, true);
    assert.equal(normalized.config.utteranceResetMarginDb, 24);
    assert.equal(normalized.config.utteranceEstablishMs, 250);
    assert.equal(normalized.config.utteranceLevelDescentDbPerSec, 3);
    assert.equal(normalized.config.utteranceLevelDescentCapDb, 24);
    assert.equal(normalized.config.utteranceLevelRaiseSustainMs, 250);
    assert.equal(normalized.config.ambiguousDecayGraceMs, 500);
    assert.equal(normalized.config.ambiguousDecayRate, 1);
    assert.equal(normalized.endpoint.configuration.ambiguousDecayEnabled, true);
  });

  it('keeps establishment and seed-support dwell compatible for both clamp boundaries', () => {
    for (const { establishMs, raiseSustainMs } of [
      { establishMs: 250, raiseSustainMs: 300 },
      { establishMs: 500, raiseSustainMs: 1_000 },
    ]) {
      const normalized = normalizeConfig({
        ...SHIPPING_SESSION_CONFIG,
        utteranceRelativeResetEnabled: true,
        utteranceEstablishMs: establishMs,
        utteranceLevelRaiseSustainMs: raiseSustainMs,
      });
      const expectedSustainMs = Math.min(establishMs, raiseSustainMs);
      assert.equal(normalized.config.utteranceLevelRaiseSustainMs, expectedSustainMs);

      const harness = makeRecorderHarness({
        frameMs: 10,
        endpointSilenceMs: 2_000,
        endpointConfig: normalized.endpoint.configuration,
        endpointMachineEnabled: normalized.config.endpointMachineEnabled,
        utteranceRelativeResetEnabled: normalized.config.utteranceRelativeResetEnabled,
        minChunkSamples: 0,
        minSpeechSamples: 0,
        recorderConfig: normalized.recorderConfig,
        gateConfig: { mode: 'static', staticRms: 0.01 },
      });
      for (let index = 0; index < 100; index += 1) harness.drive(-25);

      assert.equal(harness.utteranceReferenceEstablished, true);
      assert.ok(harness.utteranceEstablishEvidenceSamples / 16 <= 1_000);
      assert.equal(harness.utteranceEstablishSamples / 16, establishMs);
      assert.equal(harness.utteranceLevelRaiseSustainSamples / 16, expectedSustainMs);
      assert.equal(harness.sessionConfig.utteranceEstablishMs, establishMs);
      assert.equal(harness.sessionConfig.utteranceLevelRaiseSustainMs, expectedSustainMs);
      const strippedSpeech = harness.drive(-43);
      assert.equal(harness.endpoint.state, 'speechActive');
      assert.equal(strippedSpeech.frameRecord.uq, 'stripped');
      assert.equal(strippedSpeech.endpointEvidence, 'ambiguous');
    }
  });

  it('reports KD-3 for PCM16 WAV replay and tags near-threshold mismatches', () => {
    const samples = Array.from({ length: 160 }, (_, index) => (
      index % 2 === 0 ? 0.0255 : -0.0255
    ));
    const wav = decodeWav(makeWav({ audioFormat: 1, channels: 1, samples }));
    const config = { ...SHIPPING_SESSION_CONFIG, mode: 'static', analysisHpfEnabled: false };
    const session = {
      frames: [{ t: 'f', q: 0, dt: 0.01, db: -32, sourceStartSample: 0, sourceEndSample: 160 }],
      events: [{
        t: 'ev',
        k: 'emit',
        r: 'endpoint',
        sourceStartSample: 0,
        sourceEndSample: 160,
      }],
      config,
      configIsTelemetry: false,
    };

    const replay = replaySession(session, config, { fromWav: wav });
    const report = JSON.parse(JSON.stringify(replay));
    const divergence = report.knownDivergences.find(item => item.id === 'KD-3');

    assert.ok(divergence);
    assert.match(divergence.cause, /Float32→PCM16 round-toward-zero/);
    assert.match(divergence.attributionHeuristic, /heuristic/i);
    assert.ok(report.decisionParity.knownDivergences.some(item => item.id === 'KD-3'));
    assert.ok(Math.abs(report.frames[0].db - report.frames[0].th) <= 1.0);
    assert.equal(report.decisionParity.mismatches[0].kd, 'KD-3');
  });

  it('cascades KD-3 to count differences only when every other mismatch is attributed', () => {
    const replayFrames = [
      { sourceStartSample: 0, sourceEndSample: 160, db: -32, th: -32, st: -38 },
      { sourceStartSample: 160, sourceEndSample: 320, db: -20, th: -32, st: -38 },
      { sourceStartSample: 320, sourceEndSample: 480, db: -20, th: -32, st: -38 },
      { sourceStartSample: 480, sourceEndSample: 640, db: -20, th: -32, st: -38 },
    ];
    const recordedEvents = [
      { k: 'emit', r: 'original', sourceStartSample: 0, sourceEndSample: 160 },
      { k: 'emit', r: 'legacy', s0: 10, s1: 20 },
      { k: 'emit', r: 'stable', sourceStartSample: 320, sourceEndSample: 480 },
      { k: 'emit', r: 'extra', sourceStartSample: 480, sourceEndSample: 640 },
    ];
    const replayEvents = [
      { k: 'emit', r: 'replayed', sourceStartSample: 0, sourceEndSample: 160 },
      { k: 'emit', r: 'legacy-replayed', sourceStartSample: 180, sourceEndSample: 340 },
      { k: 'emit', r: 'stable', sourceStartSample: 320, sourceEndSample: 480 },
    ];
    const attributed = compareDecisionParity(recordedEvents, replayEvents, [{ dt: 0.01 }], {
      pcm16Source: true,
      replayFrames,
    });
    const countMismatch = attributed.mismatches.find(item => (
      item.reason === 'decision count differs'
    ));

    assert.equal(attributed.mismatches[0].kd, 'KD-3');
    assert.ok(attributed.knownDivergences.some(item => (
      item.decision === 1 && item.category === 'legacy_coordinates'
    )));
    assert.equal(countMismatch.kd, 'KD-3');
    assert.equal(attributed.knownDivergences[0].cascadeAttributionRule.includes(
      'downstream cascade of near-threshold flips',
    ), true);

    const unattributed = compareDecisionParity([
      { k: 'emit', r: 'original', sourceStartSample: 0, sourceEndSample: 160 },
      { k: 'emit', r: 'unexplained', sourceStartSample: 160, sourceEndSample: 320 },
      { k: 'emit', r: 'extra', sourceStartSample: 320, sourceEndSample: 480 },
    ], [
      { k: 'emit', r: 'replayed', sourceStartSample: 0, sourceEndSample: 160 },
      { k: 'emit', r: 'different', sourceStartSample: 160, sourceEndSample: 320 },
    ], [{ dt: 0.01 }], {
      pcm16Source: true,
      replayFrames: [
        ...replayFrames.slice(0, 2),
        { ...replayFrames[2], db: -32 },
      ],
    });
    const unexplainedCountMismatch = unattributed.mismatches.find(item => (
      item.reason === 'decision count differs'
    ));

    assert.equal(unattributed.mismatches[0].kd, 'KD-3');
    assert.equal(unattributed.mismatches[1].kd, undefined);
    assert.equal(unexplainedCountMismatch.kd, undefined);

    const noKd3Evidence = compareDecisionParity([
      { k: 'emit', r: 'extra', sourceStartSample: 0, sourceEndSample: 160 },
    ], [], [{ dt: 0.01 }], {
      pcm16Source: true,
      replayFrames: [{
        sourceStartSample: 0,
        sourceEndSample: 160,
        db: -20,
        th: -32,
        st: -38,
      }],
    });

    assert.equal(noKd3Evidence.mismatches[0].reason, 'decision count differs');
    assert.equal(noKd3Evidence.mismatches[0].kd, undefined);
  });

  it('parses the recorded 2026-10-24 session from the fixture JSONL convention', () => {
    const session = parseSession(fs.readFileSync(new URL(
      '../fixtures/vad-telemetry/20261024-124619/session.jsonl',
      import.meta.url,
    ), 'utf8'));

    assert.equal(session.frames.length, 119);
    assert.equal(session.frames[50].q, 50);
    assert.equal(session.frames[50].e, 'continuing');
    assert.equal(session.frames[50].es, 'idle');
    assert.equal(session.frames[50].d, 'none');
    assert.equal(session.config.endpointSilenceMs, 1900);
    assert.equal(session.events.some(event => event.k === 'stop_flush'), true);
  });

  it('accepts WAV-only invocation and pins shipping session defaults', () => {
    const options = parseArgs(['audio.wav', '--from-wav', '--labels-file', 'speech.txt']);
    assert.strictEqual(options.wavPath, 'audio.wav');
    assert.strictEqual(options.sessionPath, null);
    assert.strictEqual(options.labelsFile, 'speech.txt');
    assert.strictEqual(SHIPPING_SESSION_CONFIG.mode, 'adaptive');
    assert.strictEqual(makeRecorderHarness().utteranceRelativeResetEnabled, true);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.endpointSilenceMs, 700);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.silenceMs, 700);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.utteranceRelativeResetEnabled, true);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.utteranceResetMarginDb, 12);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.utteranceEstablishMs, 500);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.utteranceLevelDescentDbPerSec, 1);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.utteranceLevelDescentCapDb, 8);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.utteranceLevelRaiseSustainMs, 300);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.ambiguousDecayGraceMs, 800);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.ambiguousDecayRate, 0.75);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.maxNoiseSec, 6);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.vadSilenceFilteringEnabled, false);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.vadSilenceFilteringPreRollMs, 500);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.minSpeechMs, 300);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.minChunkMs, 300);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.loudRegimeEnabled, true);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.loudStrongDeltaDb, 7);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.loudContinuationDeltaDb, 3);
    assert.strictEqual(SHIPPING_SESSION_CONFIG.loudSilenceDeltaDb, 2);
    assert.strictEqual(Object.hasOwn(SHIPPING_SESSION_CONFIG, 'endpointPreRollMs'), false);
    assert.strictEqual(Object.hasOwn(SHIPPING_SESSION_CONFIG, 'loudLatchMs'), false);
  });
  it('records emitted chunk span and the endpoint state at the emission decision', () => {
    const events = [];
    const harness = makeRecorderHarness({
      gateConfig: { mode: 'static', staticRms: 0.025 },
      endpointConfig: {
        onsetMs: 70,
        endEvidenceMs: 100,
        endpointSilenceMs: 300,
        resumeMs: 120,
        ambiguousRescueMs: 320,
      },
      onEvent: event => events.push(event),
    });
    for (const db of [
      ...Array(20).fill(-80),
      ...Array(30).fill(-20),
      ...Array(50).fill(-80),
    ]) harness.drive(db);

    const emitted = events.find(event => event.k === 'emit');
    assert.ok(emitted !== undefined);
    assert.equal(emitted.es, 'endPending');
    assert.ok(Number.isFinite(emitted.s0));
    assert.ok(Number.isFinite(emitted.s1));
    assert.ok(emitted.s0 >= 0);
    assert.ok(emitted.s1 > emitted.s0);
    assert.ok(Math.abs(emitted.s1 - emitted.s0 - emitted.n / 16) < 1e-9);
  });

  it('records stop-flush span and pre-reset endpoint state on flush events', () => {
    const events = [];
    const harness = makeRecorderHarness({
      gateConfig: { mode: 'static', staticRms: 0.025 },
      endpointConfig: { onsetMs: 70 },
      onEvent: event => events.push(event),
    });
    for (const db of [...Array(20).fill(-80), ...Array(30).fill(-20)]) harness.drive(db);
    harness.flush();

    const stopFlush = events.find(event => event.k === 'stop_flush');
    const emitted = events.find(event => event.k === 'emit');
    assert.ok(stopFlush !== undefined);
    assert.ok(emitted !== undefined);
    assert.equal(stopFlush.es, 'speechActive');
    assert.equal(emitted.es, 'speechActive');
    assert.ok(Number.isFinite(stopFlush.s0));
    assert.ok(Number.isFinite(stopFlush.s1));
    assert.ok(Math.abs(stopFlush.s1 - stopFlush.s0 - stopFlush.n / 16) < 1e-9);
  });

  it('round-trips recorder telemetry with zero divergence', () => {
    const source = collectSession([
      ...Array(20).fill(-80),
      ...Array(30).fill(-20),
      ...Array(50).fill(-80),
    ]);
    const replay = replaySession(source, source.config);

    assert.equal(replay.divergence.mismatchCount, 0);
    assert.equal(replay.divergence.fieldMismatchCount, 0);
    assert.equal(replay.divergence.comparedFrameCount, source.frames.length);
    assert.equal(replay.divergence.matchedFrameCount, source.frames.length);
    assert.equal(replay.divergence.matchRate, 1);
    assert.deepEqual(replay.divergence.mismatches, []);
    assert.equal(replay.decisionParity.status, 'matched');
    assert.equal(replay.decisionParity.mismatchCount, 0);
    assert.equal(replay.metrics.utteranceCount, 1);
    assert.equal(replay.metrics.chunkCount, 1);
    assert.ok(Math.abs(replay.metrics.sessionDurationSeconds - 1) < 1e-9);
    assert.equal(replay.utterances[0].status, 'emitted');
  });

  it('expands sweep keys as a cartesian product', () => {
    const configs = expandSweep({ mode: 'adaptive', silenceMs: 700 }, [
      { key: 'strongDeltaDb', values: [8, 10] },
      { key: 'silenceDeltaDb', values: [2, 3, 4] },
    ]);
    assert.equal(configs.length, 6);
    assert.deepEqual(
      configs.map(config => [config.strongDeltaDb, config.silenceDeltaDb]),
      [[8, 2], [8, 3], [8, 4], [10, 2], [10, 3], [10, 4]],
    );
  });

  it('computes false-open and missed-speech interval math', () => {
    const metrics = computeLabelMetrics(
      [{ start: 1, end: 3 }],
      [{ start: 0, end: 2 }, { start: 4, end: 5 }],
    );
    assert.equal(metrics.falseOpenSeconds, 1);
    assert.equal(metrics.missedSpeechSeconds, 2);
    assert.deepEqual(metrics.onsetLatencies, [1, null]);
  });

  it('decodes float32 and PCM16 WAV buffers and mono-mixes channels', () => {
    const floatWav = decodeWav(makeWav({
      audioFormat: 3,
      channels: 1,
      samples: [0.1, 0.2, 0.3],
    }));
    assert.ok(floatWav.samples.every((sample, index) => Math.abs(sample - [0.1, 0.2, 0.3][index]) < 1e-7));

    const pcmWav = decodeWav(makeWav({
      audioFormat: 1,
      channels: 2,
      samples: [[0.25, 0.75], [0.5, -0.5]],
    }));
    assert.ok(Math.abs(pcmWav.samples[0] - 0.5) < 1 / 32768);
    assert.ok(Math.abs(pcmWav.samples[1]) < 1 / 32768);
  });

  it('matches the dc-corrected RMS and dB formulas for a DC-offset signal', () => {
    const signal = [0.15, 0.25, 0.35];
    const expectedRms = Math.sqrt((0.01 + 0 + 0.01) / 3);
    assert.ok(Math.abs(dcCorrectedRMS(signal) - expectedRms) < 1e-12);
    assert.ok(Math.abs(dbFromSamples(signal) - dbFromRms(expectedRms)) < 1e-12);
  });
});

// Test acoustic cuts (plan 2026-12-22), step 2: boundaries the acoustic-cut suite does not reach. Frames are
// 10 ms (160 samples) at 16 kHz; quiet and speech are constant-amplitude so each window's dBFS is exact.
const AC_SAMPLE_RATE = 16_000;
const AC_FRAME_SAMPLES = 160;
const AC_SPEECH_DB = -20;
const AC_SILENCE_DB = -80;
const AC_SPEECH_PROBABILITY = 0.9;
const AC_SILENCE_PROBABILITY = 0.1;
const AC_QUIET_CUT_FAR_SAMPLES = 400 * 16;
const AC_QUIET_CUT_NEAR_SAMPLES = 900 * 16;

function acousticHarness(options = {}) {
  const events = [];
  const harness = makeRecorderHarness({
    frameMs: 10,
    endpointConfig: { onsetMs: 70, endEvidenceMs: 100, resumeMs: 120, ambiguousRescueMs: 320 },
    endpointMachineEnabled: true,
    minChunkSamples: 1_000 * AC_SAMPLE_RATE,
    minSpeechSamples: 0,
    maxNoiseSamples: 6 * AC_SAMPLE_RATE,
    gateConfig: { mode: 'static', staticRms: 0.025 },
    recorderConfig: {
      vadSource: 'test',
      sileroStartThreshold: 0.45,
      sileroStopThreshold: 0.30,
      sileroSmoothingSteps: 1,
      postRollSamples: 400 * 16,
      vadSilenceFilteringPreRollMs: 500,
      trimTrailingSilenceOnStopEnabled: false,
      vadSilenceFilteringEnabled: false,
    },
    diskRecovery: false,
    onEvent: event => events.push(event),
    ...options,
  });
  return { harness, events };
}

function acousticDrive(harness, db, seconds, sileroProbability) {
  const samples = Math.round(seconds * AC_SAMPLE_RATE);
  const block = new Float64Array(samples).fill(10 ** (db / 20));
  for (let offset = 0; offset < samples; offset += AC_FRAME_SAMPLES) {
    const size = Math.min(AC_FRAME_SAMPLES, samples - offset);
    harness.drive(db, size / AC_SAMPLE_RATE, {
      sileroProbability,
      rawSamples: block.subarray(offset, offset + size),
    });
  }
}

function emitsOf(events) {
  return events.filter(event => event.k === 'emit');
}

describe('Test quiet cut with the endpoint machine off', () => {
  it('still cuts at the quiet band after 4.5 s of quiet, with no normal pause finalize first', () => {
    // The endpoint silence is set far past the scenario so only the quiet cut can end activity.
    const { harness, events } = acousticHarness({ endpointMachineEnabled: false, endpointSilenceMs: 60_000 });
    acousticDrive(harness, AC_SILENCE_DB, 1.5, AC_SILENCE_PROBABILITY);
    acousticDrive(harness, AC_SPEECH_DB, 1, AC_SPEECH_PROBABILITY);
    acousticDrive(harness, AC_SILENCE_DB, 7, AC_SILENCE_PROBABILITY);
    harness.end({ flush: true });
    const cuts = emitsOf(events).filter(event => event.cutKind === 'quiet_pause');
    assert.equal(cuts.length, 1, 'one quiet cut with the endpoint machine off');
    const [cut] = cuts;
    const decision = cut.emittedAtSample;
    assert.ok(decision - cut.sourceEndSample >= AC_QUIET_CUT_FAR_SAMPLES, 'cut is at least 400 ms before the decision');
    assert.ok(decision - cut.sourceEndSample <= AC_QUIET_CUT_NEAR_SAMPLES, 'cut is at most 900 ms before the decision');
  });
});

describe('Test 60 s cap boundary', () => {
  it('a 65 s speech run is cut as forced_cap at exactly 60 s and the next emit starts where it ended', () => {
    const { harness, events } = acousticHarness();
    acousticDrive(harness, AC_SPEECH_DB, 65, AC_SPEECH_PROBABILITY);
    harness.end({ flush: true });
    const emissions = emitsOf(events);
    const index = emissions.findIndex(event => event.r === 'forced_cap');
    assert.notEqual(index, -1, 'the 60 s cap emits');
    const cap = emissions[index];
    assert.equal(cap.sourceEndSample - cap.sourceStartSample, 60 * AC_SAMPLE_RATE, 'the cap sends exactly 60 s');
    assert.equal(
      emissions[index + 1]?.sourceStartSample,
      cap.sourceEndSample,
      'the remainder starts where the cap ended, with no gap or overlap',
    );
  });
});

describe('Test shadow promotion thresholds', () => {
  const STRONG_SHADOW = { evidence: 'strong', floorDb: -60 };
  // Alternating 10 dB swing: passes the 5 dB peak-to-trough check, and each frame clears the 8 dB margin.
  const swingDb = index => (index % 2 === 0 ? -40 : -30);

  // Promotion also needs 8 s (800 frames) of raw model silence in a row. The lead-in is that silence with no
  // shadow vote: it never promotes and never starts a shadow run, it only builds the silence run.
  const LEAD_IN_FRAMES = 800;
  const leadInSteps = () => Array.from({ length: LEAD_IN_FRAMES }, () => ({ db: -40, shadow: null }));

  // Feeds one 10 ms frame to the recorder's shadow promotion. onset and silence default to the only case that
  // can promote: endpoint idle or onsetPending, raw silence. The model heard speech exactly when its evidence
  // was not silence.
  function feedFrame(harness, { db, shadow, onset = true, silence = true }) {
    harness.sessionElapsedSamples += AC_FRAME_SAMPLES;
    return harness.updateShadowPromotion(db, AC_FRAME_SAMPLES, shadow, onset, silence, !silence);
  }

  // Feeds the lead-in (unless lead is false) and then each step, and returns each step's result in order.
  function promotionResults(steps, { lead = true } = {}) {
    const { harness } = acousticHarness();
    const prefix = lead ? leadInSteps() : [];
    const results = [...prefix, ...steps].map(step => feedFrame(harness, step));
    return results.slice(prefix.length);
  }

  it('promotes on the frame that completes 300 ms of qualifying shadow frames, not one frame earlier', () => {
    const steps = Array.from({ length: 30 }, (_, index) => ({ db: swingDb(index), shadow: STRONG_SHADOW }));
    const results = promotionResults(steps);
    assert.ok(results.slice(0, 29).every(result => result === null), 'no promotion at 290 ms');
    assert.equal(results[29], 'strong', 'promotes at 300 ms with the shadow vote');
  });

  it('never promotes a flat shadow run, which has no 5 dB peak-to-trough swing', () => {
    const steps = Array.from({ length: 40 }, () => ({ db: -40, shadow: STRONG_SHADOW }));
    assert.ok(promotionResults(steps).every(result => result === null));
  });

  it('frames under the 8 dB floor margin never accumulate toward the run', () => {
    // -53 dB sits 7 dB above the -60 dB floor and resets the run each time; -45 dB clears the margin alone.
    const steps = Array.from({ length: 40 }, (_, index) => ({
      db: index % 2 === 0 ? -53 : -45,
      shadow: STRONG_SHADOW,
    }));
    assert.ok(promotionResults(steps).every(result => result === null));
  });

  it('a missed or unavailable shadow frame resets the run, so 25 + 25 qualifying frames never reach 300 ms', () => {
    const steps = Array.from({ length: 51 }, (_, index) => ({
      db: swingDb(index),
      shadow: index === 25 ? null : STRONG_SHADOW,
    }));
    assert.ok(promotionResults(steps).every(result => result === null));
  });

  it('never promotes outside onset: an endpoint already in speech keeps the shadow run from promoting', () => {
    const steps = Array.from({ length: 40 }, (_, index) => ({
      db: swingDb(index),
      shadow: STRONG_SHADOW,
      onset: false,
    }));
    assert.ok(promotionResults(steps).every(result => result === null));
  });

  it('counts non-onset frames toward the run, so promotion opens on the first onset frame after 300 ms builds', () => {
    // Onset is eligible only from frame 25. The run is already 300 ms by frame 29, so frame 29 promotes.
    const steps = Array.from({ length: 30 }, (_, index) => ({
      db: swingDb(index),
      shadow: STRONG_SHADOW,
      onset: index >= 25,
    }));
    const results = promotionResults(steps);
    assert.ok(results.slice(0, 29).every(result => result === null), 'nothing promotes before the run reaches 300 ms');
    assert.equal(results[29], 'strong', 'the first onset frame with a 300 ms run promotes');
  });

  it('does not promote when the raw endpoint evidence is not silence', () => {
    const steps = Array.from({ length: 40 }, (_, index) => ({
      db: swingDb(index),
      shadow: STRONG_SHADOW,
      silence: false,
    }));
    assert.ok(promotionResults(steps).every(result => result === null));
  });

  it('marks the first promoted frame start and the promoted frames after it hold', () => {
    const { harness } = acousticHarness();
    leadInSteps().forEach(step => feedFrame(harness, step));
    const markers = Array.from({ length: 35 }, (_, index) => {
      feedFrame(harness, { db: swingDb(index), shadow: STRONG_SHADOW });
      return harness.frameShadowPromotion;
    });
    assert.ok(markers.slice(0, 29).every(marker => marker === null), 'no marker before promotion');
    assert.equal(markers[29], 'start', 'the first promoted frame is start');
    assert.ok(markers.slice(30).every(marker => marker === 'hold'), 'later promoted frames hold');
  });

  it('promotes on the frame that completes 8 s of raw model silence, not one frame earlier', () => {
    // No lead-in: the shadow run is established by frame 29, so the 8 s silence run sets the promotion frame.
    const steps = Array.from({ length: 800 }, (_, index) => ({ db: swingDb(index), shadow: STRONG_SHADOW }));
    const results = promotionResults(steps, { lead: false });
    assert.ok(results.slice(0, 799).every(result => result === null), 'no promotion at 7.99 s of silence');
    assert.equal(results[799], 'strong', 'promotes at 8 s of silence with the shadow vote');
  });

  it('7.9 s of raw model silence never promotes, even with a qualifying shadow run', () => {
    const steps = Array.from({ length: 790 }, (_, index) => ({ db: swingDb(index), shadow: STRONG_SHADOW }));
    assert.ok(promotionResults(steps, { lead: false }).every(result => result === null));
  });

  it('model speech resets the silence run: 7.0 s, one speech frame, then 7.99 s of silence never promotes', () => {
    // Without the reset, the 700 + 799 silent frames would reach 8 s at index 799, so index 799 would promote.
    const steps = Array.from({ length: 1501 }, (_, index) => ({
      db: swingDb(index),
      shadow: STRONG_SHADOW,
      silence: index !== 700,
    }));
    const results = promotionResults(steps, { lead: false });
    assert.ok(results.slice(0, 1500).every(result => result === null), 'no promotion before 8 s after the speech');
    assert.equal(results[1500], 'strong', 'promotes once 8 s of silence follows the speech');
  });

  it('a missed shadow frame does not reset the silence run, which only model speech clears', () => {
    // 760 frames with no shadow vote, then 40 qualifying frames. The shadow run is established by frame 789, but the
    // silence run reaches 8 s only at frame 799, with no speech in between, so 799 promotes.
    const steps = Array.from({ length: 800 }, (_, index) => ({
      db: swingDb(index),
      shadow: index < 760 ? null : STRONG_SHADOW,
    }));
    const results = promotionResults(steps, { lead: false });
    assert.ok(results.slice(0, 799).every(result => result === null), 'no promotion before 8 s of silence');
    assert.equal(results[799], 'strong', 'promotes at 8 s of silence despite the missed shadow frames');
  });
});

describe('replay-vad acoustic-cut CLI switch', () => {
  it('keeps acoustic cuts on by default and turns them off with --no-test-acoustic-cuts', () => {
    assert.equal(parseArgs(['session.jsonl']).testAcousticCuts, true);
    assert.equal(parseArgs(['session.jsonl', '--no-test-acoustic-cuts']).testAcousticCuts, false);
  });
});
