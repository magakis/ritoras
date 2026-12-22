import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  highBandRatioDb,
  rmsFromDb,
  VADHighBandRatioAnalyzer,
  VADWhisperDetector,
  VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT,
} from '../lib/vad-gate.mjs';
import { loadVadFixtures } from '../lib/vad-fixtures.mjs';
import {
  classifyEndPendingEvidence,
  makeRecorderHarness,
} from '../lib/recorder-sim.mjs';
import {
  compareDecisionParity,
  decodeWav,
  framesFromWav,
  parseArgs,
  parseSession,
  replaySession,
  selectSample,
  SHIPPING_SESSION_CONFIG,
} from '../bin/replay-vad.mjs';

const sampleRate = 16_000;
const frameSamples = 160;
const frameDuration = frameSamples / sampleRate;
const whisperLevelsDb = [-62.9, -61.4, -59.0, -60.2, -62.1];

function dcCorrectedRms(samples) {
  const mean = samples.reduce((total, sample) => total + sample, 0) / samples.length;
  const sumSquares = samples.reduce((total, sample) => total + (sample - mean) ** 2, 0);
  return Math.sqrt(sumSquares / samples.length);
}

function sineFrame(frequencyHz, rmsDb, frameIndex) {
  const amplitude = rmsFromDb(rmsDb) * Math.sqrt(2);
  const firstSample = frameIndex * frameSamples;
  return Array.from({ length: frameSamples }, (_, index) => (
    amplitude * Math.sin((2 * Math.PI * frequencyHz * (firstSample + index)) / sampleRate)
  ));
}

function makePcm16Wav(samples) {
  const pcm = Buffer.alloc(samples.length * 2);
  samples.forEach((sample, index) => pcm.writeInt16LE(Math.round(sample * 32768), index * 2));
  const format = Buffer.alloc(16);
  format.writeUInt16LE(1, 0);
  format.writeUInt16LE(1, 2);
  format.writeUInt32LE(sampleRate, 4);
  format.writeUInt32LE(sampleRate * 2, 8);
  format.writeUInt16LE(2, 12);
  format.writeUInt16LE(16, 14);
  const header = Buffer.alloc(12);
  header.write('RIFF', 0, 4, 'ascii');
  header.write('WAVE', 8, 4, 'ascii');
  const formatHeader = Buffer.alloc(8);
  formatHeader.write('fmt ', 0, 4, 'ascii');
  formatHeader.writeUInt32LE(format.length, 4);
  const dataHeader = Buffer.alloc(8);
  dataHeader.write('data', 0, 4, 'ascii');
  dataHeader.writeUInt32LE(pcm.length, 4);
  const wav = Buffer.concat([header, formatHeader, format, dataHeader, pcm]);
  wav.writeUInt32LE(wav.length - 8, 4);
  return wav;
}

function replayFixtureCase(fixture, overrides = {}) {
  const warmup = fixture.metadata.warmup;
  const config = {
    ...SHIPPING_SESSION_CONFIG,
    absoluteSpeechFloorDb: warmup.absolute_speech_floor_db,
    endpointSilenceMs: warmup.endpoint_silence_ms,
    silenceMs: warmup.endpoint_silence_ms,
    minSpeechMs: warmup.min_speech_ms,
    minChunkMs: warmup.min_chunk_ms,
    analysisHpfEnabled: warmup.analysis_hpf_enabled,
    analysisHpfCutoffHz: warmup.analysis_hpf_cutoff_hz,
    ...overrides,
  };
  const wav = decodeWav(fs.readFileSync(fixture.wavPath));
  const session = { frames: [], events: [], config, configIsTelemetry: false };
  return replaySession(session, config, {
    fromWav: wav,
    sourceSampleOffset: fixture.metadata.source_start_sample,
    warmup,
    compare: false,
  });
}

function hissFrame(targetRms, frameIndex) {
  let state = (frameIndex + 1) * 0x9e3779b1;
  const samples = Array.from({ length: frameSamples }, () => {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    return (state >>> 0) / 0x80000000 - 1;
  });
  const rms = dcCorrectedRms(samples);
  const scale = targetRms / rms;
  return samples.map(sample => sample * scale);
}

function makeAdaptiveHarness({
  endpointSilenceMs = 900,
  maxNoiseSamples,
  gateConfig = {},
  recorderConfig = {},
  onFrame,
} = {}) {
  return makeRecorderHarness({
    endpointSilenceMs,
    endpointConfig: {
      onsetMs: 70,
      endEvidenceMs: 100,
      endpointSilenceMs,
      resumeMs: 120,
      ambiguousRescueMs: 320,
    },
    minChunkSamples: 0,
    minSpeechSamples: 0,
    ...(maxNoiseSamples === undefined ? {} : { maxNoiseSamples }),
    onFrame,
    recorderConfig,
    gateConfig: {
      adaptiveDeltaDb: 10,
      adaptiveContinuationDeltaDb: 6,
      adaptiveSilenceDeltaDb: 3,
      adaptiveAbsoluteSpeechFloorDb: -80,
      ...gateConfig,
    },
  });
}

function primeFloorAt(harness, floorDb = -60) {
  harness.primingComplete = true;
  harness.gate.floorDb = floorDb;
  harness.gate.coldStartConverged = true;
  harness.gate.adaptiveRefinementComplete = true;
  harness.gate.adaptivePrimed = true;
}

function prefillAmbient(harness, frameCount = 300) {
  primeFloorAt(harness, -60);
  for (let index = 0; index < frameCount; index += 1) harness.drive(-60);
}

function startSpeechAndEnterEndPending(harness) {
  prefillAmbient(harness);
  for (let index = 0; index < 20; index += 1) harness.drive(-40);
  assert.equal(harness.endpoint.state, 'speechActive');

  for (let index = 0; index < 20 && harness.endpoint.state !== 'endPending'; index += 1) {
    harness.drive(-80);
  }
  assert.equal(harness.endpoint.state, 'endPending');
}

function driveWhisperFrames(harness, frameCount, analyzer = new VADHighBandRatioAnalyzer()) {
  const results = [];
  for (let index = 0; index < frameCount; index += 1) {
    const frameDb = whisperLevelsDb[index % whisperLevelsDb.length];
    const samples = sineFrame(3_500, frameDb, index);
    const ratio = analyzer.process(samples, dcCorrectedRms(samples));
    results.push(harness.drive(frameDb, frameDuration, { highBandRatioDb: ratio }));
  }
  return results;
}

describe('spectral whisper detection and quiet-audio retention', () => {
  it('distinguishes high-band whispers from low-frequency fan energy', () => {
    const whisperAnalyzer = new VADHighBandRatioAnalyzer();
    const fanAnalyzer = new VADHighBandRatioAnalyzer();
    const whisper = sineFrame(3_500, -60, 0);
    const fan = sineFrame(180, -60, 0);
    const whisperRatio = whisperAnalyzer.process(whisper, dcCorrectedRms(whisper));
    const fanRatio = fanAnalyzer.process(fan, dcCorrectedRms(fan));

    assert.ok(whisperRatio >= VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT);
    assert.ok(fanRatio < VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT);
    assert.equal(highBandRatioDb(0, 0), -100);
  });

  it('adds speech-shape, short-spread, and high-band ratio to lean frame telemetry', () => {
    const frames = [];
    const harness = makeAdaptiveHarness({ onFrame: frame => frames.push(frame) });
    primeFloorAt(harness);
    const samples = sineFrame(3_500, -62, 0);
    const ratio = new VADHighBandRatioAnalyzer().process(samples, dcCorrectedRms(samples));

    harness.drive(-62, frameDuration, { highBandRatioDb: ratio });

    assert.equal(typeof frames[0].sh, 'boolean');
    assert.ok(Object.hasOwn(frames[0], 'hbr'));
    assert.equal(frames[0].hbr, ratio);
  });

  it('modulated low-level high-band speech resumes end-pending instead of banking silence', () => {
    const harness = makeAdaptiveHarness();
    startSpeechAndEnterEndPending(harness);

    const whisperFrames = driveWhisperFrames(harness, 80);

    assert.ok(whisperFrames.some(frame => frame.output.speechShaped));
    assert.ok(whisperFrames.some(frame => frame.endpointEvidence === 'continuing'));
    assert.ok(whisperFrames.every(frame => frame.decision.type !== 'finalizeUtterance'));
    assert.equal(harness.endpoint.state, 'speechActive');
    assert.equal(harness.endpoint.accumulatedSilenceSamples, 0);
    assert.equal(harness.chunkCount, 0);
  });

  it('flat fan noise and unmodulated high-band hiss still bank silence and finalize', () => {
    const fanHarness = makeAdaptiveHarness({ endpointSilenceMs: 500 });
    startSpeechAndEnterEndPending(fanHarness);
    const fanAnalyzer = new VADHighBandRatioAnalyzer();
    let fanFinalized = false;
    for (let index = 0; index < 80; index += 1) {
      const samples = sineFrame(180, -60, index);
      const ratio = fanAnalyzer.process(samples, dcCorrectedRms(samples));
      const frame = fanHarness.drive(-60, frameDuration, { highBandRatioDb: ratio });
      assert.equal(frame.output.speechShaped, false);
      fanFinalized ||= frame.decision.type === 'finalizeUtterance';
      if (fanFinalized) break;
    }
    assert.ok(fanFinalized);
    assert.equal(fanHarness.chunkCount, 1);

    const hissHarness = makeAdaptiveHarness({ endpointSilenceMs: 500 });
    startSpeechAndEnterEndPending(hissHarness);
    const hissAnalyzer = new VADHighBandRatioAnalyzer();
    const targetRms = rmsFromDb(-60);
    let hissFinalized = false;
    for (let index = 0; index < 80; index += 1) {
      const samples = hissFrame(targetRms, index);
      const ratio = hissAnalyzer.process(samples, dcCorrectedRms(samples));
      assert.ok(ratio >= VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT);
      const frame = hissHarness.drive(-60, frameDuration, { highBandRatioDb: ratio });
      assert.equal(frame.output.speechShaped, false);
      hissFinalized ||= frame.decision.type === 'finalizeUtterance';
      if (hissFinalized) break;
    }
    assert.ok(hissFinalized);
    assert.equal(hissHarness.chunkCount, 1);
  });

  it('does not shed a quiet gap with a speech-level peak when evidence is under 100 ms', () => {
    const harness = makeAdaptiveHarness({
      maxNoiseSamples: 1_600,
      gateConfig: { adaptiveContinuationDeltaDb: 8 },
    });
    primeFloorAt(harness);
    for (let index = 0; index < 4; index += 1) harness.drive(-60);

    const peak = harness.drive(-52.5);
    assert.equal(peak.output.evidence, 'ambiguous');
    assert.equal(peak.output.speechShaped, false);
    // Stop at the first over-cap frame; later floor-level frames start a new gap.
    for (let index = 0; index < 6; index += 1) harness.drive(-60);

    assert.equal(harness.retentionShedCount, 0);
    assert.equal(harness.shedSampleCount, 0);
    assert.equal(harness.accumulatorSamples, harness.maxNoiseSamples + frameSamples);
    assert.equal(harness.retainedGapSamples, 0);
  });

  it('retains a preceding quiet-shaped span until a later strong onset opens', () => {
    const harness = makeAdaptiveHarness();
    primeFloorAt(harness);
    const quietFrames = driveWhisperFrames(harness, 40);
    assert.equal(harness.endpoint.state, 'idle');
    assert.ok(quietFrames.some(frame => frame.output.speechShaped));
    assert.ok(harness.retainedGapEvidenceSamples > 0);

    for (let index = 0; index < 20 && harness.endpoint.state !== 'speechActive'; index += 1) {
      harness.drive(-40);
    }

    assert.equal(harness.endpoint.state, 'speechActive');
    assert.ok(harness.headPrependedAtOnset > 0);
    assert.ok(harness.accumulatorSamples >= 40 * frameSamples);
    assert.equal(harness.retentionShedCount, 0);
  });

  it('leaves quiet-only onset idle but delivers the retained span on stop flush', () => {
    const harness = makeAdaptiveHarness();
    primeFloorAt(harness);
    const quietFrames = driveWhisperFrames(harness, 60);

    assert.ok(quietFrames.some(frame => frame.output.speechShaped));
    assert.equal(harness.endpoint.state, 'idle');
    assert.equal(harness.chunkCount, 0);
    assert.ok(harness.retainedGapSamples >= 250 * 16);

    harness.flush();

    assert.equal(harness.chunkCount, 1);
    assert.equal(harness.emittedSampleCount, 60 * frameSamples);
  });

  it('keeps raw strong evidence resumable during end-pending', () => {
    const harness = makeAdaptiveHarness();
    startSpeechAndEnterEndPending(harness);
    const strongFrame = {
      endpointState: harness.endpoint.state,
      evidence: 'strong',
      speechShaped: false,
      shortSpreadDb: 9,
      dynamicsSpreadDb: 14,
      flatSpreadDb: harness.gate.effectiveFlatSpreadDb,
      adjacentStepDb: 9,
      accumulatedSilenceSamples: harness.endpoint.accumulatedSilenceSamples,
      endpointSilenceSamples: harness.endpoint.configuration.endpointSilenceSamples,
      ambiguousRescueSamples: harness.endpoint.configuration.ambiguousRescueSamples,
      rescueAwareWindowsEnabled: false,
    };
    const gustEdge = classifyEndPendingEvidence({
      ...strongFrame,
      previousEvidence: 'silence',
    });
    const evidence = classifyEndPendingEvidence({
      ...strongFrame,
      previousEvidence: 'strong',
    });

    assert.equal(gustEdge, 'silence');
    assert.equal(evidence, 'strong');
    harness.endpoint.process(evidence, 120 * 16);
    assert.equal(harness.endpoint.state, 'speechActive');
    assert.equal(harness.endpoint.accumulatedSilenceSamples, 0);
  });
});

describe('VAD telemetry replay and fixtures', () => {
  const phaseOneFixtures = loadVadFixtures();

  it('loads checked-in Phase-1 fixtures when available', {
    skip: phaseOneFixtures.length === 0 ? 'Phase-1 fixtures are absent in this checkout' : false,
  }, () => {
    assert.equal(phaseOneFixtures.length, 12);
    assert.ok(phaseOneFixtures.some(fixture => fixture.metadata.kind === 'failure'));
    assert.ok(phaseOneFixtures.some(fixture => fixture.metadata.kind === 'guard'));
    for (const fixture of phaseOneFixtures) {
      const wav = decodeWav(fs.readFileSync(fixture.wavPath));
      assert.equal(wav.sampleRate, sampleRate, fixture.caseId);
      assert.equal(wav.channels, 1, fixture.caseId);
      assert.equal(wav.audioFormat, 1, fixture.caseId);
      assert.equal(wav.bitsPerSample, 16, fixture.caseId);
    }
  });

  const shedFixture = phaseOneFixtures.find(fixture => fixture.caseId === '20261027-000217-shed');
  it('retains the speech-evident 000217 gap instead of noise_guard shedding it', {
    skip: shedFixture ? false : '20261027-000217-shed fixture is absent in this checkout',
  }, () => {
    const replay = replayFixtureCase(shedFixture);
    const coreStartSample = 478_040;
    const coreEndSample = 670_303;
    const coreFrames = replay.frames.filter(frame => frame.sourceStartSample < coreEndSample
      && frame.sourceEndSample > coreStartSample);
    const shedCore = replay.events.filter(event => event.k === 'discard'
      && event.r === 'noise_guard'
      && event.sourceStartSample < coreEndSample
      && event.sourceEndSample > coreStartSample);

    assert.ok(coreFrames.some(frame => frame.sp));
    assert.deepEqual(shedCore, []);
    const emittedRanges = replay.events
      .filter(event => event.k === 'emit'
        && Number.isInteger(event.sourceStartSample)
        && Number.isInteger(event.sourceEndSample))
      .map(event => ({ start: event.sourceStartSample, end: event.sourceEndSample }))
      .sort((left, right) => left.start - right.start);
    const coreEmissions = replay.events.filter(event => event.k === 'emit'
      && Number.isInteger(event.sourceStartSample)
      && Number.isInteger(event.sourceEndSample)
      && event.sourceStartSample < coreEndSample
      && event.sourceEndSample > coreStartSample);
    assert.ok(coreEmissions.length > 0);
    for (const event of coreEmissions) {
      assert.equal(event.sourceEndSample - event.sourceStartSample, event.n);
    }
    let coveredThroughSample = coreStartSample;
    for (const range of emittedRanges) {
      if (range.start > coveredThroughSample) continue;
      coveredThroughSample = Math.max(coveredThroughSample, range.end);
      if (coveredThroughSample >= coreEndSample) break;
    }
    assert.ok(
      coveredThroughSample >= coreEndSample,
      'speech-evident gap samples must be covered by the union of emitted spans',
    );
  });

  const idleGapFixture = phaseOneFixtures.find(
    fixture => fixture.caseId === '20261027-003838-idle-gap',
  );
  it('KD-2 documents the idle-only 003838 retained-context divergence', {
    skip: idleGapFixture ? false : '20261027-003838-idle-gap fixture is absent in this checkout',
  }, () => {
    const coreStartSample = 366_155;
    const coreEndSample = 462_361;
    const replay = replayFixtureCase(idleGapFixture);
    // KD-2: the device shed a retained gap after prior speech; this clip starts at the post-emission
    // boundary with no retained gap. Recheck shed attribution on-device with Phase-2 sample-true telemetry.
    const replayStartSample = idleGapFixture.metadata.source_start_sample
      + idleGapFixture.metadata.warmup.prefix_samples;
    const coreFrames = replay.frames.filter(frame => frame.sourceStartSample < coreEndSample
      && frame.sourceEndSample > coreStartSample);
    const shedCore = replay.events.filter(event => event.k === 'discard'
      && event.r === 'noise_guard'
      && event.sourceStartSample < coreEndSample
      && event.sourceEndSample > coreStartSample);

    assert.equal(coreFrames.some(frame => frame.sp), false);
    assert.equal(replay.events.some(event => event.k === 'start_utterance'
      && replayStartSample + Math.round(event.time * sampleRate)
        >= coreStartSample
      && replayStartSample + Math.round(event.time * sampleRate)
        < coreEndSample), false);
    assert.deepEqual(shedCore, []);
  });

  const noisePulseFixture = phaseOneFixtures.find(
    fixture => fixture.caseId === '20261027-000217-noise-pulse',
  );
  it('does not change noise-pulse VAD decisions through the retained-gap cap', {
    skip: noisePulseFixture ? false : '20261027-000217-noise-pulse fixture is absent in this checkout',
  }, () => {
    const coreStartSample = 870_182;
    const coreEndSample = 914_936;
    const sixSecondReplay = replayFixtureCase(noisePulseFixture);
    const longerCapReplay = replayFixtureCase(
      noisePulseFixture,
      { maxNoiseSec: 10 },
    );
    const decisions = replay => replay.frames
      .filter(frame => frame.sourceStartSample < coreEndSample
        && frame.sourceEndSample > coreStartSample)
      .map(frame => [frame.sp, frame.e, frame.es, frame.d]);

    assert.deepEqual(decisions(sixSecondReplay), decisions(longerCapReplay));
    assert.equal(sixSecondReplay.events.some(event => event.k === 'discard'
      && event.r === 'noise_guard'), false);
  });

  it('recomputes the whisper high-band witness from WAV samples', () => {
    const samples = Array.from({ length: 3 * frameSamples }, (_, index) => (
      rmsFromDb(-60) * Math.sqrt(2)
        * Math.sin((2 * Math.PI * 3_500 * index) / sampleRate)
    ));
    const wav = decodeWav(makePcm16Wav(samples));
    const frames = framesFromWav(wav);
    const replay = replaySession({
      frames: [],
      events: [],
      config: {},
      configIsTelemetry: false,
    }, undefined, { fromWav: wav, compare: false });

    assert.ok(frames.every(frame => frame.hbr >= VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT));
    assert.ok(replay.frames.some(frame => frame.hbr >= VAD_WHISPER_HIGH_BAND_RATIO_DB_DEFAULT));
    assert.deepEqual(
      replay.frames.map(frame => frame.sourceStartSample),
      [0, frameSamples, 2 * frameSamples],
    );
  });

  it('accepts current JSONL and uploaded payload telemetry shapes', () => {
    const oldJsonl = parseSession([
      JSON.stringify({ t: 'ev', k: 'session_start', c: { mode: 'adaptive' } }),
      JSON.stringify({ t: 'f', q: 0, dt: 0.01, db: -60, e: 'silence' }),
    ].join('\n'));
    const uploaded = parseSession(JSON.stringify({
      schema_version: 2,
      vad_config: { mode: 'adaptive', absoluteSpeechFloorDb: -70 },
      summary: { retention: { historical_dropped: 0 } },
      events: [{ k: 'emit', id: 1, sourceStartSample: 0, sourceEndSample: 160 }],
      frames: [{
        q: 0,
        dt: 0.01,
        db: -60,
        sh: true,
        sdy: 4,
        hbr: -3,
        sourceStartSample: 0,
        sourceEndSample: 160,
      }],
    }));

    assert.equal(oldJsonl.frames[0].q, 0);
    assert.equal(oldJsonl.configIsTelemetry, true);
    assert.equal(uploaded.config.absoluteSpeechFloorDb, -70);
    assert.equal(uploaded.frames[0].sh, true);
    assert.equal(uploaded.frames[0].sdy, 4);
    assert.equal(uploaded.frames[0].hbr, -3);
    assert.equal(uploaded.events[0].sourceEndSample, 160);
    assert.equal(parseArgs(['client.json', 'full.wav', '--from-wav']).sessionPath, 'client.json');
    assert.equal(parseArgs(['full.wav', 'client.json', '--from-wav']).wavPath, 'full.wav');
  });

  it('checks recorded decisions within one frame and labels legacy coordinate gaps', () => {
    const recorded = [
      { k: 'emit', r: 'endpoint', sourceStartSample: 0, sourceEndSample: 320 },
      { k: 'discard', r: 'noise_guard', sourceStartSample: 400, sourceEndSample: 560 },
    ];
    const withinTolerance = [
      { k: 'emit', r: 'endpoint', sourceStartSample: 100, sourceEndSample: 420 },
      { k: 'discard', r: 'noise_guard', sourceStartSample: 500, sourceEndSample: 660 },
    ];
    const matched = compareDecisionParity(recorded, withinTolerance, [{ dt: 0.01 }]);
    const outsideTolerance = compareDecisionParity(recorded, [
      { k: 'emit', r: 'endpoint', sourceStartSample: 161, sourceEndSample: 481 },
      { k: 'discard', r: 'noise_guard', sourceStartSample: 500, sourceEndSample: 660 },
    ], [{ dt: 0.01 }]);
    const legacy = compareDecisionParity([
      { k: 'discard', r: 'noise_guard', n: 160 },
    ], [{ k: 'discard', r: 'noise_guard', n: 160, sourceStartSample: 0, sourceEndSample: 160 }]);

    assert.equal(matched.status, 'matched');
    assert.equal(matched.matchedCount, 2);
    assert.equal(matched.toleranceSamples, frameSamples);
    assert.equal(outsideTolerance.status, 'mismatch');
    assert.equal(legacy.status, 'known_divergence');
    assert.match(legacy.knownDivergences[0].reason, /lacks source sample coordinates/);
  });

  it('supports deterministic fixture sampling and all replay selection flags', () => {
    const options = parseArgs([
      '--only-fixtures', '--sample', '2', '--seed', '19', '--stop-on-first-fail',
    ]);
    const fixtures = ['case-a', 'case-b', 'case-c', 'case-d'].map(caseId => ({ caseId }));

    assert.equal(options.onlyFixtures, true);
    assert.equal(options.sample, 2);
    assert.equal(options.seed, 19);
    assert.equal(options.stopOnFirstFail, true);
    assert.deepEqual(selectSample(fixtures, 2, 19), selectSample(fixtures, 2, 19));
    assert.equal(selectSample(fixtures, 2, 19).length, 2);
    assert.throws(() => parseArgs(['--only-fixtures', '--from-wav']), /cannot be combined/);
  });

  it('treats a missing fixture directory as empty and loads valid case metadata', () => {
    const temporaryDirectory = fs.mkdtempSync(path.join(os.tmpdir(), 'vad-cases-'));
    const missingDirectory = path.join(temporaryDirectory, 'not-yet-copied');
    const emptyDirectory = path.join(temporaryDirectory, 'empty');
    const caseId = 'sample-case';
    const caseDirectory = path.join(temporaryDirectory, caseId);
    try {
      assert.deepEqual(loadVadFixtures(missingDirectory), []);
      fs.mkdirSync(emptyDirectory);
      assert.deepEqual(loadVadFixtures(emptyDirectory), []);
      fs.mkdirSync(caseDirectory);
      fs.writeFileSync(path.join(caseDirectory, 'clip.wav'), makePcm16Wav([0, 0]));
      fs.writeFileSync(path.join(caseDirectory, 'meta.json'), JSON.stringify({
        case_id: caseId,
        session: 'session-1',
        kind: 'failure',
        mechanism: 'never_emitted',
        source_start_sample: 100,
        source_end_sample: 102,
        sample_rate: sampleRate,
        evidence: ['waveform_alignment'],
        limitations: ['short clip'],
      }));

      const fixtures = loadVadFixtures(temporaryDirectory);
      assert.equal(fixtures.length, 1);
      assert.equal(fixtures[0].caseId, caseId);
      assert.equal(fixtures[0].metadata.kind, 'failure');
    } finally {
      fs.rmSync(temporaryDirectory, { recursive: true, force: true });
    }
  });

  describe('adaptive whisper detector', () => {
    const whisperRatioDb = -3;
    // Quiet runs carry low-band energy only. Loud runs carry high-band speech, so the
    // window's spectral shape varies with the modulation.
    const lowBandRatioDb = -15;
    const runFrames = 5; // 50 ms runs: each reversal clears the 40 ms leg minimum

    function hold(count, db, extra = {}) {
      return Array.from({ length: count }, () => ({ db, ...extra }));
    }

    function quiet(count, extra = {}) {
      return hold(count, -90, extra);
    }

    function whisperPattern(runs, { low = -64, high = -54, ...extra } = {}) {
      const frames = [];
      for (let run = 0; run < runs; run += 1) {
        const loud = run % 2 === 1;
        frames.push(...hold(runFrames, loud ? high : low, { ratio: loud ? whisperRatioDb : lowBandRatioDb, ...extra }));
      }
      return frames;
    }

    // Floor-supplied pattern: quiet runs sit just above the floor, loud runs alternate
    // high-band ratios so successive elevated lobes differ in spectral shape.
    const testFloorDb = -66;
    function evolvingPattern(runs, { low = -64, high = -54, floor = testFloorDb, ratios = [whisperRatioDb, -12], ...extra } = {}) {
      const frames = [];
      let loudIndex = 0;
      for (let run = 0; run < runs; run += 1) {
        const loud = run % 2 === 1;
        const ratio = loud ? ratios[loudIndex % ratios.length] : lowBandRatioDb;
        if (loud) loudIndex += 1;
        frames.push(...hold(runFrames, loud ? high : low, { ratio, floor, ...extra }));
      }
      return frames;
    }

    // Feeds frames on one sample timeline and returns one output per frame.
    function feed(detector, timeline, frames) {
      return frames.map((frame) => {
        const output = detector.process({
          sourceOffsetSeconds: timeline.index * frameDuration,
          durationSeconds: frameDuration,
          frameDb: frame.db,
          highBandRatioDb: frame.ratio ?? whisperRatioDb,
          sileroEvidence: frame.evidence ?? null,
          endpointActive: frame.endpointActive ?? false,
          floorDb: frame.floor ?? null,
          alternativeOnsetEligible: frame.alternativeEligible ?? false,
        });
        timeline.index += 1;
        return output;
      });
    }

    it('confirms an immediate whisper onset from sustained modulated high-band speech', () => {
      const detector = new VADWhisperDetector();
      const outputs = feed(detector, { index: 0 }, whisperPattern(8));
      const onsetIndex = outputs.findIndex((output) => output.confirmedOnsetStartSeconds !== null);
      assert.ok(onsetIndex >= 0, 'expected a whisper onset');
      assert.ok(onsetIndex <= 19, `onset should confirm within 200 ms, got frame ${onsetIndex}`);
      assert.equal(outputs[onsetIndex].confirmedOnsetStartSeconds, 0);
      assert.equal(outputs[onsetIndex].selectedEvidence, 'strong');
      assert.equal(outputs[onsetIndex].phase, 'whisper');
      assert.equal(outputs.at(-1).phase, 'whisper');
      assert.equal(outputs.at(-1).selectedEvidence, 'continuing');
    });

    it('confirms a delayed whisper onset after silence, anchored at the whisper start', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, quiet(60));
      const whisperStart = timeline.index * frameDuration;
      const outputs = feed(detector, timeline, whisperPattern(8));
      const onset = outputs.find((output) => output.confirmedOnsetStartSeconds !== null);
      assert.ok(onset, 'expected a delayed whisper onset');
      assert.ok(Math.abs(onset.confirmedOnsetStartSeconds - whisperStart) < 1e-9);
    });

    it('never supports levels below the -85 dBFS floor', () => {
      const detector = new VADWhisperDetector();
      const outputs = feed(detector, { index: 0 }, whisperPattern(10, { low: -90, high: -88 }));
      assert.ok(outputs.every((output) => output.supported === false));
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null));
      assert.ok(outputs.every((output) => output.phase === 'idle'));
    });

    it('supports scaled quiet modulation down to the -85 dBFS floor', () => {
      const frames = whisperPattern(8, { low: -84, high: -75 });
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, frames);
      assert.ok(outputs.every((output) => output.supported === true));
      assert.ok(outputs.some((output) => output.confirmedOnsetStartSeconds !== null));
    });

    it('keeps the -40 dBFS ceiling only when no finite floor is supplied', () => {
      const loud = whisperPattern(10, { low: -50, high: -39 });
      const fallback = feed(new VADWhisperDetector(), { index: 0 }, loud);
      const fallbackPeaks = fallback.filter((_, index) => loud[index].db === -39);
      assert.ok(fallbackPeaks.length > 0);
      assert.ok(fallbackPeaks.every((output) => output.supported === false), 'fixed ceiling without a floor');

      // A missing-or-nonfinite floor keeps the conservative ceiling.
      const nonfinite = evolvingPattern(10, { low: -50, high: -39, floor: Number.NaN });
      const nonfiniteOutputs = feed(new VADWhisperDetector(), { index: 0 }, nonfinite);
      const nonfinitePeaks = nonfiniteOutputs.filter((_, index) => nonfinite[index].db === -39);
      assert.ok(nonfinitePeaks.every((output) => output.supported === false), 'nonfinite floor keeps the ceiling');

      const floored = evolvingPattern(10, { low: -50, high: -39, floor: -52 });
      const flooredOutputs = feed(new VADWhisperDetector(), { index: 0 }, floored);
      assert.ok(flooredOutputs.every((output) => output.supported === true), 'a finite floor removes the ceiling');
      assert.ok(flooredOutputs.some((output) => output.confirmedOnsetStartSeconds !== null));
    });

    it('crosses the -40 dBFS level without dropout when a finite floor is supplied', () => {
      const frames = evolvingPattern(10, { low: -50, high: -35, floor: -52 });
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, frames);
      assert.ok(outputs.every((output) => output.supported === true));
      assert.ok(outputs.some((output) => output.confirmedOnsetStartSeconds !== null));
      assert.equal(outputs.at(-1).phase, 'whisper');
    });

    it('rejects modulation whose high band never reaches the whisper threshold', () => {
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, whisperPattern(10, { ratio: lowBandRatioDb }));
      assert.ok(outputs.some((output) => output.supported === true), 'low-band frames still count as level support');
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
    });

    it('rejects modulation whose spectral shape never varies across the window', () => {
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, whisperPattern(10, { ratio: whisperRatioDb }));
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
    });

    it('rejects modulation whose window level spread stays under 8 dB', () => {
      // 4 dB level swings with a varying high band: only the level spread gate can fail.
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, whisperPattern(10, { low: -60, high: -56 }));
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
    });

    it('confirms modulation whose window level spread reaches exactly 8 dB', () => {
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, whisperPattern(10, { low: -60, high: -52 }));
      assert.ok(outputs.some((output) => output.confirmedOnsetStartSeconds !== null));
    });

    it('lets strong Silero evidence take over immediately, even mid-whisper', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, whisperPattern(6));
      const takeover = whisperPattern(2);
      takeover[0].evidence = 'strong';
      const outputs = feed(detector, timeline, takeover);
      assert.equal(outputs[0].phase, 'normal');
      assert.equal(outputs[0].selectedEvidence, 'strong');
      assert.equal(outputs[0].whisperPreferenceActive, false);
    });

    it('drops a failed onset after the bridge and grants it no later credit', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      // 170 ms of modulated support: a candidate forms but never reaches 200 ms.
      const outputs = feed(detector, timeline, [...whisperPattern(4).slice(0, 17), ...quiet(40)]);
      assert.equal(outputs[15].phase, 'candidate');
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null));
      assert.equal(outputs.at(-1).phase, 'idle');
      assert.equal(outputs.at(-1).candidateStartSeconds, null);
    });

    it('bridges short pauses, ends whisper on sustained silence, and keeps preference', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, whisperPattern(6));
      const bridged = feed(detector, timeline, quiet(10));
      assert.equal(bridged.at(-1).selectedEvidence, 'continuing');
      const ended = feed(detector, timeline, quiet(30));
      assert.equal(ended.at(-1).phase, 'idle');
      assert.equal(ended.at(-1).selectedEvidence, 'silence');
      assert.equal(ended.at(-1).whisperPreferenceActive, true);
    });

    it('requires new modulation to resume after a pause', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, whisperPattern(6));
      feed(detector, timeline, quiet(40));
      const flat = feed(detector, timeline, hold(40, -60));
      assert.ok(flat.every((output) => output.confirmedOnsetStartSeconds === null), 'flat resumption earns nothing');
      const resumeStart = timeline.index * frameDuration;
      const resumed = feed(detector, timeline, whisperPattern(8));
      const onset = resumed.find((output) => output.confirmedOnsetStartSeconds !== null);
      assert.ok(onset, 'expected a resume onset after new modulation');
      // Contiguous supported frames may pre-roll the onset by up to the 320 ms window.
      assert.ok(onset.confirmedOnsetStartSeconds <= resumeStart + 1e-9);
      assert.ok(onset.confirmedOnsetStartSeconds >= resumeStart - 0.32 - 1e-9);
    });

    it('expires whisper preference after five seconds without a witness', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, whisperPattern(8));
      const outputs = feed(detector, timeline, quiet(600));
      assert.equal(outputs.at(-1).whisperPreferenceActive, false);
    });

    it('locks normal speech on strong Silero and releases on endpoint idle', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      const strong = feed(detector, timeline, hold(5, -60, { evidence: 'strong' }));
      assert.ok(strong.every((output) => output.phase === 'normal'));
      const released = feed(detector, timeline, quiet(1, { evidence: 'silence', endpointActive: false }));
      assert.notEqual(released[0].phase, 'normal');
      assert.equal(released[0].selectedEvidence, 'silence');
    });

    it('hands locked normal speech to whisper only after sustained structured lows', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, hold(5, -60, { evidence: 'strong' }));
      const outputs = feed(detector, timeline, evolvingPattern(10, { evidence: 'silence', endpointActive: true }));
      const handoff = outputs.findIndex((output) => output.phase === 'whisper');
      assert.ok(handoff >= 0, 'expected a handoff from sustained structured lows');
      assert.ok(outputs.slice(0, handoff).every((output) => output.phase === 'normal'));
      assert.equal(outputs[handoff].selectedEvidence, 'strong');
      assert.equal(outputs[handoff].freshVote, true);
      assert.ok((handoff + 1) * frameDuration >= 0.2 - 1e-9, 'handoff needs 200 ms of uninterrupted low evidence');
    });

    it('keeps a locked run normal through transient low dips and cancels on renewed strong', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, hold(5, -60, { evidence: 'strong' }));
      // Each low stretch is 150 ms, short of the 200 ms uninterrupted requirement, and
      // a strong frame between them restarts the count.
      const before = feed(detector, timeline, evolvingPattern(3, { evidence: 'silence', endpointActive: true }));
      const renewed = feed(detector, timeline, [{ db: -60, evidence: 'strong', endpointActive: true }]);
      const after = feed(detector, timeline, evolvingPattern(3, { evidence: 'silence', endpointActive: true }));
      const all = [...before, ...renewed, ...after];
      assert.ok(all.every((output) => output.phase === 'normal'), 'short dips never unlock');
      assert.ok(all.every((output) => output.confirmedOnsetStartSeconds === null));
      assert.equal(renewed[0].selectedEvidence, 'strong');
    });

    // Negative controls for the relative witness. Each must stay unconfirmed under a floor.
    function flatRuns(runs) {
      const frames = [];
      for (let run = 0; run < runs; run += 1) {
        const loud = run % 2 === 1;
        frames.push(...hold(runFrames, loud ? -54 : -64, { ratio: whisperRatioDb, floor: testFloorDb }));
      }
      return frames;
    }

    it('rejects flat spectra, identical periodic cycles and a single impulse under a floor', () => {
      const flat = feed(new VADWhisperDetector(), { index: 0 }, flatRuns(10));
      assert.ok(flat.every((output) => output.confirmedOnsetStartSeconds === null), 'flat spectrum');

      const periodic = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(12, { ratios: [whisperRatioDb] }));
      assert.ok(periodic.every((output) => output.confirmedOnsetStartSeconds === null), 'identical cycles');

      const impulse = [
        ...hold(20, -66, { ratio: lowBandRatioDb, floor: testFloorDb }),
        { db: -50, ratio: whisperRatioDb, floor: testFloorDb },
        ...hold(20, -66, { ratio: lowBandRatioDb, floor: testFloorDb }),
      ];
      const impulseOutputs = feed(new VADWhisperDetector(), { index: 0 }, impulse);
      assert.ok(impulseOutputs.every((output) => output.confirmedOnsetStartSeconds === null), 'single impulse');
    });

    it('rejects a low-band thump over steady hiss under a floor', () => {
      const frames = [];
      for (let run = 0; run < 10; run += 1) {
        const thump = run % 2 === 1;
        frames.push(...hold(runFrames, thump ? -54 : -64, {
          ratio: thump ? lowBandRatioDb : whisperRatioDb,
          floor: testFloorDb,
        }));
      }
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, frames);
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null));
      assert.ok(outputs.every((output) => output.freshVote === false));
    });

    it('leaves elevations under 8 dB above the floor to Silero, not the relative witness', () => {
      // Quiet runs at -64 and loud runs at -60 give 6 dB of peak contrast over a -66 floor.
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { low: -64, high: -60 }));
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null));
    });

    it('confirms speech that stays above the floor but dips 8 dB below its own peak', () => {
      // Loud runs at -48 dBFS and troughs at -58 dBFS: the troughs stay elevated over the
      // -66 floor, so no run drops back to the floor. Crests below the window peak still split
      // the speech into lobes with varying high-band shape.
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { low: -58, high: -48 }));
      assert.ok(outputs.some((output) => output.confirmedOnsetStartSeconds !== null));
      // The same level shape with a constant high band has no spectral variation: rejected.
      const flat = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { low: -58, high: -48, ratios: [whisperRatioDb] }));
      assert.ok(flat.every((output) => output.confirmedOnsetStartSeconds === null), 'flat high band over a dipping level');
    });

    it('treats nonfinite frame levels as unsupported without throwing', () => {
      const frames = evolvingPattern(10).map((frame, index) => (index % 7 === 0 ? { ...frame, db: Number.NaN } : frame));
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, frames);
      assert.equal(outputs.length, frames.length);
      outputs.forEach((output, index) => {
        assert.ok(Number.isFinite(output.supportSeconds), `support finite at ${index}`);
        if (!Number.isFinite(frames[index].db)) assert.equal(output.supported, false);
      });
    });

    it('keeps the vote fields coherent when the floor mode switches mid-stream', () => {
      const detector = new VADWhisperDetector();
      const mixed = [
        ...feed(detector, { index: 0 }, evolvingPattern(6, { floor: testFloorDb })),
        ...feed(detector, { index: 60 }, evolvingPattern(6, { floor: null })),
      ];
      mixed.forEach((output) => {
        assert.equal(typeof output.freshVote, 'boolean');
        assert.equal(typeof output.retentionActive, 'boolean');
        if (output.freshVote) assert.notEqual(output.selectedEvidence, 'silence');
      });
    });

    it('rejects flat high-band noise and sub-spread ripple', () => {
      const flat = feed(new VADWhisperDetector(), { index: 0 }, hold(200, -60));
      assert.ok(flat.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
      const ripple = Array.from({ length: 200 }, (_, index) => ({
        db: Math.floor(index / runFrames) % 2 === 0 ? -60.5 : -59.5,
      }));
      const rippled = feed(new VADWhisperDetector(), { index: 0 }, ripple);
      assert.ok(rippled.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
    });

    it('rejects single clicks and sparse support', () => {
      const frames = [];
      for (let click = 0; click < 10; click += 1) {
        frames.push({ db: click % 2 === 0 ? -50 : -62 }, ...quiet(49));
      }
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, frames);
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
    });

    it('rejects gusts, including gusts separated by silence', () => {
      const ramp = (from, to, count) => Array.from({ length: count }, (_, index) => ({
        db: from + ((to - from) * index) / (count - 1),
      }));
      const gust = [...ramp(-70, -56, 50), ...ramp(-56, -70, 50)];
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, [
        ...gust,
        ...quiet(100),
        ...gust,
        ...quiet(100),
      ]);
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null));
    });

    it('rejects modulation whose 1.8 kHz ratio is below the whisper threshold', () => {
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, whisperPattern(10, { ratio: -20 }));
      assert.ok(outputs.every((output) => output.supported === false && output.confirmedOnsetStartSeconds === null));
    });

    it('gives no repeated credit from a stale modulation peak', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, whisperPattern(6));
      const outputs = feed(detector, timeline, hold(150, -60));
      // The last witness is at 0.45 s; the 150 ms bridge closes by about 0.60 s.
      // Frames after 1.0 s must not be credited by the stale peak.
      const tail = outputs.slice(100);
      assert.ok(tail.every((output) => output.phase !== 'whisper'));
      assert.ok(tail.every((output) => output.confirmedOnsetStartSeconds === null));
      assert.equal(outputs.at(-1).phase, 'idle');
    });

    it('reset and analysis discontinuity clear whisper state', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      const active = feed(detector, timeline, whisperPattern(8));
      assert.equal(active.at(-1).phase, 'whisper');
      detector.reset();
      const afterReset = feed(detector, timeline, hold(1, -60));
      assert.equal(afterReset[0].phase, 'idle');
      assert.equal(afterReset[0].whisperPreferenceActive, false);

      const jumped = new VADWhisperDetector();
      const jumpTimeline = { index: 0 };
      feed(jumped, jumpTimeline, whisperPattern(8));
      jumpTimeline.index += 50;
      const afterJump = feed(jumped, jumpTimeline, hold(1, -60));
      assert.equal(afterJump[0].whisperPreferenceActive, false);
      assert.equal(afterJump[0].phase, 'idle');
    });

    it('treats nonfinite data as unsupported and resets on invalid timing', () => {
      const detector = new VADWhisperDetector();
      const nanLevel = detector.process({
        sourceOffsetSeconds: 0,
        durationSeconds: frameDuration,
        frameDb: Number.NaN,
        highBandRatioDb: whisperRatioDb,
      });
      assert.equal(nanLevel.supported, false);
      const invalidTiming = detector.process({
        sourceOffsetSeconds: Number.NaN,
        durationSeconds: frameDuration,
        frameDb: -60,
        highBandRatioDb: whisperRatioDb,
      });
      assert.equal(invalidTiming.supported, false);
      assert.equal(invalidTiming.phase, 'idle');
    });

    // Alternative onset (default-off per callback). Eligibility comes from the recorder; these
    // cases pin the detector side. Expected values are derived from the code, not from a run.
    // Lobe means of -3 and -7 differ by 4 dB: short of the 6 dB witness, enough for the alternative.
    function onsetIndexOf(outputs) {
      return outputs.findIndex((output) => output.confirmedOnsetStartSeconds !== null);
    }

    it('confirms a 4 dB two-lobe whisper within 200 ms only when eligible', () => {
      const eligible = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { ratios: [-3, -7], alternativeEligible: true }));
      const onset = onsetIndexOf(eligible);
      assert.ok(onset >= 0, 'expected an alternative onset');
      assert.ok(onset <= 19, `alternative onset should confirm within 200 ms, got frame ${onset}`);
      assert.equal(eligible[onset].confirmedOnsetStartSeconds, 0);
      assert.equal(eligible[onset].selectedEvidence, 'strong');
      assert.equal(eligible[onset].phase, 'whisper');
      assert.equal(eligible[onset].candidateStartSeconds, null, 'the alternative leaves no pending candidate');

      const ineligible = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { ratios: [-3, -7] }));
      assert.equal(onsetIndexOf(ineligible), -1, 'without eligibility the 4 dB lobes never confirm');
    });

    it('opens a 6 dB two-lobe whisper strictly earlier through the alternative than the original path', () => {
      const original = onsetIndexOf(feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { ratios: [-3, -9] })));
      const alternative = onsetIndexOf(feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { ratios: [-3, -9], alternativeEligible: true })));
      assert.ok(original >= 0, 'original path confirms the 6 dB pattern');
      assert.ok(alternative >= 0, 'alternative confirms the 6 dB pattern');
      assert.ok(alternative < original, `alternative frame ${alternative} should precede original frame ${original}`);
    });

    it('leaves a 3 dB two-lobe whisper unconfirmed even when eligible', () => {
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(20, { ratios: [-3, -6], alternativeEligible: true }));
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'));
    });

    it('does not stitch two 100 ms pieces across a 200 ms gap into an alternative onset', () => {
      const pattern = evolvingPattern(4, { ratios: [-3, -7], alternativeEligible: true });
      const pieceA = pattern.slice(0, 10);
      const pieceB = pattern.slice(10, 20);
      const gap = quiet(20, { floor: testFloorDb, alternativeEligible: true });
      const outputs = feed(new VADWhisperDetector(), { index: 0 }, [...pieceA, ...gap, ...pieceB]);
      assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null), 'a gap longer than the bridge splits the run');

      const control = feed(new VADWhisperDetector(), { index: 0 }, evolvingPattern(10, { ratios: [-3, -7], alternativeEligible: true }));
      assert.ok(onsetIndexOf(control) >= 0, 'the uninterrupted control confirms');
    });

    it('treats identical inputs the same when eligibility is omitted or explicitly false', () => {
      const frames = evolvingPattern(10, { ratios: [-3, -7] });
      const run = (explicitFalse) => {
        const detector = new VADWhisperDetector();
        return frames.map((frame, index) => {
          const input = {
            sourceOffsetSeconds: index * frameDuration,
            durationSeconds: frameDuration,
            frameDb: frame.db,
            highBandRatioDb: frame.ratio,
            floorDb: frame.floor,
          };
          if (explicitFalse) input.alternativeOnsetEligible = false;
          return detector.process(input);
        });
      };
      const omitted = run(false);
      assert.ok(omitted.every((output) => output.confirmedOnsetStartSeconds === null), 'no onset without eligibility');
      assert.deepEqual(run(true), omitted);
    });

    it('never starts an alternative onset from flat, identical, impulsive, wind or energy-only input', () => {
      const eligibleFlag = { alternativeEligible: true, floor: testFloorDb };
      const cases = {
        flatLevel: hold(200, -60, { ratio: whisperRatioDb, ...eligibleFlag }),
        identicalLobes: evolvingPattern(12, { ratios: [whisperRatioDb], ...eligibleFlag }),
        singleImpulse: [
          ...hold(20, -66, { ratio: lowBandRatioDb, ...eligibleFlag }),
          { db: -50, ratio: whisperRatioDb, ...eligibleFlag },
          ...hold(20, -66, { ratio: lowBandRatioDb, ...eligibleFlag }),
        ],
        wind: evolvingPattern(12, { ratios: [lowBandRatioDb], ...eligibleFlag }),
        energyOnly: Array.from({ length: 200 }, (_, index) => ({
          db: Math.floor(index / runFrames) % 2 === 0 ? -64 : -54,
          ratio: -30,
          ...eligibleFlag,
        })),
      };
      Object.entries(cases).forEach(([name, frames]) => {
        const outputs = feed(new VADWhisperDetector(), { index: 0 }, frames);
        assert.ok(outputs.every((output) => output.confirmedOnsetStartSeconds === null && output.phase === 'idle'), name);
      });
    });

    it('keeps normal takeover ahead of the alternative path', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      feed(detector, timeline, [{ db: -60, evidence: 'strong', endpointActive: true }]);
      const outputs = feed(detector, timeline, evolvingPattern(10, { ratios: [-3, -7], alternativeEligible: true, endpointActive: true }));
      assert.ok(outputs.every((output) => output.phase === 'normal' && output.confirmedOnsetStartSeconds === null));
    });

    it('hands off a locked run only through the original witness, never the alternative', () => {
      const handoffOutputs = (ratios) => {
        const detector = new VADWhisperDetector();
        const timeline = { index: 0 };
        feed(detector, timeline, hold(5, -60, { evidence: 'strong' }));
        return feed(detector, timeline, evolvingPattern(10, { ratios, evidence: 'silence', endpointActive: true, alternativeEligible: true }));
      };

      const sixDb = handoffOutputs([-3, -9]);
      const handoff = sixDb.findIndex((output) => output.phase === 'whisper');
      assert.ok(handoff >= 0, 'expected a handoff from a 6 dB two-lobe whisper');
      assert.ok((handoff + 1) * frameDuration >= 0.2 - 1e-9, 'handoff needs 200 ms of low evidence');
      assert.equal(sixDb[handoff].freshVote, true);

      const fourDb = handoffOutputs([-3, -7]);
      assert.ok(fourDb.every((output) => output.phase === 'normal'), 'a 4 dB pattern cannot hand off');
    });

    it('holds the alternative during whisper preference and opens it only after expiry', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      const sixDb = feed(detector, timeline, evolvingPattern(10, { ratios: [-3, -9] }));
      assert.ok(onsetIndexOf(sixDb) >= 0, 'precondition: a 6 dB whisper confirms');

      // 3 s of silence after the last witness keeps preference active.
      const gap = feed(detector, timeline, quiet(300, { floor: testFloorDb }));
      assert.equal(gap.at(-1).whisperPreferenceActive, true);

      const held = feed(detector, timeline, evolvingPattern(10, { ratios: [-3, -7], alternativeEligible: true }));
      assert.ok(held.every((output) => output.confirmedOnsetStartSeconds === null), 'preference blocks the alternative');
      assert.equal(held.at(-1).whisperPreferenceActive, true);

      // Silence past the five-second expiry clears preference.
      const expired = feed(detector, timeline, quiet(250, { floor: testFloorDb }));
      assert.equal(expired.at(-1).whisperPreferenceActive, false);

      const fresh = feed(detector, timeline, evolvingPattern(10, { ratios: [-3, -7], alternativeEligible: true }));
      assert.ok(onsetIndexOf(fresh) >= 0, 'the alternative opens after preference expires');
    });

    it('drops a 6 dB candidate across a 150 ms gap so a later 4 dB onset starts after the gap', () => {
      const detector = new VADWhisperDetector();
      const timeline = { index: 0 };
      // 190 ms of 6 dB modulation forms a candidate that does not reach 200 ms.
      const candidate = feed(detector, timeline, evolvingPattern(10, { ratios: [-3, -9] }).slice(0, 19));
      assert.equal(candidate.at(-1).phase, 'candidate');

      feed(detector, timeline, quiet(20, { floor: testFloorDb }));
      const patternStart = timeline.index * frameDuration;
      const outputs = feed(detector, timeline, evolvingPattern(10, { ratios: [-3, -7], alternativeEligible: true }));
      const onset = outputs.find((output) => output.confirmedOnsetStartSeconds !== null);
      assert.ok(onset, 'expected a 4 dB alternative onset after the reset');
      assert.ok(onset.confirmedOnsetStartSeconds >= patternStart - 1e-9, 'the stale candidate start must not survive the gap');
    });

    describe('recorder eligibility for alternative onset', () => {
      // Wraps the detector so each callback's eligibility is observable without a test-only hook.
      function observeEligibility(harness) {
        const observed = [];
        const detector = harness.whisperDetector;
        const processOriginal = detector.process.bind(detector);
        detector.process = (input) => {
          observed.push(input.alternativeOnsetEligible);
          return processOriginal(input);
        };
        return observed;
      }

      function adaptiveRecorder() {
        return makeAdaptiveHarness({ recorderConfig: { vadSource: 'adaptive' } });
      }

      it('grants eligibility while the endpoint is onsetPending', () => {
        const harness = adaptiveRecorder();
        const observed = observeEligibility(harness);
        prefillAmbient(harness);
        harness.endpoint.state = 'onsetPending';
        const before = observed.length;
        harness.drive(-40, frameDuration, { highBandRatioDb: whisperRatioDb });
        const callback = observed.slice(before);
        assert.ok(callback.length > 0, 'the adaptive detector ran');
        assert.ok(callback.every((value) => value === true));
      });

      it('gives every slice of a short onsetPending callback the eligibility fixed at its start', () => {
        const harness = adaptiveRecorder();
        const observed = observeEligibility(harness);
        prefillAmbient(harness);
        harness.endpoint.state = 'onsetPending';
        const adaptiveSubframes = [0, 1, 2, 3].map(() => ({ sampleCount: 40, frameDb: -40, highBandRatioDb: whisperRatioDb }));
        const before = observed.length;
        harness.drive(-40, frameDuration, { highBandRatioDb: whisperRatioDb, adaptiveSubframes });
        const callback = observed.slice(before);
        assert.equal(callback.length, 4);
        assert.ok(callback.every((value) => value === true));
      });

      it('withholds eligibility from every slice of a callback that starts in endPending', () => {
        const harness = adaptiveRecorder();
        const observed = observeEligibility(harness);
        prefillAmbient(harness);
        harness.endpoint.state = 'endPending';
        const adaptiveSubframes = [0, 1, 2, 3].map(() => ({ sampleCount: 40, frameDb: -40, highBandRatioDb: whisperRatioDb }));
        const before = observed.length;
        harness.drive(-40, frameDuration, { highBandRatioDb: whisperRatioDb, adaptiveSubframes });
        const callback = observed.slice(before);
        assert.equal(callback.length, 4);
        assert.ok(callback.every((value) => value === false));
      });

      it('confirms a cold whisper start through the real endpoint machine on an eligible idle callback', () => {
        const harness = adaptiveRecorder();
        const calls = [];
        const detector = harness.whisperDetector;
        const processOriginal = detector.process.bind(detector);
        detector.process = (input) => {
          calls.push({ eligible: input.alternativeOnsetEligible });
          return processOriginal(input);
        };
        primeFloorAt(harness, -66);
        for (let index = 0; index < 300; index += 1) harness.drive(-66, frameDuration);
        assert.equal(harness.endpoint.state, 'idle');

        const steps = [];
        for (const frame of evolvingPattern(10, { ratios: [whisperRatioDb, -7] })) {
          const before = harness.endpoint.state;
          const start = calls.length;
          harness.drive(frame.db, frameDuration, { highBandRatioDb: frame.ratio });
          steps.push({ before, after: harness.endpoint.state, eligible: calls.slice(start).map((call) => call.eligible) });
        }

        const starts = steps.filter((step) => step.before === 'idle' && step.after !== 'idle');
        assert.ok(starts.length > 0, 'the whisper pattern starts an utterance from idle');
        assert.ok(starts[0].eligible.length > 0 && starts[0].eligible.every((value) => value === true),
          'the callback that leaves idle was eligible for the alternative onset');
      });
    });
  });

});
