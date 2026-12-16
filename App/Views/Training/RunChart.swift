import Charts
import SwiftUI
import WTCore

/// Training › the chart card: loss, held-out, long play and controls over the steps. Each stage
/// measures something else, so only one stage is drawn at a time.
struct ChartCard: View {
    let history: TrainingHistory
    /// The stage the world is in, shown until another one is picked.
    var stage: TrainingPhase
    @State private var mode = ChartCard.first
    @State private var picked: TrainingPhase?
    /// The chart shown first (snapshots choose it).
    static var first = Mode.loss
    enum Mode: Hashable { case loss, heldOut, longPlay, controls }

    var body: some View {
        let stages = stages, shown = picked.flatMap { stages.contains($0) ? $0 : nil } ?? (stages.contains(stage) ? stage : stages.last ?? .training)
        let s = series(shown)
        Panel(padding: 20) {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Segmented(options: [(.loss, "Loss"), (.heldOut, "Held-out"), (.longPlay, "Long play"), (.controls, "Controls")], selection: $mode, compact: true).fixedSize()
                    Spacer(minLength: 8)
                    if s.filter({ $0.named }).count > 1 { ForEach(s.filter(\.named)) { legend($0.color, $0.name) } }
                    else if stages.count > 1 {
                        Picker("", selection: Binding(get: { shown }, set: { picked = $0 })) { ForEach(stages, id: \.self) { Text($0.title).tag($0) } }
                            .labelsHidden().fixedSize().help("Every stage measures something else, so each has its own chart").accessibilityLabel("Stage")
                    }
                }
                Group {
                    if s.allSatisfy({ $0.points.isEmpty }) {
                        VStack(spacing: 8) {
                            Image(systemName: "chart.xyaxis.line").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.faint)
                            Text(empty).font(Theme.font(13)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        RunChart(series: s, best: mode == .heldOut ? history.best(in: shown)?.step : nil, log: mode == .loss && shown == .training, baseline: mode == .controls ? (1, "ignores your keys") : nil, decimals: mode == .controls ? 2 : 4)
                    }
                }
                .frame(height: 280)
                .id(AnyHashable([AnyHashable(mode), AnyHashable(shown)]))
                .transition(.opacity)
                Text(caption(shown)).font(Theme.font(12)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(Theme.spring, value: mode)
        .animation(Theme.spring, value: shown)
    }

    /// The stages that have something to show in this chart.
    private var stages: [TrainingPhase] {
        TrainingHistory.stages.filter { s in
            switch mode {
            case .loss: history.loss.contains { $0.stage == s && !$0.points.isEmpty }
            case .longPlay: s == .selfPlay && !history.metrics(in: s).isEmpty
            case .heldOut, .controls: !history.metrics(in: s).isEmpty
            }
        }
    }

    private func series(_ stage: TrainingPhase) -> [RunSeries] {
        let m = history.metrics(in: stage)
        switch mode {
        case .loss:
            // Several runs of the same stage: one line each, with a gap where another stage was.
            return history.loss.filter { $0.stage == stage }.map { RunSeries(name: "Training \($0.id)", color: Theme.text, points: $0.points, dots: false, named: false) }
        case .heldOut: return [RunSeries(name: "Held-out", color: Theme.accentLine, points: history.scored(in: stage).map { .init(step: $0.step, value: $0.heldOut) })]
        case .controls: return [RunSeries(name: "Listens to keys", color: Theme.live, points: m.map { .init(step: $0.step, value: $0.controlUse) })]
        case .longPlay:
            let colors = [Theme.text, Theme.accentLine, Theme.live, Theme.warning, Theme.ai, Theme.correction]
            let horizons = Array(Set(m.flatMap { $0.longPlay.map(\.seconds) })).sorted().prefix(colors.count)
            return horizons.enumerated().map { i, h in
                RunSeries(name: LastCheckCard.seconds(h), color: colors[i], points: m.compactMap { x in x.longPlay.first { $0.seconds == h }.map { .init(step: x.step, value: $0.error) } })
            }
        }
    }

    private var empty: String {
        switch mode {
        case .loss: "The chart appears once training starts."
        case .longPlay: "Results appear once it practises long play."
        default: "Results appear after the first check on held-out recordings."
        }
    }

    private func caption(_ stage: TrainingPhase) -> String {
        switch (mode, stage) {
        case (.loss, .selfPlay): "How far its own play still is from what it learned. This one jumps around; the held-out chart says more."
        case (.loss, .picture): "How much its final pictures differ from the real ones."
        case (.loss, _): "How wrong the world is on the clips it learns from. It falls quickly at first, then slowly."
        case (.heldOut, .selfPlay) where history.metrics(in: .selfPlay).last?.realism != nil: "Long-play score: how unlike the real game it looks and steers while playing ten seconds on its own, from recordings it never learned from. 0 is just like the real game."
        case (.heldOut, .selfPlay): "Long-play score: how far it drifts while playing up to ten seconds on its own, on recordings it never learned from. 0 is identical to what really happened, 1 is as different as two random moments."
        case (.heldOut, _): "Error of the very next pictures, on recordings it never learned from. When it stops falling, more footage helps more than more training."
        case (.longPlay, _): "How far its picture is from the real one after so many seconds on its own. 0 is identical, 1 is as different as two random moments. It always grows with time; lower lines are better."
        case (.controls, _): "How much worse it gets with the wrong keys. At 1.0 it ignores them; the higher, the better it listens."
        }
    }

    private func legend(_ c: Color, _ s: String) -> some View {
        HStack(spacing: 6) { Capsule().fill(c).frame(width: 12, height: 2); Text(s).font(Theme.font(12)).foregroundStyle(Theme.text2).lineLimit(1).fixedSize() }.padding(.leading, 6)
    }
}

struct RunSeries: Identifiable {
    let name: String
    let color: Color
    let points: [TrainingHistory.Point]
    var dots = true
    /// Shown in the legend.
    var named = true
    var id: String { name }
}

struct RunChart: View {
    let series: [RunSeries]
    var best: Int?
    var log = false
    var baseline: (Double, String)?
    var decimals = 4
    @State private var hover: Int?

    var body: some View {
        let all = series.flatMap(\.points).filter { $0.value.isFinite && (!log || $0.value > 0) }
        let lo = all.map(\.value).min() ?? 0, hi = all.map(\.value).max() ?? 1
        let pad = max((hi - lo) * 0.12, abs(hi) * 0.02, 1e-6)
        let low = log ? lo / 1.25 : min(baseline.map { $0.0 - pad } ?? .infinity, max(0, lo - pad)), high = log ? hi * 1.25 : max(hi + pad, baseline.map { $0.0 + pad } ?? -.infinity)
        let near = hover.map { x in series.compactMap { s in s.points.filter(\.value.isFinite).min { abs($0.step - x) < abs($1.step - x) }.map { (s, $0) } } } ?? []
        Chart {
            ForEach(series) { s in
                ForEach(s.points.filter { $0.value.isFinite && (!log || $0.value > 0) }) { p in
                    LineMark(x: .value("Step", p.step), y: .value("Value", p.value), series: .value("Series", s.name))
                        .foregroundStyle(s.color).lineStyle(StrokeStyle(lineWidth: 1.8)).interpolationMethod(.monotone)
                    if s.dots { PointMark(x: .value("Step", p.step), y: .value("Value", p.value)).foregroundStyle(s.color).symbolSize(s.points.count > 60 ? 6 : 16) }
                }
            }
            if let (v, t) = baseline {
                RuleMark(y: .value("Baseline", v)).foregroundStyle(Theme.warning.opacity(0.7)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 5]))
                    .annotation(position: .bottom, alignment: .leading) { Text(t).font(Theme.font(11, .semibold)).foregroundStyle(Theme.warning) }
            }
            if let best {
                RuleMark(x: .value("Best", best)).foregroundStyle(Theme.live.opacity(0.7)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 5]))
                    .annotation(position: .top, alignment: .center, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) { Text("best · \(best.formatted())").font(Theme.font(11, .semibold)).foregroundStyle(Theme.live) }
            }
            if let first = near.first {
                RuleMark(x: .value("Here", first.1.step)).foregroundStyle(Color.white.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, alignment: .center, spacing: -34, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Step \(first.1.step.formatted())").font(Theme.font(11)).foregroundStyle(Theme.muted)
                            ForEach(near, id: \.0.id) { s, p in
                                HStack(spacing: 6) {
                                    Circle().fill(s.color).frame(width: 6, height: 6)
                                    if near.count > 1 { Text(s.name).font(Theme.font(11)).foregroundStyle(Theme.text2) }
                                    Text(String(format: "%.\(decimals)f", p.value)).font(Theme.font(12, .semibold)).monospacedDigit().foregroundStyle(Theme.text)
                                }
                            }
                        }
                        .padding(8)
                        .background(Theme.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairlineStrong))
                    }
                ForEach(near, id: \.0.id) { s, p in PointMark(x: .value("Step", p.step), y: .value("Value", p.value)).foregroundStyle(s.color).symbolSize(50) }
            }
        }
        .chartYScale(domain: low ... high, type: log ? .log : .linear)
        .chartXScale(domain: (all.map(\.step).min() ?? 0) ... max((all.map(\.step).max() ?? 1), (all.map(\.step).min() ?? 0) + 1))
        .chartXSelection(value: $hover)
        .darkAxes(yTicks: log ? Self.logTicks(low, high) : nil)
        .padding(.top, 6)
    }

    /// 1, 2 and 5 of every power of ten in view (a log axis by itself only marks the powers).
    private static func logTicks(_ lo: Double, _ hi: Double) -> [Double] {
        guard lo > 0, hi > lo, hi.isFinite else { return [] }
        let all = (Int(log10(lo).rounded(.down)) ... Int(log10(hi).rounded(.up))).flatMap { e in [1.0, 2, 5].map { $0 * pow(10, Double(e)) } }.filter { $0 >= lo && $0 <= hi }
        return all.count > 8 ? all.filter { abs(log10($0) - log10($0).rounded()) < 1e-6 } : all
    }
}

extension View {
    /// Quiet axes and grid for charts on black.
    @ViewBuilder func darkAxes(yTicks: [Double]? = nil) -> some View {
        let x = chartXAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(Color.white.opacity(0.05)); AxisValueLabel().foregroundStyle(Theme.faint).font(Theme.font(11)) } }
        if let yTicks {
            x.chartYAxis { AxisMarks(values: yTicks) { _ in AxisGridLine().foregroundStyle(Color.white.opacity(0.06)); AxisValueLabel().foregroundStyle(Theme.faint).font(Theme.font(11)) } }
        } else {
            x.chartYAxis { AxisMarks { _ in AxisGridLine().foregroundStyle(Color.white.opacity(0.06)); AxisValueLabel().foregroundStyle(Theme.faint).font(Theme.font(11)) } }
        }
    }
}
