import SwiftUI
import WTCore

/// AgentTrainer's Library, live and read only.
struct LibraryView: View {
    @Bindable var app: AppModel
    // Selection, open folders and search live on the app model, so they survive switching tabs.
    private var selection: Set<URL> { get { app.libraryUI.selection } nonmutating set { app.libraryUI.selection = newValue } }
    private var anchor: URL? { get { app.libraryUI.anchor } nonmutating set { app.libraryUI.anchor = newValue } }
    private var expanded: Set<URL> { get { app.libraryUI.expanded } nonmutating set { app.libraryUI.expanded = newValue } }
    private var search: String { get { app.libraryUI.search } nonmutating set { app.libraryUI.search = newValue } }
    /// The search text once typing pauses (what the sidebar is filtered by).
    @State private var query = ""

    private var lib: LibraryStore { app.library }

    var body: some View {
        HStack(spacing: 0) {
            sidebar.frame(width: 360).riseIn()
            Rectangle().fill(Theme.hairline).frame(width: 1)
            // Plays once when the tab opens; picking another recording swaps the content without a fade.
            detail.frame(maxWidth: .infinity, maxHeight: .infinity).riseIn(0.06)
        }
        .onAppear { lib.refreshInBackground(); openFirst() }
        .onChange(of: lib.loaded) { _, _ in openFirst() }
        .onChange(of: lib.all) { _, recs in
            let present = Set(recs.map(\.url))
            let kept = selection.filter(present.contains)
            if kept != selection { selection = kept }
        }
    }

    private func openFirst() {
        if expanded.isEmpty, let first = lib.tree.children.first { expanded.insert(first.url) }
    }

    // MARK: Data

    /// One line of the sidebar. The tree is flattened into these so the list stays lazy: only the
    /// rows on screen are built, however many recordings an open folder holds.
    private enum Row: Identifiable {
        case folder(url: URL, name: String, icon: String, count: Int, depth: Int, isFolder: Bool, open: Bool)
        case recording(LibraryRecording, depth: Int)
        case empty(URL, depth: Int)

        var id: String {
            switch self {
            case .folder(let u, _, _, _, _, _, _): "f:" + u.path
            case .recording(let r, _): "r:" + r.url.path
            case .empty(let u, _): "e:" + u.path
            }
        }
    }

    private var searching: Bool { !query.isEmpty }

    private func matches(_ r: LibraryRecording) -> Bool {
        r.meta.name.localizedCaseInsensitiveContains(query) || r.meta.target.displayName.localizedCaseInsensitiveContains(query)
    }

    private func isOpen(_ url: URL) -> Bool { searching || expanded.contains(url) }

    /// The sidebar's rows. While searching, every folder with a match is open, folders without
    /// one are hidden, and the counts are the number of matches.
    private var rows: [Row] {
        let searching = searching
        func recs(_ url: URL, all: Bool = false) -> [LibraryRecording] {
            let a = lib.recordings(in: url)
            return searching && !all ? a.filter(matches) : a
        }
        var out: [Row] = []
        let root = lib.tree.url
        let rootRecs = recs(root)
        if !rootRecs.isEmpty || (!searching && lib.tree.recordingCount > 0) {
            let open = isOpen(root)
            out.append(.folder(url: root, name: "Unsorted", icon: "tray", count: searching ? rootRecs.count : lib.tree.recordingCount, depth: 0, isFolder: false, open: open))
            if open { out += rootRecs.map { .recording($0, depth: 0) } }
        }
        // A folder whose name matches shows everything in it.
        func walk(_ f: LibraryFolder, _ depth: Int, all: Bool = false) -> (rows: [Row], count: Int) {
            let open = isOpen(f.url)
            // Closed folders (when not searching) don't need their insides worked out.
            guard open else {
                return ([.folder(url: f.url, name: f.name, icon: "folder", count: lib.totalCount(f.url), depth: depth, isFolder: true, open: false)], 0)
            }
            let all = all || (searching && f.name.localizedCaseInsensitiveContains(query))
            let own = recs(f.url, all: all)
            let kids = f.children.map { walk($0, depth + 1, all: all) }
            let count = searching ? own.count + kids.reduce(0) { $0 + $1.count } : lib.totalCount(f.url)
            if searching && count == 0 { return ([], 0) }
            var r: [Row] = [.folder(url: f.url, name: f.name, icon: "folder", count: count, depth: depth, isFolder: true, open: true)]
            r += own.map { .recording($0, depth: depth) }
            r += kids.flatMap(\.rows)
            if !searching && own.isEmpty && f.children.isEmpty { r.append(.empty(f.url, depth: depth)) }
            return (r, count)
        }
        for f in lib.tree.children { out += walk(f, 0).rows }
        return out
    }

    /// Recordings in the order they appear in the sidebar (for ⇧-click ranges and ⌘A).
    private var visibleOrder: [URL] {
        rows.compactMap { if case .recording(let r, _) = $0 { r.url } else { nil } }
    }

    /// The selected recordings, newest first.
    private var selected: [LibraryRecording] {
        if selection.count < 2 { return selection.compactMap { lib.byURL[$0] } }
        return lib.all.filter { selection.contains($0.url) }
    }

    private func click(_ url: URL) {
        let flags = NSEvent.modifierFlags
        app.libraryUI.folder = nil
        if flags.contains(.command) {
            if selection.contains(url) { selection.remove(url) } else { selection.insert(url) }
            anchor = url
        } else if flags.contains(.shift), let a = anchor {
            let order = visibleOrder
            if let i = order.firstIndex(of: a), let j = order.firstIndex(of: url) { selection = Set(order[min(i, j) ... max(i, j)]) }
        } else {
            selection = [url]
            anchor = url
        }
    }

    /// Opens or closes a folder and shows its page.
    private func click(folder url: URL) {
        withAnimation(.easeOut(duration: 0.18)) { if expanded.contains(url) { expanded.remove(url) } else { expanded.insert(url) } }
        selection = []
        app.libraryUI.folder = url
    }

    /// ↑ and ↓ walk through the recordings.
    private func step(_ d: Int) {
        let order = visibleOrder
        guard !order.isEmpty else { return }
        let i = anchor.flatMap(order.firstIndex(of:)) ?? (d > 0 ? -1 : order.count)
        let u = order[min(order.count - 1, max(0, i + d))]
        app.libraryUI.folder = nil
        selection = [u]
        anchor = u
    }

    // MARK: Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.muted)
                    TextField("Search", text: $app.libraryUI.search).textFieldStyle(.plain).font(Theme.font(13.5))
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted) }.buttonStyle(.plain).accessibilityLabel("Clear search")
                    }
                }
                .padding(.horizontal, 12).frame(height: 34)
                .background(Theme.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                if AgentTrainerApp.isInstalled {
                    Button { AgentTrainerApp.open() } label: { Image(systemName: "record.circle").font(.system(size: 14)) }
                        .buttonStyle(ATButtonStyle(kind: .secondary, height: 34)).help("Record in AgentTrainer")
                        .accessibilityLabel("Record in AgentTrainer")
                }
            }
            .padding(.horizontal, 16).padding(.top, 18).padding(.bottom, 10)
            // Filter once typing pauses, not on every keystroke.
            .task(id: search) {
                let q = search.trimmingCharacters(in: .whitespaces)
                if !q.isEmpty, query != q { try? await Task.sleep(for: .milliseconds(120)) }
                guard !Task.isCancelled else { return }
                query = q
            }

            ScrollViewReader { proxy in
                ScrollView {
                    let list = rows
                    let used = folderUse
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(list) { row in
                            switch row {
                            case let .folder(url, name, icon, count, depth, isFolder, open):
                                folderRow(url: url, name: name, icon: icon, count: count, depth: depth, isFolder: isFolder, open: open, worlds: used[url.standardizedFileURL.path] ?? [])
                            case let .recording(r, depth):
                                recordingRow(r, depth: depth)
                            case let .empty(_, depth):
                                Text("Empty").font(Theme.font(12)).foregroundStyle(Theme.faint)
                                    .padding(.leading, 34 + CGFloat(depth) * 16).frame(height: 26)
                            }
                        }
                        if list.isEmpty, lib.loaded, searching {
                            VStack(spacing: 10) {
                                Image(systemName: "magnifyingglass").font(.system(size: 28, weight: .light)).foregroundStyle(Theme.faint)
                                Text("No results for “\(query)”").font(Theme.font(14, .semibold)).multilineTextAlignment(.center)
                                Text("Search looks at folder names, recording names and apps.").font(Theme.font(12.5)).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity).padding(.top, 60).padding(.horizontal, 20)
                        }
                    }
                    .padding(.horizontal, 10).padding(.bottom, 12)
                }
                .scrollIndicators(.never)
                // Coming back to the tab: bring the selected recording into view.
                .onAppear {
                    if let u = anchor.flatMap({ selection.contains($0) ? $0 : nil }) ?? visibleOrder.first(where: selection.contains) {
                        proxy.scrollTo("r:" + u.path, anchor: .center)
                    }
                }
                .onChange(of: anchor) { _, u in if let u, !NSEvent.modifierFlags.contains(.command) { proxy.scrollTo("r:" + u.path) } }
            }
            .focusable()
            .focusEffectDisabled()
            .onCommand(#selector(NSResponder.selectAll(_:))) { app.libraryUI.folder = nil; selection = Set(visibleOrder) }
            .onMoveCommand { d in if d == .up { step(-1) } else if d == .down { step(1) } }

            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack {
                Text(footer).font(Theme.font(12)).foregroundStyle(Theme.muted).contentTransition(.numericText()).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 18).frame(height: 40)
        }
    }

    /// The worlds that learn from each folder, by folder path.
    private var folderUse: [String: [WorldEntry]] {
        var out: [String: [WorldEntry]] = [:]
        for w in app.worlds.worlds { for k in Set(w.definition.folders) { out[lib.folderURL(k).standardizedFileURL.path, default: []].append(w) } }
        return out
    }

    private var footer: String {
        guard lib.loaded else { return "Reading the Library…" }
        guard !lib.all.isEmpty else { return "No recordings" }
        let base = "\(lib.all.count.formatted()) recordings · \(lib.totalSeconds.durationText)"
        return selection.count > 1 ? "\(selection.count) selected · " + base : base + " · ⌘-click to select several"
    }

    private func folderRow(url: URL, name: String, icon: String, count: Int, depth: Int, isFolder: Bool, open: Bool, worlds: [WorldEntry]) -> some View {
        Button { click(folder: url) } label: {
            HStack(spacing: 9) {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .bold)).foregroundStyle(Theme.muted)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Image(systemName: open && isFolder ? "folder.fill" : icon).font(.system(size: 14)).foregroundStyle(Theme.text2).frame(width: 18)
                Text(name).font(Theme.font(14, .semibold)).lineLimit(1)
                Spacer(minLength: 4)
                if !worlds.isEmpty {
                    Image(systemName: "globe").font(.system(size: 11, weight: .medium)).foregroundStyle(Theme.accentLine)
                        .help("Used by " + worlds.map(\.name).joined(separator: ", "))
                        .accessibilityLabel("Used by " + worlds.map(\.name).joined(separator: ", "))
                }
                Text("\(count)").font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted)
            }
            .padding(.leading, 10 + CGFloat(depth) * 16).padding(.trailing, 10)
            .frame(height: 38)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle(selected: selection.isEmpty && app.libraryUI.folder == url))
        .contextMenu {
            Button("Create World from This Folder…") { app.createWorld(from: url) }.disabled(lib.totalCount(url) == 0)
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            if AgentTrainerApp.isInstalled { Button("Record in AgentTrainer") { AgentTrainerApp.open() } }
        }
    }

    private func recordingRow(_ r: LibraryRecording, depth: Int) -> some View {
        let on = selection.contains(r.url)
        return Button { click(r.url) } label: {
            HStack(spacing: 10) {
                AsyncThumb(url: r.thumbnail).frame(width: 48, height: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.meta.name).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(r.meta.duration.durationText).font(Theme.font(11.5)).foregroundStyle(Theme.muted)
                        if r.meta.isCorrectionRun { CorrectionTag(model: r.meta.modelName, compact: true) }
                        if r.hasNoInputs { Text("video only").font(Theme.font(11)).foregroundStyle(Theme.faint) }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, 34 + CGFloat(depth) * 16).padding(.trailing, 10).padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowButtonStyle(selected: on))
        .contextMenu {
            let targets = on ? selected.map(\.url) : [r.url]
            if targets.count == 1 {
                ForEach(app.playableWorlds(for: r)) { w in Button("Play in \(w.name)") { app.playFromHere(r, at: 0.5, in: w) } }
            }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(targets) }
            if AgentTrainerApp.isInstalled { Button("Open AgentTrainer") { AgentTrainerApp.open() } }
        }
    }

    // MARK: Detail

    @ViewBuilder
    private var detail: some View {
        let sel = selected
        if !lib.loaded {
            ProgressView().controlSize(.small).tint(Theme.muted)
        } else if lib.missing {
            EmptyState(symbol: "folder.badge.questionmark", title: "The Library isn't there",
                       detail: "WorldTrainer reads AgentTrainer's recordings from \(lib.root.tildePath), but that folder doesn't exist. Record something in AgentTrainer first, or choose another folder.") {
                HStack(spacing: 8) {
                    if AgentTrainerApp.isInstalled { Button("Open AgentTrainer") { AgentTrainerApp.open() }.buttonStyle(.atPrimary) }
                    Button("Choose Folder…") { app.showSettings(.storage) }.buttonStyle(.atSecondary)
                }
            }
        } else if lib.all.isEmpty {
            EmptyState(symbol: "film.stack", title: "No recordings yet",
                       detail: "Worlds learn from gameplay you record in AgentTrainer. Everything you record there shows up here by itself.") {
                if AgentTrainerApp.isInstalled { Button { AgentTrainerApp.open() } label: { Label("Record in AgentTrainer", systemImage: "record.circle") }.buttonStyle(.atPrimary) }
            }
        } else if sel.count == 1, let r = sel.first {
            RecordingDetailView(app: app, recording: r).id(r.url)
        } else if sel.count > 1 {
            several(sel)
        } else if let u = app.libraryUI.folder, lib.folder(u) != nil {
            FolderDetailView(app: app, url: u).id(u)
        } else {
            EmptyState(symbol: "film", title: "No recording selected", detail: "Pick a recording to watch it and see what was pressed, or a folder to make a world from it.")
        }
    }

    private func several(_ sel: [LibraryRecording]) -> some View {
        let folders = Set(sel.compactMap { lib.folderKey($0.folder) }).sorted()
        return VStack(spacing: 18) {
            ZStack {
                ForEach(0 ..< min(3, sel.count), id: \.self) { i in
                    AsyncThumb(url: sel[i].thumbnail, maxPixel: 400).frame(width: 150, height: 86)
                        .rotationEffect(.degrees(Double(i - 1) * 6))
                        .offset(x: CGFloat(i - 1) * 26)
                        .shadow(color: .black.opacity(0.6), radius: 12, y: 6)
                }
            }
            .frame(height: 120)
            Text("\(sel.count) recordings selected").displayStyle(32)
            Text("\(sel.reduce(0) { $0 + $1.meta.duration }.durationText) in total").font(Theme.font(14)).foregroundStyle(Theme.muted)
            HStack(spacing: 8) {
                Button { app.createWorld(fromKeys: folders) } label: { Label(folders.count == 1 ? "Create world from their folder…" : "Create world from their \(folders.count) folders…", systemImage: "globe") }
                    .buttonStyle(.atSecondary)
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(sel.map(\.url)) }.buttonStyle(.atSecondary)
            }
            Text("Worlds learn from whole folders. Single recordings can be left out in Worlds › Data.").font(Theme.font(12)).foregroundStyle(Theme.faint)
        }
        .padding(32)
    }
}

extension AppModel {
    /// Opens New World with a folder (and the folders inside it) already chosen.
    func createWorld(from folder: URL) {
        guard let f = library.folder(folder) else { return }
        var keys: [String] = []
        func walk(_ f: LibraryFolder) { if f.recordingCount > 0, let k = library.folderKey(f.url) { keys.append(k) }; f.children.forEach(walk) }
        // "Unsorted" is only the loose recordings, not everything below the Library.
        if folder.sameFile(as: library.root) { keys = [""] } else { walk(f) }
        newWorld = NewWorldRequest(name: library.folderKey(folder) == "" ? "" : f.name, folders: keys)
    }
    func createWorld(fromKeys keys: [String]) {
        newWorld = NewWorldRequest(name: keys.count == 1 && keys[0] != "" ? (keys[0] as NSString).lastPathComponent : "", folders: keys)
    }
}

/// A folder's page: how much is in it, which worlds learn from it, and the recordings as pictures.
struct FolderDetailView: View {
    let app: AppModel
    let url: URL

    var body: some View {
        let lib = app.library
        let isRoot = url.sameFile(as: lib.root)
        let own = isRoot ? lib.recordings(in: url) : lib.recordingsInside(url)
        let key = lib.folderKey(url) ?? ""
        let worlds = app.worlds.worlds.filter { w in w.definition.folders.contains { $0 == key || (!isRoot && $0.hasPrefix(key + "/")) } }
        let seconds = own.reduce(0) { $0 + $1.meta.duration }
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .bottom, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        SectionLabel(isRoot ? "Library" : (key as NSString).deletingLastPathComponent.isEmpty ? "Folder" : (key as NSString).deletingLastPathComponent)
                        Text(isRoot ? "Unsorted" : url.lastPathComponent).displayStyle(38).lineLimit(1).minimumScaleFactor(0.6).truncationMode(.middle)
                    }
                    Spacer(minLength: 12)
                    HStack(spacing: 8) {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }.buttonStyle(.atSmall).help("Show in Finder").accessibilityLabel("Show in Finder")
                        if AgentTrainerApp.isInstalled { Button { AgentTrainerApp.open() } label: { Image(systemName: "record.circle") }.buttonStyle(.atSmall).help("Record in AgentTrainer").accessibilityLabel("Record in AgentTrainer") }
                        Button { app.createWorld(from: url) } label: { Label("Create world from this folder…", systemImage: "globe") }
                            .buttonStyle(.atSmallPrimary).disabled(own.isEmpty)
                    }
                    .fixedSize()
                }
                Panel {
                    HStack(alignment: .bottom, spacing: 36) {
                        BigStat(value: own.count.formatted(), caption: own.count == 1 ? "recording" : "recordings", size: 30)
                        BigStat(value: seconds.durationText, caption: "of gameplay", size: 30)
                        BigStat(value: own.reduce(0) { $0 + $1.meta.eventCount }.formatted(.number.notation(.compactName)), caption: "keys, clicks and mouse moves", size: 30)
                        Spacer(minLength: 0)
                    }
                }
                Panel {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Worlds that learn from it").font(Theme.font(14, .semibold))
                        if worlds.isEmpty {
                            Text("None yet. A world made from this folder learns from everything in it, including what you record later.").font(Theme.font(13)).foregroundStyle(Theme.muted)
                        } else {
                            WorldChips(app: app, worlds: worlds)
                        }
                    }
                }
                if !own.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 14)], spacing: 14) {
                        ForEach(own) { r in
                            Button { app.show(recording: r.url) } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    AsyncThumb(url: r.thumbnail, maxPixel: 480, radius: 8).aspectRatio(16 / 10, contentMode: .fit)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(r.meta.name).font(Theme.font(12.5, .medium)).lineLimit(1).truncationMode(.middle)
                                        Text(r.meta.duration.durationText).font(Theme.font(11.5)).foregroundStyle(Theme.muted)
                                    }
                                }
                                .padding(8)
                            }
                            .buttonStyle(RowButtonStyle(radius: 12))
                        }
                    }
                }
            }
            .padding(.horizontal, 36).padding(.vertical, 28)
        }
        .scrollIndicators(.never)
    }
}

/// Worlds as chips; a click opens one.
struct WorldChips: View {
    let app: AppModel
    let worlds: [WorldEntry]
    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(worlds) { w in
                Button { app.edit(w, section: .data) } label: {
                    Label(w.name, systemImage: "globe").font(Theme.font(12, .medium)).foregroundStyle(Theme.text2).lineLimit(1)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Theme.raised, in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(w.isTrained ? "\(w.trainedSteps.formatted()) steps trained" : "Not trained yet")
            }
        }
    }
}
