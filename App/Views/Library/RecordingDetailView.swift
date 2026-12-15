import AVKit
import SwiftUI
import WTCore

/// A recording: its video, what was pressed when, and what it is used for. Nothing here writes to it.
struct RecordingDetailView: View {
    let app: AppModel
    let recording: LibraryRecording
    /// The player and playhead. Made cheaply in `init` (which SwiftUI runs on every redraw of the
    /// Library tab); the player itself is only created once the view is really on screen.
    @State private var session: DetailSession
    @State private var annotations = RecordingAnnotations()
    @State private var activity: [ActivityRow] = []
    @State private var timeObserver: Any?

    init(app: AppModel, recording: LibraryRecording) {
        self.app = app
        self.recording = recording
        _session = State(initialValue: DetailSession(video: recording.url.appendingPathComponent(RecordingPackage.video)))
    }

    private var player: AVPlayer { session.player }
    /// Where playback is. Only the views that show it read it, so playing doesn't redraw the page.
    private var playhead: Playhead { session.playhead }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .bottom, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            SectionLabel(app.library.relativeName(recording.folder))
                            if recording.meta.isCorrectionRun { CorrectionTag(model: recording.meta.modelName) }
                            if recording.meta.isVideoOnly {
                                Pill(text: recording.meta.pseudoLabels.map { "Video · inputs guessed by \($0.modelName)" } ?? "Video · no inputs", color: Theme.ai)
                                    .help(recording.meta.pseudoLabels != nil ? "An imported video. Its keys and mouse were guessed in AgentTrainer, and worlds learn from those."
                                          : "An imported video without keyboard and mouse. Worlds skip it, because it doesn't show what each key does.")
                            }
                        }
                        Text(recording.meta.name).displayStyle(38).lineLimit(1).minimumScaleFactor(0.6).truncationMode(.middle)
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([recording.url]) } label: { Image(systemName: "folder") }
                            .buttonStyle(.atSmall).help("Show in Finder").accessibilityLabel("Show in Finder")
                        if AgentTrainerApp.isInstalled {
                            Button("Open AgentTrainer") { AgentTrainerApp.open() }.buttonStyle(.atSmall).help("Rename, trim, label or delete recordings there")
                        }
                        playButton
                    }
                    .fixedSize()
                }

                HStack(alignment: .top, spacing: 22) {
                    VStack(alignment: .leading, spacing: 14) {
                        PlayerView(player: player)
                            .aspectRatio(CGFloat(recording.meta.captureWidth) / CGFloat(max(recording.meta.captureHeight, 1)), contentMode: .fit)
                            .background(Theme.surface)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
                        Panel(padding: 14) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("Input activity").font(Theme.font(13, .semibold))
                                    if !annotations.modelControlled.isEmpty {
                                        HStack(spacing: 12) {
                                            LegendDot(color: Theme.ai, text: "AI")
                                            LegendDot(color: Theme.accent, text: "You")
                                        }
                                        .padding(.leading, 10)
                                    }
                                    if !annotations.excluded.isEmpty { LegendDot(color: Color.white.opacity(0.22), text: "Left out of training").padding(.leading, 10) }
                                    Spacer()
                                    PlayheadReader(playhead: playhead) { t in
                                        Text("\(t.durationText) / \(recording.meta.duration.durationText)").font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted)
                                    }
                                }
                                PlayheadReader(playhead: playhead) { t in
                                    ActivityTimeline(rows: activity, duration: recording.meta.duration, current: t, annotations: annotations, seek: seek)
                                }
                                .frame(height: CGFloat(max(activity.count, 1)) * 14 + 24)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        useCard
                        infoRows
                        if !annotations.excluded.isEmpty { leftOut }
                    }
                    .frame(width: 300)
                }
            }
            .padding(.horizontal, 36).padding(.vertical, 28)
        }
        .scrollIndicators(.never)
        .task {
            let url = recording.url, meta = recording.meta
            let r = await Task.detached { (RecordingIO.readAnnotations(url), ActivityRow.load(url: url, meta: meta)) }.value
            annotations = r.0
            withAnimation(Theme.spring) { activity = r.1 }
        }
        .onAppear {
            let head = playhead
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { t in
                MainActor.assumeIsolated { head.time = t.seconds }
            }
        }
        .onDisappear {
            player.pause()
            if let o = timeObserver { player.removeTimeObserver(o); timeObserver = nil }
        }
    }

    private func seek(_ t: Double) {
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Play from here

    /// Opens Play at the moment the video shows. With several trained worlds, asks which one.
    @ViewBuilder private var playButton: some View {
        let worlds = app.playableWorlds(for: recording)
        if worlds.count == 1, let w = worlds.first {
            Button { app.playFromHere(recording, at: playhead.time, in: w) } label: { Label("Play from here", systemImage: "play.fill") }
                .buttonStyle(.atSmallPrimary).help("Start \(w.name) at the moment the video shows")
        } else if worlds.count > 1 {
            Menu {
                ForEach(worlds) { w in Button(w.name) { app.playFromHere(recording, at: playhead.time, in: w) } }
            } label: { Label("Play from here", systemImage: "play.fill") }
                .menuStyle(.button).buttonStyle(.atSmallPrimary).menuIndicator(.hidden).fixedSize().help("Start a world at the moment the video shows")
        }
    }

    private var useCard: some View {
        let key = app.library.folderKey(recording.folder)
        let using = key.map { app.worlds.using(folder: $0) } ?? []
        let here = using.filter { !$0.definition.leftOut.contains(recording.meta.id) }
        let without = using.filter { $0.definition.leftOut.contains(recording.meta.id) }
        return Panel {
            VStack(alignment: .leading, spacing: 10) {
                Text("Worlds").font(Theme.font(14, .semibold))
                if here.isEmpty {
                    Text(without.isEmpty ? "No world learns from this folder yet." : "Left out of \(without.map(\.name).joined(separator: ", ")).")
                        .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    WorldChips(app: app, worlds: here)
                    if !without.isEmpty { Text("Left out of \(without.map(\.name).joined(separator: ", ")).").font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true) }
                    if app.playableWorlds(for: recording).isEmpty {
                        Text("Once one is trained, you can play from any moment of this video.").font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button { app.createWorld(from: recording.folder) } label: { Label("Create world from this folder…", systemImage: "globe") }.buttonStyle(.atSmall)
            }
        }
    }

    private var infoRows: some View {
        let m = recording.meta
        return Rows {
            Row(title: "Target") { value(m.target.displayName) }
            Row(title: "Video") { value("\(m.captureWidth) × \(m.captureHeight) · \(m.captureFPS) fps") }
            Row(title: "Frames") { value("\(m.frameCount.formatted()) · \(m.droppedFrames) dropped") }
            Row(title: "Input") { value("\(m.eventCount.formatted()) events") }
            Row(title: "Recorded") { value(m.createdAt.formatted(date: .abbreviated, time: .shortened)) }
        }
    }

    private var leftOut: some View {
        Panel {
            VStack(alignment: .leading, spacing: 8) {
                Text("Left out of training").font(Theme.font(14, .semibold))
                ForEach(annotations.excluded.sorted { $0.start < $1.start }.prefix(8)) { r in
                    Button { seek(r.start) } label: {
                        Text("\(r.start.durationText) – \(min(r.end, recording.meta.duration).durationText)").font(Theme.font(13)).monospacedDigit().foregroundStyle(Theme.text2)
                    }
                    .buttonStyle(.plain).help("Show this part")
                }
                if annotations.excluded.count > 8 { Text("and \(annotations.excluded.count - 8) more").font(Theme.font(12)).foregroundStyle(Theme.muted) }
                Text("Marked in AgentTrainer. Worlds skip these parts too.").font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func value(_ s: String) -> some View { Text(s).font(Theme.font(13)).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle) }
}

/// Where a recording's playback is, updated 20 times a second while it plays.
@MainActor @Observable
final class Playhead {
    var time = 0.0
}

/// A recording's player and playhead, kept across redraws in `@State`.
@MainActor
final class DetailSession {
    private let video: URL
    let playhead = Playhead()
    /// Made on first use, so the throwaway copies SwiftUI makes while redrawing never open the video.
    private(set) lazy var player = AVPlayer(url: video)
    init(video: URL) { self.video = video }
}

/// Builds `content` from the playhead, so only this part redraws as the video plays.
struct PlayheadReader<Content: View>: View {
    let playhead: Playhead
    @ViewBuilder let content: (Double) -> Content
    var body: some View { content(playhead.time) }
}

/// Per-key / per-button activity over time, sampled at 10 Hz.
struct ActivityRow: Identifiable, Sendable {
    let id: String
    let label: String
    let active: [Bool]

    static func load(url: URL, meta: RecordingMeta) -> [ActivityRow] {
        guard let frames = try? RecordingIO.readFrames(url), let events = try? RecordingIO.readTrainingEvents(url, meta: meta) else { return [] }
        let steps = TimelineBuilder.build(frames: frames, events: events, meta: meta, annotations: RecordingAnnotations(), rateHz: 10)
        var counts: [String: Int] = [:]
        for s in steps { for k in s.action.keys { counts[k, default: 0] += 1 }; for p in s.action.pointer { counts["p:" + p.rawValue, default: 0] += 1 } }
        var rows = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.prefix(10).map { key, _ -> ActivityRow in
            let pointer = key.hasPrefix("p:") ? PointerEvent(rawValue: String(key.dropFirst(2))) : nil
            let label = pointer.map { shortLabel($0) } ?? KeyCatalog.info(key)?.label.uppercased() ?? key
            return ActivityRow(id: key, label: label, active: steps.map { s in pointer.map { s.action.pointer.contains($0) } ?? s.action.keys.contains(key) })
        }
        let moving = steps.map { abs($0.action.dx) + abs($0.action.dy) > 1 }
        if moving.contains(true) { rows.append(ActivityRow(id: "mouse", label: "Mouse", active: moving)) }
        return rows
    }

    private static func shortLabel(_ p: PointerEvent) -> String {
        switch p {
        case .left: "Click"
        case .right: "Right click"
        case .middle: "Middle click"
        case .scrollUp, .scrollUpFast: "Scroll ↑"
        case .scrollDown, .scrollDownFast: "Scroll ↓"
        default: p.label
        }
    }
}

/// "Correction" label for recordings made with AgentTrainer's correction shortcut.
struct CorrectionTag: View {
    var model: String?
    var compact = false
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "arrow.uturn.backward.circle.fill").font(.system(size: compact ? 9.5 : 11, weight: .semibold))
            Text("Correction").font(Theme.font(compact ? 10.5 : 11.5, .semibold))
        }
        .foregroundStyle(Theme.correction)
        .padding(.horizontal, compact ? 6 : 8).padding(.vertical, compact ? 1.5 : 3)
        .background(Theme.correction.opacity(0.14), in: Capsule())
        .help(model.map { "You corrected \($0) here. The part before is the AI's." } ?? "You corrected the AI here. The part before is the AI's.")
    }
}

struct LegendDot: View {
    let color: Color
    let text: String
    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 6)
            Text(text).font(Theme.font(11.5, .medium)).foregroundStyle(Theme.muted)
        }
    }
}

struct ActivityTimeline: View {
    let rows: [ActivityRow]
    let duration: Double
    let current: Double
    let annotations: RecordingAnnotations
    let seek: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let labelW: CGFloat = 76, w = geo.size.width - labelW
            Canvas { ctx, size in
                // Parts left out of training.
                for r in annotations.excluded {
                    let x0 = labelW + w * min(1, r.start / max(duration, 0.01)), x1 = labelW + w * min(1, r.end / max(duration, 0.01))
                    ctx.fill(Path(CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: size.height)), with: .color(Color.white.opacity(0.12)))
                }
                // The AI's part (a correction's history, or the AI playing).
                for r in annotations.modelControlled {
                    let x0 = labelW + w * min(1, r.start / max(duration, 0.01)), x1 = labelW + w * min(1, r.end / max(duration, 0.01))
                    ctx.fill(Path(CGRect(x: x0, y: 0, width: max(2, x1 - x0), height: size.height)), with: .color(Theme.ai.opacity(0.07)))
                }
                let ai = annotations.modelControlled
                for (i, row) in rows.enumerated() {
                    let y = 8 + CGFloat(i) * 14
                    ctx.draw(Text(row.label).font(Theme.font(10, .medium)).foregroundStyle(Theme.muted), at: CGPoint(x: 2, y: y + 5), anchor: .leading)
                    let n = max(row.active.count, 1)
                    // whether step j is the AI's: runs are split where that changes
                    let isAI = { (j: Int) in !ai.isEmpty && ai.contains { r in let t = duration * (Double(j) + 0.5) / Double(n); return t >= r.start && t < r.end } }
                    var run: Int?, runAI = false
                    for j in 0 ... row.active.count {
                        let on = j < row.active.count && row.active[j]
                        let jAI = on && isAI(j)
                        if let st = run, !on || jAI != runAI {
                            let base = runAI ? Theme.ai : row.id == "mouse" ? Theme.accentLine : Theme.accent
                            ctx.fill(Path(roundedRect: CGRect(x: labelW + w * CGFloat(st) / CGFloat(n), y: y, width: max(1.5, w * CGFloat(j - st) / CGFloat(n)), height: 10), cornerRadius: 2),
                                     with: .color(row.id == "mouse" ? base.opacity(0.55) : base))
                            run = nil
                        }
                        if on, run == nil { run = j; runAI = jAI }
                    }
                }
                if rows.isEmpty { ctx.draw(Text("No keys or mouse in this one").font(Theme.font(12)).foregroundStyle(Theme.faint), at: CGPoint(x: size.width / 2, y: size.height / 2)) }
                let x = labelW + w * min(1, current / max(duration, 0.01))
                ctx.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(Theme.text))
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { v in
                seek(max(0, min(duration, Double((v.location.x - labelW) / w) * duration)))
            })
        }
    }
}

/// AppKit's player view. SwiftUI's `VideoPlayer` (AVKit's SwiftUI overlay) crashes on this macOS
/// version while building its type metadata, so the Library uses `AVPlayerView` directly.
struct PlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.player = player
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.videoGravity = .resizeAspect
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {
        if v.player !== player { v.player = player }
    }

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}
