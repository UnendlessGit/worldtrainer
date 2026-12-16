import SwiftUI
import WTCore

struct TrainingView: View {
    @Bindable var app: AppModel
    private var tc: TrainingController { app.training }

    private var entry: WorldEntry? { app.selectedWorld ?? app.worlds.worlds.first }

    var body: some View {
        Group {
            if let entry {
                VStack(alignment: .leading, spacing: 22) {
                    header(entry).riseIn()
                    if let e = tc.errorMessage { InlineError(message: e) }
                    ScrollView {
                        VStack(spacing: 22) {
                            if !app.downloads.isReady(entry.definition.engine) {
                                Panel { DownloadsInline(app: app, engine: entry.definition.engine, bare: true) }
                            }
                            if tc.isTraining(entry.id) { PhaseBar(app: app, entry: entry).transition(.opacity.combined(with: .move(edge: .top))) }
                            stats(entry).fixedSize(horizontal: false, vertical: true)
                            HStack(alignment: .top, spacing: 22) {
                                VStack(spacing: 22) {
                                    PreviewCard(app: app, entry: entry)
                                    ChartCard(history: tc.history, stage: stage(entry))
                                    DataSummary(app: app, entry: entry)
                                }
                                .frame(maxWidth: .infinity)
                                VStack(spacing: 16) {
                                    CheckpointsCard(app: app, entry: entry)
                                    if let m = tc.history.metrics.last { LastCheckCard(metrics: m, history: tc.history.metrics) }
                                    resources
                                    if tc.isTraining(entry.id) || tc.jobWorldID == entry.id, !tc.logs.isEmpty { logPanel }
                                }
                                .frame(width: 350)
                            }
                        }
                        .padding(.bottom, 32)
                    }
                    .scrollIndicators(.never)
                    .riseIn(0.06)
                }
                .padding([.horizontal, .top], 32)
            } else {
                EmptyState(symbol: "globe", title: "No worlds yet", detail: "Make a world first: give it a name and the folders it learns from.") {
                    Button("New World…") { app.tab = .worlds; app.newWorld = NewWorldRequest() }.buttonStyle(.atPrimary)
                }
            }
        }
        .animation(Theme.spring, value: tc.phase)
        .animation(Theme.spring, value: tc.errorMessage)
        .onAppear { tc.watching = true; if let entry { app.selectedWorldID = entry.id; tc.show(entry) } }
        .onDisappear { tc.watching = false }
        .onChange(of: app.selectedWorldID) { _, id in if let e = app.worlds.entry(id) { tc.show(e) } }
    }

    // MARK: Header

    private func header(_ entry: WorldEntry) -> some View {
        let mine = tc.isTraining(entry.id)
        return HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if mine || isElsewhere(entry) { LiveDot(color: tc.phase == .paused && mine ? Theme.warning : Theme.live) }
                    SectionLabel(stateLabel(entry)).lineLimit(1)
                }
                NameMenu(name: entry.name) {
                    ForEach(app.worlds.worlds) { w in
                        Button { app.selectedWorldID = w.id } label: { if tc.isTraining(w.id) { Label(w.name, systemImage: "circle.fill") } else { Text(w.name) } }
                    }
                }
                Text(dataLine(entry)).font(Theme.font(13)).foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                if mine {
                    if tc.phase == .paused {
                        Button { tc.resume() } label: { Label("Resume", systemImage: "play.fill") }.buttonStyle(.atPrimary)
                    } else {
                        Button { tc.pause() } label: { Label("Pause", systemImage: "pause.fill") }.buttonStyle(.atPrimary).disabled(!tc.canPause || tc.pausing)
                            .help("Frees the graphics chip until you go on")
                    }
                    Button("Stop") { tc.stop() }.buttonStyle(.atDestructive).help("Saves a checkpoint and ends this run. You can continue later.")
                } else {
                    let reason = tc.blocked(entry) ?? (app.downloads.isReady(entry.definition.engine) ? nil : "Download what it needs first")
                    Button { tc.start(entry) } label: { Label(entry.isTrained ? "Continue training" : "Start training", systemImage: "play.fill") }
                        .buttonStyle(.atPrimary)
                        .disabled(reason != nil)
                        .help(reason ?? tc.next(entry) ?? "")
                }
            }
            .fixedSize()
        }
    }

    private func isElsewhere(_ e: WorldEntry) -> Bool { tc.isTrainedElsewhere(e.id) }

    private func stateLabel(_ entry: WorldEntry) -> String {
        if tc.isActive, tc.jobWorldID != entry.id { return "Another world is training" }
        if isElsewhere(entry) { return "Training outside the app" }
        if let p = tc.phase, tc.jobWorldID == entry.id { return tc.message.isEmpty ? p.title : tc.message }
        return entry.isTrained ? "Trained \(max(entry.trainedSteps, tc.history.last?.step ?? 0).formatted()) steps" : "Ready"
    }

    private func dataLine(_ entry: WorldEntry) -> String {
        let s = tc.data(for: entry.definition)
        guard !s.train.isEmpty else { return entry.definition.folders.isEmpty ? "No folders chosen yet" : "No recordings in the chosen folders" }
        var t = "\(s.train.count.formatted()) recordings · \(s.seconds.durationText) of gameplay"
        if !s.heldOut.isEmpty { t += " · \(s.heldOut.count) held out" }
        return t
    }

    // MARK: Stats strip

    /// What a run would do now (before one starts).
    private func plan(_ e: WorldEntry) -> RunPlan { tc.plan(e.definition) }

    /// The stage whose numbers are shown: the running one, else the one training ended in.
    private func stage(_ e: WorldEntry) -> TrainingPhase {
        if tc.isTraining(e.id), let s = tc.stage, s != .preparing { return s }
        return tc.history.lastStage
    }

    private func stats(_ entry: WorldEntry) -> some View {
        let h = tc.history, p = h.last
        let stage = stage(entry)
        // Sharpening has no checks of its own: what counts then is still how well it plays.
        let scored = stage == .picture ? .selfPlay : stage
        let best = h.best(in: scored)
        let total = p?.totalSteps ?? plan(entry).total
        let step = p?.step ?? entry.trainedSteps
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(step.formatted()).displayStyle(38).contentTransition(.numericText()).lineLimit(1).minimumScaleFactor(0.5)
                    Text("/ \(total.formatted())").font(Theme.font(19, .semibold)).foregroundStyle(Theme.faint).lineLimit(1).minimumScaleFactor(0.6)
                }
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Theme.track)
                        Capsule().fill(Theme.text).frame(width: max(4, g.size.width * min(1, max(0, Double(step) / Double(max(1, total))))))
                    }
                }
                .frame(height: 4)
                Text(timeLeft(entry).map { "steps · \($0) left" } ?? (p == nil ? tc.duration(entry.definition).map { "steps · \($0)" } : p!.step >= p!.totalSteps ? "steps · finished" : nil) ?? "steps").font(Theme.font(12)).foregroundStyle(Theme.muted)
            }
            .padding(22).frame(maxWidth: .infinity, alignment: .leading)
            divider
            BigStat(value: p.map { Self.short($0.gameSecondsPerSecond) } ?? "–", caption: p.map { String(format: "game-seconds / s · %.2f s per step", $0.secondsPerStep) } ?? "game-seconds learned per second", size: 38)
                .padding(22).frame(maxWidth: .infinity, alignment: .leading)
            divider
            BigStat(value: h.lastLoss.map { String(format: "%.4f", $0) } ?? "–", caption: p.map { String(format: "training loss · lr %.1e", $0.learningRate) } ?? "training loss", size: 38)
                .padding(22).frame(maxWidth: .infinity, alignment: .leading)
            divider
            BigStat(value: best.map { String(format: scored == .selfPlay ? "%.3f" : "%.4f", $0.heldOut) } ?? "–",
                    caption: (scored == .selfPlay ? "best long-play score" : "best held-out error") + (best.map { " · step \($0.step.formatted())" } ?? ""), size: 38, color: best == nil ? Theme.text : Theme.live)
                .padding(22).frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Theme.hairline))
        .animation(Theme.spring, value: p?.step)
    }

    private func timeLeft(_ e: WorldEntry) -> String? {
        if tc.isTraining(e.id) { return tc.secondsLeft?.roughDuration }
        guard isElsewhere(e), let p = tc.history.last, let s = tc.history.secondsPerStep(in: p.stage) else { return nil }
        return TrainingController.secondsLeft(p, now: s, e.definition, history: tc.history).roughDuration
    }

    static func short(_ v: Double) -> String { v >= 100 ? String(format: "%.0f", v) : v >= 10 ? String(format: "%.1f", v) : String(format: "%.2f", v) }

    private var divider: some View { Rectangle().fill(Color.white.opacity(0.06)).frame(width: 1).padding(.vertical, 18) }

    // MARK: Side panels

    private var resources: some View {
        Rows(title: "This Mac") {
            Row(title: "Graphics chip") { value(tc.gpuUtilization.map { "\(Int($0))%" } ?? "–") }
            Row(title: "Most memory used") { value(tc.history.last.map { String(format: "%.1f GB", $0.peakMemoryGB) } ?? "–") }
            Row(title: "Heat") { value(thermalText).foregroundStyle(tc.thermal.rawValue >= 2 ? Theme.warning : Theme.text2) }
        }
    }

    private var logPanel: some View {
        Panel(padding: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Engine log").font(Theme.font(14, .semibold)).padding(.bottom, 4)
                ForEach(Array(tc.logs.suffix(8).enumerated()), id: \.offset) {
                    Text($0.element).font(.system(size: 11, design: .monospaced)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func value(_ s: String) -> some View { Text(s).font(Theme.font(13)).monospacedDigit().foregroundStyle(Theme.text2) }

    private var thermalText: String {
        switch tc.thermal {
        case .nominal: "Normal"
        case .fair: "Warm"
        case .serious: "Hot · slowed down"
        case .critical: "Very hot"
        @unknown default: "–"
        }
    }
}

// MARK: Phases

/// The four stages of a run, with how far the preparation is.
struct PhaseBar: View {
    let app: AppModel
    let entry: WorldEntry

    private static let stages: [TrainingPhase] = [.preparing, .training, .selfPlay, .picture]

    var body: some View {
        let tc = app.training
        let now = Self.stages.firstIndex(of: tc.stage ?? .preparing) ?? 0
        let t = entry.definition.training
        let live = tc.phase != .paused
        Panel(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 0) {
                    ForEach(Array(Self.stages.enumerated()), id: \.offset) { i, s in
                        let skipped = (s == .selfPlay && t.selfPlayShare == 0) || (s == .picture && !t.sharpensPicture)
                        HStack(spacing: 8) {
                            ZStack {
                                if i < now, !skipped {
                                    Circle().fill(Theme.live.opacity(0.16))
                                    Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(Theme.live)
                                } else if i == now {
                                    Circle().strokeBorder(live ? Theme.live : Theme.warning, lineWidth: 1.5)
                                    LiveDot(color: live ? Theme.live : Theme.warning, size: 7, pulsing: live).id(live)
                                } else {
                                    Circle().strokeBorder(Theme.faint.opacity(skipped ? 0.4 : 1), lineWidth: 1.5)
                                }
                            }
                            .frame(width: 20, height: 20)
                            Text(s.title).font(Theme.font(13, i == now ? .semibold : .medium)).foregroundStyle(i == now ? Theme.text : i < now ? Theme.text2 : Theme.muted)
                                .strikethrough(skipped, color: Theme.faint).opacity(skipped ? 0.6 : 1).lineLimit(1)
                        }
                        .help(skipped ? "Switched off in Worlds › Training" : "")
                        .fixedSize()
                        if i < Self.stages.count - 1 {
                            Capsule().fill(i < now ? Theme.live.opacity(0.5) : Theme.track).frame(height: 2).frame(maxWidth: .infinity).padding(.horizontal, 12)
                        }
                    }
                }
                if tc.stage == .preparing {
                    let p = tc.preparation
                    VStack(alignment: .leading, spacing: 6) {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Theme.track)
                                Capsule().fill(Theme.text).frame(width: max(4, g.size.width * (tc.preparedShare ?? 0)))
                            }
                        }
                        .frame(height: 4)
                        Text(p.map { "\(Int((tc.preparedShare ?? 0) * 100))% · \($0.current)" } ?? "Looking at the recordings…")
                            .font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.middle)
                        Text("Done once. Later runs only prepare what is new.").font(Theme.font(12)).foregroundStyle(Theme.faint)
                    }
                    .transition(.opacity)
                }
            }
        }
        .animation(Theme.spring, value: now)
        .animation(Theme.spring, value: tc.preparation?.done)
    }
}

// MARK: Data

/// Which folders the world learns from (chosen in Worlds › Data).
struct DataSummary: View {
    let app: AppModel
    let entry: WorldEntry
    var body: some View {
        let folders = entry.definition.folders.sorted()
        Panel(padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Training data").font(Theme.font(14, .semibold))
                    Text(DataTotals(folders: folders, leftOut: entry.definition.leftOut, library: app.library).line).font(Theme.font(12)).foregroundStyle(Theme.muted).lineLimit(1)
                    Spacer()
                    Button("Choose folders…") { app.edit(entry, section: .data) }.buttonStyle(.atSmall)
                        .disabled(app.training.isTraining(entry.id)).help(app.training.isTraining(entry.id) ? "New folders count from the next run on. Stop this one first." : "")
                }
                if folders.isEmpty {
                    Text("No folders chosen yet. Pick the recordings this world learns from.").font(Theme.font(13)).foregroundStyle(Theme.muted)
                } else {
                    FolderChips(items: folders.map { $0.isEmpty ? "Unsorted" : $0 })
                }
            }
        }
    }
}

// MARK: Last check

struct LastCheckCard: View {
    let metrics: WorldMetrics
    let history: [WorldMetrics]

    var body: some View {
        // Only checks of the same stage can be compared with each other.
        let long = metrics.stage == .selfPlay
        let before = history.dropLast().last { $0.stage == metrics.stage }
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Last check").font(Theme.font(14, .semibold))
                    Spacer()
                    Text("step \(metrics.step.formatted())").font(Theme.font(12)).foregroundStyle(Theme.muted)
                }
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10, alignment: .top), GridItem(.flexible(), spacing: 10, alignment: .top)], spacing: 14) {
                    if long {
                        metric("Long-play score", String(format: "%.3f", metrics.heldOut), "Playing on its own\((metrics.realism ?? metrics.longPlay).map(\.seconds).max().map { " for up to \(Self.seconds($0))" } ?? ""). \(metrics.realism == nil ? "0 is identical to the real game, 1 is two random moments" : "0 looks and steers just like the real game")\(trend(metrics.heldOut, before.flatMap { ($0.realism == nil) == (metrics.realism == nil) ? $0.heldOut : nil })).")
                    } else {
                        metric("Next pictures", String(format: "%.4f", metrics.heldOut), "Error on recordings it never saw. Lower is better\(trend(metrics.heldOut, before?.heldOut)).")
                    }
                    metric("Listens to keys", String(format: "%.2f×", metrics.controlUse), controlNote, color: metrics.controlUse < 1.05 ? Theme.warning : Theme.text)
                    if let t = metrics.turning {
                        metric("Steering", "\(Int((t * 100).rounded()))%", t < 0.6 ? "Turns more lazily than the real game." : t > 1.5 ? "Turns harder than the real game." : "Turns about as fast as the real game.", color: t < 0.4 ? Theme.warning : Theme.text)
                    }
                    if let l = metrics.liveliness {
                        metric("Liveliness", "\(Int((l * 100).rounded()))%", l < 0.7 ? "The picture washes out in long play." : l > 1.35 ? "Busier than the real game in long play." : "Stays as lively as the real game.", color: l < 0.7 ? Theme.warning : Theme.text)
                    }
                }
                if !metrics.longPlay.isEmpty {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Difference from the real game over time").font(Theme.font(12, .medium)).foregroundStyle(Theme.text2)
                        ForEach(metrics.longPlay, id: \.seconds) { h in
                            HStack(spacing: 10) {
                                Text(Self.seconds(h.seconds)).font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted).frame(width: 44, alignment: .leading)
                                GeometryReader { g in
                                    ZStack(alignment: .leading) { Capsule().fill(Theme.track); Capsule().fill(Theme.text).frame(width: max(3, g.size.width * (h.error.isFinite ? min(1, max(0, h.error)) : 1))) }
                                }
                                .frame(height: 4)
                                Text(String(format: "%.2f", h.error)).font(Theme.font(12, .medium)).monospacedDigit().foregroundStyle(Theme.text2).frame(width: 36, alignment: .trailing)
                            }
                        }
                        Text("0 is the same picture, 1 is as different as two random moments. Worlds invent what they can't see, so this grows even when all is well.").font(Theme.font(11)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    static func seconds(_ s: Double) -> String { s < 0.95 ? String(format: "%.2g s", s) : abs(s - s.rounded()) < 0.05 ? "\(Int(s.rounded())) s" : String(format: "%.1f s", s) }

    private func trend(_ now: Double, _ before: Double?) -> String {
        guard let b = before, b.isFinite, now.isFinite else { return "" }
        return now < b ? ", and it went down" : ", but it went up"
    }

    private var controlNote: String {
        let c = metrics.controlUse
        if c < 1.05 { return "1.0 means it ignores your keys. Give it more time." }
        return "1.0 means it ignores your keys. Higher means it listens."
    }

    private func metric(_ title: String, _ value: String, _ help: String, color: Color = Theme.text) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(Theme.font(20, .semibold)).monospacedDigit().contentTransition(.numericText()).foregroundStyle(color)
            Text(title).font(Theme.font(12, .medium)).foregroundStyle(Theme.text2)
            Text(help).font(Theme.font(11)).foregroundStyle(Theme.faint).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Checkpoints

struct CheckpointsCard: View {
    let app: AppModel
    let entry: WorldEntry

    var body: some View {
        let playing = entry.playCheckpoint?.name
        Panel(padding: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text("Checkpoints").font(Theme.font(14, .semibold))
                    Spacer()
                    if entry.checkpoints.count > 4 { Button("All \(entry.checkpoints.count)") { app.edit(entry, section: .checkpoints) }.buttonStyle(.atQuiet) }
                }
                .padding(.leading, 10).padding(.top, 8).padding(.bottom, 6)
                if entry.checkpoints.isEmpty {
                    Text("Saved along the way, when you stop, and whenever the world does better on held-out recordings.")
                        .font(Theme.font(12)).foregroundStyle(Theme.muted).padding(.horizontal, 10).padding(.bottom, 8).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(entry.checkpoints.prefix(4)) { c in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(c.label).font(Theme.font(14, .semibold)).foregroundStyle(c.isBest ? Theme.live : Theme.text).lineLimit(1)
                            Text(subtitle(c)).font(Theme.font(11.5)).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                        .layoutPriority(1)
                        Spacer(minLength: 4)
                        if c.name == playing {
                            Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)).foregroundStyle(Theme.live).help("Used by Play").frame(width: 30)
                        } else {
                            Button { app.worlds.update(entry.id) { $0.playsCheckpoint = c.name } } label: { Image(systemName: "play.circle") }
                                .buttonStyle(.atQuiet).help("Use in Play").accessibilityLabel("Use in Play")
                        }
                        Button { app.training.start(entry, resumeFrom: c.name) } label: { Image(systemName: "arrow.clockwise") }
                            .buttonStyle(.atQuiet).help("Go on training from here").disabled(app.training.blocked(entry) != nil).accessibilityLabel("Go on training from here")
                    }
                    .padding(.horizontal, 10).padding(.vertical, 8)
                }
                if entry.stillLearning(entry.playCheckpoint) {
                    Text(CheckpointInfo.stillLearningNote).font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 4)
                }
                if entry.isTrained {
                    Button { app.play(entry) } label: { Label("Play this world", systemImage: "play.fill").frame(maxWidth: .infinity) }
                        .buttonStyle(.atSmall).padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 8)
                }
            }
        }
    }

    private func subtitle(_ c: CheckpointInfo) -> String {
        var p: [String] = []
        if let h = c.heldOut, h.isFinite { p.append(String(format: "score %.3f", h)) }
        p.append(c.date.formatted(.relative(presentation: .named)))
        return p.joined(separator: " · ")
    }
}
