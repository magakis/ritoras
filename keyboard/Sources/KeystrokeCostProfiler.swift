import Foundation

/// Fixed-size duration histogram for the keystroke hot path.
///
/// The keyboard extension runs under a 48 MB Jetsam cap, so samples are not
/// stored: `record` updates one bucket counter, the running sum and the max.
/// Bucket edges step in roughly 1–2–5 increments from 1 µs to 50 ms, which
/// keeps percentiles meaningful at the sub-millisecond times this profiler
/// exists to chase.
///
/// Percentiles are approximate by construction: each reports the midpoint of
/// the bucket holding the rank, and the overflow bucket reports `maxNs`.
struct KeystrokeCostAccumulator {

    /// Exclusive upper bounds of buckets 1…15, in nanoseconds. Bucket 0 holds
    /// everything below the first edge; bucket 15 holds everything at or above
    /// the last edge (50 ms).
    static let bucketEdgesNs: [UInt64] = [
        1_000, 2_000, 5_000, 10_000, 20_000, 50_000,
        100_000, 200_000, 500_000,
        1_000_000, 2_000_000, 5_000_000, 10_000_000, 20_000_000, 50_000_000,
    ]

    static var bucketCount: Int { bucketEdgesNs.count + 1 }

    /// Pre-sized once at init. `record` only rewrites elements, so sampling
    /// performs no allocation and no resizing.
    private var bucketCounts = [UInt64](
        repeating: 0,
        count: KeystrokeCostAccumulator.bucketCount
    )
    private(set) var count = 0
    private var sumNs: UInt64 = 0
    private(set) var maxNs: UInt64 = 0

    /// Records one duration in nanoseconds. Bucket selection is a bounded scan
    /// of the 15 edges — no heap traffic on the hot path.
    mutating func record(_ durationNs: UInt64) {
        let edges = Self.bucketEdgesNs
        var index = 0
        while index < edges.count && durationNs >= edges[index] {
            index += 1
        }
        bucketCounts[index] += 1
        count += 1
        // Wrapping add: a window is 250 keys, so overflow is unreachable in
        // practice; wrapping keeps a corrupted clock from trapping the keyboard.
        sumNs &+= durationNs
        if durationNs > maxNs { maxNs = durationNs }
    }

    struct Snapshot {
        let count: Int
        let meanUs: Double
        let p50Us: Double
        let p95Us: Double
        let p99Us: Double
        let maxUs: Double
    }

    func snapshot() -> Snapshot {
        Snapshot(
            count: count,
            meanUs: count == 0 ? 0 : Self.microseconds(sumNs / UInt64(count)),
            p50Us: Self.microseconds(percentileNs(50)),
            p95Us: Self.microseconds(percentileNs(95)),
            p99Us: Self.microseconds(percentileNs(99)),
            maxUs: Self.microseconds(maxNs)
        )
    }

    mutating func reset() {
        for index in 0..<Self.bucketCount {
            bucketCounts[index] = 0
        }
        count = 0
        sumNs = 0
        maxNs = 0
    }

    /// Nanoseconds to microseconds, rounded to two decimals to keep the log
    /// payload compact.
    static func microseconds(_ nanoseconds: UInt64) -> Double {
        (Double(nanoseconds) / 1_000 * 100).rounded() / 100
    }

    private func percentileNs(_ percentile: Int) -> UInt64 {
        guard count > 0 else { return 0 }
        let rank = (count * percentile + 99) / 100  // 1-based
        var cumulative = 0
        for index in 0..<Self.bucketCount {
            cumulative += Int(bucketCounts[index])
            if cumulative >= rank {
                return representativeNs(forBucket: index)
            }
        }
        return maxNs
    }

    private func representativeNs(forBucket index: Int) -> UInt64 {
        let edges = Self.bucketEdgesNs
        guard index < edges.count else { return maxNs }
        let lower = index == 0 ? 0 : edges[index - 1]
        return lower + (edges[index] - lower) / 2
    }
}

/// Attributes synchronous main-thread cost on the keystroke path and emits one
/// aggregated log line per window.
///
/// Main-thread only, no locking: every recording call site is reached from the
/// main run loop — the `KeyboardViewDelegate` callbacks (`didPerform`, the
/// backspace begin handler, suggestion/emoji taps), `captureKeyTrace`'s
/// main-queue-deferred autocorrect callers, the backspace repeat timer, and
/// the view lifecycle hooks.
final class KeystrokeCostProfiler {

    /// Keys between summaries. 250 is roughly a minute of typing: frequent
    /// enough to expose a regression, rare enough not to flood the log.
    static let summaryInterval = 250

    private enum Metric {
        static let traceContextRead = "trace_context_read"
        static let traceAppend = "trace_append"
        static let traceKeyCapture = "trace_key_capture_total"
        static let keystrokeTotal = "keystroke_total"
    }

    private var traceContextRead = KeystrokeCostAccumulator()
    private var traceAppend = KeystrokeCostAccumulator()
    private var traceKeyCapture = KeystrokeCostAccumulator()
    private var keystrokeTotal = KeystrokeCostAccumulator()

    @inline(__always)
    func recordTraceContextRead(_ durationNs: UInt64) {
        traceContextRead.record(durationNs)
    }

    @inline(__always)
    func recordTraceAppend(_ durationNs: UInt64) {
        traceAppend.record(durationNs)
    }

    @inline(__always)
    func recordTraceKeyCapture(_ durationNs: UInt64) {
        traceKeyCapture.record(durationNs)
    }

    /// Records one key press and emits the window summary once it is full.
    /// The duration is captured by the caller first, so emission cost never
    /// inflates the sample it reports.
    @inline(__always)
    func recordKeystroke(_ durationNs: UInt64) {
        keystrokeTotal.record(durationNs)
        if keystrokeTotal.count >= Self.summaryInterval {
            emitSummaryAndReset()
        }
    }

    /// Emits the pending window when anything was recorded. Used on
    /// `viewWillDisappear` so a short appearance is not silently dropped.
    func emitSummaryIfSampled() {
        guard hasSamples else { return }
        emitSummaryAndReset()
    }

    /// Trace-only paths (suggestion taps, emoji selection) accumulate without
    /// a key press, so the window can be non-empty with `keystrokeTotal`
    /// still at zero.
    private var hasSamples: Bool {
        keystrokeTotal.count > 0
            || traceAppend.count > 0
            || traceKeyCapture.count > 0
            || traceContextRead.count > 0
    }

    private func emitSummaryAndReset() {
        var payload: [String: Any] = [:]
        Self.write(traceContextRead.snapshot(), named: Metric.traceContextRead, into: &payload)
        Self.write(traceAppend.snapshot(), named: Metric.traceAppend, into: &payload)
        Self.write(traceKeyCapture.snapshot(), named: Metric.traceKeyCapture, into: &payload)
        Self.write(keystrokeTotal.snapshot(), named: Metric.keystrokeTotal, into: &payload)
        payload["phys_footprint_bytes"] = MemoryMonitor.currentFootprint()

        FileLogger.shared.info(.keyboard, "keystroke cost summary", payload: payload)
        reset()
    }

    private func reset() {
        traceContextRead.reset()
        traceAppend.reset()
        traceKeyCapture.reset()
        keystrokeTotal.reset()
    }

    private static func write(
        _ snapshot: KeystrokeCostAccumulator.Snapshot,
        named name: String,
        into payload: inout [String: Any]
    ) {
        payload["\(name)_count"] = snapshot.count
        payload["\(name)_mean_us"] = snapshot.meanUs
        payload["\(name)_p50_us"] = snapshot.p50Us
        payload["\(name)_p95_us"] = snapshot.p95Us
        payload["\(name)_p99_us"] = snapshot.p99Us
        payload["\(name)_max_us"] = snapshot.maxUs
    }
}
