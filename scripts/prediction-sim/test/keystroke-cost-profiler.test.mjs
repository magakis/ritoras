import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  BUCKET_COUNT,
  BUCKET_EDGES_NS,
  KeystrokeCostAccumulator,
  microseconds,
} from '../lib/keystroke-cost-profiler.mjs';

describe('keystroke cost accumulator', () => {
  it('exposes 16 buckets across the documented 1 µs…50 ms range', () => {
    assert.equal(BUCKET_COUNT, 16);
    assert.equal(BUCKET_EDGES_NS[0], 1_000);
    assert.equal(BUCKET_EDGES_NS.at(-1), 50_000_000);
  });

  it('places a sample in the bucket whose edges enclose it', () => {
    const accumulator = new KeystrokeCostAccumulator();
    accumulator.record(999); // below the first edge → bucket 0, midpoint 500 ns
    assert.equal(accumulator.snapshot().p50Us, 0.5);
    accumulator.record(1_000); // [1 µs, 2 µs) → midpoint 1.5 µs
    assert.equal(accumulator.snapshot().p95Us, 1.5);
  });

  it('tracks count, mean and max', () => {
    const accumulator = new KeystrokeCostAccumulator();
    for (const ns of [1_000, 3_000, 8_000]) accumulator.record(ns);
    const snapshot = accumulator.snapshot();
    assert.equal(snapshot.count, 3);
    assert.equal(snapshot.meanUs, 4);
    assert.equal(snapshot.maxUs, 8);
  });

  it('reports the bucket midpoint for each percentile rank', () => {
    const accumulator = new KeystrokeCostAccumulator();
    for (let i = 0; i < 99; i += 1) accumulator.record(100_000); // 150 µs midpoint
    accumulator.record(5_000_000);
    const snapshot = accumulator.snapshot();
    assert.equal(snapshot.p50Us, 150);
    assert.equal(snapshot.p95Us, 150);
    assert.equal(snapshot.p99Us, 150);
    assert.equal(snapshot.maxUs, 5_000);
  });

  it('reports the recorded max for the overflow bucket', () => {
    const accumulator = new KeystrokeCostAccumulator();
    accumulator.record(60_000_000); // above the 50 ms final edge
    const snapshot = accumulator.snapshot();
    assert.equal(snapshot.p50Us, 60_000);
    assert.equal(snapshot.maxUs, 60_000);
  });

  it('resets every counter', () => {
    const accumulator = new KeystrokeCostAccumulator();
    accumulator.record(2_000);
    accumulator.reset();
    assert.deepEqual(accumulator.snapshot(), {
      count: 0,
      meanUs: 0,
      p50Us: 0,
      p95Us: 0,
      p99Us: 0,
      maxUs: 0,
    });
    accumulator.record(1_000);
    assert.equal(accumulator.snapshot().count, 1);
  });

  it('rounds microsecond values to two decimals', () => {
    assert.equal(microseconds(0), 0);
    assert.equal(microseconds(1_234), 1.23);
    assert.equal(microseconds(1_236), 1.24);
  });
});
