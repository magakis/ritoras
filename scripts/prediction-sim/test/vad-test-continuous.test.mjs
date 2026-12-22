import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { makeRecorderHarness } from '../lib/recorder-sim.mjs';

// Test continuous coverage: the immediate pause policy. Test finalizes a pause at its first eligible
// decision, 2,400 ms of silence after the last speech frame, without waiting for the next onset. The
// chunk is [cursor, D - 6,400) and the final 400 ms, [D - 6,400, D), stays buffered for the next chunk
// or the stop. Timing comes from the harness (vadSource 'test'), so these cases pass no endpoint timing;
// the conflicting-settings case checks that Test ignores an explicit endpointSilenceMs. Adaptive's
// deferred cut is compared on identical PCM in its own case. The stop remainder is 'flush' without the
// disk path and 'disk_remainder' with it. These tests assert exact ordered source ranges.

const FRAME_MS = 10;
const FRAME_SAMPLES = 160;
const FRAME_SECONDS = FRAME_MS / 1_000;
// 100 ms frames are 1,600 samples, which divide the 960,000-sample cap evenly.
const LONG_FRAME_SAMPLES = 1_600;
const LONG_FRAME_SECONDS = 0.1;
const CAP_SAMPLES = 60 * 16_000;
const WINDOW_SAMPLES = 320;
const SPEECH_DB = -20;
const SILENCE_DB = -80;
// Test takes Adaptive's Silero evidence when it is supplied.
const SPEECH_PROBABILITY = 0.9;
const SILENCE_PROBABILITY = 0.1;
const PRE_ROLL_MS = 500;
const POST_ROLL_SAMPLES = 400 * 16;
// Test's fixed pause and retained suffix on the 16 kHz sample clock.
const PAUSE_SAMPLES = 2_400 * 16;
const RETAINED_SAMPLES = 400 * 16;
// 2,500 ms of quiet: one 100 ms past the 2,400 ms decision.
const QUIET_FRAMES = 250;
const CUT_REASON = 'endpoint';
const CAP_REASON = 'forced_cap';
const NON_DISK_REMAINDER = 'flush';
const DISK_REMAINDER = 'disk_remainder';
const TRIM_STATES = [false, true];
const FILTER_STATES = [false, true];

// Test takes its pause from the harness. An explicit endpointSilenceMs is passed only by the
// conflicting-settings case, where Test must ignore it.
function makeHarness({
  vadSource = 'test',
  endpointSilenceMs,
  diskRecovery = false,
  trimTrailingSilenceOnStopEnabled = false,
  vadSilenceFilteringEnabled = false,
  endpointMachineEnabled = true,
  minChunkSamples = 0,
  minSpeechSamples = 0,
  onEvent,
} = {}) {
  const timing = endpointSilenceMs === undefined ? {} : { endpointSilenceMs };
  return makeRecorderHarness({
    frameMs: FRAME_MS,
    ...timing,
    endpointConfig: {
      onsetMs: 70,
      endEvidenceMs: 100,
      resumeMs: 120,
      ambiguousRescueMs: 320,
      ...timing,
    },
    endpointMachineEnabled,
    minChunkSamples,
    minSpeechSamples,
    maxNoiseSamples: 6 * 16_000,
    gateConfig: { mode: 'static', staticRms: 0.025 },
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

// Explicit PCM: constant amplitude, so every window's mean square is exactly 10^(dB/10).
function pcmBlock(db, samples) {
  return new Float64Array(samples).fill(10 ** (db / 20));
}

// Drives one block in callbacks of the given sizes, cycled. Silero follows loudness unless overridden.
// Returns the session sample at which the block starts.
function driveBlock(harness, db, samples, {
  sizes = [160],
  sileroProbability = db >= -40 ? SPEECH_PROBABILITY : SILENCE_PROBABILITY,
} = {}) {
  const start = harness.sessionElapsedSamples;
  const block = pcmBlock(db, samples);
  let offset = 0;
  for (let index = 0; offset < samples; index += 1) {
    const size = Math.min(sizes[index % sizes.length], samples - offset);
    harness.drive(db, size / 16_000, { sileroProbability, rawSamples: block.subarray(offset, offset + size) });
    offset += size;
  }
  return start;
}

function emitEvents(events) {
  return events.filter(event => event.k === 'emit');
}

function spans(events) {
  return emitEvents(events).map(event => [event.sourceStartSample, event.sourceEndSample, event.r]);
}

// Finalize decisions that did not emit report here, so a same-frame finalize shows up as an outcome.
function outcomes(events) {
  return events.filter(event => event.k === 'outcome');
}

// Each emit carries its decision time on the session clock. Times never decrease, and no chunk ends after
// the moment it was emitted.
function assertEmitTelemetry(events) {
  let previous = 0;
  for (const emission of emitEvents(events)) {
    assert.equal(typeof emission.emittedAtSample, 'number', 'every emit carries emittedAtSample');
    assert.ok(emission.emittedAtSample >= previous, 'emit times never decrease');
    assert.ok(emission.sourceEndSample <= emission.emittedAtSample, 'no chunk ends after it was emitted');
    previous = emission.emittedAtSample;
  }
}

// The emitted chunks tile [0, totalSamples) exactly, in order, with consecutive IDs.
function assertTilesFrom0(events, totalSamples, label) {
  const emissions = emitEvents(events);
  assert.ok(emissions.length > 0, `${label}: something must be delivered`);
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
  assertEmitTelemetry(events);
}

// Returns only the events the stop produced.
function stopHarness(harness, events) {
  const firstStopEventIndex = events.length;
  harness.end({ flush: true });
  return events.slice(firstStopEventIndex);
}

// A decided pause: the decision is the first frame whose silence run reaches 2,400 ms, counted from
// the run start. The chunk ends 6,400 samples before that decision. `slackSamples` allows one callback
// of lateness when callbacks are longer than a frame. `pauseSamples` overrides the 2,400 ms decision
// only for a case whose qualification legitimately moves it.
function assertTestCut(emission, runStart, label, slackSamples = 0, pauseSamples = PAUSE_SAMPLES) {
  assert.ok(emission, `${label}: the pause must finalize`);
  const lag = emission.emittedAtSample - runStart;
  assert.ok(
    lag >= pauseSamples && lag <= pauseSamples + slackSamples,
    `${label}: decision must come ${pauseSamples / 16} ms into the silence run, got ${lag / 16} ms`,
  );
  assert.equal(emission.r, CUT_REASON, `${label}: the cut is labelled endpoint`);
  assert.equal(
    emission.emittedAtSample - emission.sourceEndSample,
    RETAINED_SAMPLES,
    `${label}: exactly 6,400 samples are retained before the decision`,
  );
}

// A live Test chunk ships at its decision, starts at sample 0, and leaves exactly 6,400 samples behind.
function assertLiveTestChunk(events, speechEndSample, slackSamples, label) {
  const liveEmissions = emitEvents(events);
  assert.equal(liveEmissions.length, 1, `${label}: exactly one chunk must ship before stop`);
  const [chunk] = liveEmissions;
  assert.equal(chunk.r, CUT_REASON, `${label}: the live chunk must come from the endpoint`);
  assert.equal(chunk.sourceStartSample, 0, `${label}: the live chunk must start at sample 0`);
  const shipLagSamples = chunk.emittedAtSample - speechEndSample;
  assert.ok(
    shipLagSamples >= PAUSE_SAMPLES && shipLagSamples <= PAUSE_SAMPLES + slackSamples,
    `${label}: chunk must ship ${shipLagSamples / 16} ms after speech end, within the pause plus one callback`,
  );
  assert.equal(
    chunk.emittedAtSample - chunk.sourceEndSample,
    RETAINED_SAMPLES,
    `${label}: the live chunk must leave exactly the 400 ms suffix for stop`,
  );
  return chunk;
}

// Stop delivers exactly what the live chunk left behind: from its end to the session end.
function assertStopSuffix(stopEvents, liveChunk, totalSamples, label) {
  const stopEmissions = emitEvents(stopEvents);
  assert.ok(stopEmissions.length > 0, `${label}: stop must deliver the suffix`);
  assert.equal(
    stopEmissions[0].sourceStartSample,
    liveChunk.sourceEndSample,
    `${label}: the suffix must start where the live chunk ends`,
  );
  const suffixSamples = stopEmissions.reduce((total, emission) => total + emission.n, 0);
  assert.ok(suffixSamples >= RETAINED_SAMPLES, `${label}: the suffix must hold at least 400 ms`);
  assert.equal(suffixSamples, totalSamples - liveChunk.sourceEndSample, `${label}: the suffix must end at session end`);
}

describe('test continuous coverage: decision timing', () => {
  it('a pause is decided 2,400 ms into its silence run and ships before stop, while silence continues', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, QUIET_FRAMES);
    assert.equal(harness.effectiveVADSource, 'test');
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'decided pause');
    assert.deepEqual(spans(events), [[0, cut.sourceEndSample, CUT_REASON]], 'only the decided cut precedes stop');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'decided pause');
    assert.deepEqual(spans(events), [
      [0, cut.sourceEndSample, CUT_REASON],
      [cut.sourceEndSample, total, NON_DISK_REMAINDER],
    ]);
  });

  it('a silence just short of 2,400 ms sends nothing before stop, and stop delivers the whole run once', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 239);
    assert.deepEqual(spans(events), [], 'no pause may send before its 2,400 ms decision');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'stop before decision');
    assert.deepEqual(spans(events), [[0, total, NON_DISK_REMAINDER]]);
  });

  it('a decision on the exact 2,400 ms frame ships live, and a stop there is contiguous', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, 240);
    const total = harness.sessionElapsedSamples;
    assert.equal(total, 80 * FRAME_SAMPLES + PAUSE_SAMPLES, 'the stop lands on the decision sample');
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'decision at stop');

    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'stop at decision');
    assert.deepEqual(spans(events), [
      [0, cut.sourceEndSample, CUT_REASON],
      [cut.sourceEndSample, total, NON_DISK_REMAINDER],
    ]);
  });

  it('a stop after the decision keeps the cut and delivers the rest once', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, 350);
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'stop after decision');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'stop after decision');
    assert.deepEqual(spans(events), [
      [0, cut.sourceEndSample, CUT_REASON],
      [cut.sourceEndSample, total, NON_DISK_REMAINDER],
    ]);
  });

  it('no repeat during silence: after the decision, more silence sends nothing until stop', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, QUIET_FRAMES);
    quiet(harness, 600);
    assert.equal(emitEvents(events).length, 1, 'the decision is the only send during silence');
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'long silence');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'long silence');
    assert.deepEqual(spans(events), [
      [0, cut.sourceEndSample, CUT_REASON],
      [cut.sourceEndSample, total, NON_DISK_REMAINDER],
    ]);
  });

  it('two pauses are each decided in their own silence run, before the next onset', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart1 = quiet(harness, QUIET_FRAMES);
    const onset = speech(harness, 80);
    const quietStart2 = quiet(harness, QUIET_FRAMES);
    assert.equal(emitEvents(events).length, 2, 'each pause must finalize during its own silence run');
    const [first, second] = emitEvents(events);
    assertTestCut(first, quietStart1, 'first pause');
    assert.ok(first.emittedAtSample < onset, 'the first cut is decided before the next onset');
    assertTestCut(second, quietStart2, 'second pause');
    assert.equal(second.sourceStartSample, first.sourceEndSample, 'the second chunk starts at the first cursor');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'two decided pauses');
    assert.deepEqual(spans(events).at(-1), [second.sourceEndSample, total, NON_DISK_REMAINDER]);
  });

  it('a route reset after a decision keeps the pending PCM and the cursor, so the tiling stays exact', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart1 = quiet(harness, QUIET_FRAMES);
    const [first] = emitEvents(events);
    assertTestCut(first, quietStart1, 'pause before route change');
    harness.resetAfterRouteChange();
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    assert.equal(emitEvents(events).length, 2, 'the pause after the route change must finalize');
    const [, second] = emitEvents(events);
    assert.equal(second.sourceStartSample, first.sourceEndSample, 'the route change keeps the cursor');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'route reset after decision');
  });

  it('a route reset during an onset still tiles the full interval', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    speech(harness, 3);
    harness.resetAfterRouteChange();
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'route reset during onset');
  });
});

describe('test continuous coverage: caps, spill and ties', () => {
  it('all silence of exactly one cap sends one cap chunk, and the stop sends nothing', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    quiet(harness, 600, LONG_FRAME_SECONDS);
    assert.deepEqual(spans(events), [[0, CAP_SAMPLES, CAP_REASON]]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assert.equal(total, CAP_SAMPLES);
    assert.deepEqual(spans(events), [[0, CAP_SAMPLES, CAP_REASON]]);
  });

  it('all silence of two caps plus a short tail sends two cap chunks and the exact tail', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    quiet(harness, 1_200, LONG_FRAME_SECONDS);
    quiet(harness, 30);
    assert.deepEqual(spans(events), [
      [0, CAP_SAMPLES, CAP_REASON],
      [CAP_SAMPLES, 2 * CAP_SAMPLES, CAP_REASON],
    ]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'two caps and tail');
    assert.deepEqual(spans(events).at(-1), [2 * CAP_SAMPLES, total, NON_DISK_REMAINDER]);
  });

  it('uninterrupted speech is forced at the cap and the stop delivers the overflow', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 700, LONG_FRAME_SECONDS);
    assert.deepEqual(spans(events), [[0, CAP_SAMPLES, CAP_REASON]]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'uninterrupted speech');
    assert.deepEqual(spans(events).at(-1), [CAP_SAMPLES, total, NON_DISK_REMAINDER]);
  });

  it('a pause decision on the cap sample: the cap wins the tie, emits once, and the overflow waits for stop', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    // 576 long speech frames end at 921,600 samples. 24 quiet frames then reach the 2,400 ms decision
    // at 960,000 samples, which is also the 60 s cap.
    speech(harness, 576, LONG_FRAME_SECONDS);
    const quietStart = quiet(harness, 24, LONG_FRAME_SECONDS);
    assert.equal(quietStart, 576 * LONG_FRAME_SAMPLES, 'the silence run starts after 576 speech frames');
    assert.deepEqual(spans(events), [[0, CAP_SAMPLES, CAP_REASON]], 'the cap wins the tie and emits once');
    // Regression: the cap frame skips the finalize, so it neither reports a merge nor sets the soft-latch
    // suppression, and the utterance stays open for what follows.
    assert.deepEqual(outcomes(events), [], 'no finalize outcome on the cap frame');
    assert.equal(harness.postFinalizeSoftLatchSuppressionSamplesRemaining, 0, 'no finalize ran on the cap frame');
    assert.equal(harness.continuousUtteranceOpen, true, 'the utterance stays open after a skipped finalize');

    quiet(harness, 2, LONG_FRAME_SECONDS);
    const total = harness.sessionElapsedSamples;
    assert.equal(total, CAP_SAMPLES + 2 * LONG_FRAME_SAMPLES);
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'cap tie');
    assert.deepEqual(spans(events), [
      [0, CAP_SAMPLES, CAP_REASON],
      [CAP_SAMPLES, total, NON_DISK_REMAINDER],
    ]);
  });

  it('a silent frame that crosses the cap and the pause threshold together emits only the cap chunk', () => {
    const events = [];
    // Endpoint machine off: the silence clock decides the pause on the frame that also crosses the cap.
    const harness = makeHarness({ endpointMachineEnabled: false, onEvent: event => events.push(event) });
    // 576 long speech frames end at 921,600 samples. One 4.8 s silent frame then ends at 998,400.
    speech(harness, 576, LONG_FRAME_SECONDS);
    quiet(harness, 1, 4.8);
    assert.deepEqual(spans(events), [[0, CAP_SAMPLES, CAP_REASON]], 'only the cap chunk is emitted on the frame');
    // Regression: the same-frame pause finalize is skipped, so it reports no merge outcome.
    assert.deepEqual(outcomes(events), [], 'no pause finalize outcome on the cap frame');
    assert.equal(harness.continuousUtteranceOpen, true, 'the utterance stays open after a skipped finalize');

    const total = harness.sessionElapsedSamples;
    assert.equal(total, 998_400);
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'silent cap frame');
    assert.deepEqual(spans(events), [
      [0, CAP_SAMPLES, CAP_REASON],
      [CAP_SAMPLES, total, NON_DISK_REMAINDER],
    ]);
  });

  it('a decided cut is followed by cap-forced sends measured from that cut', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, QUIET_FRAMES);
    speech(harness, 600, LONG_FRAME_SECONDS);
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'pause before the cap');
    assert.deepEqual(spans(events), [
      [0, cut.sourceEndSample, CUT_REASON],
      [cut.sourceEndSample, cut.sourceEndSample + CAP_SAMPLES, CAP_REASON],
    ]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'cut then cap');
  });
});

describe('test continuous coverage: endpoint machine, settings and fallback', () => {
  for (const endpointSilenceMs of [500, 1_000, 5_000]) {
    it(`an explicit endpointSilenceMs=${endpointSilenceMs} does not change the Test decision`, () => {
      const events = [];
      const harness = makeHarness({ endpointSilenceMs, onEvent: event => events.push(event) });
      assert.equal(harness.silenceThresholdSamples, PAUSE_SAMPLES, 'the harness threshold is the Test pause');
      speech(harness, 80);
      const quietStart = quiet(harness, 150);
      assert.deepEqual(spans(events), [], 'the setting must not decide a 1.5 s pause');
      quiet(harness, QUIET_FRAMES - 150);
      const [cut] = emitEvents(events);
      assertTestCut(cut, quietStart, `setting ${endpointSilenceMs} ms`);
    });
  }

  it('endpoint machine off: the legacy silence clock uses the same 2,400 ms decision', () => {
    const events = [];
    const harness = makeHarness({ endpointMachineEnabled: false, onEvent: event => events.push(event) });
    assert.equal(harness.silenceThresholdSamples, PAUSE_SAMPLES, 'the legacy clock reads the Test pause');
    speech(harness, 80);
    const quietStart = quiet(harness, QUIET_FRAMES);
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'legacy clock');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'endpoint off');
  });

  it('endpoint machine off: a gap below 2,400 ms does not cut', () => {
    const events = [];
    const harness = makeHarness({ endpointMachineEnabled: false, onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 200);
    speech(harness, 80);
    quiet(harness, 200);
    assert.deepEqual(spans(events), [], 'no cut may send below the Test pause');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'endpoint off short gap');
    assert.deepEqual(spans(events), [[0, total, NON_DISK_REMAINDER]]);
  });

  it('a non-finite probability switches Test to DSP, keeps the 2,400 ms pause, and reports the fault once', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    // The first frame is a model fault, and the fallback consumes it as speech.
    harness.drive(SPEECH_DB, FRAME_SECONDS, { sileroProbability: Number.NaN });
    speech(harness, 79);
    const quietStart = quiet(harness, QUIET_FRAMES);

    assert.equal(harness.requestedVADSource, 'test');
    assert.equal(harness.effectiveVADSource, 'test_fallback_dsp');
    assert.equal(harness.silenceThresholdSamples, PAUSE_SAMPLES, 'the fallback keeps the Test clock');
    assert.equal(events.filter(event => event.k === 'test_model_error').length, 1, 'the fault is reported once');
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'DSP fallback');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'DSP fallback');
  });
});

describe('test continuous coverage: evidence, noise and soft speech', () => {
  it('a noisy pause with no speech/floor separation still decides at 2,400 ms with the same suffix', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    // Loud PCM with silence evidence: no window is quiet, but the silence run still counts.
    const runStart = driveBlock(harness, SPEECH_DB, PAUSE_SAMPLES + 2_000, { sileroProbability: SILENCE_PROBABILITY });
    const [cut] = emitEvents(events);
    assertTestCut(cut, runStart, 'noisy pause');
  });

  it('a loud click inside a pause does not move the decision, which stays 2,400 ms after the run start', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, 50);
    // One loud window with silence evidence: it is not quiet, but the silence run continues through it.
    driveBlock(harness, SPEECH_DB, WINDOW_SAMPLES, { sileroProbability: SILENCE_PROBABILITY });
    quiet(harness, 200);
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'click');
  });

  // Follows Swift-parity qualification, which decides this pause at 1,900 ms. Rescue is not the cause:
  // the value is 1,900 ms with rescue on or off, and 2,400 ms only with qualification off.
  it('soft speech inside a pause restarts the silence run; the decision is 1,900 ms after the soft speech', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 50);
    // -45 dB with speech evidence: above the quiet line, so it both resets the run and is not quiet.
    const softStart = driveBlock(harness, -45, 3_200, { sileroProbability: SPEECH_PROBABILITY });
    const runStart = softStart + 3_200;
    quiet(harness, QUIET_FRAMES);
    const [cut] = emitEvents(events);
    assertTestCut(cut, runStart, 'soft speech', 0, 1_900 * 16);
    assert.ok(cut.sourceEndSample > runStart, 'the cut must not land inside the soft speech');
    assert.deepEqual(spans(events), [[0, cut.sourceEndSample, CUT_REASON]]);
  });
});

describe('test continuous coverage: live delivery and callbacks', () => {
  for (const sizes of [[160], [80, 160, 360, 592]]) {
    it(`callback sizes ${sizes.join('/')} decide within one callback of 2,400 ms, and the pauses tile`, () => {
      const events = [];
      const harness = makeHarness({ onEvent: event => events.push(event) });
      const slack = sizes.length === 1 ? 0 : Math.max(...sizes);
      driveBlock(harness, SPEECH_DB, 12_800, { sizes });
      const quietStart1 = driveBlock(harness, SILENCE_DB, 40_000, { sizes });
      driveBlock(harness, SPEECH_DB, 12_800, { sizes });
      const quietStart2 = driveBlock(harness, SILENCE_DB, 40_000, { sizes });
      const emissions = emitEvents(events);
      assert.equal(emissions.length, 2, 'both pauses must finalize');
      assertTestCut(emissions[0], quietStart1, `first pause, sizes ${sizes.join('/')}`, slack);
      assertTestCut(emissions[1], quietStart2, `second pause, sizes ${sizes.join('/')}`, slack);

      const total = harness.sessionElapsedSamples;
      stopHarness(harness, events);
      assertTilesFrom0(events, total, `callbacks ${sizes.join('/')}`);
    });
  }

  it('whisper-only speech with no Silero probability ships at its decision, then stop delivers the suffix', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    for (let index = 0; index < 60; index += 1) {
      const upperHalf = Math.floor(index / 4) % 2 === 1;
      harness.drive(upperHalf ? -62 : -70, FRAME_SECONDS, { highBandRatioDb: upperHalf ? -16 : -8 });
    }
    for (let index = 0; index < QUIET_FRAMES; index += 1) harness.drive(-80, FRAME_SECONDS);
    const speechEndSample = 60 * FRAME_SAMPLES;
    const liveChunk = assertLiveTestChunk(events, speechEndSample, 0, 'whisper live');

    const totalSamples = harness.sessionElapsedSamples;
    const stopEvents = stopHarness(harness, events);
    assert.equal(harness.effectiveVADSource, 'test');
    assertStopSuffix(stopEvents, liveChunk, totalSamples, 'whisper stop');
    assertTilesFrom0(events, totalSamples, 'whisper stop');
  });

  it('Silero speech ships at its decision, and stop delivers the suffix', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    const speechEndSample = 80 * FRAME_SAMPLES;
    const liveChunk = assertLiveTestChunk(events, speechEndSample, 0, 'silero live');

    const totalSamples = harness.sessionElapsedSamples;
    const stopEvents = stopHarness(harness, events);
    assert.equal(harness.effectiveVADSource, 'test');
    assert.ok(stopEvents.some(event => event.k === 'session_end'));
    assertStopSuffix(stopEvents, liveChunk, totalSamples, 'silero stop');
    assertTilesFrom0(events, totalSamples, 'silero stop');
  });
});

describe('test continuous coverage: minimums and short merges', () => {
  it('a decision whose cut is below the chunk minimum merges, and the next decision sends the merged span from 0', () => {
    const events = [];
    const harness = makeHarness({ minChunkSamples: 50_000, onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    assert.deepEqual(spans(events), [], 'the first decision is below the chunk minimum and must merge');
    assert.ok(
      events.some(event => event.k === 'outcome' && event.r === 'below_minimums_merged'),
      'the merge must be reported',
    );

    speech(harness, 80);
    const quietStart2 = quiet(harness, QUIET_FRAMES);
    const [cut] = emitEvents(events);
    assert.equal(cut.sourceStartSample, 0, 'the merged span starts at 0');
    assertTestCut(cut, quietStart2, 'second decision');
    assert.ok(cut.sourceEndSample >= 50_000, 'the merged chunk meets the minimum');
    assert.deepEqual(spans(events), [[0, cut.sourceEndSample, CUT_REASON]]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'chunk minimum merge');
  });

  it('a pause with less speech than the speech minimum merges, and the resumed speech counts toward the next cut', () => {
    const events = [];
    const harness = makeHarness({ minSpeechSamples: 20_000, onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    assert.deepEqual(spans(events), [], 'the first pause has only 0.8 s of speech and must merge');

    speech(harness, 80);
    const quietStart2 = quiet(harness, QUIET_FRAMES);
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart2, 'second decision');
    assert.equal(cut.sourceStartSample, 0, 'the merged span starts at 0');
    assert.deepEqual(spans(events), [[0, cut.sourceEndSample, CUT_REASON]]);

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    assertTilesFrom0(events, total, 'speech minimum merge');
  });
});

describe('test continuous coverage: trim and filter toggles', () => {
  for (const trim of TRIM_STATES) {
    for (const filter of FILTER_STATES) {
      it(`a pause shorter than 2,400 ms is delivered whole by the stop (trim=${trim}, filter=${filter})`, () => {
        const events = [];
        const harness = makeHarness({
          trimTrailingSilenceOnStopEnabled: trim,
          vadSilenceFilteringEnabled: filter,
          onEvent: event => events.push(event),
        });
        speech(harness, 80);
        quiet(harness, 200);
        speech(harness, 80);
        quiet(harness, 200);
        assert.deepEqual(spans(events), [], 'no short pause may send before stop');

        const total = harness.sessionElapsedSamples;
        stopHarness(harness, events);
        assertTilesFrom0(events, total, `short pauses trim=${trim} filter=${filter}`);
        assert.deepEqual(spans(events), [[0, total, NON_DISK_REMAINDER]]);
      });

      it(`a decided pause is the same cut with trim=${trim}, filter=${filter}`, () => {
        const events = [];
        const harness = makeHarness({
          trimTrailingSilenceOnStopEnabled: trim,
          vadSilenceFilteringEnabled: filter,
          onEvent: event => events.push(event),
        });
        speech(harness, 80);
        const quietStart = quiet(harness, QUIET_FRAMES);
        const [cut] = emitEvents(events);
        assertTestCut(cut, quietStart, `trim=${trim} filter=${filter}`);

        const total = harness.sessionElapsedSamples;
        stopHarness(harness, events);
        assertTilesFrom0(events, total, `decided trim=${trim} filter=${filter}`);
        assert.deepEqual(spans(events), [
          [0, cut.sourceEndSample, CUT_REASON],
          [cut.sourceEndSample, total, NON_DISK_REMAINDER],
        ]);
      });
    }
  }
});

describe('test continuous coverage: cancel, repeated stop and short stops', () => {
  it('cancel after a decision adds nothing: the cut stands and the retained suffix is discarded', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    const cutBeforeCancel = emitEvents(events);
    assert.equal(cutBeforeCancel.length, 1, 'the pause must be decided before cancel');
    const beforeCancel = events.length;

    harness.end({ flush: false });
    const cancelEvents = events.slice(beforeCancel);
    assert.equal(emitEvents(cancelEvents).length, 0, 'cancel must not emit chunks');
    assert.deepEqual(spans(events), [[0, cutBeforeCancel[0].sourceEndSample, CUT_REASON]], 'cancel must not move the cut');
    assert.equal(cancelEvents.some(event => event.k === 'stop_flush'), false, 'cancel must not flush');
    assert.ok(cancelEvents.some(event => event.k === 'session_end'));
  });

  it('cancel before any decision discards all unsent audio', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, 100);

    harness.end({ flush: false });
    assert.deepEqual(spans(events), [], 'cancel must not deliver the unsent audio');
    assert.equal(events.some(event => event.k === 'stop_flush'), false, 'cancel must not flush');
    assert.ok(events.some(event => event.k === 'session_end'));
  });

  it('a repeated stop emits nothing new', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    const quietStart = quiet(harness, QUIET_FRAMES);
    const [cut] = emitEvents(events);
    assertTestCut(cut, quietStart, 'before repeated stop');

    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    const again = stopHarness(harness, events);
    assert.equal(emitEvents(again).length, 0, 'a second stop must not send anything');
    assertTilesFrom0(events, total, 'repeated stop');
  });

  for (const diskRecovery of [false, true]) {
    const remainder = diskRecovery ? DISK_REMAINDER : NON_DISK_REMAINDER;

    it(`50 ms stop delivers one bounded range (disk=${diskRecovery})`, () => {
      const events = [];
      const harness = makeHarness({ diskRecovery, onEvent: event => events.push(event) });
      speech(harness, 5);
      const total = harness.sessionElapsedSamples;
      stopHarness(harness, events);
      assertTilesFrom0(events, total, 'short stop');
      assert.deepEqual(spans(events), [[0, total, remainder]]);
    });

    it(`empty session stop emits nothing (disk=${diskRecovery})`, () => {
      const events = [];
      const harness = makeHarness({ diskRecovery, onEvent: event => events.push(event) });
      stopHarness(harness, events);
      assert.equal(emitEvents(events).length, 0);
    });
  }
});

describe('test continuous coverage: deferred Adaptive versus immediate Test', () => {
  // The same speech, pause, onset and pause for either policy. Adaptive keeps HEAD's 1 s endpoint.
  function runSpeechPauseOnsetPause(vadSource) {
    const events = [];
    const harness = makeHarness({
      vadSource,
      ...(vadSource === 'adaptive' ? { endpointSilenceMs: 1_000 } : {}),
      // Adaptive HEAD does not set emittedAtSample. Stamp such emits with the session clock read in
      // their callback, which is when they were emitted. Test's own value is kept as it is.
      onEvent: event => {
        if (event.k === 'emit' && event.emittedAtSample === undefined) {
          events.push({ ...event, emittedAtSample: harness.sessionElapsedSamples });
        } else {
          events.push(event);
        }
      },
    });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    const onset = speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    return { events, onset, total };
  }

  it('on identical PCM, deferred Adaptive cuts at the next onset while immediate Test cuts at its own decision', () => {
    const adaptive = runSpeechPauseOnsetPause('adaptive');
    const test = runSpeechPauseOnsetPause('test');
    assert.equal(adaptive.total, test.total, 'both policies see the same stream length');
    assert.equal(adaptive.onset, test.onset, 'both policies see the same onset');

    const [adaptiveFirst] = emitEvents(adaptive.events);
    const [testFirst] = emitEvents(test.events);
    assert.ok(adaptiveFirst.emittedAtSample >= adaptive.onset, 'Adaptive defers the pause cut to the onset');
    assert.ok(testFirst.emittedAtSample < test.onset, 'Test decides the pause before the onset');
    assertTilesFrom0(adaptive.events, adaptive.total, 'deferred Adaptive');
    assertTilesFrom0(test.events, test.total, 'immediate Test');
  });
});

describe('test continuous coverage: route change', () => {
  it('a route change clears the onset candidate and keeps the cursor and any armed pause', () => {
    // Adaptive is the policy that keeps an onset candidate. Test never sets one.
    const harness = makeHarness({ vadSource: 'adaptive', endpointSilenceMs: 1_000 });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    let frames = 0;
    while (harness.endpoint.state !== 'onsetPending' && frames < 20) {
      speech(harness, 1);
      frames += 1;
    }
    assert.equal(harness.endpoint.state, 'onsetPending', 'speech reaches onsetPending');
    assert.notEqual(harness.continuousCandidateStart, null, 'the first onsetPending frame is the candidate');

    const cursor = harness.continuousNextUnsent;
    const armed = harness.continuousCutArmed;
    harness.resetAfterRouteChange();
    // Regression: the candidate is cleared, while PCM, the cursor and the armed pause are untouched.
    assert.equal(harness.continuousCandidateStart, null, 'a route change clears the onset candidate');
    assert.equal(harness.continuousNextUnsent, cursor, 'a route change leaves the cursor alone');
    assert.equal(harness.continuousCutArmed, armed, 'a route change leaves the armed pause alone');
  });
});

describe('test continuous coverage: emission telemetry', () => {
  it('a stop emits at the session clock it ran on, after every chunk it delivers', () => {
    const events = [];
    const harness = makeHarness({ onEvent: event => events.push(event) });
    speech(harness, 80);
    quiet(harness, QUIET_FRAMES);
    speech(harness, 40);
    const total = harness.sessionElapsedSamples;
    stopHarness(harness, events);
    const emissions = emitEvents(events);
    assert.equal(emissions.at(-1).emittedAtSample, total, 'the stop chunk is emitted at the stop');
    assertEmitTelemetry(events);
  });
});
