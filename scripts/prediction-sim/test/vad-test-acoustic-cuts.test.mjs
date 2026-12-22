import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { makeRecorderHarness } from '../lib/recorder-sim.mjs';

// Test acoustic cuts (plan 2026-12-22), step 2. A quiet run of 4.5 s after
// activity cuts at the lowest quiet window ending in [D - 900 ms, D - 400 ms] (latest wins ties). Stop
// partitions a pending span longer than 5 s at each quiet run of 4 s or more bracketed by activity. The live
// cut emits reason 'quiet_pause'. Each stop piece emits 'flush' in memory, or 'disk_remainder' with disk
// recovery. Cases select cuts by the cutKind telemetry, not by reason. The cases use a huge minChunkSamples
// so the endpoint finalize merges and the quiet cut is the only cut that can fire (except where a case says
// otherwise). They assert exact emitted ranges, not only counts.
//
// The pause threshold needs 50 completed windows (1 s) and a quiet floor before any window can be
// classified, so windows before that are 'unknown' and cannot establish activity. Every case therefore
// opens with a quiet lead-in; without it, speech is never 'active' and no cut can fire.

const SAMPLE_RATE = 16_000;
const FRAME_SAMPLES = 160;
const WINDOW_SAMPLES = 320;
const SPEECH_DB = -20;
const SILENCE_DB = -80;
const SPEECH_PROBABILITY = 0.9;
const SILENCE_PROBABILITY = 0.1;
const MERGE_ALL_SAMPLES = 1_000 * SAMPLE_RATE;
const LIVE_CUT_KIND = 'quiet_pause';
const STOP_CUT_KIND = 'stop_quiet_pause';
const LIVE_CUT_MIN_RUN_SAMPLES = 72_000;
const STOP_CUT_MIN_RUN_SAMPLES = 64_000;
const LEAD_IN_SAMPLES = Math.round(1.5 * SAMPLE_RATE);
const NEAR_SAMPLES = Math.round(0.9 * SAMPLE_RATE);
const FAR_SAMPLES = Math.round(0.4 * SAMPLE_RATE);

function seconds(value) {
  return Math.round(value * SAMPLE_RATE);
}

function makeHarness({
  minChunkSamples = MERGE_ALL_SAMPLES,
  endpointMachineEnabled = true,
  testAcousticCutsEnabled = true,
  diskRecovery = false,
  vadSource = 'test',
  onEvent,
} = {}) {
  return makeRecorderHarness({
    frameMs: 10,
    endpointConfig: {
      onsetMs: 70,
      endEvidenceMs: 100,
      resumeMs: 120,
      ambiguousRescueMs: 320,
    },
    endpointMachineEnabled,
    minChunkSamples,
    minSpeechSamples: 0,
    maxNoiseSamples: 6 * SAMPLE_RATE,
    gateConfig: { mode: 'static', staticRms: 0.025 },
    recorderConfig: {
      vadSource,
      sileroStartThreshold: 0.45,
      sileroStopThreshold: 0.30,
      sileroSmoothingSteps: 1,
      postRollSamples: 400 * 16,
      vadSilenceFilteringPreRollMs: 500,
      trimTrailingSilenceOnStopEnabled: false,
      vadSilenceFilteringEnabled: false,
    },
    testAcousticCutsEnabled,
    diskRecovery,
    onEvent,
  });
}

// Constant-amplitude PCM per frame, so each window's dBFS equals db exactly.
function drivePcm(harness, db, samples, sileroProbability) {
  const block = new Float64Array(samples).fill(10 ** (db / 20));
  for (let offset = 0; offset < samples; offset += FRAME_SAMPLES) {
    const size = Math.min(FRAME_SAMPLES, samples - offset);
    harness.drive(db, size / SAMPLE_RATE, {
      sileroProbability,
      rawSamples: block.subarray(offset, offset + size),
    });
  }
}

function speech(harness, samples) {
  drivePcm(harness, SPEECH_DB, samples, SPEECH_PROBABILITY);
}

function quiet(harness, samples) {
  drivePcm(harness, SILENCE_DB, samples, SILENCE_PROBABILITY);
}

function leadIn(harness, samples = LEAD_IN_SAMPLES) {
  quiet(harness, samples);
}

// Runs a script on a fresh harness, flushes the stop, and returns the emit events in order.
function runSession(options, script) {
  const events = [];
  const harness = makeHarness({ ...options, onEvent: event => events.push(event) });
  script(harness);
  harness.end({ flush: true });
  return events.filter(event => event.k === 'emit');
}

function cutsOfKind(emissions, kind) {
  return emissions.filter(emission => emission.cutKind === kind);
}

function quietCuts(emissions) {
  return cutsOfKind(emissions, LIVE_CUT_KIND);
}

function stopCuts(emissions) {
  return cutsOfKind(emissions, STOP_CUT_KIND);
}

describe('Test quiet cut after activity', () => {
  it('cuts once at the latest quiet window in the near band, with the decision time on the emit', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(7));
    });
    const cuts = quietCuts(emissions);
    assert.equal(cuts.length, 1, 'one quiet cut for 4.5 s of quiet after speech');
    const [cut] = cuts;
    const decision = cut.emittedAtSample;
    assert.equal(cut.sourceStartSample, 0, 'the cut covers the pending span from the cursor');
    assert.ok(decision - cut.sourceEndSample >= FAR_SAMPLES, 'cut is at least 400 ms before the decision');
    assert.ok(decision - cut.sourceEndSample <= NEAR_SAMPLES, 'cut is at most 900 ms before the decision');
    assert.equal(cut.sourceEndSample % WINDOW_SAMPLES, 0, 'cut lands on a window boundary');
    assert.ok(
      cut.sourceEndSample + WINDOW_SAMPLES > decision - FAR_SAMPLES,
      'with equal quiet windows, the latest window in the band wins',
    );
  });

  it('live cut carries pause telemetry: quiet_pause reason, bypassed speech minimum, and the run it cut', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(7));
    });
    const [cut] = quietCuts(emissions);
    assert.equal(cut.r, 'quiet_pause', 'the live cut reason is quiet_pause');
    assert.equal(cut.speechMinBypassed, true, 'pause cuts record that the speech minimum was bypassed');
    assert.equal(cut.decisionSample, cut.emittedAtSample, 'the decision is the emit time for a live cut');
    assert.equal(cut.cutSample, cut.sourceEndSample, 'the cut sample is the chunk end');
    assert.ok(cut.quietRunSamples >= LIVE_CUT_MIN_RUN_SAMPLES, 'the run is at least 4.5 s');
    assert.equal(typeof cut.thresholdDb, 'number', 'the threshold the window was judged against is recorded');
    assert.equal(typeof cut.cutWindowDb, 'number', 'the dB of the cut window is recorded');
  });

  it('never cuts on quiet alone when no activity precedes it', () => {
    const emissions = runSession({}, harness => {
      quiet(harness, seconds(10));
    });
    assert.deepEqual(quietCuts(emissions), []);
  });

  it('does not cut when the acoustic cuts are disabled (replay baseline)', () => {
    const emissions = runSession({ testAcousticCutsEnabled: false }, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(7));
    });
    assert.deepEqual(quietCuts(emissions), []);
  });

  it('does not retrigger after a cut: the retained suffix is quiet and activity is cleared', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(15));
    });
    assert.equal(quietCuts(emissions).length, 1, 'a second 4.5 s of quiet needs new activity');
  });

  it('picks the lowest-dB quiet window in the band, not the latest', () => {
    // Quiet starts at 2.5 s, so the decision is at 7.0 s and the band is [6.1 s, 6.6 s]. The -92 dB window
    // ends at 6.3 s, inside the band; every other quiet window is -80 dB.
    const quietStart = LEAD_IN_SAMPLES + seconds(1);
    const deepEnd = quietStart + seconds(3.8);
    const deepStart = deepEnd - WINDOW_SAMPLES;
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, deepStart - quietStart);
      drivePcm(harness, -92, WINDOW_SAMPLES, SILENCE_PROBABILITY);
      quiet(harness, seconds(3));
    });
    const cuts = quietCuts(emissions);
    assert.equal(cuts.length, 1);
    assert.equal(cuts[0].sourceEndSample, deepEnd, 'the -92 dB window wins over later -80 dB windows');
  });

  it('a normal finalize ends activity, so quiet after it cannot trigger a quiet cut', () => {
    const emissions = runSession({ minChunkSamples: 0 }, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(8));
    });
    assert.ok(emissions.some(emission => emission.r === 'endpoint'), 'the endpoint finalize emits');
    assert.deepEqual(quietCuts(emissions), [], 'quiet alone does not retrigger after the finalize');
  });
});

describe('Test stop partition', () => {
  it('partitions a pending span over 5 s at a 4 s quiet run bracketed by activity', () => {
    // Speech 1.5-2.5 s, quiet 2.5-6.7 s (4.2 s, below the 4.5 s live cut), speech resumes at 6.7 s.
    // The band is [5.8 s, 6.3 s]; the latest quiet window, ending at 6.3 s, wins the tie.
    const resumed = LEAD_IN_SAMPLES + seconds(1) + seconds(4.2);
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(4.2));
      speech(harness, seconds(1));
    });
    const cuts = stopCuts(emissions);
    assert.equal(cuts.length, 1, 'one partition at the bracketed quiet run');
    assert.equal(cuts[0].r, 'flush', 'memory-mode stop pieces use the flush reason');
    assert.ok(cuts[0].sourceEndSample <= resumed - FAR_SAMPLES, 'cut is before the resumed activity');
    assert.ok(cuts[0].sourceEndSample >= resumed - NEAR_SAMPLES, 'cut is within 900 ms of the resumed activity');
    assert.equal(cuts[0].sourceEndSample, resumed - FAR_SAMPLES, 'the latest quiet window in the band wins ties');
    assert.equal(cuts[0].quietRunSamples, seconds(4.2), 'the cut reports the 4.2 s quiet run it used');
    assert.equal(cuts[0].speechMinBypassed, true);
    const tail = emissions[emissions.length - 1];
    assert.equal(tail.cutKind, undefined, 'the stop tail is not a cut');
    assert.equal(tail.r, 'flush', 'the stop tail is an ordinary flush');
    assert.equal(tail.sourceStartSample, cuts[0].sourceEndSample, 'the tail starts where the partition ends');
  });

  it('does not partition a pending span of 5 s or less', () => {
    // Pending is 1 s + 0.6 s + 3 s + 0.3 s = 4.9 s. The 3 s quiet run is below the 4 s bracket, so this case
    // checks the length guard only as far as a sub-4 s run allows; it does not isolate the 5 s boundary.
    const emissions = runSession({}, harness => {
      leadIn(harness, seconds(1));
      speech(harness, seconds(0.6));
      quiet(harness, seconds(3));
      speech(harness, seconds(0.3));
    });
    assert.deepEqual(stopCuts(emissions), [], 'no quiet run of 4 s or more, so no partition');
  });

  it('does not partition a quiet run without activity before it', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      quiet(harness, seconds(4));
      speech(harness, seconds(2));
    });
    assert.deepEqual(stopCuts(emissions), [], 'leading quiet is never a split point');
  });

  it('needs a quiet run of at least 4 s: 3.9 s does not partition', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(3.9));
      speech(harness, seconds(1));
    });
    assert.deepEqual(stopCuts(emissions), [], 'a 3.9 s quiet run is below the 4 s stop minimum');
  });

  it('a quiet run of exactly 4 s partitions, and the cut reports the full run it used', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(4));
      speech(harness, seconds(1));
    });
    const cuts = stopCuts(emissions);
    assert.equal(cuts.length, 1, 'a 4.0 s quiet run meets the stop minimum');
    assert.equal(cuts[0].quietRunSamples, STOP_CUT_MIN_RUN_SAMPLES, 'the run is exactly 4 s');
    assert.equal(cuts[0].speechMinBypassed, true);
  });
});

describe('Test quiet cut hygiene', () => {
  it('quiet cut emits no chunk that ends after its decision time', () => {
    const emissions = runSession({}, harness => {
      leadIn(harness);
      speech(harness, seconds(1));
      quiet(harness, seconds(7));
    });
    // Only cut emits carry emittedAtSample; the stop flush does not, so it is excluded here.
    const timed = emissions.filter(emission => emission.emittedAtSample !== undefined);
    assert.ok(timed.length > 0, 'the quiet cut emit carries its decision time');
    for (const emission of timed) {
      assert.ok(emission.sourceEndSample <= emission.emittedAtSample, 'no chunk ends after it was emitted');
    }
  });
});

describe('Test cut ranges by recovery mode', () => {
  // Memory (diskRecovery off) and disk recovery on must cut the same ranges. Only the reason differs for stop
  // pieces: flush in memory, disk_remainder with disk recovery. The live cut keeps quiet_pause in both.
  const stopScript = harness => {
    leadIn(harness);
    speech(harness, seconds(1));
    quiet(harness, seconds(4.2));
    speech(harness, seconds(1));
  };
  const liveScript = harness => {
    leadIn(harness);
    speech(harness, seconds(1));
    quiet(harness, seconds(7));
  };

  it('memory: stop pieces are reason flush and the tail is an ordinary flush', () => {
    const emissions = runSession({ diskRecovery: false }, stopScript);
    const cuts = stopCuts(emissions);
    assert.equal(cuts.length, 1);
    assert.equal(cuts[0].r, 'flush');
    const tail = emissions[emissions.length - 1];
    assert.equal(tail.r, 'flush');
    assert.equal(tail.sourceStartSample, cuts[0].sourceEndSample);
  });

  it('disk recovery: the same stop range is reason disk_remainder and the tail is disk_remainder', () => {
    const emissions = runSession({ diskRecovery: true }, stopScript);
    const memory = stopCuts(runSession({ diskRecovery: false }, stopScript));
    const cuts = stopCuts(emissions);
    assert.equal(cuts.length, 1);
    assert.equal(cuts[0].r, 'disk_remainder');
    assert.equal(cuts[0].sourceStartSample, memory[0].sourceStartSample, 'recovery mode does not move the start');
    assert.equal(cuts[0].sourceEndSample, memory[0].sourceEndSample, 'recovery mode does not move the cut');
    assert.equal(cuts[0].quietRunSamples, memory[0].quietRunSamples, 'recovery mode keeps the same run');
    const tail = emissions[emissions.length - 1];
    assert.equal(tail.r, 'disk_remainder');
    assert.equal(tail.sourceStartSample, cuts[0].sourceEndSample);
  });

  it('live cut is quiet_pause with the same exact range in memory and disk recovery', () => {
    const memory = quietCuts(runSession({ diskRecovery: false }, liveScript));
    const disk = quietCuts(runSession({ diskRecovery: true }, liveScript));
    assert.equal(memory.length, 1);
    assert.equal(disk.length, 1);
    assert.equal(disk[0].r, 'quiet_pause');
    assert.equal(disk[0].sourceStartSample, memory[0].sourceStartSample);
    assert.equal(disk[0].sourceEndSample, memory[0].sourceEndSample);
    assert.equal(disk[0].quietRunSamples, memory[0].quietRunSamples);
  });
});
