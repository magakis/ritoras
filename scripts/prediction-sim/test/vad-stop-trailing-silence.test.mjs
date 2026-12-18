import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { makeRecorderHarness } from '../lib/recorder-sim.mjs';

const FRAME_MS = 10;
const POST_ROLL_SAMPLES = 400 * 16;
const VAD_PROFILES = ['dsp', 'silero'];
const DISK_PATHS = [false, true];
const TOGGLE_STATES = [false, true];

function makeHarness({
  profile,
  diskRecovery,
  trimTrailingSilenceOnStopEnabled,
  endpointSilenceMs = 1_000,
  maxNoiseSamples = 6 * 16_000,
  diskWriteFailureAfterSamples = null,
  recorderOverrides = {},
  gateConfig = { mode: 'static', staticRms: 0.025 },
  onEvent,
}) {
  return makeRecorderHarness({
    frameMs: FRAME_MS,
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
    maxNoiseSamples,
    gateConfig,
    recorderConfig: {
      vadSource: profile,
      sileroStartThreshold: 0.45,
      sileroStopThreshold: 0.30,
      sileroSmoothingSteps: 1,
      postRollSamples: POST_ROLL_SAMPLES,
      trimTrailingSilenceOnStopEnabled,
      ...recorderOverrides,
    },
    diskRecovery,
    diskWriteFailureAfterSamples,
    onEvent,
  });
}

function driveFrames(harness, profile, kind, count) {
  const frameDb = kind === 'speech' ? -20 : -80;
  const sileroProbability = kind === 'speech' ? 0.9 : 0.1;
  for (let index = 0; index < count; index += 1) {
    if (profile === 'silero') {
      harness.drive(frameDb, FRAME_MS / 1_000, { sileroProbability });
    } else {
      harness.drive(frameDb, FRAME_MS / 1_000);
    }
  }
}

function emitEvents(events) {
  return events.filter(event => event.k === 'emit');
}

function endpointEmissions(events) {
  return emitEvents(events).filter(event => event.r === 'endpoint');
}

function stopHarness(harness, events) {
  const firstStopEventIndex = events.length;
  harness.end({ flush: true });
  return events.slice(firstStopEventIndex);
}

function driveSpeechUntilEndpoint(harness, events, profile) {
  const previousEndpointCount = endpointEmissions(events).length;
  driveFrames(harness, profile, 'speech', 80);
  let silenceFrames = 0;
  while (endpointEmissions(events).length === previousEndpointCount && silenceFrames < 250) {
    driveFrames(harness, profile, 'silence', 1);
    silenceFrames += 1;
  }
  const endpointEmission = endpointEmissions(events)[previousEndpointCount];
  assert.ok(endpointEmission, `${profile} endpoint must emit before stop`);
  return endpointEmission;
}

describe('manual stop trailing-silence rule', () => {
  for (const profile of VAD_PROFILES) {
    for (const diskRecovery of DISK_PATHS) {
      for (const trimTrailingSilenceOnStopEnabled of TOGGLE_STATES) {
        for (const tailMs of [200, 2_000]) {
          it(
            `case 1: ${profile}, ${diskRecovery ? 'disk' : 'memory'}, toggle ${trimTrailingSilenceOnStopEnabled ? 'on' : 'off'}, ${tailMs} ms`,
            () => {
              const events = [];
              const harness = makeHarness({
                profile,
                diskRecovery,
                trimTrailingSilenceOnStopEnabled,
                onEvent: event => events.push(event),
              });
              const endpointEmission = driveSpeechUntilEndpoint(harness, events, profile);
              const emissionsBeforeStop = emitEvents(events).length;
              driveFrames(harness, profile, 'silence', tailMs / FRAME_MS);
              const stopEndSample = harness.sessionElapsedSamples;
              const pendingSilenceSamples = stopEndSample - endpointEmission.sourceEndSample;

              const stopEvents = stopHarness(harness, events);
              const stopEmissions = stopEvents.filter(event => event.k === 'emit');
              assert.ok(stopEvents.some(event => event.k === 'session_end'));

              assert.equal(harness.sessionConfig.trimTrailingSilenceOnStopEnabled,
                trimTrailingSilenceOnStopEnabled);
              if (trimTrailingSilenceOnStopEnabled) {
                assert.equal(stopEmissions.length, 0,
                  'silence-only pending audio must not be emitted');
                assert.deepEqual(harness.lastStopTailDecision, {
                  action: 'suppress',
                  trimmedSamples: 0,
                  suppressedSamples: pendingSilenceSamples,
                });
              } else {
                assert.equal(harness.lastStopTailDecision.action, 'passthrough');
                assert.equal(stopEmissions.length, 1);
                assert.equal(stopEmissions[0].n, pendingSilenceSamples);
                assert.equal(emitEvents(events).length, emissionsBeforeStop + 1);
              }
            },
          );
        }
      }
    }

    for (const diskRecovery of DISK_PATHS) {
      for (const trimTrailingSilenceOnStopEnabled of TOGGLE_STATES) {
        for (const tailMs of [0, 200, 900]) {
          it(
            `case 2: ${profile}, ${diskRecovery ? 'disk' : 'memory'}, toggle ${trimTrailingSilenceOnStopEnabled ? 'on' : 'off'}, ${tailMs} ms tail`,
            () => {
              const events = [];
              const harness = makeHarness({
                profile,
                diskRecovery,
                trimTrailingSilenceOnStopEnabled,
                endpointSilenceMs: 2_000,
                onEvent: event => events.push(event),
              });
              driveFrames(harness, profile, 'speech', 80);
              driveFrames(harness, profile, 'silence', tailMs / FRAME_MS);
              assert.equal(emitEvents(events).length, 0,
                'stop occurs before an endpoint emission');

              const stopEndSample = harness.sessionElapsedSamples;
              const tailSamples = tailMs * 16;
              const expectedTrimSamples = trimTrailingSilenceOnStopEnabled
                ? Math.max(0, tailSamples - POST_ROLL_SAMPLES)
                : 0;
              const expectedEndSample = stopEndSample - expectedTrimSamples;
              const stopEvents = stopHarness(harness, events);
              const stopEmissions = stopEvents.filter(event => event.k === 'emit');

              assert.ok(stopEvents.some(event => event.k === 'session_end'));
              assert.equal(stopEmissions.length, 1);
              assert.equal(stopEmissions[0].sourceEndSample, expectedEndSample);
              assert.equal(stopEmissions[0].n, expectedEndSample);
              assert.deepEqual(harness.lastStopTailDecision, {
                action: trimTrailingSilenceOnStopEnabled ? 'trim' : 'passthrough',
                trimmedSamples: expectedTrimSamples,
                suppressedSamples: 0,
              });
            },
          );
        }
      }
    }
  }

  for (const profile of VAD_PROFILES) {
    for (const diskRecovery of DISK_PATHS) {
      it(`case 2 preserves a burst just before stop (${profile}, ${diskRecovery ? 'disk' : 'memory'})`, () => {
        const events = [];
        const harness = makeHarness({
          profile,
          diskRecovery,
          trimTrailingSilenceOnStopEnabled: true,
          endpointSilenceMs: 1_500,
          onEvent: event => events.push(event),
        });
        driveFrames(harness, profile, 'speech', 30);
        driveFrames(harness, profile, 'silence', 80);
        driveFrames(harness, profile, 'speech', 5);
        assert.equal(emitEvents(events).length, 0, 'the burst remains inside the endpoint window');

        const stopEndSample = harness.sessionElapsedSamples;
        const stopEvents = stopHarness(harness, events);
        const stopEmission = stopEvents.find(event => event.k === 'emit');

        assert.ok(stopEmission);
        assert.equal(stopEmission.sourceEndSample, stopEndSample);
        assert.equal(harness.lastStopTailDecision.action, 'trim');
        assert.equal(harness.lastStopTailDecision.trimmedSamples, 0);
      });
    }
  }

  for (const profile of VAD_PROFILES) {
    it(`suppresses an over-six-second shed tail after endpoint (${profile})`, () => {
      const events = [];
      const harness = makeHarness({
        profile,
        diskRecovery: true,
        trimTrailingSilenceOnStopEnabled: true,
        onEvent: event => events.push(event),
      });
      const endpointEmission = driveSpeechUntilEndpoint(harness, events, profile);
      const emissionsBeforeStop = emitEvents(events).length;
      driveFrames(harness, profile, 'silence', 7_000 / FRAME_MS);
      assert.ok(harness.retentionShedCount > 0, 'the tail must cross the bounded retained-gap limit');
      const expectedSuppressedSamples = harness.sessionElapsedSamples - endpointEmission.sourceEndSample;

      const stopEvents = stopHarness(harness, events);

      assert.equal(stopEvents.filter(event => event.k === 'emit').length, 0);
      assert.equal(emitEvents(events).length, emissionsBeforeStop);
      assert.equal(harness.lastStopTailDecision.action, 'suppress');
      assert.equal(harness.lastStopTailDecision.suppressedSamples, expectedSuppressedSamples);
      assert.ok(stopEvents.some(event => event.k === 'session_end'));
    });
  }

  it('preserves interior recovered spans before suppressing the terminal silence remainder', () => {
    const events = [];
    const harness = makeHarness({
      profile: 'dsp',
      diskRecovery: true,
      trimTrailingSilenceOnStopEnabled: true,
      endpointSilenceMs: 100,
      maxNoiseSamples: 1_600,
      onEvent: event => events.push(event),
    });
    driveFrames(harness, 'dsp', 'speech', 15);
    driveFrames(harness, 'dsp', 'silence', 20);
    const firstEmission = emitEvents(events).find(event => event.r === 'endpoint');
    assert.ok(firstEmission);
    driveFrames(harness, 'dsp', 'silence', 300);
    driveFrames(harness, 'dsp', 'speech', 15);
    driveFrames(harness, 'dsp', 'silence', 20);
    const endpointEmissions = emitEvents(events).filter(event => event.r === 'endpoint');
    assert.equal(endpointEmissions.length, 2);
    const latestEmission = endpointEmissions[1];
    driveFrames(harness, 'dsp', 'silence', 500);

    const stopEvents = stopHarness(harness, events);
    const interiorRemainders = stopEvents.filter(event => (
      event.k === 'emit'
      && event.r === 'disk_remainder'
      && event.sourceEndSample <= latestEmission.sourceEndSample
    ));

    assert.ok(interiorRemainders.length > 0);
    assert.ok(interiorRemainders.every(event => event.sourceStartSample >= firstEmission.sourceEndSample));
    assert.ok(stopEvents.every(event => (
      event.k !== 'emit'
      || event.r !== 'disk_remainder'
      || event.sourceEndSample <= latestEmission.sourceEndSample
    )));
    assert.equal(harness.lastStopTailDecision.action, 'suppress');
    assert.ok(harness.lastStopTailDecision.suppressedSamples > 0);
  });

  it('passes case-2 disk recovery through when a WAV write failed during speech', () => {
    const events = [];
    const writtenSamplesAtFailure = 500 * 16;
    const harness = makeHarness({
      profile: 'dsp',
      diskRecovery: true,
      trimTrailingSilenceOnStopEnabled: true,
      endpointSilenceMs: 2_000,
      diskWriteFailureAfterSamples: writtenSamplesAtFailure,
      onEvent: event => events.push(event),
    });
    driveFrames(harness, 'dsp', 'speech', 120);
    driveFrames(harness, 'dsp', 'silence', 90);
    assert.equal(emitEvents(events).length, 0, 'stop is inside the endpoint window');
    assert.equal(harness.diskWrittenSampleCount, writtenSamplesAtFailure);
    assert.ok(harness.sessionElapsedSamples > harness.diskWrittenSampleCount);

    const stopEvents = stopHarness(harness, events);
    const recovered = stopEvents.filter(event => event.k === 'emit' && event.r === 'disk_remainder');

    assert.equal(recovered.length, 1);
    assert.equal(recovered[0].sourceStartSample, 0);
    assert.equal(recovered[0].sourceEndSample, writtenSamplesAtFailure);
    assert.equal(recovered[0].n, writtenSamplesAtFailure);
    assert.deepEqual(harness.lastStopTailDecision, {
      action: 'passthrough',
      trimmedSamples: 0,
      suppressedSamples: 0,
    });
  });

  it('still trims the case-2 disk remainder when WAV writes cover the full session', () => {
    const events = [];
    const harness = makeHarness({
      profile: 'dsp',
      diskRecovery: true,
      trimTrailingSilenceOnStopEnabled: true,
      endpointSilenceMs: 2_000,
      onEvent: event => events.push(event),
    });
    driveFrames(harness, 'dsp', 'speech', 120);
    driveFrames(harness, 'dsp', 'silence', 90);
    assert.equal(harness.diskWrittenSampleCount, harness.sessionElapsedSamples);
    const expectedTrimSamples = 900 * 16 - POST_ROLL_SAMPLES;
    const expectedEndSample = harness.sessionElapsedSamples - expectedTrimSamples;

    const stopEvents = stopHarness(harness, events);
    const recovered = stopEvents.filter(event => event.k === 'emit' && event.r === 'disk_remainder');

    assert.equal(recovered.length, 1);
    assert.equal(recovered[0].sourceEndSample, expectedEndSample);
    assert.equal(recovered[0].n, expectedEndSample);
    assert.deepEqual(harness.lastStopTailDecision, {
      action: 'trim',
      trimmedSamples: expectedTrimSamples,
      suppressedSamples: 0,
    });
  });

  it('trims only the terminal case-2 span after an earlier disk emission', () => {
    const events = [];
    const harness = makeHarness({
      profile: 'dsp',
      diskRecovery: true,
      trimTrailingSilenceOnStopEnabled: true,
      endpointSilenceMs: 2_000,
      maxNoiseSamples: 1_600,
      onEvent: event => events.push(event),
    });
    const firstEmission = driveSpeechUntilEndpoint(harness, events, 'dsp');
    driveFrames(harness, 'dsp', 'silence', 5_000 / FRAME_MS);
    const secondEmission = driveSpeechUntilEndpoint(harness, events, 'dsp');
    assert.ok(secondEmission.sourceEndSample > 0);
    assert.ok(harness.retentionShedCount > 0);
    driveFrames(harness, 'dsp', 'speech', 80);
    driveFrames(harness, 'dsp', 'silence', 900 / FRAME_MS);
    assert.equal(emitEvents(events).filter(event => event.r === 'endpoint').length, 2);

    const unadjustedSpans = harness.diskRecoverySpans();
    const sessionEndSample = harness.sessionElapsedSamples;
    const expectedTrimSamples = 900 * 16 - POST_ROLL_SAMPLES;
    const expectedEndSample = sessionEndSample - expectedTrimSamples;
    const expectedSpans = unadjustedSpans.flatMap(span => {
      const endSample = Math.min(span.endSample, expectedEndSample);
      return endSample > span.startSample
        ? [{ startSample: span.startSample, endSample }]
        : [];
    });
    const interiorSpans = expectedSpans.filter(span => (
      span.startSample >= firstEmission.sourceEndSample
      && span.endSample <= secondEmission.sourceStartSample
    ));
    assert.ok(interiorSpans.length > 0, 'the disk-remainder plan includes an interior gap');

    const stopEvents = stopHarness(harness, events);
    const recovered = stopEvents.filter(event => event.k === 'emit' && event.r === 'disk_remainder');

    assert.deepEqual(recovered.map(event => ({
      startSample: event.sourceStartSample,
      endSample: event.sourceEndSample,
    })), expectedSpans);
    assert.equal(recovered.at(-1)?.sourceEndSample, expectedEndSample);
    assert.deepEqual(harness.lastStopTailDecision, {
      action: 'trim',
      trimmedSamples: expectedTrimSamples,
      suppressedSamples: 0,
    });
  });

  it('keeps empty and sub-250 ms stop-flush paths unchanged with the toggle enabled', () => {
    const emptyEvents = [];
    const emptyHarness = makeHarness({
      profile: 'dsp',
      diskRecovery: false,
      trimTrailingSilenceOnStopEnabled: true,
      onEvent: event => emptyEvents.push(event),
    });
    stopHarness(emptyHarness, emptyEvents);
    assert.ok(['empty', 'priming_window'].includes(
      emptyEvents.find(event => event.k === 'stop_flush')?.r,
    ));
    assert.equal(emitEvents(emptyEvents).length, 0);
    assert.ok(emptyEvents.some(event => event.k === 'session_end'));

    const tailEvents = [];
    const tailHarness = makeHarness({
      profile: 'dsp',
      diskRecovery: false,
      trimTrailingSilenceOnStopEnabled: true,
      endpointSilenceMs: 1_000,
      onEvent: event => tailEvents.push(event),
    });
    driveFrames(tailHarness, 'dsp', 'speech', 5);
    driveFrames(tailHarness, 'dsp', 'silence', 10);
    stopHarness(tailHarness, tailEvents);
    assert.equal(tailEvents.find(event => event.k === 'stop_flush')?.r, 'tail_floor');
    assert.equal(emitEvents(tailEvents).length, 0);
    assert.ok(tailEvents.some(event => event.k === 'discard' && event.r === 'tail_floor'));
  });
});

describe('adaptive VAD live, retention, stop and fallback', () => {
  const WHISPER_FRAMES = 25;

  // 40 ms level and high-band legs: quiet, spectrally varied whisper-like frames.
  function driveWhisper(harness, count) {
    for (let index = 0; index < count; index += 1) {
      const upperHalf = Math.floor(index / 4) % 2 === 1;
      harness.drive(upperHalf ? -62 : -70, FRAME_MS / 1_000, {
        highBandRatioDb: upperHalf ? -16 : -8,
      });
    }
  }

  function driveUntilEndpointSilence(harness, events) {
    let silenceFrames = 0;
    while (endpointEmissions(events).length === 0 && silenceFrames < 250) {
      harness.drive(-80, FRAME_MS / 1_000);
      silenceFrames += 1;
    }
    return endpointEmissions(events)[0];
  }

  function makeAdaptiveHarness(events, overrides = {}) {
    return makeHarness({
      profile: 'adaptive',
      diskRecovery: false,
      trimTrailingSilenceOnStopEnabled: false,
      onEvent: event => events.push(event),
      ...overrides,
    });
  }

  it('live: strong Silero speech ends at the endpoint and stays adaptive', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    const endpointEmission = driveSpeechUntilEndpoint(harness, events, 'silero');

    assert.ok(endpointEmission.n > 0);
    assert.equal(harness.effectiveVADSource, 'adaptive');
    assert.equal(events.some(event => event.k === 'adaptive_fallback_dsp'), false);
    assert.ok(stopHarness(harness, events).some(event => event.k === 'session_end'));
  });

  it('live: whisper-only speech with no Silero probability reaches the endpoint', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    driveWhisper(harness, 60);
    const endpointEmission = driveUntilEndpointSilence(harness, events);

    assert.ok(endpointEmission, 'whisper speech must end at the endpoint');
    assert.equal(harness.effectiveVADSource, 'adaptive');
  });

  it('floor: the whisper detector receives the shadow DSP floor after priming', () => {
    const events = [];
    // The relative floor needs the adaptive DSP gate; the static gate reports no floor by design.
    const harness = makeAdaptiveHarness(events, {
      gateConfig: {
        mode: 'adaptive',
        adaptiveDeltaDb: 10,
        adaptiveContinuationDeltaDb: 6,
        adaptiveSilenceDeltaDb: 3,
        adaptiveAbsoluteSpeechFloorDb: -80,
      },
    });
    const detector = harness.whisperDetector;
    const seenFloors = [];
    const originalProcess = detector.process.bind(detector);
    detector.process = input => {
      seenFloors.push(input.floorDb ?? null);
      return originalProcess(input);
    };
    // Quiet lead-in seeds the DSP floor before the whisper run.
    for (let index = 0; index < 100; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(harness, 60);

    assert.ok(seenFloors.length > 0, 'the detector must be called for every adaptive slice');
    assert.ok(seenFloors.every(floor => floor === null || Number.isFinite(floor)), 'floors must be finite or absent');
    assert.ok(seenFloors.some(floor => Number.isFinite(floor)), 'a finite DSP floor must reach the detector');
  });

  // Pause control: 1 s silence, then 60 frames (600 ms, 2.1–2.7 s into the pause) of either
  // structured whisper or constant matched-level noise, then 300 ms silence before stop.
  function driveResumptionPause(harness, kind) {
    for (let index = 0; index < 210; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    for (let index = 0; index < 60; index += 1) {
      if (kind === 'whisper') {
        const upperHalf = Math.floor(index / 4) % 2 === 1;
        harness.drive(upperHalf ? -62 : -70, FRAME_MS / 1_000, {
          highBandRatioDb: upperHalf ? -16 : -8,
        });
      } else {
        harness.drive(-62, FRAME_MS / 1_000, { highBandRatioDb: -8 });
      }
    }
    for (let index = 0; index < 30; index += 1) harness.drive(-80, FRAME_MS / 1_000);
  }

  it('pause: structured resumption at 2.1–2.7 s is kept while matched noise at those offsets is not', () => {
    const overlapsWindow = event => event.s0 < 2_700 && event.s1 > 2_100;

    const whisperEvents = [];
    const whisperHarness = makeAdaptiveHarness(whisperEvents, { trimTrailingSilenceOnStopEnabled: true });
    driveResumptionPause(whisperHarness, 'whisper');
    stopHarness(whisperHarness, whisperEvents);
    assert.ok(
      emitEvents(whisperEvents).some(overlapsWindow),
      'structured resumption must be emitted from the 2.1–2.7 s window',
    );

    const noiseEvents = [];
    const noiseHarness = makeAdaptiveHarness(noiseEvents, { trimTrailingSilenceOnStopEnabled: true });
    driveResumptionPause(noiseHarness, 'noise');
    stopHarness(noiseHarness, noiseEvents);
    assert.equal(
      emitEvents(noiseEvents).some(overlapsWindow),
      false,
      'matched-level noise at the same offsets must not be delivered',
    );
  });

  it('retention: a pending whisper candidate keeps its lookback under a tight gap cap', () => {
    const events = [];
    // 200 ms cap: the gap overflows during the pending candidate, which must not shed it.
    // Votes come only from fresh witnesses, so the run must carry 70 ms of consecutive onset
    // support after confirmation; bridge-only frames cannot earn it.
    const retentionWhisperFrames = 60;
    const harness = makeAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveWhisper(harness, retentionWhisperFrames);
    const endpointEmission = driveUntilEndpointSilence(harness, events);

    assert.ok(endpointEmission, 'whisper speech must end at the endpoint');
    assert.ok(
      endpointEmission.n >= retentionWhisperFrames * 160,
      `endpoint emitted ${endpointEmission.n} samples; expected the whole whisper run`,
    );
  });

  it('stop: an unfinished whisper candidate is kept by the stop flush', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    // 100 ms quiet lead-in plus a 170 ms whisper run clears the 250 ms stop-flush minimum
    // while the candidate is still unconfirmed (confirmation needs 200 ms of support).
    for (let index = 0; index < 10; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(harness, 17);
    const stopEmissions = emitEvents(stopHarness(harness, events));

    assert.ok(
      stopEmissions.some(event => event.n > 0),
      'an accepted pending candidate must reach the stop flush',
    );

    const trimEvents = [];
    const trimHarness = makeAdaptiveHarness(trimEvents, {
      trimTrailingSilenceOnStopEnabled: true,
      recorderOverrides: { postRollSamples: 0 },
    });
    for (let index = 0; index < 10; index += 1) trimHarness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(trimHarness, 17);
    const lastSupportSeconds = trimHarness.adaptiveLatestDetectorOutput?.lastSupportSeconds;
    assert.ok(Number.isFinite(lastSupportSeconds), 'accepted candidate must expose last support');
    const lastSupportSample = Math.round(lastSupportSeconds * 16_000);
    const stopEndSample = trimHarness.sessionElapsedSamples;
    const trimStopEmissions = emitEvents(stopHarness(trimHarness, trimEvents));
    const trimEmission = trimStopEmissions.find(event => event.n > 0);

    assert.ok(trimEmission, 'accepted candidate must survive a zero-postroll stop trim');
    assert.equal(trimHarness.lastStopTailDecision.action, 'trim');
    assert.equal(trimHarness.lastStopTailDecision.trimmedSamples, stopEndSample - lastSupportSample);
    assert.equal(trimEmission.sourceEndSample, lastSupportSample);
  });

  it('stop: a whisper run too short to form a candidate is discarded', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    driveWhisper(harness, 5);

    assert.equal(emitEvents(stopHarness(harness, events)).length, 0);
  });

  it('fallback: a non-finite probability switches to DSP once and DSP still ends speech', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    harness.drive(-80, FRAME_MS / 1_000, { sileroProbability: Number.NaN });
    harness.drive(-80, FRAME_MS / 1_000, { sileroProbability: Number.NaN });

    assert.equal(harness.effectiveVADSource, 'adaptive_fallback_dsp');
    assert.equal(harness.isModelBacked(), false);
    assert.equal(events.filter(event => event.k === 'adaptive_fallback_dsp').length, 1);

    const endpointEmission = driveSpeechUntilEndpoint(harness, events, 'dsp');
    assert.ok(endpointEmission.n > 0);
  });

  // Filtering on with zero pre-roll: only undecided or confirmed adaptive audio may be kept.
  function makeFilteringAdaptiveHarness(events, overrides = {}) {
    return makeAdaptiveHarness(events, {
      recorderOverrides: { vadSilenceFilteringEnabled: true, vadSilenceFilteringPreRollMs: 0 },
      ...overrides,
    });
  }

  function assertSpansDisjoint(spans, label) {
    for (let index = 1; index < spans.length; index += 1) {
      assert.ok(
        spans[index].startSample >= spans[index - 1].endSample,
        `${label}: spans ${index - 1} and ${index} overlap or are unsorted`,
      );
    }
  }

  function sumSpanSamples(spans) {
    return spans.reduce((total, span) => total + span.endSample - span.startSample, 0);
  }

  // 100 ms quiet lead-in, then whisper: the gap passes the 200 ms cap while the candidate
  // is still pending (170 ms of support, confirmation needs 200 ms).
  function driveLeadInThenPendingWhisper(harness) {
    for (let index = 0; index < 10; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(harness, 17);
  }

  it('filter: overflow filters quiet lead-in but keeps the pending candidate', () => {
    const events = [];
    const harness = makeFilteringAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveLeadInThenPendingWhisper(harness);

    assert.equal(harness.adaptivePhase, 'candidate');
    assert.ok(
      harness.filteredSourceSpans.length > 0,
      'quiet lead-in must be filtered under pressure with zero pre-roll',
    );
    assert.ok(
      harness.adaptiveProtectedSourceSpans.every(prot =>
        harness.retainedGapSourceSpans.some(span =>
          span.startSample <= prot.startSample && prot.endSample <= span.endSample)),
      'every protected candidate span must stay in the retained gap',
    );
  });

  it('lock: an undecided candidate holds its gap under pressure, never shed or moved unfiltered', () => {
    const events = [];
    const harness = makeFilteringAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveLeadInThenPendingWhisper(harness);

    assert.equal(harness.adaptivePhase, 'candidate');
    assert.ok(harness.adaptiveProtectedSourceSpans.length > 0, 'candidate audio must be protected');
    assert.ok(harness.retainedGapSamples > 0, 'a pending candidate must keep its gap');
    assert.equal(harness.accumulatorSamples, 0, 'a pending candidate must not move unfiltered');
  });

  it('no duplicate: promoted candidate spans never overlap or double-count samples', () => {
    const events = [];
    const harness = makeFilteringAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveWhisper(harness, WHISPER_FRAMES);

    assert.ok(harness.retainedGapSourceSpans.length > 0, 'the whisper run must keep gap audio');
    assertSpansDisjoint(harness.retainedGapSourceSpans, 'retained gap');
    assertSpansDisjoint(harness.retainedGapSpeechEvidenceSourceSpans, 'speech evidence');
    assert.equal(harness.retainedGapSamples, sumSpanSamples(harness.retainedGapSourceSpans));
    assert.ok(
      harness.adaptivePhase === 'candidate' || harness.adaptiveProtectedSourceSpans.length === 0,
      'a decided candidate must be promoted out of the protected set exactly once',
    );
  });

  function whisperFrame(harness, index) {
    const upperHalf = Math.floor(index / 4) % 2 === 1;
    harness.drive(upperHalf ? -62 : -70, FRAME_MS / 1_000, {
      highBandRatioDb: upperHalf ? -16 : -8,
    });
  }

  function spanCovers(spans, sample) {
    return spans.some(span => span.startSample < sample && span.endSample >= sample);
  }

  it('retention: a weak witness in the gap pins its own frame outside the normal lock, and pins survive idle frames', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    for (let index = 0; index < 10; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    const pinnedFrameEnds = [];
    for (let index = 0; index < 60; index += 1) {
      const gapBefore = harness.retainedGapSamples;
      whisperFrame(harness, index);
      const output = harness.adaptiveLatestDetectorOutput;
      const frameEnd = harness.sessionElapsedSamples;
      // Only gap frames are protected; accumulated frames are already held by the chunk.
      const frameInGap = harness.retainedGapSamples === gapBefore + FRAME_MS * 16;
      if (frameInGap && output?.retentionEvidence && output.phase !== 'normal') {
        pinnedFrameEnds.push(frameEnd);
        assert.ok(
          spanCovers(harness.adaptiveRetentionSourceSpans, frameEnd),
          `weak witness in ${output.phase} must pin its gap frame`,
        );
      }
    }
    assert.ok(
      pinnedFrameEnds.length > 0,
      'the whisper run must produce weak witness frames in the gap outside the normal lock',
    );
    // Quiet idle frames must not wipe pins while the gap they belong to is still held.
    for (let index = 0; index < 20; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    if (harness.retainedGapSamples > 0 && harness.retainedGapStartSessionSamples !== null) {
      const currentGapStart = harness.retainedGapStartSessionSamples;
      for (const frameEnd of pinnedFrameEnds.filter(sample => sample > currentGapStart)) {
        assert.ok(
          spanCovers(harness.adaptiveRetentionSourceSpans, frameEnd),
          `pin ending at ${frameEnd} was wiped by idle frames while its gap is held`,
        );
      }
    }
  });

  it('retention: a long whisper-shaped run pins at most one noise window', () => {
    const harness = makeAdaptiveHarness([], { maxNoiseSamples: 3_200 });
    let peakPinned = 0;
    for (let index = 0; index < 200; index += 1) {
      whisperFrame(harness, index);
      peakPinned = Math.max(peakPinned, sumSpanSamples(harness.adaptiveRetentionSourceSpans));
      assertSpansDisjoint(harness.adaptiveRetentionSourceSpans, 'retention');
    }
    assert.ok(peakPinned > 0, 'the whisper run must pin retention audio');
    assert.ok(peakPinned <= 3_200, `retention pinned ${peakPinned} samples; the cap is one noise window`);
  });

  it('retention: quiet and constant matched-level noise pin nothing; only structured weak frames do', () => {
    const quiet = makeAdaptiveHarness([]);
    let quietPinned = 0;
    for (let index = 0; index < 300; index += 1) {
      quiet.drive(-80, FRAME_MS / 1_000);
      quietPinned = Math.max(quietPinned, sumSpanSamples(quiet.adaptiveRetentionSourceSpans));
    }
    assert.equal(quietPinned, 0, 'quiet audio must not pin retention');

    // Constant level and high-band ratio: no spectral spread, so no weak witness.
    const noise = makeAdaptiveHarness([]);
    let noisePinned = 0;
    for (let index = 0; index < 300; index += 1) {
      noise.drive(-62, FRAME_MS / 1_000, { highBandRatioDb: -8 });
      noisePinned = Math.max(noisePinned, sumSpanSamples(noise.adaptiveRetentionSourceSpans));
    }
    assert.equal(noisePinned, 0, 'constant noise must not pin retention');
  });

  it('emit: retained ranges are emitted once, in order, without overlap', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    for (let index = 0; index < 10; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(harness, 60);
    driveUntilEndpointSilence(harness, events);
    stopHarness(harness, events);

    const emissions = emitEvents(events);
    assert.ok(emissions.length > 0, 'the whisper run must emit');
    for (let index = 1; index < emissions.length; index += 1) {
      assert.ok(
        emissions[index].sourceStartSample >= emissions[index - 1].sourceEndSample,
        `emission ${index} overlaps the previous emitted range`,
      );
    }
  });
});

describe('adaptive VAD variable callbacks and spectral shape', () => {
  const SAMPLES_PER_MS = 16;
  // Real callbacks are not a fixed 10 ms: 85 ms and 108 ms alternate here.
  const VARIABLE_CALLBACK_MS = [85, 108];
  const NORMAL_CALLBACK_MS = [10];
  const SUBFRAME_SAMPLES = 320;
  // 40 ms per level and high-band leg, so each leg clears the whisper minimum.
  const LEG_SAMPLES = 40 * SAMPLES_PER_MS;

  function makeAdaptiveHarness(events) {
    return makeHarness({
      profile: 'adaptive',
      diskRecovery: false,
      trimTrailingSilenceOnStopEnabled: false,
      onEvent: event => events.push(event),
    });
  }

  function makeClock() {
    return { samples: 0 };
  }

  function quietShapeAt() {
    return { frameDb: -80, highBandRatioDb: -30 };
  }

  // Level and high-band ratio both alternate every leg: a varied whisper spectrum.
  function whisperShapeAt(sample) {
    const upperHalf = Math.floor(sample / LEG_SAMPLES) % 2 === 1;
    return { frameDb: upperHalf ? -62 : -70, highBandRatioDb: upperHalf ? -16 : -8 };
  }

  // The level still alternates, but the high-band ratio never varies.
  function flatSpectrumShapeAt(sample) {
    const upperHalf = Math.floor(sample / LEG_SAMPLES) % 2 === 1;
    return { frameDb: upperHalf ? -62 : -70, highBandRatioDb: -8 };
  }

  // Splits a callback into 320-sample subframes followed by one remainder, as the recorder does.
  function subframesFor(startSample, sampleCount, shapeAt) {
    const subframes = [];
    for (let offset = 0; offset < sampleCount; offset += SUBFRAME_SAMPLES) {
      const count = Math.min(SUBFRAME_SAMPLES, sampleCount - offset);
      subframes.push({ sampleCount: count, ...shapeAt(startSample + offset) });
    }
    return subframes;
  }

  function driveCallback(harness, clock, durationMs, shapeAt) {
    const sampleCount = Math.round(durationMs * SAMPLES_PER_MS);
    const frameShape = shapeAt(clock.samples);
    harness.drive(frameShape.frameDb, sampleCount / 16_000, {
      highBandRatioDb: frameShape.highBandRatioDb,
      adaptiveSubframes: subframesFor(clock.samples, sampleCount, shapeAt),
    });
    clock.samples += sampleCount;
  }

  function driveForMs(harness, clock, durationsMs, totalMs, shapeAt) {
    const endSample = clock.samples + Math.round(totalMs * SAMPLES_PER_MS);
    for (let index = 0; clock.samples < endSample; index += 1) {
      driveCallback(harness, clock, durationsMs[index % durationsMs.length], shapeAt);
    }
  }

  // Drives quiet callbacks until the endpoint emits, and reports the silence it took.
  function driveQuietUntilEndpoint(harness, events, clock, durationsMs) {
    const silenceStart = clock.samples;
    for (let index = 0; endpointEmissions(events).length === 0
      && clock.samples - silenceStart < 5 * 16_000; index += 1) {
      driveCallback(harness, clock, durationsMs[index % durationsMs.length], quietShapeAt);
    }
    return {
      endpoint: endpointEmissions(events)[0],
      silenceSamples: clock.samples - silenceStart,
    };
  }

  // Quiet lead-in, a ~1.2 s whisper run, then quiet until the endpoint fires.
  function runWhisperScenario(durationsMs, shapeAt = whisperShapeAt) {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    const clock = makeClock();
    driveForMs(harness, clock, durationsMs, 200, quietShapeAt);
    const whisperStart = clock.samples;
    driveForMs(harness, clock, durationsMs, 1_200, shapeAt);
    const whisperSamples = clock.samples - whisperStart;
    const { endpoint, silenceSamples } = driveQuietUntilEndpoint(
      harness,
      events,
      clock,
      durationsMs,
    );
    return { harness, events, endpoint, whisperSamples, silenceSamples };
  }

  it('onset and offset: variable 85/108 ms callbacks confirm whisper and end at the endpoint', () => {
    const run = runWhisperScenario(VARIABLE_CALLBACK_MS);

    assert.ok(run.endpoint, 'whisper speech must end at the endpoint');
    assert.ok(
      run.endpoint.n >= run.whisperSamples,
      `endpoint emitted ${run.endpoint.n} samples; expected at least ${run.whisperSamples}`,
    );
    assert.equal(run.harness.effectiveVADSource, 'adaptive');
    assert.equal(run.events.some(event => event.k === 'adaptive_fallback_dsp'), false);
  });

  it('normal timing: 10 ms callbacks with the same whisper shape reach the endpoint', () => {
    const run = runWhisperScenario(NORMAL_CALLBACK_MS);

    assert.ok(run.endpoint, 'whisper speech must end at the endpoint');
    assert.ok(run.endpoint.n >= run.whisperSamples);
  });

  it('offset timing: variable callbacks end speech within one callback of normal timing', () => {
    const variable = runWhisperScenario(VARIABLE_CALLBACK_MS);
    const normal = runWhisperScenario(NORMAL_CALLBACK_MS);
    const largestCallbackSamples = Math.max(...VARIABLE_CALLBACK_MS) * SAMPLES_PER_MS;

    assert.ok(variable.endpoint && normal.endpoint, 'both timings must reach the endpoint');
    assert.ok(
      Math.abs(variable.silenceSamples - normal.silenceSamples) <= largestCallbackSamples,
      `silence to endpoint differs by ${variable.silenceSamples - normal.silenceSamples} samples`,
    );
  });

  it('spectral shape: a flat high-band ratio over variable callbacks never ends speech', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    const clock = makeClock();
    driveForMs(harness, clock, VARIABLE_CALLBACK_MS, 200, quietShapeAt);
    driveForMs(harness, clock, VARIABLE_CALLBACK_MS, 1_200, flatSpectrumShapeAt);
    const { endpoint } = driveQuietUntilEndpoint(harness, events, clock, VARIABLE_CALLBACK_MS);

    assert.equal(endpoint, undefined, 'without spectral variation, whisper must not confirm');
  });

  it('stop: a 170 ms unconfirmed candidate under 85/108 ms callbacks is kept by the stop flush', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    const clock = makeClock();
    // The whisper run reaches the 160 ms onset support, so a candidate exists. Its span
    // stays under the 200 ms confirmation span, so it is still pending at stop and the
    // stop flush must keep it through the stop-candidate criterion.
    driveCallback(harness, clock, 108, quietShapeAt);
    driveForMs(harness, clock, [85], 170, whisperShapeAt);
    const stopEmissions = emitEvents(stopHarness(harness, events));

    assert.ok(
      stopEmissions.some(event => event.n > 0),
      'an accepted pending candidate must reach the stop flush',
    );
  });
});

describe('endpoint emit keeps adaptive protected pins (Swift parity)', () => {
  it('carries adaptive protected pins across the endpoint gap clear', () => {
    const events = [];
    const harness = makeHarness({
      profile: 'dsp',
      diskRecovery: false,
      trimTrailingSilenceOnStopEnabled: false,
      onEvent: event => events.push(event),
    });
    driveFrames(harness, 'dsp', 'speech', 80);
    const pin = {
      startSample: harness.sessionElapsedSamples,
      endSample: harness.sessionElapsedSamples + 160,
    };
    harness.adaptiveProtectedSourceSpans.push({ ...pin });

    const previousEndpointCount = endpointEmissions(events).length;
    let silenceFrames = 0;
    while (endpointEmissions(events).length === previousEndpointCount && silenceFrames < 250) {
      driveFrames(harness, 'dsp', 'silence', 1);
      silenceFrames += 1;
    }
    assert.equal(endpointEmissions(events).length, previousEndpointCount + 1,
      'endpoint must emit before the pin is checked');
    assert.deepEqual(harness.adaptiveProtectedSourceSpans, [pin],
      'the emit must not drop protected pins that Swift keeps');
  });
});
