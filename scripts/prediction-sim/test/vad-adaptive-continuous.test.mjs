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
    gateConfig: { mode: 'static', staticRms: 0.025 },
    recorderConfig: {
      vadSource: 'adaptive',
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
