import SwiftUI
import UniformTypeIdentifiers
import WTCore

struct WorldsView: View {
    @Bindable var app: AppModel
    /// The world being dragged to a new place in the list.
    @State private var dragging: UUID?
    @State private var confirmTrash: WorldEntry?

    var body: some View {
        HStack(spacing: 0) {
            list.frame(width: 300).riseIn()
            Rectangle().fill(Theme.hairline).frame(width: 1)
            ZStack {
                if let e = app.selectedWorld {
                    WorldEditor(app: app, entry: e).id(e.id).transition(.identity)
                } else {
                    EmptyState(symbol: "globe", title: "No worlds yet",
                               detail: "A world is a game engine learned from your recordings: it watches how the game looks and answers your keys, and then you play inside it.") {
                        Button("New World…") { app.newWorld = NewWorldRequest() }.buttonStyle(.atPrimary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // Plays once when the tab opens; picking another world swaps the editor without a fade.
            .riseIn(0.06)
        }
        .onAppear { if app.selectedWorld == nil { app.selectedWorldID = app.worlds.worlds.first?.id } }
        .onChange(of: app.worlds.worlds.map(\.id)) { _, ids in if app.selectedWorld == nil { app.selectedWorldID = ids.first } }
        .trashWorldDialog(app: app, request: $confirmTrash)
    }

    private var list: some View {
        VStack(spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(app.worlds.worlds) { w in
                        let on = app.selectedWorldID == w.id
                        Button { withAnimation(Theme.snappy) { app.selectedWorldID = w.id } } label: {
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(w.name).font(Theme.font(14, .semibold)).lineLimit(1)
                                    HStack(spacing: 6) {
                                        if app.training.isTraining(w.id) { LiveDot(color: app.training.phase == .paused ? Theme.warning : Theme.live, size: 5) }
                                        Text(subtitle(w)).font(Theme.font(12)).foregroundStyle(Theme.muted).lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 4)
                                if w.definition.engine == .scratch { Text("Scratch").font(Theme.font(12)).foregroundStyle(Theme.faint) }
                            }
                            .padding(.horizontal, 14).padding(.vertical, 11)
                        }
                        .buttonStyle(RowButtonStyle(selected: on, radius: 12))
                        .contextMenu {
                            if w.isTrained { Button("Play") { app.play(w) } }
                            Button("Duplicate") { Task { if let c = await app.worlds.duplicate(w) { app.selectedWorldID = c.id } } }.disabled(app.training.isTraining(w.id))
                            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([w.url]) }
                            Divider()
                            Button("Move to Trash…", role: .destructive) { confirmTrash = w }.disabled(app.isBusy(w))
                        }
                        .onDrag {
                            dragging = w.id
                            return NSItemProvider(object: w.id.uuidString as NSString)
                        }
                        .onDrop(of: [.text], delegate: WorldRowDrop(target: w.id, dragging: $dragging, store: app.worlds))
                    }
                }
                .padding(10)
                // Dropping outside a row (or cancelling) ends the drag too.
                .onDrop(of: [.text], isTargeted: nil) { _ in dragging = nil; return true }
            }
            .scrollIndicators(.never)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            Button { app.newWorld = NewWorldRequest() } label: { Label("New World", systemImage: "plus").frame(maxWidth: .infinity) }
                .buttonStyle(.atPrimary)
                .padding(14)
        }
    }

    private func subtitle(_ w: WorldEntry) -> String {
        if app.training.isTraining(w.id) { return app.training.phase == .paused ? "Training paused" : "Training now" }
        if app.training.isTrainedElsewhere(w.id) { return "Training in another process" }
        if let b = w.best { return "\(w.trainedSteps.formatted()) steps · best \(b.step.formatted())" }
        if w.isTrained { return "\(w.trainedSteps.formatted()) steps trained" }
        if let s = w.definition.startFrom { return "From \(app.worlds.entry(s.worldID)?.name ?? "a missing world") · not trained" }
        return "Not trained"
    }
}

extension AppModel {
    /// Training or playing: the world's files are in use.
    func isBusy(_ w: WorldEntry) -> Bool { training.isTraining(w.id) || player.playing?.id == w.id || training.isTrainedElsewhere(w.id) }
}

extension View {
    func trashWorldDialog(app: AppModel, request: Binding<WorldEntry?>) -> some View {
        confirmationDialog("Move “\(request.wrappedValue?.name ?? "")” to the Trash?", isPresented: Binding(get: { request.wrappedValue != nil }, set: { if !$0 { request.wrappedValue = nil } }),
                           titleVisibility: .visible, presenting: request.wrappedValue) { w in
            Button("Move to Trash", role: .destructive) { app.worlds.trash(w); app.player.settle() }
            Button("Cancel", role: .cancel) {}
        } message: { w in
            Text(w.isTrained ? "Everything it learned (\(w.trainedSteps.formatted()) steps) goes with it. You can restore it from the Trash. Your recordings stay as they are."
                 : "You can restore it from the Trash. Your recordings stay as they are.")
        }
    }
}

/// Drag to reorder: the dragged world moves into a row's place as it passes over it.
struct WorldRowDrop: DropDelegate {
    let target: UUID
    @Binding var dragging: UUID?
    let store: WorldStore

    func dropEntered(info: DropInfo) {
        guard let d = dragging, d != target else { return }
        withAnimation(Theme.snappy) { store.move(d, to: target) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}

// MARK: New world

struct NewWorldSheet: View {
    let app: AppModel
    let request: NewWorldRequest
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var engine = WorldEngine.waypoint
    @State private var folders: [String]

    init(app: AppModel, request: NewWorldRequest) {
        self.app = app; self.request = request
        _name = State(initialValue: request.name)
        _folders = State(initialValue: request.folders)
    }

    var body: some View {
        let totals = DataTotals(folders: folders, leftOut: [], library: app.library)
        VStack(alignment: .leading, spacing: 18) {
            Text("New world").displayStyle(30)
            TextField("Name", text: $name).textFieldStyle(DarkFieldStyle())
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("How it is made")
                ForEach(WorldEngine.allCases) { e in RadioRow(title: e.title, detail: e.detail, on: engine == e) { engine = e } }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    SectionLabel("Folders to learn from")
                    Spacer()
                    Text(totals.recordings == 0 ? "You can choose them later" : totals.line).font(Theme.font(12)).foregroundStyle(Theme.muted).contentTransition(.numericText())
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        FolderPicker(app: app, folders: $folders, leftOut: []).padding(.vertical, 4)
                    }
                    .scrollIndicators(.automatic)
                    // Opened from a folder: show that it is chosen.
                    .onAppear { if let f = request.folders.first { proxy.scrollTo(f, anchor: .center) } }
                }
                .frame(height: 210)
                .background(Theme.ground.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
                if let a = DataAdvice.of(engine: engine, totals: totals), totals.recordings > 0 {
                    Text(a.text).font(Theme.font(12)).foregroundStyle(a.warns ? Theme.warning : Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.atSecondary).keyboardShortcut(.cancelAction)
                Button("Create") { create() }
                    .buttonStyle(.atPrimary)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(28)
        .frame(width: 580)
        .background(Theme.surface)
        .preferredColorScheme(.dark)
    }

    private func create() {
        var d = WorldDefinition(name: name.trimmingCharacters(in: .whitespaces), engine: engine)
        d.folders = folders.sorted()
        if let e = app.worlds.create(d) {
            app.selectedWorldID = e.id
            app.worldSection = folders.isEmpty ? .data : .general
            app.tab = .worlds
        }
        dismiss()
    }
}

// MARK: Editor

enum WorldSection: String, CaseIterable { case general = "General", data = "Data", picture = "Picture", model = "Model", training = "Training", checkpoints = "Checkpoints" }

struct WorldEditor: View {
    let app: AppModel
    let entry: WorldEntry
    @State private var def: WorldDefinition
    @State private var confirmReset = false
    @State private var duplicating = false
    @State private var bytes: Int64?

    init(app: AppModel, entry: WorldEntry) {
        self.app = app
        self.entry = entry
        _def = State(initialValue: entry.definition)
    }

    private var locked: Bool { entry.isTrained || app.training.isTraining(entry.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header.padding(.horizontal, 40).padding(.top, 28)
            Segmented(options: WorldSection.allCases.map { ($0, $0.rawValue) }, selection: Bindable(app).worldSection)
                .padding(.horizontal, 40).padding(.top, 22).padding(.bottom, 4)
            ScrollView {
                Group {
                    switch app.worldSection {
                    case .general: general
                    case .data: WorldDataSection(app: app, def: $def)
                    case .picture: PictureSection(app: app, def: $def, locked: locked)
                    case .model: ModelSection(def: $def, locked: locked)
                    case .training: WorldTrainingSection(app: app, def: $def)
                    case .checkpoints: CheckpointsSection(app: app, entry: entry)
                    }
                }
                .id(app.worldSection)
                .transition(.opacity.combined(with: .offset(y: 8)))
                .padding(.horizontal, 40).padding(.top, 18).padding(.bottom, 40)
            }
            .scrollIndicators(.never)
            .animation(Theme.spring, value: app.worldSection)
        }
        .onChange(of: def) { _, d in app.worlds.saveEdits(d) }
        // What training (or another tab) wrote meanwhile. Edits made here are on disk already, so this
        // never takes one back.
        .onChange(of: entry.definition) { _, d in if d != def { def = d } }
        .confirmationDialog("Reset \(entry.name)?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Reset World", role: .destructive) { reset() }
            Button("Cancel", role: .cancel) {}
        } message: {
            let moments = entry.package.moments().count
            Text("Everything it learned (\(entry.trainedSteps.formatted()) steps, \(entry.checkpoints.count) checkpoint\(entry.checkpoints.count == 1 ? "" : "s")\(moments > 0 ? ", \(moments) saved moment\(moments == 1 ? "" : "s")" : "")) goes to the Trash, and every setting can be changed again. Its settings and folders stay.")
        }
        .task(id: entry.checkpoints) { bytes = await DiskUsage.bytes(entry.url) }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The name has the whole width, so long ones keep most of themselves.
            Text(def.name.isEmpty ? "Untitled" : def.name).displayStyle(42).lineLimit(1)
            HStack(spacing: 16) {
                HStack(spacing: 14) {
                    Text(def.engine.title)
                    Text(entry.isTrained ? "\(entry.trainedSteps.formatted()) steps trained" : "Not trained yet")
                    if let b = entry.best { Pill(text: "Best · step \(b.step.formatted())") }
                }
                .font(Theme.font(13)).foregroundStyle(Theme.muted).lineLimit(1)
                Spacer(minLength: 0)
                buttons
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            if entry.isTrained {
                Button { confirmReset = true } label: { Label("Reset", systemImage: "arrow.counterclockwise") }
                    .buttonStyle(.atSmall).disabled(app.isBusy(entry))
                    .help(app.isBusy(entry) ? "Stop training or playing this world first." : "Forget what it learned, so every setting can be changed again.")
            }
            Button(duplicating ? "Duplicating…" : "Duplicate") {
                duplicating = true
                Task { if let c = await app.worlds.duplicate(entry) { app.selectedWorldID = c.id }; duplicating = false }
            }
            .buttonStyle(.atSmall).disabled(duplicating || app.training.isTraining(entry.id))
            .help(app.training.isTraining(entry.id) ? "Stop training first, so the copy is complete." : "A copy with everything this world learned")
            Button { app.selectedWorldID = entry.id; app.tab = .training } label: { Label("Train", systemImage: "chart.line.uptrend.xyaxis") }
                .buttonStyle(entry.isTrained ? .atSmall : .atSmallPrimary)
            if entry.isTrained {
                Button { app.play(entry) } label: { Label("Play", systemImage: "play.fill") }.buttonStyle(.atSmallPrimary)
            }
        }
        .fixedSize()
    }

    private func reset() {
        guard !app.isBusy(entry) else { return }
        app.worlds.reset(entry)
        if let e = app.worlds.entry(entry.id) { withAnimation(Theme.spring) { def = e.definition } }
        app.training.reload()
    }

    // MARK: General

    private var others: [WorldEntry] { app.worlds.worlds.filter { $0.id != def.id && $0.isTrained } }

    private var general: some View {
        VStack(alignment: .leading, spacing: 18) {
            if locked { LockBanner() }
            HStack(alignment: .top, spacing: 18) {
                Panel {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Starting point").font(Theme.font(14, .semibold))
                        ForEach(WorldEngine.allCases) { e in
                            RadioRow(title: e.title, detail: e.detail, on: def.engine == e && def.startFrom == nil) { def.engine = e; def.startFrom = nil }.disabled(locked)
                        }
                        startingWorld
                        if !locked { DownloadsInline(app: app, engine: def.engine).padding(.top, 2) }
                    }
                }
                Panel {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("About").font(Theme.font(14, .semibold))
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Name").font(Theme.font(12)).foregroundStyle(Theme.muted)
                            TextField("Name", text: $def.name).textFieldStyle(DarkFieldStyle())
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Notes").font(Theme.font(12)).foregroundStyle(Theme.muted)
                            TextField("What is this world for?", text: $def.notes, axis: .vertical).textFieldStyle(DarkFieldStyle()).lineLimit(3 ... 6)
                        }
                        let totals = DataTotals(folders: def.folders, leftOut: def.leftOut, library: app.library)
                        HStack(spacing: 28) {
                            BigStat(value: totals.seconds.durationText, caption: "of gameplay", size: 30)
                            BigStat(value: "\(entry.checkpoints.count)", caption: entry.checkpoints.count == 1 ? "checkpoint" : "checkpoints", size: 30)
                            if entry.isTrained, let bytes { BigStat(value: bytes.bytesText, caption: "on disk", size: 30) }
                        }
                        .padding(.top, 6)
                    }
                }
            }
        }
    }

    @ViewBuilder private var startingWorld: some View {
        let on = def.startFrom != nil
        RadioRow(title: "Another world",
                 detail: others.isEmpty ? "Start from a world you already trained. None has a checkpoint yet."
                     : "Start from what another world knows, then learn from this world's recordings. Good for a game like one you already have.", on: on) {
            if let o = others.first { start(from: o, checkpoint: nil) }
        }
        .disabled(locked || others.isEmpty)
        .opacity(others.isEmpty && !on ? 0.5 : 1)
        if let s = def.startFrom {
            let source = app.worlds.entry(s.worldID)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Menu {
                        ForEach(others) { o in Button(o.name) { start(from: o, checkpoint: nil) } }
                    } label: { Text(source?.name ?? "A world that is gone").lineLimit(1) }
                    if let source {
                        Menu {
                            Button("The one it plays with") { def.startFrom?.checkpoint = nil }
                            Divider()
                            ForEach(source.checkpoints) { c in Button(c.label) { def.startFrom?.checkpoint = c.name } }
                        } label: { Text(s.checkpoint.flatMap { n in source.checkpoints.first { $0.name == n }?.label } ?? "The one it plays with") }
                            .fixedSize()
                    }
                }
                .disabled(locked)
                Text(source == nil ? "Choose another starting point before training." : "It is made the same way as \(source?.name ?? "") (\(def.engine.title.lowercased()), same size), so everything that world knows carries over.")
                    .font(Theme.font(12)).foregroundStyle(source == nil ? Theme.warning : Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 40)
        }
    }

    /// The new world has to have the other one's shape for its weights to fit.
    private func start(from o: WorldEntry, checkpoint: String?) {
        def.startFrom = StartingWorld(worldID: o.id, checkpoint: checkpoint)
        def.engine = o.definition.engine
        def.scratch = o.definition.scratch
        def.training.rank = o.definition.training.rank
    }
}

/// Shown once training started: what can't change any more, and the way out.
struct LockBanner: View {
    var body: some View {
        NoteBanner(text: "The starting point, picture and model are fixed once training starts. Reset the world to change them (a duplicate keeps what it learned, so they stay fixed there too).", symbol: "lock.fill")
    }
}
