import Foundation
import WTCore

extension WorldProgress {
    /// The stage this step belongs to (lines from before stages were logged count as learning).
    var stage: TrainingPhase { phase ?? .training }
}

extension WorldMetrics {
    /// The stage this check belongs to. Only "Practising long play" lets the world play on its own.
    var stage: TrainingPhase { phase ?? (longPlay.isEmpty ? .training : .selfPlay) }
}

/// A world's training log as the app shows it. The stages measure different things, so their numbers
/// never share a line or a "best". Charts draw from thinned-out points, so a run of tens of thousands
/// of steps stays quick to draw.
struct TrainingHistory {
    struct Point: Identifiable, Hashable { var step: Int; var value: Double; var id: Int { step } }
    /// A stretch of training without a break, all in one stage.
    struct Stretch: Identifiable { var id: Int; var stage: TrainingPhase; var points: [Point] }

    private(set) var progress: [WorldProgress] = []
    private(set) var metrics: [WorldMetrics] = []
    /// Training loss, smoothed, at most `chartPoints` points altogether.
    private(set) var loss: [Stretch] = []

    static let chartPoints = 500
    /// The stages with numbers of their own, in the order a run goes through them.
    static let stages: [TrainingPhase] = [.training, .selfPlay, .picture]

    var isEmpty: Bool { progress.isEmpty && metrics.isEmpty }
    var last: WorldProgress? { progress.last }
    /// The stage training is in, or ended in.
    var lastStage: TrainingPhase { progress.last?.stage ?? metrics.last?.stage ?? .training }

    func metrics(in s: TrainingPhase) -> [WorldMetrics] { metrics.filter { $0.stage == s } }
    /// The checks of a stage whose scores mean the same as its newest one's. (The long-play score used
    /// to compare pixels; now it says how real the world looks and steers.)
    func scored(in s: TrainingPhase) -> [WorldMetrics] {
        let m = metrics(in: s)
        guard let last = m.last else { return [] }
        return m.filter { ($0.realism == nil) == (last.realism == nil) }
    }
    func best(in s: TrainingPhase) -> WorldMetrics? { scored(in: s).filter { $0.heldOut.isFinite }.min { $0.heldOut < $1.heldOut } }
    /// The newest smoothed loss, if the newest stage has one.
    var lastLoss: Double? { loss.last?.points.last?.value }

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
        loss = []
        var a = 0
        while a < good.count {
            var z = a + 1
            while z < good.count, good[z].stage == good[a].stage, good[z].runStart == good[a].runStart { z += 1 }
            loss.append(Stretch(id: good[a].step, stage: good[a].stage, points: Self.thin(good[a ..< z], to: max(2, Self.chartPoints * (z - a) / good.count))))
            a = z
        }
    }

    private static func thin(_ steps: ArraySlice<WorldProgress>, to most: Int) -> [Point] {
        let n = steps.count, buckets = min(most, n), first = steps.startIndex
        // Single steps are noisy: buckets of them, then a light running average over the curve.
        var run: Double?
        return (0 ..< buckets).map { b in
            let a = b * n / buckets, z = (b + 1) * n / buckets
            let mean = steps[(first + a) ..< (first + z)].reduce(0) { $0 + $1.loss } / Double(z - a)
            run = run.map { $0 * 0.8 + mean * 0.2 } ?? mean
            return Point(step: steps[first + z - 1].step, value: run!)
        }
    }

    /// Mean seconds per step over the last steps of a stage (nil = it has none yet).
    func secondsPerStep(in s: TrainingPhase? = nil) -> Double? {
        let r = progress.reversed().lazy.filter { s == nil || $0.stage == s }.prefix(20).map(\.secondsPerStep).filter { $0.isFinite && $0 > 0 }
        return r.isEmpty ? nil : r.reduce(0, +) / Double(r.count)
    }
}

/// How a run divides its steps over the stages, and how long that takes.
struct RunPlan: Equatable {
    var learning: Int, practising: Int, sharpening: Int
    var total: Int { learning + practising + sharpening }

    /// `steps`: what is asked for (learning and practising together).
    init(steps: Int, training t: WorldTraining) {
        practising = t.selfPlaySteps(of: steps)
        learning = max(0, steps - practising)
        sharpening = t.sharpensPicture ? min(1500, max(20, steps / 2)) : 0
    }

    /// From a running job's whole length, the other way round.
    init(total: Int, training t: WorldTraining) {
        var steps = total
        if t.sharpensPicture { steps = total - 1500 >= 3000 ? total - 1500 : total * 2 / 3 }
        self.init(steps: max(1, steps), training: t)
    }

    func steps(in s: TrainingPhase) -> Int { s == .selfPlay ? practising : s == .picture ? sharpening : learning }

    /// Seconds a step takes, measured on an M3 Max with nothing else running. Worlds from scratch were
    /// timed at 640 × 12 with 32 frames of memory; other sizes are scaled from that.
    static func pace(_ s: TrainingPhase, _ d: WorldDefinition) -> Double {
        if s == .picture { return 0.5 }
        guard d.engine == .scratch else { return s == .selfPlay ? 10 : 1.9 }
        let a = d.scratch, size = Double(a.layers) / 12 * pow(Double(a.dim) / 640, 2) * Double(a.context) / 32
        return (s == .selfPlay ? 4.3 : 1.1) * size
    }

    /// Seconds from `done` steps into the run to its end. `measured`: the world's own pace on this Mac,
    /// as far as its log knows it. Stages it doesn't know are scaled by one it does.
    func seconds(after done: Int = 0, _ d: WorldDefinition, measured: (TrainingPhase) -> Double? = { _ in nil }) -> Double {
        let known = [TrainingPhase.training, .selfPlay].compactMap { s in measured(s).map { $0 / Self.pace(s, d) } }.first ?? 1
        var left = 0.0, before = 0
        for s in TrainingHistory.stages {
            let n = steps(in: s), todo = min(n, max(0, before + n - done))
            before += n
            guard todo > 0 else { continue }
            // Sharpening takes the same for every size of world, so a small one's pace says nothing about it.
            left += Double(todo) * (measured(s) ?? Self.pace(s, d) * (s == .picture && d.engine == .scratch ? 1 : known))
        }
        return left
    }
}

extension Double {
    /// "about 40 minutes", "about 4½ hours": for plans, where more precision would be a lie.
    var aboutDuration: String {
        let m = self / 60
        if m < 10 { return "a few minutes" }
        if m < 55 { return "about \(Int((m / 5).rounded()) * 5) minutes" }
        let halves = Int((m / 30).rounded()), h = halves / 2
        if halves < 20, halves % 2 == 1 { return "about \(h)½ hours" }
        let whole = Int((m / 60).rounded())
        return whole >= 48 ? "about \(whole / 24) days" : whole == 1 ? "about an hour" : "about \(whole) hours"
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
