import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  UNIFIED_FRAME_MAX_QUEUED_FRAMES,
  UNIFIED_FRAME_SAMPLE_COUNT,
  UnifiedFrameCoalescer,
  UnifiedFrameSession,
} from '../lib/unified-frame-coalescer.mjs';

function samplesFrom(start, count) {
  return Array.from({ length: count }, (_, index) => start + index);
}

describe('unified audio frame coalescer', () => {
  it('emits one frame at exactly 8,960 samples', () => {
    const coalescer = new UnifiedFrameCoalescer();
    const samples = samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT);

    assert.deepEqual(coalescer.append(samples), [samples]);
    assert.equal(coalescer.flush(), null);
  });

  it('emits an all-zero frame without silence filtering', () => {
    const coalescer = new UnifiedFrameCoalescer();
    const silence = new Array(UNIFIED_FRAME_SAMPLE_COUNT).fill(0);

    assert.deepEqual(coalescer.append(silence), [silence]);
  });

  it('carries a sub-frame remainder into the next buffer', () => {
    const coalescer = new UnifiedFrameCoalescer();

    assert.deepEqual(coalescer.append(samplesFrom(0, 4_000)), []);
    const frames = coalescer.append(samplesFrom(4_000, 4_960));

    assert.equal(frames.length, 1);
    assert.deepEqual(frames[0], samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT));
  });

  it('flushes a non-empty remainder and clears it', () => {
    const coalescer = new UnifiedFrameCoalescer();
    const samples = samplesFrom(10, 123);

    assert.deepEqual(coalescer.append(samples), []);
    assert.deepEqual(coalescer.flush(), samples);
    assert.equal(coalescer.flush(), null);
  });

  it('accumulates multiple buffers into complete frames', () => {
    const coalescer = new UnifiedFrameCoalescer();
    const buffers = [
      samplesFrom(0, 2_000),
      samplesFrom(2_000, 3_000),
      samplesFrom(5_000, 5_000),
    ];

    assert.deepEqual(coalescer.append(buffers[0]), []);
    assert.deepEqual(coalescer.append(buffers[1]), []);
    const frames = coalescer.append(buffers[2]);

    assert.equal(frames.length, 1);
    assert.deepEqual(frames[0], samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT));
    assert.deepEqual(coalescer.flush(), samplesFrom(UNIFIED_FRAME_SAMPLE_COUNT, 1_040));
  });

  it('conserves samples without drops or duplicates across frames and flush', () => {
    const coalescer = new UnifiedFrameCoalescer();
    const buffers = [
      samplesFrom(0, 5_000),
      samplesFrom(5_000, 7_000),
      samplesFrom(12_000, 10_000),
    ];
    const frames = buffers.flatMap((buffer) => coalescer.append(buffer));
    const remainder = coalescer.flush();
    const output = [...frames.flat(), ...remainder];

    assert.equal(frames.length, 2);
    assert.equal(output.length, 22_000);
    assert.deepEqual(output, samplesFrom(0, 22_000));
  });

  it('treats an empty flush as a no-op', () => {
    const coalescer = new UnifiedFrameCoalescer();

    assert.equal(coalescer.flush(), null);
    assert.deepEqual(coalescer.append([42]), []);
    assert.deepEqual(coalescer.flush(), [42]);
  });
});

function frames(outcome) {
  assert.equal(outcome.type, 'frames', `expected frames, got ${JSON.stringify(outcome)}`);
  return outcome.frames;
}

describe('unified frame session numbering', () => {
  it('numbers fragmented input from 1 and reassembles frames across calls', () => {
    const session = new UnifiedFrameSession();

    assert.deepEqual(frames(session.append(samplesFrom(0, 4_000), 0)), []);
    const first = frames(session.append(samplesFrom(4_000, 4_960), 0));
    assert.deepEqual(first, [{ id: 1, samples: samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT) }]);

    const second = frames(session.append(samplesFrom(8_960, 8_960), 0));
    assert.deepEqual(second, [{ id: 2, samples: samplesFrom(8_960, UNIFIED_FRAME_SAMPLE_COUNT) }]);
  });

  it('numbers every frame completed by one large buffer in order', () => {
    const session = new UnifiedFrameSession();
    const output = frames(session.append(samplesFrom(0, 2 * UNIFIED_FRAME_SAMPLE_COUNT + 5), 0));

    assert.deepEqual(output.map((frame) => frame.id), [1, 2]);
    assert.deepEqual(output[1].samples, samplesFrom(UNIFIED_FRAME_SAMPLE_COUNT, UNIFIED_FRAME_SAMPLE_COUNT));
  });

  it('emits numbered all-zero frames without silence filtering', () => {
    const session = new UnifiedFrameSession();
    const silence = new Array(UNIFIED_FRAME_SAMPLE_COUNT).fill(0);

    assert.deepEqual(frames(session.append(silence, 0)), [{ id: 1, samples: silence }]);
  });

  it('exact boundary leaves nothing to finish and a duplicate finish is a no-op', () => {
    const session = new UnifiedFrameSession();

    frames(session.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), 0));
    assert.deepEqual(frames(session.finish(0)), []);
    assert.deepEqual(frames(session.finish(0)), []);
  });

  it('numbers a short remainder on finish', () => {
    const session = new UnifiedFrameSession();
    const tail = samplesFrom(10, 123);

    assert.deepEqual(frames(session.append(tail, 0)), []);
    assert.deepEqual(frames(session.finish(0)), [{ id: 1, samples: tail }]);
  });

  it('conserves samples across numbered frames and the finish remainder', () => {
    const session = new UnifiedFrameSession();
    const buffers = [samplesFrom(0, 5_000), samplesFrom(5_000, 7_000), samplesFrom(12_000, 10_000)];
    const outputs = [
      ...buffers.map((buffer) => session.append(buffer, 0)),
      session.finish(0),
    ].flatMap((outcome) => frames(outcome));

    assert.deepEqual(outputs.map((frame) => frame.id), [1, 2, 3]);
    assert.deepEqual(outputs.flatMap((frame) => frame.samples), samplesFrom(0, 22_000));
  });

  it('starts a fresh session at ID 1 regardless of any earlier session', () => {
    const earlier = new UnifiedFrameSession();
    frames(earlier.append(samplesFrom(0, 2 * UNIFIED_FRAME_SAMPLE_COUNT), 0));

    const fresh = new UnifiedFrameSession();
    assert.deepEqual(frames(fresh.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), 0))[0].id, 1);
  });
});

describe('unified frame session lifecycle', () => {
  it('abort discards pending samples and rejects later appends and finish', () => {
    const session = new UnifiedFrameSession();

    frames(session.append(samplesFrom(0, 500), 0));
    session.abort();

    assert.deepEqual(session.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), 0),
      { type: 'rejected', reason: 'aborted' });
    assert.deepEqual(session.finish(0), { type: 'rejected', reason: 'aborted' });
  });

  it('abort after finish keeps the finished state', () => {
    const session = new UnifiedFrameSession();

    frames(session.finish(0));
    session.abort();

    assert.deepEqual(frames(session.finish(0)), []);
    assert.deepEqual(session.append([1], 0), { type: 'rejected', reason: 'finished' });
  });

  it('rejects appends after finish', () => {
    const session = new UnifiedFrameSession();

    frames(session.finish(0));
    assert.deepEqual(session.append([1], 0), { type: 'rejected', reason: 'finished' });
  });

  it('allows exactly the queue bound and latches overflow as sticky', () => {
    const atBound = new UnifiedFrameSession();
    assert.equal(atBound.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), UNIFIED_FRAME_MAX_QUEUED_FRAMES - 1).type,
      'frames');

    const overflowing = new UnifiedFrameSession();
    assert.deepEqual(
      overflowing.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), UNIFIED_FRAME_MAX_QUEUED_FRAMES),
      { type: 'rejected', reason: 'queueOverflow' });
    assert.deepEqual(overflowing.append(samplesFrom(0, 10), 0),
      { type: 'rejected', reason: 'queueOverflow' });
    assert.deepEqual(overflowing.finish(0), { type: 'rejected', reason: 'queueOverflow' });
    overflowing.abort();
    assert.deepEqual(overflowing.finish(0), { type: 'rejected', reason: 'queueOverflow' });
  });

  it('latches frame ID exhaustion after the last 32-bit ID', () => {
    const session = new UnifiedFrameSession({ firstFrameID: 2 ** 32 - 1 });

    assert.deepEqual(frames(session.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), 0)),
      [{ id: 2 ** 32 - 1, samples: samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT) }]);
    assert.deepEqual(session.append(samplesFrom(0, UNIFIED_FRAME_SAMPLE_COUNT), 0),
      { type: 'rejected', reason: 'frameIDsExhausted' });
    assert.deepEqual(session.finish(0), { type: 'rejected', reason: 'frameIDsExhausted' });
  });
});
