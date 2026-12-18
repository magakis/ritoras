// Pure-logic JS mirror of keyboard/Sources/KeystrokeCostProfiler.swift.

export const BUCKET_EDGES_NS = Object.freeze([
  1_000, 2_000, 5_000, 10_000, 20_000, 50_000,
  100_000, 200_000, 500_000,
  1_000_000, 2_000_000, 5_000_000, 10_000_000, 20_000_000, 50_000_000,
]);

export const BUCKET_COUNT = BUCKET_EDGES_NS.length + 1;

/// Nanoseconds to microseconds, rounded to two decimals exactly like the Swift
/// mirror (same operation order so both sides round identically).
export function microseconds(nanoseconds) {
  return Math.round((nanoseconds / 1_000) * 100) / 100;
}

export class KeystrokeCostAccumulator {
  #bucketCounts = new Array(BUCKET_COUNT).fill(0);
  #count = 0;
  #sumNs = 0;
  #maxNs = 0;

  get count() {
    return this.#count;
  }

  get maxNs() {
    return this.#maxNs;
  }

  record(durationNs) {
    let index = 0;
    while (index < BUCKET_EDGES_NS.length && durationNs >= BUCKET_EDGES_NS[index]) {
      index += 1;
    }
    this.#bucketCounts[index] += 1;
    this.#count += 1;
    this.#sumNs += durationNs;
    if (durationNs > this.#maxNs) this.#maxNs = durationNs;
  }

  snapshot() {
    return {
      count: this.#count,
      meanUs: this.#count === 0
        ? 0
        : microseconds(Math.floor(this.#sumNs / this.#count)),
      p50Us: microseconds(this.#percentileNs(50)),
      p95Us: microseconds(this.#percentileNs(95)),
      p99Us: microseconds(this.#percentileNs(99)),
      maxUs: microseconds(this.#maxNs),
    };
  }

  reset() {
    this.#bucketCounts.fill(0);
    this.#count = 0;
    this.#sumNs = 0;
    this.#maxNs = 0;
  }

  #percentileNs(percentile) {
    if (this.#count === 0) return 0;
    const rank = Math.floor((this.#count * percentile + 99) / 100); // 1-based
    let cumulative = 0;
    for (let index = 0; index < BUCKET_COUNT; index += 1) {
      cumulative += this.#bucketCounts[index];
      if (cumulative >= rank) return this.#representativeNs(index);
    }
    return this.#maxNs;
  }

  #representativeNs(index) {
    if (index >= BUCKET_EDGES_NS.length) return this.#maxNs;
    const lower = index === 0 ? 0 : BUCKET_EDGES_NS[index - 1];
    return lower + (BUCKET_EDGES_NS[index] - lower) / 2;
  }
}
