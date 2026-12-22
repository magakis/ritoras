import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { makeRecorderHarness } from '../lib/recorder-sim.mjs';

// Adaptive continuous coverage: every converted sample is delivered exactly once, in source order.
// A confirmed onset cuts the armed pause at max(pauseStart, candidateStart - pre-roll, unsent cursor),
// labelled 'endpoint' as in Swift. Cap-forced sends are labelled 'forced_cap'. The stop remainder is
// 'disk_remainder' on the disk path and 'flush' without it. These tests assert the exact ordered
// source ranges, not only totals.

const FRAME_MS = 10;
const FRAME_SECONDS = FRAME_MS / 1_000;
// 100 ms frames are 1,600 samples, which divide the 960,000-sample cap evenly.
const LONG_FRAME_SECONDS = 0.1;
const CAP_SAMPLES = 60 * 16_000;
const SPEECH_DB = -20;
const SILENCE_DB = -80;
// Adaptive takes Silero evidence when it is supplied; speech and silence probabilities as in the
// adaptive stop-trailing tests.
const SPEECH_PROBABILITY = 0.9;
const SILENCE_PROBABILITY = 0.1;
const PRE_ROLL_MS = 500;
const POST_ROLL_SAMPLES = 400 * 16;
const CUT_REASON = 'endpoint';
const CAP_REASON = 'forced_cap';
const NON_DISK_REMAINDER = 'flush';
const DISK_REMAINDER = 'disk_remainder';
const TRIM_STATES = [false, true];
const FILTER_STATES = [false, true];

function makeHarness({
  diskRecovery = false,
  trimTrailingSilenceOnStopEnabled = false,
  vadSilenceFilteringEnabled = false,
  endpointMachineEnabled = true,
  minChunkSamples = 0,
  minSpeechSamples = 0,
  vadSource = 'adaptive',
  gateConfig = { mode: 'static', staticRms: 0.025 },
  onEvent,
} = {}) {
  return makeRecorderHarness({
    frameMs: FRAME_MS,
    endpointSilenceMs: 1_000,
    endpointConfig: {
      onsetMs: 70,
      endEvidenceMs: 100,
      endpointSilenceMs: 1_000,
      resumeMs: 120,
      ambiguousRescueMs: 320,
    },
    endpointMachineEnabled,
    minChunkSamples,
    minSpeechSamples,
    maxNoiseSamples: 6 * 16_000,
    gateConfig,
    recorderConfig: {
      vadSource,
      sileroStartThreshold: 0.45,
      sileroStopThreshold: 0.30,
      sileroSmoothingSteps: 1,
      postRollSamples: POST_ROLL_SAMPLES,
      vadSilenceFilteringPreRollMs: PRE_ROLL_MS,
      trimTrailingSilenceOnStopEnabled,
      vadSilenceFilteringEnabled,
    },
    diskRecovery,
    onEvent,
  });
}

// Each drive helper returns the session sample at which its first frame started.
function speech(harness, frames, seconds = FRAME_SECONDS) {
  const start = harness.sessionElapsedSamples;
  for (let index = 0; index < frames; index += 1) {
    harness.drive(SPEECH_DB, seconds, { sileroProbability: SPEECH_PROBABILITY });
  }
  return start;
}

function quiet(harness, frames, seconds = FRAME_SECONDS) {
  const start = harness.sessionElapsedSamples;
  for (let index = 0; index < frames; index += 1) {
    harness.drive(SILENCE_DB, seconds, { sileroProbability: SILENCE_PROBABILITY });
  }
  return start;
}

// Continuous cut boundaries depend on the Swift pre-roll (vadSilenceFilteringPreRollSamples).
function preRollSamples(harness) {
  const value = harness.vadSilenceFilteringPreRollSamples;
  assert.ok(
    Number.isFinite(value),
    'harness must expose vadSilenceFilteringPreRollSamples (Swift pre-roll); continuous cut boundaries depend on it',
  );
  return value;
}

// A confirmed onset cuts the pending interval [next, onset) at onset - pre-roll, never before next.
function expectedCut(harness, onset, next = 0) {
  return Math.max(next, onset - Math.min(preRollSamples(harness), onset - next));
}

function emitEvents(events) {
  return events.filter(event => event.k === 'emit');
}

function spans(events) {
  return emitEvents(events).map(event => [event.sourceStartSample, event.sourceEndSample, event.r]);
}

// Chunks must start at 0, each start where the previous chunk ended, carry consecutive IDs,
// be non-empty, and end exactly at totalSamples.
function assertTilesFrom0(events, totalSamples, label) {
  const emissions = emitEvents(events);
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

// Returns only the events the stop produced.
function stopHarness(harness, events) {
  const firstStopEventIndex = events.length;
  harness.end({ flush: true });
  return events.slice(firstStopEventIndex);
}

// Open-utterance rescue: a silent whisper callback votes 'continuing' only inside an open utterance
// (speechActive or endPending) whose levels sit well above the shadow floor and still vary. drive()
// returns { frameRecord, ... }; the helpers below return frameRecord, which carries wcHold on the
// callbacks the rescue voted on.
describe('adaptive open-utterance rescue', () => {
  const WEAK_SILERO = 0.1;
  // The shadow DSP gate needs an adaptive floor: a static threshold sits far above whisper levels.
  const ADAPTIVE_GATE = { mode: 'adaptive', adaptiveAbsoluteSpeechFloorDb: -80 };

  // Level and high-band ratio alternate every 40 ms: a varied whisper spectrum. The levels default to
  // -62/-70 dB; a caller passes its own pair.
  function whisperFrame(harness, index, { upperDb = -62, lowerDb = -70 } = {}) {
    const upperHalf = Math.floor(index / 4) % 2 === 1;
    return harness.drive(upperHalf ? upperDb : lowerDb, FRAME_SECONDS, {
      highBandRatioDb: upperHalf ? -16 : -8,
      sileroProbability: WEAK_SILERO,
    }).frameRecord;
  }

  // Constant level and a flat high-band ratio: a steady fan or hiss with no variation to rescue.
  function flatFrame(harness) {
    return harness.drive(-66, FRAME_SECONDS, {
      highBandRatioDb: -8,
      sileroProbability: WEAK_SILERO,
    }).frameRecord;
  }

  // Whisper at the utterance level: -28/-22 dB against the -20 dB speech reference. Every callback stays
  // within utteranceResetMarginDb (12 dB) of the reference, which descends at most 1 dB/s (3 dB over the
  // 3 s), so qualification keeps the rescued votes.
  const NEAR_REFERENCE_WHISPER = { upperDb: -22, lowerDb: -28 };
  // Quiet whisper at -62/-70 dB: the nearer level sits about 42 dB under the reference, past the margin.
  const FAR_REFERENCE_WHISPER = { upperDb: -62, lowerDb: -70 };

  for (const vadSource of ['adaptive', 'test']) {
    it(`${vadSource}: a confirmed start survives 3 s of varying whisper with weak Silero`, () => {
      const harness = makeHarness({ vadSource, gateConfig: ADAPTIVE_GATE });
      quiet(harness, 30);
      speech(harness, 80);
      assert.equal(harness.endpoint.state, 'speechActive', 'the start must be confirmed first');
      let rescued = 0;
      for (let index = 0; index < 300; index += 1) {
        if (whisperFrame(harness, index, NEAR_REFERENCE_WHISPER).wcHold === true) rescued += 1;
      }
      assert.ok(rescued > 0, 'the rescue must vote on some whisper callbacks');
      assert.equal(harness.endpoint.state, 'speechActive', 'the utterance must stay open through the whisper');
    });

    it(`${vadSource}: a rescued whisper vote more than utteranceResetMarginDb below the reference is stripped`, () => {
      const harness = makeHarness({ vadSource, gateConfig: ADAPTIVE_GATE });
      quiet(harness, 30);
      speech(harness, 80);
      assert.ok(
        harness.utteranceLevelReferenceDb - FAR_REFERENCE_WHISPER.upperDb > harness.utteranceResetMarginDb,
        'the whisper must sit beyond the reset margin below the reference',
      );
      let rescued = 0;
      for (let index = 0; index < 300; index += 1) {
        if (whisperFrame(harness, index, FAR_REFERENCE_WHISPER).wcHold === true) rescued += 1;
      }
      assert.ok(rescued > 0, 'the rescue must vote before qualification strips the vote');
      assert.notEqual(harness.endpoint.state, 'speechActive', 'stripped votes must not hold the utterance open');
    });
  }

  it('adaptive: the rescue never votes from idle or onsetPending', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    quiet(harness, 20);
    // 40 ms of whisper is below the 70 ms onset, so the endpoint can only be idle or onsetPending.
    for (let index = 0; index < 4; index += 1) {
      const record = whisperFrame(harness, index);
      assert.notEqual(record.wcHold, true, `callback ${index} is idle or onsetPending and must not rescue`);
      assert.ok(['idle', 'onsetPending'].includes(harness.endpoint.state), 'the endpoint must not be speechActive');
    }
  });

  it('adaptive: a flat fan after speech loses the rescue and reaches the endpoint without a reanchor or cap', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    quiet(harness, 30);
    speech(harness, 80);
    let rescuedAfter500Ms = 0;
    // 2.5 s of flat fan: the first 500 ms may still vote, after that the rescue must not.
    for (let index = 0; index < 250; index += 1) {
      const record = flatFrame(harness);
      if (index >= 50 && record.wcHold === true) rescuedAfter500Ms += 1;
    }
    assert.equal(rescuedAfter500Ms, 0, 'a flat fan must lose the rescue within 500 ms');
    assert.equal(harness.endpoint.state, 'idle', 'the utterance must reach its endpoint within 2.5 s');
  });

  // Guard parameters, driven straight through applyAdaptiveRescue. Callbacks are contiguous 800-sample
  // (50 ms) steps over a shadow floor of -70 dB, so the margin line is -62 dB and the 500 ms window
  // holds 10 callbacks.
  const RESCUE_FLOOR_DB = -70;
  const RESCUE_STEP_SAMPLES = 800;
  const RESCUE_DEFAULTS = {
    detected: 'silence',
    callbackDb: -61.25,
    startSamples: 0,
    endSamples: RESCUE_STEP_SAMPLES,
    shadowEvidence: 'continuing',
    shadowFloorDb: RESCUE_FLOOR_DB,
    didReanchor: false,
    utteranceOpen: true,
    rescueEligible: true,
  };

  function callRescue(harness, overrides) {
    return harness.applyAdaptiveRescue({ ...RESCUE_DEFAULTS, ...overrides });
  }

  // Appends one contiguous callback; cursor.next is the sample where the next callback starts.
  function stepRescue(harness, cursor, callbackDb, overrides = {}) {
    const startSamples = cursor.next;
    const endSamples = startSamples + RESCUE_STEP_SAMPLES;
    cursor.next = endSamples;
    return callRescue(harness, { callbackDb, startSamples, endSamples, ...overrides });
  }

  it('margin: a callback 7.9 dB above the floor does not vote, and 8.0 dB does', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    assert.equal(stepRescue(harness, cursor, -67.5), 'silence', 'the seed is below the margin');
    assert.equal(stepRescue(harness, cursor, -62.1), 'silence', 'floor + 7.9 dB is inside the margin');
    assert.equal(stepRescue(harness, cursor, -62), 'continuing', 'floor + 8 dB clears the margin');
  });

  it('spread: 4.75 dB of level variation does not vote, and 5.0 dB does', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    assert.equal(stepRescue(harness, cursor, -66.25), 'silence', 'the seed is below the margin');
    assert.equal(stepRescue(harness, cursor, -61.5), 'silence', 'a 4.75 dB spread is below 5 dB');
    assert.equal(stepRescue(harness, cursor, -61.25), 'continuing', 'a 5.0 dB spread votes');
  });

  it('window: a level older than 500 ms no longer counts toward the spread', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    assert.equal(stepRescue(harness, cursor, -66.25), 'silence');
    // Callback k ends at 800 * k samples. The seed (end 800) is inside the window through k = 10 (end 8000).
    for (let index = 2; index <= 10; index += 1) {
      assert.equal(stepRescue(harness, cursor, -61.25), 'continuing', `callback ${index} is inside the window`);
    }
    assert.equal(stepRescue(harness, cursor, -61.25), 'silence', 'the seed has left the 500 ms window');
  });

  it('gap: a discontinuous callback clears the history and restarts the window', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    stepRescue(harness, cursor, -66.25);
    assert.equal(
      callRescue(harness, { callbackDb: -61.25, startSamples: 5_000, endSamples: 5_800 }),
      'silence',
      'the callback after a gap cannot use the seed before it',
    );
    assert.equal(harness.adaptiveRescueLevels.length, 1, 'only the discontinuous callback remains');
  });

  it('reanchor: the reanchor callback abstains and restarts the history', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    stepRescue(harness, cursor, -66.25);
    assert.equal(stepRescue(harness, cursor, -61.25, { didReanchor: true }), 'silence', 'a reanchor abstains');
    assert.equal(harness.adaptiveRescueLevels.length, 1, 'the history restarts at the reanchor callback');
    assert.equal(stepRescue(harness, cursor, -61.25), 'silence', 'the seed before the reanchor is gone');
  });

  it('non-finite callback or floor abstains, and a non-finite callback is not recorded', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    stepRescue(harness, cursor, -66.25);
    assert.equal(stepRescue(harness, cursor, NaN), 'silence', 'a NaN callback abstains');
    assert.equal(harness.adaptiveRescueLevels.length, 0, 'a NaN callback clears the history and is not recorded');
    stepRescue(harness, cursor, -66.25);
    assert.equal(
      stepRescue(harness, cursor, -61.25, { shadowFloorDb: NaN }),
      'silence',
      'a NaN floor abstains',
    );
    assert.equal(
      stepRescue(harness, cursor, -61.25, { shadowFloorDb: null }),
      'silence',
      'a missing floor abstains',
    );
  });

  it('closed utterance: an idle callback clears the history and abstains', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    stepRescue(harness, cursor, -66.25);
    assert.equal(stepRescue(harness, cursor, -61.25, { utteranceOpen: false }), 'silence');
    assert.equal(harness.adaptiveRescueLevels.length, 0, 'an idle callback clears the history');
  });

  it('onsetPending: the callback is recorded but cannot vote, and the next eligible callback sees it', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    stepRescue(harness, cursor, -66.25);
    assert.equal(stepRescue(harness, cursor, -61.25, { rescueEligible: false }), 'silence');
    assert.equal(harness.adaptiveRescueLevels.length, 2, 'the open-utterance history still records the callback');
    assert.equal(stepRescue(harness, cursor, -61.25), 'continuing', 'the recorded callback counts toward the spread');
  });

  it('shadow: a silent shadow DSP vote does not rescue', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    stepRescue(harness, cursor, -66.25);
    assert.equal(stepRescue(harness, cursor, -61.25, { shadowEvidence: 'silence' }), 'silence');
  });

  it('history is capped at 64 callbacks', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    const cursor = { next: 0 };
    for (let index = 0; index < 100; index += 1) {
      stepRescue(harness, cursor, index % 2 === 0 ? -61.25 : -66.25);
    }
    assert.equal(harness.adaptiveRescueLevels.length, 64);
  });

  it('test: a quiet override vetoes the rescue vote, so the utterance still closes', () => {
    const harness = makeHarness({ vadSource: 'test', gateConfig: ADAPTIVE_GATE });
    // The quiet threshold sits above every whisper level, so each whisper frame is quiet and overrides
    // the rescue's vote to silence. The rescue is still attempted, so wcHold stays true.
    harness.computePauseQuietThresholdDb = () => -40;
    quiet(harness, 30);
    speech(harness, 80);
    let attempted = 0;
    for (let index = 0; index < 400; index += 1) {
      if (whisperFrame(harness, index).wcHold === true) attempted += 1;
    }
    assert.ok(attempted > 0, 'the rescue must still be attempted, so the veto is what decides the vote');
    assert.equal(harness.endpoint.state, 'idle', 'the quiet veto must let the endpoint close');
  });

  it('test: a flat fan after speech loses the rescue and reaches the endpoint within 3 s', () => {
    const harness = makeHarness({ vadSource: 'test', gateConfig: ADAPTIVE_GATE });
    quiet(harness, 30);
    speech(harness, 80);
    let rescuedAfter500Ms = 0;
    for (let index = 0; index < 300; index += 1) {
      const record = flatFrame(harness);
      if (index >= 50 && record.wcHold === true) rescuedAfter500Ms += 1;
    }
    assert.equal(rescuedAfter500Ms, 0, 'a flat fan must lose the rescue within 500 ms');
    assert.equal(harness.endpoint.state, 'idle', 'the utterance must reach its endpoint within 3 s');
  });

  it('silero: the rescue never runs, so whisper-shaped frames leave no hold and the endpoint stays idle', () => {
    const harness = makeHarness({ vadSource: 'silero', gateConfig: ADAPTIVE_GATE });
    quiet(harness, 20);
    for (let index = 0; index < 60; index += 1) {
      assert.notEqual(whisperFrame(harness, index).wcHold, true, `frame ${index} must not carry a rescue hold`);
    }
    assert.equal(harness.endpoint.state, 'idle');
  });
});

describe('adaptive continuous coverage: pauses and onsets', () => {
  it('live: a confirmed pause splits at the new onset minus pre-roll, and the stop delivers the rest', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    const onset = speech(harness, 80);
    quiet(harness, 150);
    const cut = expectedCut(harness, onset);
    assert.deepEqual(spans(events), [[0, cut, CUT_REASON]], 'only the confirmed cut may send before stop');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'live pause split');
    assert.deepEqual(spans(events), [
      [0, cut, CUT_REASON],
      [cut, total, NON_DISK_REMAINDER],
    ]);
    assert.equal(harness.effectiveVADSource, 'adaptive');
  });

  it('aborted onset does not cut; the armed cut survives to the real onset', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    // 30 ms of speech is below the 70 ms onset, so this candidate is a false start.
    speech(harness, 3);
    quiet(harness, 150);
    assert.deepEqual(spans(events), [], 'a false start must not send anything');

    const onset = speech(harness, 80);
    quiet(harness, 150);
    const cut = expectedCut(harness, onset);
    assert.deepEqual(spans(events), [[0, cut, CUT_REASON]], 'the cut must use the real onset, not the false start');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'aborted onset');
  });

  it('nine quiet islands tile into nine exact ranges', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    const onsets = [];
    for (let island = 0; island < 9; island += 1) {
      if (island > 0) quiet(harness, 150);
      onsets.push(speech(harness, 80));
    }
    quiet(harness, 150);

    const expected = [];
    let cursor = 0;
    for (const onset of onsets.slice(1)) {
      const cut = expectedCut(harness, onset, cursor);
      expected.push([cursor, cut, CUT_REASON]);
      cursor = cut;
    }
    const total = harness.sessionElapsedSamples;
    expected.push([cursor, total, NON_DISK_REMAINDER]);

    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'nine islands');
    assert.deepEqual(spans(events), expected);
  });

  it('endpoint off: the legacy silence threshold arms the cut and the first resumed speech frame confirms it', () => {
    const events = [];
    const harness = makeHarness({ endpointMachineEnabled: false, onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    const onset = speech(harness, 80);
    quiet(harness, 150);
    const cut = expectedCut(harness, onset);
    assert.deepEqual(spans(events), [[0, cut, CUT_REASON]]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'endpoint off');
  });

  it('endpoint off: a gap below the legacy silence threshold does not cut', () => {
    const events = [];
    const harness = makeHarness({ endpointMachineEnabled: false, onEvent: event => events.push(event) });
    speech(harness, 80);
    // 500 ms is below the 1 s legacy threshold.
    quiet(harness, 50);
    speech(harness, 80);
    quiet(harness, 150);
    assert.deepEqual(spans(events), [], 'no cut may send below the legacy threshold');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assert.deepEqual(spans(events), [[0, total, NON_DISK_REMAINDER]]);
  });

  it('route reset keeps the armed cut and the PCM, so the boundary stays exact', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    harness.resetAfterRouteChange();
    const onset = speech(harness, 80);
    quiet(harness, 150);
    const cut = expectedCut(harness, onset);
    assert.deepEqual(spans(events), [[0, cut, CUT_REASON]], 'route reset must not drop the armed cut');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'route reset after pause');
  });

  it('route reset during an onset candidate still tiles the full interval', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    speech(harness, 3);
    harness.resetAfterRouteChange();
    speech(harness, 80);
    quiet(harness, 150);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'route reset during candidate');
  });

  it('cancel drains nothing after the confirmed cut', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    speech(harness, 80);
    const beforeCancel = events.length;

    harness.end({ flush: false });
    const cancelEvents = events.slice(beforeCancel);
    assert.equal(emitEvents(cancelEvents).length, 0, 'cancel must not emit chunks');
    assert.equal(cancelEvents.some(event => event.k === 'stop_flush'), false, 'cancel must not flush');
    assert.ok(cancelEvents.some(event => event.k === 'session_end'));
  });

  it('model fault falls back to DSP boundary evidence without losing coverage', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    // A non-finite probability is a model fault; Adaptive falls back before consuming the frame.
    harness.drive(SPEECH_DB, FRAME_SECONDS, { sileroProbability: Number.NaN });
    speech(harness, 79);
    quiet(harness, 150);
    const onset = speech(harness, 80);
    quiet(harness, 150);

    assert.ok(events.some(event => event.k === 'adaptive_fallback_dsp'), 'the fault must be reported');
    const cut = expectedCut(harness, onset);
    assert.deepEqual(spans(events), [[0, cut, CUT_REASON]]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'DSP fallback');
  });

  it('variable callback sizes tile exactly with the same single cut', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    // Callback lengths of 80, 160, 360 and 592 samples, cycled through.
    const callbackSeconds = [0.005, FRAME_SECONDS, 0.0225, 0.037];
    let callback = 0;
    const next = () => {
      const seconds = callbackSeconds[callback % callbackSeconds.length];
      callback += 1;
      return seconds;
    };
    const driveRun = (dB, frames) => {
      const start = harness.sessionElapsedSamples;
      const sileroProbability = dB === SPEECH_DB ? SPEECH_PROBABILITY : SILENCE_PROBABILITY;
      for (let index = 0; index < frames; index += 1) harness.drive(dB, next(), { sileroProbability });
      return start;
    };
    driveRun(SPEECH_DB, 120);
    driveRun(SILENCE_DB, 200);
    const onset = driveRun(SPEECH_DB, 120);
    driveRun(SILENCE_DB, 200);

    const cut = expectedCut(harness, onset);
    assert.deepEqual(spans(events), [[0, cut, CUT_REASON]]);
    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'variable callbacks');
  });
});

describe('adaptive continuous coverage: filtering and trim do not carve the interval', () => {
  for (const trim of TRIM_STATES) {
    for (const filter of FILTER_STATES) {
      it(`pause before stop is delivered whole (trim=${trim}, filter=${filter})`, () => {
        const events = [];
        const harness = makeHarness({
          trimTrailingSilenceOnStopEnabled: trim,
          vadSilenceFilteringEnabled: filter,
          onEvent: event => events.push(event),
        });
        speech(harness, 80);
        quiet(harness, 150);
        const total = harness.sessionElapsedSamples;

        stopHarness(harness, events);
        assertTilesFrom0(events, total, `trim=${trim} filter=${filter}`);
        assert.deepEqual(spans(events), [[0, total, NON_DISK_REMAINDER]]);
      });
    }
  }
});

describe('adaptive continuous coverage: nonzero minimums', () => {
  // The resumed utterance is eight speech frames (80 ms). Its pending speech counts toward its own
  // minimum, so a 50 ms minimum arms its pause. Counting only the onset frame would leave it below.
  it('a resumed utterance keeps its pending speech and arms its own cut', () => {
    const events = [];
    const harness = makeHarness({ minSpeechSamples: 800, onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    const onsetB = speech(harness, 8);
    quiet(harness, 150);
    const onsetC = speech(harness, 80);
    const firstCut = expectedCut(harness, onsetB);
    const secondCut = expectedCut(harness, onsetC, firstCut);
    assert.deepEqual(spans(events), [
      [0, firstCut, CUT_REASON],
      [firstCut, secondCut, CUT_REASON],
    ], 'the resumed utterance must arm its own cut before stop');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'resumed utterance above minimum');
    assert.deepEqual(spans(events), [
      [0, firstCut, CUT_REASON],
      [firstCut, secondCut, CUT_REASON],
      [secondCut, total, NON_DISK_REMAINDER],
    ]);
  });

  // The same eight-frame resumed utterance is below a 100 ms minimum: its pause arms nothing, so the
  // next onset cuts nothing and the utterance merges forward.
  it('a short resumed utterance below the minimum merges into the next one', () => {
    const events = [];
    const harness = makeHarness({ minSpeechSamples: 1_600, onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    const onsetB = speech(harness, 8);
    quiet(harness, 150);
    speech(harness, 80);
    const firstCut = expectedCut(harness, onsetB);
    assert.deepEqual(spans(events), [[0, firstCut, CUT_REASON]], 'only the first cut may send before stop');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'short resumed utterance merged');
    assert.deepEqual(spans(events), [
      [0, firstCut, CUT_REASON],
      [firstCut, total, NON_DISK_REMAINDER],
    ]);
  });
});

describe('adaptive open-utterance rescue: state boundaries', () => {
  const WEAK_SILERO = 0.1;
  const ADAPTIVE_GATE = { mode: 'adaptive', adaptiveAbsoluteSpeechFloorDb: -80 };

  // Same varied whisper spectrum as the rescue suite above.
  function whisperFrame(harness, index) {
    const upperHalf = Math.floor(index / 4) % 2 === 1;
    return harness.drive(upperHalf ? -62 : -70, FRAME_SECONDS, {
      highBandRatioDb: upperHalf ? -16 : -8,
      sileroProbability: WEAK_SILERO,
    }).frameRecord;
  }

  // Same whisper levels with no Silero probability, so the callback is DSP-only once fallback has switched.
  function dspWhisperFrame(harness, index) {
    const upperHalf = Math.floor(index / 4) % 2 === 1;
    return harness.drive(upperHalf ? -62 : -70, FRAME_SECONDS, {
      highBandRatioDb: upperHalf ? -16 : -8,
    }).frameRecord;
  }

  function flatFrame(harness) {
    return harness.drive(-66, FRAME_SECONDS, {
      highBandRatioDb: -8,
      sileroProbability: WEAK_SILERO,
    }).frameRecord;
  }

  it('endPending: one speech callback does not resume the utterance, and sustained speech does', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    speech(harness, 80);
    quiet(harness, 15);
    assert.equal(harness.endpoint.state, 'endPending', 'the pause must enter endPending first');
    speech(harness, 1);
    assert.notEqual(harness.endpoint.state, 'speechActive', 'a single callback must not resume');
    speech(harness, 15);
    assert.equal(harness.endpoint.state, 'speechActive', 'sustained speech must resume');
  });

  it('merge: a below-minimum utterance that closes clears the rescue history', () => {
    const harness = makeHarness({ minSpeechSamples: 1_600, gateConfig: ADAPTIVE_GATE });
    speech(harness, 8);
    for (let index = 0; index < 6; index += 1) whisperFrame(harness, index);
    assert.ok(harness.adaptiveRescueLevels.length > 0, 'the open utterance must collect rescue history');
    quiet(harness, 150);
    assert.equal(harness.endpoint.state, 'idle', 'the short utterance must close');
    assert.equal(harness.adaptiveRescueLevels.length, 0, 'the merge boundary must clear the history');
  });

  it('fallback: switching to DSP clears the rescue history, and the DSP callbacks never rescue', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    speech(harness, 80);
    for (let index = 0; index < 30; index += 1) whisperFrame(harness, index);
    assert.ok(harness.adaptiveRescueLevels.length > 0, 'the open whisper must collect history before fallback');
    harness.drive(-62, FRAME_SECONDS, { highBandRatioDb: -16, sileroProbability: Number.NaN });
    harness.drive(-62, FRAME_SECONDS, { highBandRatioDb: -16, sileroProbability: Number.NaN });
    assert.equal(harness.effectiveVADSource, 'adaptive_fallback_dsp');
    assert.equal(harness.adaptiveRescueLevels.length, 0, 'fallback must clear the history');
    for (let index = 0; index < 30; index += 1) {
      assert.notEqual(dspWhisperFrame(harness, index).wcHold, true, `DSP callback ${index} must not rescue`);
    }
  });

  it('60 s cap: the rescue cannot extend an open utterance past the continuous cap', () => {
    const events = [];
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE, onEvent: event => events.push(event) });
    speech(harness, 80);
    let index = 0;
    while (harness.sessionElapsedSamples < CAP_SAMPLES + 3_200) {
      whisperFrame(harness, index);
      index += 1;
    }
    assert.deepEqual(spans(events)[0], [0, CAP_SAMPLES, CAP_REASON], 'the cap must force the first send at exactly 60 s');
  });

  it('adaptive: a flat fan after speech reaches idle at the 1 s profile pause, not at a reanchor or cap', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    quiet(harness, 30);
    speech(harness, 80);
    let frames = 0;
    while (harness.endpoint.state !== 'idle' && frames < 400) {
      flatFrame(harness);
      frames += 1;
    }
    assert.equal(harness.endpoint.state, 'idle', 'the flat fan must reach idle');
    const idleMs = frames * FRAME_MS;
    assert.ok(idleMs >= 1_000 && idleMs <= 1_600, `idle after ${idleMs} ms must sit at the 1 s pause plus the 500 ms rescue window`);
  });

  // Silence at -70 dB sits above the -80 dB floor clamp, so the floor leaves its init clamp and the
  // 8 s stuck-run timer is the only reanchor source. Flat strong speech keeps the machine out of idle.
  it('reanchor timer: a flat speech run reanchors at the 8 s stuck-run timer, not the init clamp', () => {
    const harness = makeHarness({ gateConfig: ADAPTIVE_GATE });
    for (let index = 0; index < 40; index += 1) {
      harness.drive(-70, FRAME_SECONDS, { highBandRatioDb: -8, sileroProbability: SILENCE_PROBABILITY });
    }
    const silenceEndSamples = harness.sessionElapsedSamples;
    let reanchorMs = -1;
    for (let index = 0; index < 1_300 && reanchorMs < 0; index += 1) {
      const before = harness.reanchorEventCount;
      harness.drive(-50, FRAME_SECONDS, { highBandRatioDb: -8, sileroProbability: SPEECH_PROBABILITY });
      if (harness.reanchorEventCount > before) {
        reanchorMs = (harness.sessionElapsedSamples - silenceEndSamples) / 16;
      }
    }
    assert.ok(reanchorMs >= 0, 'the 8 s timer must reanchor during 13 s of flat speech');
    assert.ok(reanchorMs >= 7_950 && reanchorMs <= 8_200, `the reanchor at ${reanchorMs} ms must come from the 8 s timer`);
  });

  for (const vadSource of ['adaptive', 'test']) {
    it(`${vadSource}: qualification strips a rescued vote more than the reset margin below an established reference`, () => {
      // Each call gets a fresh harness: a qualification call updates the reference it reads.
      const establishedHarness = () => {
        const harness = makeHarness({ vadSource, gateConfig: ADAPTIVE_GATE });
        harness.utteranceReferenceEstablished = true;
        harness.utteranceLevelReferenceDb = -50;
        return harness;
      };
      const margin = establishedHarness().utteranceResetMarginDb;
      const stripped = establishedHarness()
        .qualifyEndpointEvidence('continuing', 'continuing', -50 - margin - 1, 800, FRAME_SECONDS, 'speechActive');
      assert.equal(stripped.evidence, 'ambiguous');
      assert.equal(stripped.state, 'stripped');
      const kept = establishedHarness()
        .qualifyEndpointEvidence('continuing', 'continuing', -50 - margin + 1, 800, FRAME_SECONDS, 'speechActive');
      assert.equal(kept.evidence, 'continuing', 'a vote within the margin must pass qualification');
    });
  }
});

describe('adaptive continuous coverage: short and empty stops', () => {
  for (const diskRecovery of [false, true]) {
    const remainder = diskRecovery ? DISK_REMAINDER : NON_DISK_REMAINDER;

    it(`50 ms stop delivers one bounded range (disk=${diskRecovery})`, () => {
      const events = [];
      const harness = makeHarness({ diskRecovery, onEvent: event => events.push(event) });
      speech(harness, 5);
      const total = harness.sessionElapsedSamples;

      stopHarness(harness, events);
      assert.deepEqual(spans(events), [[0, total, remainder]]);
      assertTilesFrom0(events, total, `short stop disk=${diskRecovery}`);
    });

    it(`empty session stop emits nothing (disk=${diskRecovery})`, () => {
      const events = [];
      const harness = makeHarness({ diskRecovery, onEvent: event => events.push(event) });
      const stopEvents = stopHarness(harness, events);
      assert.equal(emitEvents(stopEvents).length, 0, 'an empty suffix must not send a chunk');
      assert.ok(stopEvents.some(event => event.k === 'session_end'));
    });
  }
});

describe('adaptive continuous coverage: silence and speech caps', () => {
  it('all silence of exactly one cap sends one cap chunk, and the stop sends nothing', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    quiet(harness, CAP_SAMPLES / 1_600, LONG_FRAME_SECONDS);
    assert.deepEqual(spans(events), [[0, CAP_SAMPLES, CAP_REASON]]);

    const stopEvents = stopHarness(harness, events);
    assert.equal(emitEvents(stopEvents).length, 0, 'the exact-cap suffix is empty');
    assertTilesFrom0(events, CAP_SAMPLES, 'exact cap');
  });

  it('all silence of two caps plus a short tail sends two cap chunks and the exact tail', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    quiet(harness, 2 * CAP_SAMPLES / 1_600, LONG_FRAME_SECONDS);
    assert.deepEqual(spans(events), [
      [0, CAP_SAMPLES, CAP_REASON],
      [CAP_SAMPLES, 2 * CAP_SAMPLES, CAP_REASON],
    ]);
    quiet(harness, 2, LONG_FRAME_SECONDS);

    const total = 2 * CAP_SAMPLES + 3_200;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'two caps plus tail');
    assert.deepEqual(spans(events), [
      [0, CAP_SAMPLES, CAP_REASON],
      [CAP_SAMPLES, 2 * CAP_SAMPLES, CAP_REASON],
      [2 * CAP_SAMPLES, total, NON_DISK_REMAINDER],
    ]);
  });

  it('uninterrupted speech is forced at each cap and the stop delivers the overflow', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    // 2.5 caps of speech: no pause means no natural cut, so the cap alone forces the sends.
    speech(harness, 1_500, LONG_FRAME_SECONDS);
    assert.deepEqual(spans(events), [
      [0, CAP_SAMPLES, CAP_REASON],
      [CAP_SAMPLES, 2 * CAP_SAMPLES, CAP_REASON],
    ]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'uninterrupted speech');
    assert.deepEqual(spans(events).at(-1), [2 * CAP_SAMPLES, total, NON_DISK_REMAINDER]);
  });

  it('a natural cut inside the stream is followed by cap-forced sends on the new side', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 150);
    const onset = speech(harness, 1_500, LONG_FRAME_SECONDS);
    const cut = expectedCut(harness, onset);
    const total = harness.sessionElapsedSamples;

    // Only the natural cut and the two cap-forced sends fit before the remainder.
    const firstCapEnd = cut + CAP_SAMPLES;
    const secondCapEnd = cut + 2 * CAP_SAMPLES;
    assert.ok(total - secondCapEnd < CAP_SAMPLES, 'the remainder must be below the cap');
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'natural cut then cap');
    assert.deepEqual(spans(events), [
      [0, cut, CUT_REASON],
      [cut, firstCapEnd, CAP_REASON],
      [firstCapEnd, secondCapEnd, CAP_REASON],
      [secondCapEnd, total, NON_DISK_REMAINDER],
    ]);
  });
});
