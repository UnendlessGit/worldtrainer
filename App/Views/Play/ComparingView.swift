import Charts
import SwiftUI
import WTCore
import WTRuntime

/// The real recording and the world side by side, both driven by the recording's own keys.
struct ComparingView: View {
    let app: AppModel
    @State private var held = Set<Int>()
    private var p: PlayController { app.player }

    var body: some View {
        let c = p.comparison
        ZStack {
            Color.black
            VStack(spacing: 18) {
                HStack(spacing: 12) {
                    picture("Real", PictureView(frames: p.realFrames, aspect: p.aspect))
                    picture("World", GameView(player: p, aspect: p.aspect) {})
                }
                HStack(alignment: .top, spacing: 28) {
                    verdict(c).frame(width: 330, alignment: .leading)
                    MatchChart(comparison: c).frame(maxWidth: .infinity).frame(minHeight: 110, maxHeight: 190)
                }
                .padding(20)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
                ZStack(alignment: .bottom) {
                    HStack(alignment: .bottom) { keys; Spacer(minLength: 0); note }
                    if c.ended {
                        HStack(spacing: 8) {
                            Button { p.restart() } label: { Label("Replay", systemImage: "arrow.counterclockwise") }.buttonStyle(.atPrimary)
                            Button("Close") { Task { await p.stop() } }.buttonStyle(.atSecondary)
                        }
                        .transition(.opacity)
                    } else { PlayBar(app: app).transition(.opacity) }
                }
                .frame(minHeight: 84)
            }
            .padding(.horizontal, 28).padding(.top, 56).padding(.bottom, 22)
            .opacity(isLoading ? 0.35 : 1)
            if case .loading(let m) = p.phase { OpeningNote(name: p.playing?.name ?? "", message: m) { Task { await p.stop() } } }
            VStack {
                HStack { Spacer(); if let since = p.recordingSince { RecordingChip(since: since) } }
                Spacer()
                if let n = p.notice { PlayNotice(notice: n) }
            }
            .padding(.horizontal, 28).padding(.top, 14).padding(.bottom, 118)
        }
        .ignoresSafeArea()
        .animation(Theme.spring, value: c.ended)
        .animation(Theme.snappy, value: p.notice)
        .onAppear { p.overlayShown = true }
    }

    private var isLoading: Bool { if case .loading = p.phase { true } else { false } }

    private func picture(_ label: String, _ view: some View) -> some View {
        view
            .aspectRatio(p.aspect, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairlineStrong))
            .overlay(alignment: .topLeading) {
                Text(label).font(Theme.font(13, .semibold)).foregroundStyle(Theme.text)
                    .padding(.horizontal, 11).padding(.vertical, 5).background(Color.black.opacity(0.66), in: Capsule()).padding(12)
                    .allowsHitTesting(false)
            }
            .overlay { if p.isPaused { Text("Paused").displayStyle(26).padding(.horizontal, 16).padding(.vertical, 8).background(Color.black.opacity(0.66), in: Capsule()).allowsHitTesting(false) } }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: The result

    private func verdict(_ c: PlaySession.Comparison) -> some View {
        let total = c.seconds.last ?? 0, lost = c.trueSeconds < total - 0.01
        return VStack(alignment: .leading, spacing: 6) {
            Text(c.ended || lost ? "Stayed true for" : "Stays true for").font(Theme.font(13)).foregroundStyle(Theme.muted)
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(total > 0 ? String(format: "%.1f", c.trueSeconds) : "–").displayStyle(48).foregroundStyle(lost ? Theme.text : Theme.live).contentTransition(.numericText())
                Text("s").font(Theme.font(24, .semibold)).foregroundStyle(Theme.faint)
                if c.ended { Text("of \(String(format: "%.0f", total)) s").font(Theme.font(14)).foregroundStyle(Theme.muted).padding(.leading, 6) }
            }
            Text(result(c, total, lost)).font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func result(_ c: PlaySession.Comparison, _ total: Double, _ lost: Bool) -> String {
        guard total > 0 else { return "It starts from the same moment and gets the same keys." }
        if !lost { return c.ended ? "It stayed in the same place until the recording ended." : "Still clearly the same place." }
        return "After that it went somewhere of its own. Worlds invent what they can't see, so drifting apart after a few seconds is normal."
    }

    private var keys: some View {
        let c = WorldControls(p.playing?.definition.facts)
        let held = p.heldButtons
        return HStack(alignment: .bottom, spacing: 14) {
            if !c.keys.isEmpty {
                KeyboardHUD(seen: c.keys, pressed: WorldControls.keys(of: held), unit: c.unit(fitting: 180, upTo: 22), fill: Theme.text, ink: .black, anchor: .bottomLeading, emptyText: "")
            }
            if !c.buttons.isEmpty || c.mouse { MouseHUD(velocity: .zero, buttons: WorldControls.buttons(of: held), scroll: .zero, fill: Theme.text, scale: 0.7) }
        }
        .accessibilityLabel("The recording's keys")
    }

    private var note: some View {
        Text(p.comparesTrained ? "The world learned from this recording, so this is the easy test." : "The world never learned from this recording: the fair test.")
            .font(Theme.font(12)).foregroundStyle(p.comparesTrained ? Theme.warning : Theme.muted).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 210, alignment: .trailing)
    }
}

/// How alike the two pictures are over time. Above the dashed line they clearly show the same place.
struct MatchChart: View {
    let comparison: PlaySession.Comparison
    private struct Point: Identifiable { let id: Int; let t: Double; let v: Double }

    var body: some View {
        let c = comparison, total = c.seconds.last ?? 0
        let pts = zip(c.seconds, c.match).enumerated().map { Point(id: $0.offset, t: $0.element.0, v: $0.element.1) }
        let lost = c.trueSeconds < total - 0.01
        Chart {
            ForEach(pts) { p in
                AreaMark(x: .value("Time", p.t), y: .value("Match", p.v)).foregroundStyle(LinearGradient(colors: [Theme.accentLine.opacity(0.28), Theme.accentLine.opacity(0.02)], startPoint: .top, endPoint: .bottom)).interpolationMethod(.monotone)
            }
            ForEach(pts) { p in
                LineMark(x: .value("Time", p.t), y: .value("Match", p.v)).foregroundStyle(Theme.accentLine).lineStyle(StrokeStyle(lineWidth: 2)).interpolationMethod(.monotone)
            }
            RuleMark(y: .value("Same place", 0.5)).foregroundStyle(Color.white.opacity(0.25)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 5]))
            if lost {
                RuleMark(x: .value("True until", c.trueSeconds)).foregroundStyle(Theme.live.opacity(0.8)).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 5]))
            }
        }
        .chartYScale(domain: 0 ... 1)
        .chartXScale(domain: 0 ... max(10, total))
        .chartXAxis { AxisMarks { v in AxisGridLine().foregroundStyle(Color.white.opacity(0.05)); AxisValueLabel { if let s = v.as(Double.self) { Text("\(Int(s)) s") } }.foregroundStyle(Theme.faint).font(Theme.font(11)) } }
        .chartYAxis {
            AxisMarks(values: [0, 0.5, 1]) { v in
                AxisGridLine().foregroundStyle(Color.white.opacity(0.06))
                AxisValueLabel { if let x = v.as(Double.self) { Text(x == 1 ? "same picture" : x == 0 ? "nothing alike" : "same place") } }.foregroundStyle(Theme.faint).font(Theme.font(11))
            }
        }
        .accessibilityLabel("Match over time")
    }
}

/// Play › Compare: what it does, and whether the chosen moment is a fair test.
struct CompareCard: View {
    let app: AppModel
    var body: some View {
        let p = app.player
        if let r = p.startedRecording {
            let trained = !p.heldOut.contains(r.url)
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle().fill(Theme.accent.opacity(0.16)).frame(width: 40, height: 40)
                    Image(systemName: "rectangle.split.2x1").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.accentLine)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Compare with the real game").font(Theme.font(16, .semibold))
                    Text("Plays this recording's own keys in the world, next to what really happened. Worlds invent what they can't see, so drifting apart after a few seconds is normal.")
                        .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    Label(trained ? "The world learned from this one, so this is the easy test. Pick a “Held out” moment for the fair one." : "The world never learned from this recording: the fair test.",
                          systemImage: trained ? "info.circle" : "checkmark.seal")
                        .font(Theme.font(12)).foregroundStyle(trained ? Theme.warning : Theme.live).fixedSize(horizontal: false, vertical: true).padding(.top, 2)
                }
                Spacer(minLength: 8)
                Button { p.compare() } label: { Label("Compare", systemImage: "rectangle.split.2x1") }
                    .buttonStyle(.atSmall).disabled(p.compareBlocked != nil).help(p.compareBlocked ?? "Watch the world and the recording side by side").fixedSize()
            }
            .padding(18)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
        }
    }
}
