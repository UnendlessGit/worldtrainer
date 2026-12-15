import Foundation
import WTCore

/// A world's training log as the app shows it. Charts draw from `loss` and friends, which are
/// thinned out, so a run of tens of thousands of steps stays quick to draw.
struct TrainingHistory {
    struct Point: Identifiable, Hashable { var step: Int; var value: Double; var id: Int { step } }

    private(set) var progress: [WorldProgress] = []
    private(set) var metrics: [WorldMetrics] = []
    /// Training loss, smoothed, at most `chartPoints` of them.
    private(set) var loss: [Point] = []

    static let chartPoints = 500
    var isEmpty: Bool { progress.isEmpty && metrics.isEmpty }
    var last: WorldProgress? { progress.last }
    var best: WorldMetrics? { metrics.filter { $0.heldOut.isFinite }.min { $0.heldOut < $1.heldOut } }

    mutating func add(_ lines: [WorldLogLine]) {
        guard !lines.isEmpty else { return }
        for l in lines { if let p = l.progress { append(p) }; if let m = l.metrics { append(m) } }
        thin()
    }
    mutating func add(_ p: WorldProgress) { append(p); thin() }
    mutating func add(_ m: WorldMetrics) { append(m) }

    /// Going on from an earlier checkpoint repeats steps: what came after it no longer counts.
    private mutating func append(_ p: WorldProgress) {
        if let l = progress.last, l.step > p.step { metrics.removeAll { $0.step > p.step } }
        while let l = progress.last, l.step >= p.step { progress.removeLast() }
        progress.append(p)
    }
    private mutating func append(_ m: WorldMetrics) {
        while let l = metrics.last, l.step >= m.step { metrics.removeLast() }
        metrics.append(m)
    }

    private mutating func thin() {
        let good = progress.filter { $0.loss.isFinite }
        let n = good.count, buckets = min(Self.chartPoints, n)
        guard n > 0 else { loss = []; return }
        var out: [Point] = []
        out.reserveCapacity(buckets)
        for b in 0 ..< buckets {
            let a = b * n / buckets, z = (b + 1) * n / buckets
            var s = 0.0
            for i in a ..< z { s += good[i].loss }
            out.append(Point(step: good[z - 1].step, value: s / Double(z - a)))
        }
        // Single steps are noisy: a light running average over the thinned curve.
        var run: Double?
        loss = out.map { p in run = run.map { $0 * 0.8 + p.value * 0.2 } ?? p.value; return Point(step: p.step, value: run!) }
    }

    /// Mean seconds per step over the last steps.
    var secondsPerStep: Double? {
        let r = progress.suffix(20).map(\.secondsPerStep).filter { $0.isFinite && $0 > 0 }
        return r.isEmpty ? nil : r.reduce(0, +) / Double(r.count)
    }
}

/// Follows a `training-log.jsonl` as it grows, reading only what is new.
actor TrainingLogReader {
    private var url: URL?
    private var offset: UInt64 = 0
    private var rest = Data()

    struct Update: Sendable { var lines: [WorldLogLine]; var restarted: Bool; var modified: Date? }

    /// New lines since the last call. `restarted` = the log is another one (or began again), so what
    /// was read before no longer counts.
    func read(_ log: URL, fromStart: Bool = false) -> Update {
        let attrs = try? FileManager.default.attributesOfItem(atPath: log.path)
        let size = (attrs?[.size] as? UInt64) ?? 0, modified = attrs?[.modificationDate] as? Date
        var restarted = false
        if fromStart || url != log || size < offset { url = log; offset = 0; rest = Data(); restarted = true }
        guard size > offset, let h = try? FileHandle(forReadingFrom: log) else { return Update(lines: [], restarted: restarted, modified: modified) }
        defer { try? h.close() }
        try? h.seek(toOffset: offset)
        let new = (try? h.readToEnd()) ?? Data()
        offset += UInt64(new.count)
        var buf = rest + new
        // A line still being written waits for the next read.
        if let end = buf.lastIndex(of: 0x0A) { rest = Data(buf[buf.index(after: end)...]); buf = Data(buf[..<end]) } else { rest = buf; buf = Data() }
        let d = TrainingJSON.decoder()
        return Update(lines: buf.split(separator: 0x0A).compactMap { try? d.decode(WorldLogLine.self, from: Data($0)) }, restarted: restarted, modified: modified)
    }
}
