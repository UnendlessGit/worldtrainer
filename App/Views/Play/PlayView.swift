import SwiftUI
import WTCore
import WTRuntime

struct PlayView: View {
    @Bindable var app: AppModel
    private var p: PlayController { app.player }

    var body: some View {
        Group {
            if p.isActive, p.comparing { ComparingView(app: app).transition(.opacity) }
            else if p.isActive, !p.inWindow { PlayingView(app: app).transition(.opacity) }
            else { setup }
        }
        .onAppear { p.settle() }
        .onChange(of: app.library.loaded) { _, _ in p.settle() }
        .onChange(of: app.worlds.worlds.map(\.id)) { _, _ in if !p.isActive { p.settle() } }
    }

    @ViewBuilder private var setup: some View {
        if app.worlds.worlds.isEmpty {
            EmptyState(symbol: "play.circle", title: "Nothing to play yet", detail: "Make a world from your recordings and train it. Then you can walk, drive or fight inside it here.") {
                Button("New World…") { app.tab = .worlds; app.newWorld = NewWorldRequest() }.buttonStyle(.atPrimary)
            }
        } else {
            VStack(alignment: .leading, spacing: 24) {
                hero.riseIn()
                if let e = p.errorMessage { InlineError(message: e) }
                TrainingNote(app: app)
                if !p.isActive, let w = p.world, w.stillLearning(w.playCheckpoint) {
                    HStack(spacing: 14) {
                        Image(systemName: "graduationcap").font(.system(size: 14)).foregroundStyle(Theme.warning)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Still learning").font(Theme.font(14, .semibold))
                            Text("Until it has practised long play, this world plays like the untrained model and doesn't know your game yet.")
                                .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("Go to Training") { app.selectedWorldID = w.id; app.tab = .training }.buttonStyle(.atSmall)
                    }
                    .padding(.horizontal, 18).padding(.vertical, 14)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.warning.opacity(0.35)))
                }
                if let w = p.world, w.isTrained, !app.downloads.isReady(w.definition.engine) { Panel { DownloadsInline(app: app, engine: w.definition.engine, bare: true) } }
                HStack(alignment: .top, spacing: 24) {
                    // Both columns scroll on their own if there is more than fits.
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            if p.isActive { WindowPanel(app: app) } else {
                                RecordPlayCard(app: app)
                                CompareCard(app: app)
                                StartGrid(app: app)
                            }
                        }
                        .padding(.bottom, 32)
                    }
                    .scrollIndicators(.never)
                    .scrollBounceBehavior(.basedOnSize)
                    .riseIn(0.05)
                    ScrollView { settings.padding(.bottom, 32) }
                        .scrollIndicators(.never)
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(width: 380)
                        .riseIn(0.1)
                }
            }
            .padding([.horizontal, .top], 32)
            .animation(Theme.spring, value: p.errorMessage)
        }
    }

    // MARK: Hero

    private var hero: some View {
        let w = p.isActive ? p.playing : p.world, opening = if case .loading = p.phase { true } else { false }
        return HStack(spacing: 26) {
            GoButton(running: p.isActive && !opening, starting: opening) { p.toggle() }
                .disabled(!p.isActive && p.blocked != nil)
                .help(p.isActive ? "Stop (\(app.settings.stored.startStopHotkey.display))" : p.blocked ?? "Start playing (\(app.settings.stored.startStopHotkey.display))")
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    NameMenu(name: w?.name ?? "Choose a world", size: 34) {
                        ForEach(app.worlds.worlds) { e in
                            Button(e.isTrained ? e.name : "\(e.name) (not trained)") { p.selectedWorldID = e.id }.disabled(!e.isTrained)
                        }
                    }
                    .allowsHitTesting(!p.isActive)
                    if let w, let c = w.playCheckpoint { Pill(text: c.label, color: w.stillLearning(c) ? Theme.warning : c.isBest ? Theme.live : Theme.text2).fixedSize() }
                }
                HStack(spacing: 10) {
                    if p.isActive { LiveDot(color: p.isPlaying ? Theme.live : Theme.warning) }
                    Text(status).font(Theme.font(13)).foregroundStyle(Theme.muted).lineLimit(1)
                    if let w, !w.isTrained { Button("Train it") { app.selectedWorldID = w.id; app.tab = .training }.buttonStyle(.atSmall) }
                }
                let st = app.settings.stored
                Text("Start/stop \(st.startStopHotkey.display) · Pause \(st.pauseHotkey.display) · Back 5 s \(st.rewindHotkey.display) · Save moment \(st.saveMomentHotkey.display)")
                    .font(Theme.font(12)).foregroundStyle(Theme.faint).lineLimit(1)
            }
            Spacer(minLength: 0)
            // The last session's numbers, once there was one.
            let s = p.stats, any = s.playedSeconds > 0
            HStack(spacing: 30) {
                BigStat(value: any ? String(format: "%.1f", s.fps) : "–", caption: "pictures / s", size: 34)
                BigStat(value: any ? String(format: "%.0f", s.chunkMilliseconds) : "–", unit: "ms", caption: "to draw", size: 34)
                BigStat(value: any ? String(format: "%.0f", s.delayMilliseconds) : "–", unit: "ms", caption: "key delay", size: 34)
                BigStat(value: any ? s.playedSeconds.durationText : "–", caption: "played", size: 34)
            }
            .fixedSize()
        }
        .padding(.horizontal, 26).padding(.vertical, 22)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(p.isActive ? Theme.live.opacity(0.35) : Theme.hairline))
        .animation(Theme.spring, value: p.phase)
    }

    private var status: String {
        switch p.phase {
        case .loading(let m): return m + "…"
        case .playing: return "Playing in its own window"
        case .paused: return "Paused"
        default: break
        }
        if let b = p.blocked { return b }
        switch p.start {
        case .recording(let u, let t): return "Ready · starts at \(t.durationText) of \(app.library.byURL[u]?.meta.name ?? u.deletingPathExtension().lastPathComponent)"
        case .saved(let u): return "Ready · starts at your saved moment \(p.saved.first { p.world?.package.momentFolder($0).sameFile(as: u) == true }?.name ?? "")"
        case nil: return "Ready"
        }
    }

    // MARK: Settings

    private var settings: some View {
        @Bindable var p = app.player
        @Bindable var settings = app.settings
        let facts = p.world?.definition.facts
        return VStack(alignment: .leading, spacing: 16) {
            Rows(title: "Picture", footer: "These can be changed while you play, too.") {
                VStack(alignment: .leading, spacing: 6) {
                    Row(title: "Quality") {
                        Segmented(options: PlayQuality.allCases.map { ($0, $0.title) }, selection: $p.options.quality, compact: true).fixedSize()
                    }
                    Text(qualityNote).font(Theme.font(12)).foregroundStyle(Theme.muted)
                }
                Toggle(isOn: $p.options.smoothMotion) { Row(title: "Smooth motion", detail: "Adds an in-between picture for every one the world draws. Looks twice as fluid and costs a little delay.") }
                Toggle(isOn: $p.options.upscales) { Row(title: "Sharper picture", detail: "Enlarges the picture with MetalFX instead of simply stretching it.") }
            }
            .toggleStyle(.oled)
            Rows(title: "Mouse", footer: facts?.usesMouse == false ? "The recordings of this world hardly use the mouse, so it won't react to it." : "Click the picture to play with the mouse. Esc lets it go, Esc again pauses.") {
                LabeledSlider(title: "Sensitivity", value: $p.options.mouseSensitivity, range: 0.25 ... 3, step: 0.05, format: { String(format: "%.2f×", $0) })
            }
            Rows(title: "Window", footer: settings.stored.playsInWindow
                 ? "AgentTrainer can play here: choose this window in its Run tab. It looks like a game's window: the picture, a title bar and nothing else."
                 : "The world fills this window, with its controls on top.") {
                Toggle("Play in its own window", isOn: $settings.stored.playsInWindow).toggleStyle(.oled).disabled(p.isActive)
            }
            keys(facts)
        }
    }

    private var qualityNote: String {
        switch p.options.quality {
        case .full: "The cleanest picture, a touch slower than real time on an M3 Max."
        case .balanced: "Real time on an M3 Max, and nearly as clean."
        case .fast: "The quickest answers to your keys, with a rougher picture."
        }
    }

    private func keys(_ facts: WorldFacts?) -> some View {
        @Bindable var settings = app.settings
        let c = WorldControls(facts)
        return Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text("Keys this world knows").font(Theme.font(14, .semibold))
                    Spacer()
                    if !c.keys.isEmpty { Text("\(c.keys.count)").font(Theme.font(12)).foregroundStyle(Theme.muted) }
                }
                if facts == nil {
                    Text("It finds out which keys your game uses when training starts.").font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack(alignment: .bottom, spacing: 14) {
                        let room: CGFloat = c.mouse || !c.buttons.isEmpty ? 280 : 340
                        if !c.keys.isEmpty {
                            KeyboardHUD(seen: c.keys, pressed: [], unit: c.unit(fitting: room, upTo: 30), fill: Theme.text, ink: .black, anchor: .bottomLeading, emptyText: "")
                        }
                        if c.mouse || !c.buttons.isEmpty { MouseHUD(velocity: .zero, buttons: c.buttons, scroll: .zero, fill: Theme.text2, scale: 0.9) }
                    }
                    Text(used(facts)).font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
                Toggle(isOn: $settings.stored.showsKeys) { Row(title: "Show them while you play") }.toggleStyle(.oled)
            }
        }
    }

    /// "Mostly W (62% of the time), D and Left click. Other keys do nothing here."
    private func used(_ f: WorldFacts?) -> String {
        let top = (f?.controls ?? []).sorted { $0.share > $1.share }.prefix(3).map { "\(ControlMap.label($0.index)) (\(max(1, Int(($0.share * 100).rounded())))%)" }
        return top.isEmpty ? "The recordings use no keys." : "Used most: \(top.joined(separator: ", ")) of the time. Keys your recordings never use do nothing here."
    }
}

/// The large start/stop control.
struct GoButton: View {
    let running: Bool
    let starting: Bool
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(running ? Theme.danger : Theme.text).frame(width: 72, height: 72)
                Circle().strokeBorder((running ? Theme.danger : Color.white).opacity(0.15), lineWidth: 6).frame(width: 86, height: 86)
                if starting {
                    ProgressView().controlSize(.small).tint(.black)
                } else if running {
                    RoundedRectangle(cornerRadius: 5, style: .continuous).fill(.white).frame(width: 22, height: 22)
                } else {
                    Image(systemName: "play.fill").font(.system(size: 26)).foregroundStyle(.black).offset(x: 2)
                }
            }
            .scaleEffect(hover && enabled ? 1.05 : 1)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
        .animation(Theme.spring, value: running)
        .animation(Theme.snappy, value: hover)
        .accessibilityLabel(running ? "Stop" : "Start")
    }
}

/// Training and playing share the graphics chip: says so, with the way out.
struct TrainingNote: View {
    let app: AppModel
    /// Over the picture while playing (shorter, and only when it slows play down).
    var overlay = false

    var body: some View {
        let t = app.training, name = app.worlds.entry(t.jobWorldID)?.name ?? "A world"
        let auto = app.settings.stored.pausesTrainingWhilePlaying
        if t.isActive, t.phase != .paused, !(overlay && t.pausing) {
            if overlay {
                HStack(spacing: 10) {
                    Image(systemName: "hourglass").foregroundStyle(Theme.warning)
                    Text("Training runs at the same time, so play is slow").foregroundStyle(Theme.text)
                    if t.canPause { Button("Pause training") { t.pause() }.buttonStyle(.atSmallPrimary) }
                }
                .font(Theme.font(13)).padding(.leading, 14).padding(.trailing, t.canPause ? 6 : 14).padding(.vertical, 6)
                .background(Color.black.opacity(0.78), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairlineStrong))
            } else {
                HStack(spacing: 14) {
                    Image(systemName: "hourglass").font(.system(size: 14)).foregroundStyle(Theme.warning)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(name) is training").font(Theme.font(14, .semibold)).lineLimit(1)
                        Text(auto ? "Both need the graphics chip, so training pauses when you start playing and goes on by itself afterwards."
                             : "Both share the graphics chip: play would drop to about 4 pictures a second. Pause training for smooth play.")
                            .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    Button(t.pausing ? "Pausing…" : "Pause training now") { t.pause() }.buttonStyle(.atSmall).disabled(!t.canPause || t.pausing)
                        .help(t.canPause ? "" : "The recordings are still being prepared, which can't be paused")
                }
                .padding(.horizontal, 18).padding(.vertical, 14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.warning.opacity(0.35)))
            }
        } else if t.isActive, t.phase == .paused, !overlay {
            HStack(spacing: 14) {
                Image(systemName: "pause.circle").font(.system(size: 15)).foregroundStyle(Theme.warning)
                Text("Training \(name) is paused.").font(Theme.font(13)).foregroundStyle(Theme.text2).lineLimit(1)
                Spacer(minLength: 8)
                Button("Resume training") { t.resume() }.buttonStyle(.atSmall)
            }
            .padding(.horizontal, 18).padding(.vertical, 12)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
        }
    }
}

// MARK: Where to start

struct StartGrid: View {
    let app: AppModel
    @State private var renaming: SavedMoment?
    @State private var name = ""
    private var p: PlayController { app.player }
    private let columns = [GridItem(.adaptive(minimum: 172, maximum: 280), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if !p.saved.isEmpty, let w = p.world {
                VStack(alignment: .leading, spacing: 12) {
                    SectionLabel("Saved moments")
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(p.saved) { m in
                            let s = StartMoment.saved(w.package.momentFolder(m))
                            tile(on: p.start == s, title: m.name, detail: "\(m.playedSeconds.durationText) into play · \(m.date.formatted(.relative(presentation: .named)))") {
                                AsyncThumb(url: w.package.momentImage(m), maxPixel: 560, radius: 8)
                            } action: { p.start = s }
                            .contextMenu {
                                Button("Rename…") { name = m.name; renaming = m }
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([w.package.momentFolder(m)]) }
                                Divider()
                                Button("Move to Trash", role: .destructive) { p.delete(m) }
                            }
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    SectionLabel("Where to start")
                    Spacer()
                    Button { app.tab = .library } label: { Label("Pick from the Library", systemImage: "film.stack") }.buttonStyle(.atQuiet)
                        .help("Open a recording, stop it where you like, then press Play from here")
                    Button { withAnimation(Theme.spring) { p.shuffle() } } label: { Label("Shuffle", systemImage: "shuffle") }.buttonStyle(.atSmall).disabled(p.suggestions.isEmpty)
                }
                if p.suggestions.isEmpty {
                    Panel {
                        Text(p.world?.definition.folders.isEmpty != false ? "This world has no folders yet, so there are no recordings to start from. Choose some in Worlds › Data."
                             : app.library.loaded ? "The folders of this world have no recordings to start from." : "Looking through the recordings…")
                            .font(Theme.font(13)).foregroundStyle(Theme.muted)
                    }
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(p.suggestions, id: \.self) { s in
                            if case .recording(let u, let t) = s {
                                tile(on: p.start == s, title: app.library.byURL[u].map { app.library.relativeName($0.folder) } ?? "Recording", detail: "\(t.durationText) of \(app.library.byURL[u]?.meta.name ?? u.deletingPathExtension().lastPathComponent)") {
                                    MomentThumb(recording: u, seconds: t).overlay(alignment: .topLeading) {
                                        if p.heldOut.contains(u) {
                                            Text("Held out").font(Theme.font(10.5, .semibold)).foregroundStyle(Theme.live)
                                                .padding(.horizontal, 7).padding(.vertical, 3).background(Color.black.opacity(0.7), in: Capsule()).padding(6)
                                                .help("The world never learned from this recording, so it is the fair test for Compare.")
                                        }
                                    }
                                } action: { p.start = s }
                                .contextMenu { Button("Show in Library") { app.show(recording: u) } }
                            }
                        }
                    }
                    Text("Real moments from this world's recordings. The world takes over from the picture you choose. It never learned from the ones marked “Held out”.").font(Theme.font(12)).foregroundStyle(Theme.faint)
                }
            }
        }
        .alert("Rename moment", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $name)
            Button("Rename") { if let m = renaming { p.rename(m, to: name) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func tile<V: View>(on: Bool, title: String, detail: String, @ViewBuilder picture: () -> V, action: @escaping () -> Void) -> some View {
        Button { withAnimation(Theme.snappy) { action() } } label: {
            VStack(alignment: .leading, spacing: 8) {
                picture().aspectRatio(16 / 10, contentMode: .fit)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.font(13, .semibold)).lineLimit(1)
                    Text(detail).font(Theme.font(11.5)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                .padding(.horizontal, 2)
            }
            .padding(10)
            .background(on ? Theme.raised : Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(on ? Theme.text : Theme.hairline, lineWidth: on ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A frame of a recording at a moment.
struct MomentThumb: View {
    let recording: URL
    let seconds: Double
    @State private var image: CGImage?
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.raised)
            if let image = MomentPictures.cached(recording, seconds) ?? image {
                Color.clear.overlay { Image(decorative: image, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fill) }
            } else { Image(systemName: "film").font(.system(size: 13)).foregroundStyle(Theme.faint) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.06)))
        .task(id: "\(recording.path)|\(seconds)") {
            let img = await MomentPictures.load(recording, seconds)
            withAnimation(.easeOut(duration: 0.2)) { image = img }
        }
    }
}

/// Frames for the start tiles: a few decoded at a time, and kept.
enum MomentPictures {
    private static let cache: NSCache<NSString, CGImage> = { let c = NSCache<NSString, CGImage>(); c.countLimit = 200; return c }()
    private static let gate = Gate(3)
    private static func key(_ u: URL, _ t: Double) -> NSString { "\(t)|\(u.path)" as NSString }
    static func cached(_ u: URL, _ t: Double) -> CGImage? { cache.object(forKey: key(u, t)) }
    static func load(_ u: URL, _ t: Double) async -> CGImage? {
        if let c = cached(u, t) { return c }
        await gate.enter()
        let img = Task.isCancelled ? nil : await StartPictures.image(recording: u, seconds: t, maxWidth: 560)
        await gate.leave()
        if let img { cache.setObject(img, forKey: key(u, t)) }
        return img
    }

    private actor Gate {
        private var free: Int
        private var waiting: [CheckedContinuation<Void, Never>] = []
        init(_ n: Int) { free = n }
        func enter() async { if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } } }
        func leave() { if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() } }
    }
}

// MARK: Record your play

/// Saves play as a video, or as a recording AgentTrainer can open.
struct RecordPlayCard: View {
    let app: AppModel

    var body: some View {
        @Bindable var settings = app.settings
        let p = app.player, kind = settings.stored.recordKind
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                ZStack {
                    Circle().fill(Theme.danger.opacity(0.12)).frame(width: 40, height: 40)
                    Circle().fill(Theme.danger).frame(width: 12, height: 12).opacity(0.85)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Record your play").font(Theme.font(16, .semibold))
                    Text(kind == .video ? "Saves what you see as a video file, to watch or share."
                         : "Saves the picture with your keys and mouse, like a recording made in AgentTrainer, so agents can train on it.")
                        .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button { p.play(recording: true) } label: { Label("Start and record", systemImage: "record.circle") }
                    .buttonStyle(.atSmall).disabled(p.blocked != nil).fixedSize()
                    .help(p.blocked ?? "Starts the world and records from the first moment. While playing, \(settings.stored.recordHotkey.display) starts and stops recording.")
            }
            HStack(spacing: 12) {
                Segmented(options: [(PlayRecordingKind.video, "Video"), (.recording, "AgentTrainer recording")], selection: $settings.stored.recordKind, compact: true).fixedSize()
                Text(app.settings.folder(for: kind).tildePath).font(Theme.font(12)).foregroundStyle(Theme.faint).lineLimit(1).truncationMode(.head)
                    .help(app.settings.folder(for: kind).path)
                Spacer(minLength: 0)
                Button("Choose…") { choose(kind) }.buttonStyle(.atQuiet)
            }
            if p.savingRecording {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text("Saving the recording…").font(Theme.font(12)).foregroundStyle(Theme.text2) }
            } else if let last = p.lastRecording {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.live).font(.system(size: 12))
                    Text("Saved \(last.deletingPathExtension().lastPathComponent)").font(Theme.font(12)).foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if app.library.byURL[last] != nil { Button("Show in Library") { app.show(recording: last) }.buttonStyle(.atQuiet) }
                    if last.pathExtension != RecordingPackage.fileExtension { Button("Watch") { NSWorkspace.shared.open(last) }.buttonStyle(.atQuiet) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([last]) }.buttonStyle(.atQuiet)
                }
            }
        }
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
        .animation(Theme.spring, value: p.lastRecording)
    }

    private func choose(_ kind: PlayRecordingKind) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        let now = app.settings.folder(for: kind)
        panel.directoryURL = FileManager.default.fileExists(atPath: now.path) ? now : now.deletingLastPathComponent()
        if panel.runModal() == .OK, let u = panel.url {
            if kind == .video { app.settings.stored.videoFolder = u.path } else { app.settings.stored.recordingFolder = u.path }
        }
    }
}
