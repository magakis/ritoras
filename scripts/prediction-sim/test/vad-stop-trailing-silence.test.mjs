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

// Chunks must start at 0, each start where the previous chunk ended, carry consecutive IDs,
// be non-empty, and end exactly at totalSamples.
function assertTilesFrom0(emissions, totalSamples, label) {
  assert.ok(emissions.length > 0, `${label}: stop must deliver the pending interval`);
  let cursor = 0;
  emissions.forEach((emission, index) => {
    assert.ok(emission.n > 0, `${label}: chunk ${index} must not be empty`);
    assert.equal(emission.sourceStartSample, cursor, `${label}: chunk ${index} must start at ${cursor}`);
    assert.equal(
      emission.sourceEndSample - emission.sourceStartSample,
      emission.n,
      `${label}: chunk ${index} length must match its source span`,
    );
    assert.equal(emission.id, emissions[0].id + index, `${label}: chunk IDs must be consecutive`);
    cursor = emission.sourceEndSample;
  });
  assert.equal(cursor, totalSamples, `${label}: chunks must cover [0, ${totalSamples})`);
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

  // Continuous delivery sends nothing at the endpoint. A fixed quiet tail is long enough for the
  // endpoint machine to finalize; the pending interval is then delivered by the stop.
  function driveSilenceTail(harness, frames = 150) {
    for (let index = 0; index < frames; index += 1) harness.drive(-80, FRAME_MS / 1_000);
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

  it('live: strong Silero speech is held pending until stop and stays adaptive', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    driveFrames(harness, 'silero', 'speech', 80);
    driveFrames(harness, 'silero', 'silence', 150);
    assert.deepEqual(emitEvents(events), [], 'no send may precede stop without a confirmed onset');
    const totalSamples = harness.sessionElapsedSamples;

    const stopEvents = stopHarness(harness, events);
    assert.equal(harness.effectiveVADSource, 'adaptive');
    assert.equal(events.some(event => event.k === 'adaptive_fallback_dsp'), false);
    assert.ok(stopEvents.some(event => event.k === 'session_end'));
    assertTilesFrom0(emitEvents(events), totalSamples, 'silero stop');
  });

  it('live: whisper-only speech with no Silero probability is delivered whole at stop', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    driveWhisper(harness, 60);
    driveSilenceTail(harness);
    assert.deepEqual(emitEvents(events), [], 'whisper speech must not send before stop');
    const totalSamples = harness.sessionElapsedSamples;

    stopHarness(harness, events);
    assert.equal(harness.effectiveVADSource, 'adaptive');
    assertTilesFrom0(emitEvents(events), totalSamples, 'whisper stop');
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

  it('pause: structured resumption and matched noise at 2.1–2.7 s are both delivered in the stop range', () => {
    // Trim and filter settings do not carve the pending interval, so the stop delivers the
    // 2.1–2.7 s window for both kinds of pause audio inside one chunk.
    const windowStart = 2_100 * 16;
    const windowEnd = 2_700 * 16;
    for (const kind of ['whisper', 'noise']) {
      const events = [];
      const harness = makeAdaptiveHarness(events, { trimTrailingSilenceOnStopEnabled: true });
      driveResumptionPause(harness, kind);
      const totalSamples = harness.sessionElapsedSamples;
      stopHarness(harness, events);

      const emissions = emitEvents(events);
      assertTilesFrom0(emissions, totalSamples, `${kind} pause`);
      const covering = emissions.filter(
        emission => emission.sourceStartSample < windowEnd && emission.sourceEndSample > windowStart,
      );
      assert.equal(covering.length, 1, `${kind}: exactly one chunk must carry the 2.1–2.7 s window`);
      assert.ok(
        covering[0].sourceStartSample <= windowStart && covering[0].sourceEndSample >= windowEnd,
        `${kind}: the chunk must fully contain the 2.1–2.7 s window`,
      );
    }
  });

  it('retention: a pending whisper candidate is never shed under a tight gap cap; stop delivers it whole', () => {
    const events = [];
    // The 200 ms gap cap no longer sheds or moves audio on the continuous path: the whole run,
    // from sample 0, must reach the stop range.
    const retentionWhisperFrames = 60;
    const harness = makeAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveWhisper(harness, retentionWhisperFrames);
    driveSilenceTail(harness);
    const totalSamples = harness.sessionElapsedSamples;
    assert.ok(totalSamples >= retentionWhisperFrames * 160, 'the driven timeline must cover the whisper run');

    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'tight-cap whisper stop');
  });

  it('stop: an unfinished whisper candidate is delivered whole by the stop, with or without trim', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    // 100 ms quiet lead-in plus a 170 ms whisper run: the candidate is still unconfirmed at stop.
    for (let index = 0; index < 10; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(harness, 17);
    const stopEndSample = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), stopEndSample, 'unconfirmed candidate stop');

    const trimEvents = [];
    const trimHarness = makeAdaptiveHarness(trimEvents, {
      trimTrailingSilenceOnStopEnabled: true,
      recorderOverrides: { postRollSamples: 0 },
    });
    for (let index = 0; index < 10; index += 1) trimHarness.drive(-80, FRAME_MS / 1_000);
    driveWhisper(trimHarness, 17);
    const lastSupportSeconds = trimHarness.adaptiveLatestDetectorOutput?.lastSupportSeconds;
    assert.ok(Number.isFinite(lastSupportSeconds), 'accepted candidate must expose last support');
    const trimEndSample = trimHarness.sessionElapsedSamples;
    stopHarness(trimHarness, trimEvents);

    // Continuous delivery bypasses stop trim: the stop range still ends at the session end.
    assert.notEqual(trimHarness.lastStopTailDecision?.action, 'trim');
    assertTilesFrom0(emitEvents(trimEvents), trimEndSample, 'trim-enabled unconfirmed candidate stop');
  });

  it('stop: a whisper run too short to form a candidate is delivered as the stop suffix', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    driveWhisper(harness, 5);
    const totalSamples = harness.sessionElapsedSamples;
    assert.equal(totalSamples, 5 * 160);

    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'short whisper stop');
  });

  it('fallback: a non-finite probability switches to DSP once and the DSP stream is delivered at stop', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    harness.drive(-80, FRAME_MS / 1_000, { sileroProbability: Number.NaN });
    harness.drive(-80, FRAME_MS / 1_000, { sileroProbability: Number.NaN });

    assert.equal(harness.effectiveVADSource, 'adaptive_fallback_dsp');
    assert.equal(harness.isModelBacked(), false);
    assert.equal(events.filter(event => event.k === 'adaptive_fallback_dsp').length, 1);

    driveFrames(harness, 'dsp', 'speech', 80);
    driveFrames(harness, 'dsp', 'silence', 150);
    assert.deepEqual(emitEvents(events), [], 'DSP fallback must not send before stop');
    const totalSamples = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'DSP fallback stop');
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

  it('filter: overflow with filtering on keeps the lead-in and the pending candidate; nothing is filtered', () => {
    const events = [];
    const harness = makeFilteringAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveLeadInThenPendingWhisper(harness);

    assert.equal(harness.adaptivePhase, 'candidate');
    assert.equal(harness.filteredSourceSpans.length, 0, 'continuous delivery must not filter the lead-in');
    const totalSamples = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'filtering stop');
  });

  it('lock: an undecided candidate stays in the pending interval and is delivered at stop, not moved or shed', () => {
    const events = [];
    const harness = makeFilteringAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveLeadInThenPendingWhisper(harness);

    assert.equal(harness.adaptivePhase, 'candidate');
    assert.deepEqual(emitEvents(events), [], 'a pending candidate must not be sent before stop');
    const totalSamples = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'pending candidate stop');
  });

  it('no duplicate: the whisper run is delivered once, tiling the stop range without double-counting', () => {
    const events = [];
    const harness = makeFilteringAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    driveWhisper(harness, WHISPER_FRAMES);
    const totalSamples = harness.sessionElapsedSamples;
    stopHarness(harness, events);

    const emissions = emitEvents(events);
    assertTilesFrom0(emissions, totalSamples, 'whisper run stop');
    assert.equal(emissions.reduce((total, emission) => total + emission.n, 0), WHISPER_FRAMES * 160);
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

  it('retention: a weak-witness whisper run is delivered whole at stop, with no pin bookkeeping in the range', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    for (let index = 0; index < 10; index += 1) harness.drive(-80, FRAME_MS / 1_000);
    for (let index = 0; index < 60; index += 1) whisperFrame(harness, index);
    driveSilenceTail(harness, 20);
    const totalSamples = harness.sessionElapsedSamples;
    assert.equal(totalSamples, 90 * 160, 'the driven timeline must be 900 ms');

    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'weak witness stop');
  });

  it('retention: a long whisper-shaped run is held pending and delivered as one range at stop', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events, { maxNoiseSamples: 3_200 });
    for (let index = 0; index < 200; index += 1) whisperFrame(harness, index);
    assert.deepEqual(emitEvents(events), [], 'a continuous whisper run must not send before stop');
    const totalSamples = harness.sessionElapsedSamples;
    assert.equal(totalSamples, 200 * 160);

    stopHarness(harness, events);
    assertTilesFrom0(emitEvents(events), totalSamples, 'long whisper stop');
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
    driveSilenceTail(harness);
    const totalSamples = harness.sessionElapsedSamples;
    stopHarness(harness, events);

    // Ordered, consecutive, non-overlapping chunks: the stop range is tiled exactly once.
    assertTilesFrom0(emitEvents(events), totalSamples, 'retained-range stop');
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

  // Sum of emitted samples that fall inside [startSample, endSample).
  function overlapSamples(emissions, startSample, endSample) {
    return emissions.reduce((total, emission) => {
      const overlap = Math.min(emission.sourceEndSample, endSample)
        - Math.max(emission.sourceStartSample, startSample);
      return total + Math.max(0, overlap);
    }, 0);
  }

  // Stop range tiles [0, total) and the whisper span is delivered exactly once.
  function assertWhisperDelivered(run, label) {
    const emissions = emitEvents(run.events);
    assertTilesFrom0(emissions, run.totalSamples, label);
    assert.equal(
      overlapSamples(emissions, run.whisperStart, run.whisperStart + run.whisperSamples),
      run.whisperSamples,
      `${label}: the whisper run must be delivered exactly once`,
    );
  }

  // Quiet lead-in, a ~1.2 s whisper run, then a quiet tail. Continuous delivery sends nothing
  // before stop; the stop range must cover the whole timeline.
  function runWhisperScenario(durationsMs, shapeAt = whisperShapeAt) {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    const clock = makeClock();
    driveForMs(harness, clock, durationsMs, 200, quietShapeAt);
    const whisperStart = clock.samples;
    driveForMs(harness, clock, durationsMs, 1_200, shapeAt);
    const whisperSamples = clock.samples - whisperStart;
    // Read the phase at the end of the whisper run: the quiet tail resets it to idle.
    const confirmedPhase = harness.adaptivePhase;
    driveForMs(harness, clock, durationsMs, 1_000, quietShapeAt);
    assert.deepEqual(emitEvents(events), [], 'no send may precede stop');
    assert.equal(harness.sessionElapsedSamples, clock.samples, 'callback clock and session clock must agree');
    const totalSamples = clock.samples;
    stopHarness(harness, events);
    return { harness, events, whisperStart, whisperSamples, totalSamples, confirmedPhase };
  }

  it('onset and offset: variable 85/108 ms callbacks confirm whisper and deliver the run at stop', () => {
    const run = runWhisperScenario(VARIABLE_CALLBACK_MS);

    assert.equal(run.confirmedPhase, 'whisper', 'variable callbacks must confirm the whisper run');
    assertWhisperDelivered(run, 'variable callbacks');
    assert.equal(run.harness.effectiveVADSource, 'adaptive');
    assert.equal(run.events.some(event => event.k === 'adaptive_fallback_dsp'), false);
  });

  it('normal timing: 10 ms callbacks with the same whisper shape deliver the run at stop', () => {
    const run = runWhisperScenario(NORMAL_CALLBACK_MS);

    assertWhisperDelivered(run, 'normal callbacks');
  });

  it('offset timing: variable and normal callbacks drive the same whisper length within one callback', () => {
    const variable = runWhisperScenario(VARIABLE_CALLBACK_MS);
    const normal = runWhisperScenario(NORMAL_CALLBACK_MS);
    const largestCallbackSamples = Math.max(...VARIABLE_CALLBACK_MS) * SAMPLES_PER_MS;

    assertWhisperDelivered(variable, 'variable offset timing');
    assertWhisperDelivered(normal, 'normal offset timing');
    assert.ok(
      Math.abs(variable.whisperSamples - normal.whisperSamples) <= largestCallbackSamples,
      `whisper length differs by ${variable.whisperSamples - normal.whisperSamples} samples`,
    );
  });

  it('spectral shape: a flat high-band ratio over variable callbacks never confirms whisper', () => {
    const events = [];
    const harness = makeAdaptiveHarness(events);
    const clock = makeClock();
    driveForMs(harness, clock, VARIABLE_CALLBACK_MS, 200, quietShapeAt);
    driveForMs(harness, clock, VARIABLE_CALLBACK_MS, 1_200, flatSpectrumShapeAt);

    assert.notEqual(harness.adaptivePhase, 'whisper', 'without spectral variation, whisper must not confirm');
    stopHarness(harness, events);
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
    const totalSamples = harness.sessionElapsedSamples;
    assert.equal(totalSamples, clock.samples, 'callback clock and session clock must agree');
    stopHarness(harness, events);

    assertTilesFrom0(emitEvents(events), totalSamples, 'variable-callback pending candidate stop');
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
