import SwiftUI
import WTCore

/// What a world's folders add up to.
struct DataTotals {
    var recordings = 0
    var seconds = 0.0
    /// Imported videos without keys and mouse: skipped.
    var noInputs = 0
    var leftOut = 0

    @MainActor
    init(folders: [String], leftOut: Set<UUID>, library: LibraryStore) {
        for k in Set(folders) {
            for r in library.recordings(in: library.folderURL(k)) {
                if leftOut.contains(r.meta.id) { self.leftOut += 1 } else if r.hasNoInputs { noInputs += 1 } else { recordings += 1; seconds += r.meta.duration }
            }
        }
    }

    var line: String {
        guard recordings > 0 else { return "No recordings chosen" }
        var s = "\(recordings.formatted()) recording\(recordings == 1 ? "" : "s") · \(seconds.durationText)"
        if leftOut > 0 { s += " · \(leftOut) left out" }
        if noInputs > 0 { s += " · \(noInputs) video\(noInputs == 1 ? "" : "s") skipped (no inputs)" }
        return s
    }
}

/// An honest word about how much there is to learn from.
struct DataAdvice {
    var text: String
    var warns: Bool

    static func of(engine: WorldEngine, totals t: DataTotals) -> DataAdvice? {
        let min = t.seconds / 60
        guard t.recordings > 0 else { return nil }
        switch engine {
        case .waypoint:
            if min < 10 { return DataAdvice(text: "That is very little footage. The world will look like your game only where you already played, and make things up everywhere else. Aim for at least 30 minutes.", warns: true) }
            if min < 60 { return DataAdvice(text: "Enough to pick up your game's look and controls. Places you rarely visited will stay vague; more varied footage helps most.", warns: false) }
            if min < 600 { return DataAdvice(text: "A good amount. Places you visit often will come out best.", warns: false) }
            return DataAdvice(text: "A lot to learn from. A deeper fine-tune (Model) can make use of it.", warns: false)
        case .scratch:
            if min < 120 { return DataAdvice(text: "From scratch, a world knows nothing but these recordings, and this is little for that: expect blurry pictures that fall apart after a while. Pretrained does much better with less than a few hours.", warns: true) }
            if min < 600 { return DataAdvice(text: "Enough for a small world in places you played a lot. Pretrained will probably still look better.", warns: false) }
            return DataAdvice(text: "A good amount for a world from scratch.", warns: false)
        }
    }
}

/// Worlds › Data: the library folders a world learns from. Whole folders, so anything recorded into
/// them later is used next time it trains; single recordings can be left out.
struct WorldDataSection: View {
    let app: AppModel
    @Binding var def: WorldDefinition
    @State private var choosing: ChosenFolder?

    var body: some View {
        let lib = app.library
        let totals = DataTotals(folders: def.folders, leftOut: def.leftOut, library: lib)
        let held = app.training.data(for: def).heldOut.count
        VStack(alignment: .leading, spacing: 18) {
            Panel {
                HStack(alignment: .bottom, spacing: 32) {
                    BigStat(value: totals.recordings.formatted(), caption: totals.recordings == 1 ? "recording" : "recordings", size: 30)
                    BigStat(value: totals.seconds.durationText, caption: "of gameplay", size: 30)
                    BigStat(value: "\(totals.leftOut)", caption: "left out", size: 30)
                    Spacer(minLength: 0)
                    Text(held > 0 ? "\(held) held out to check the world honestly" : "Too few to hold any out for checking")
                        .font(Theme.font(12)).foregroundStyle(Theme.muted).multilineTextAlignment(.trailing)
                }
            }
            if let a = DataAdvice.of(engine: def.engine, totals: totals) {
                NoteBanner(text: a.text, symbol: a.warns ? "exclamationmark.triangle.fill" : "lightbulb.fill", color: a.warns ? Theme.warning : Theme.text2)
            }
            if def.folders.contains(where: { $0 == AppSettings.recordingFolderName || $0.hasPrefix(AppSettings.recordingFolderName + "/") }) {
                NoteBanner(text: "“\(AppSettings.recordingFolderName)” holds play recorded inside your worlds. Learning from made-up pictures makes a world worse; only choose it to experiment.", symbol: "exclamationmark.triangle.fill")
            }
            if totals.noInputs > 0 {
                NoteBanner(text: "\(totals.noInputs) imported video\(totals.noInputs == 1 ? " has" : "s have") no keyboard and mouse, so \(totals.noInputs == 1 ? "it is" : "they are") skipped. AgentTrainer can guess the inputs of a video (Library › Guess Inputs).", symbol: "film", color: Theme.text2)
            }
            if lib.loaded && lib.all.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No recordings yet").font(Theme.font(14, .semibold))
                        Text("Record some gameplay in AgentTrainer, then choose its folder here.").font(Theme.font(13)).foregroundStyle(Theme.muted)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    Text("Folders to learn from").font(Theme.font(14, .semibold)).padding(.horizontal, 18).padding(.top, 16).padding(.bottom, 4)
                    FolderPicker(app: app, folders: $def.folders, leftOut: def.leftOut) { choosing = ChosenFolder(key: $0) }
                    Text("The world learns from every recording directly in the chosen folders, including ones you add later. Choosing a folder also chooses the folders inside it.")
                        .font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 18).padding(.bottom, 14).padding(.top, 6)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairline))
            }
        }
        .sheet(item: $choosing) { c in LeaveOutSheet(app: app, key: c.key, leftOut: $def.leftOut) }
    }

    private struct ChosenFolder: Identifiable { let key: String; var id: String { key } }
}

/// The library's folders with checkboxes (used by Data and New World).
struct FolderPicker: View {
    let app: AppModel
    @Binding var folders: [String]
    let leftOut: Set<UUID>
    /// Opens a folder's recordings, to leave single ones out (nil = not offered).
    var recordings: ((String) -> Void)?
    @State private var collapsed = Set<String>()

    private struct Node: Identifiable {
        let key: String
        let name: String
        let depth: Int
        let own: [LibraryRecording]
        var id: String { key }
    }

    var body: some View {
        let nodes = self.nodes(app.library), chosen = Set(folders)
        let nested = nodes.contains { $0.depth > 0 }
        let shown = nodes.filter { n in !collapsed.contains { !$0.isEmpty && n.key.hasPrefix($0 + "/") } }
        VStack(spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, n in
                if i > 0 { Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1).padding(.leading, 18) }
                row(n, nodes: nodes, chosen: chosen, nested: nested).padding(.horizontal, 18).frame(minHeight: recordings == nil ? 36 : 42).id(n.key)
            }
            // Chosen folders that were renamed or moved away in AgentTrainer.
            ForEach(chosen.subtracting(nodes.map(\.key)).sorted(), id: \.self) { k in
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Theme.warning)
                    Text(k).font(Theme.font(14)).foregroundStyle(Theme.text2).lineLimit(1)
                    Text("not in the Library any more").font(Theme.font(12)).foregroundStyle(Theme.warning)
                    Spacer(minLength: 8)
                    Button("Remove") { withAnimation(Theme.snappy) { folders.removeAll { $0 == k } } }.buttonStyle(.atSmall)
                }
                .padding(.horizontal, 18).frame(minHeight: 42)
            }
        }
    }

    private func nodes(_ lib: LibraryStore) -> [Node] {
        var out: [Node] = []
        if lib.tree.recordingCount > 0 || folders.contains("") { out.append(Node(key: "", name: "Unsorted", depth: 0, own: lib.recordings(in: lib.root))) }
        func walk(_ f: LibraryFolder, _ depth: Int) {
            guard let k = lib.folderKey(f.url) else { return }
            out.append(Node(key: k, name: f.name, depth: depth, own: lib.recordings(in: f.url)))
            f.children.forEach { walk($0, depth + 1) }
        }
        lib.tree.children.forEach { walk($0, 0) }
        return out
    }

    private func row(_ n: Node, nodes: [Node], chosen: Set<String>, nested: Bool) -> some View {
        // The folder and every folder below it ("", Unsorted, is only itself).
        let sub = n.key.isEmpty ? [n] : nodes.filter { $0.key == n.key || $0.key.hasPrefix(n.key + "/") }
        let on = sub.filter { chosen.contains($0.key) }.count
        let state = on == 0 ? 0 : on == sub.count ? 2 : 1
        let recs = sub.flatMap(\.own)
        let out = chosen.contains(n.key) ? n.own.filter { leftOut.contains($0.meta.id) }.count : 0
        let hasChildren = sub.count > 1
        let open = !collapsed.contains(n.key)
        return HStack(spacing: 10) {
            Button {
                withAnimation(Theme.snappy) {
                    var s = Set(folders)
                    if state == 2 { s.subtract(sub.map(\.key)) } else { s.formUnion(sub.map(\.key)) }
                    folders = s.sorted()
                }
            } label: {
                HStack(spacing: 10) {
                    TriCheck(state: state)
                    Image(systemName: n.key.isEmpty ? "tray" : "folder").font(.system(size: 13)).foregroundStyle(Theme.text2)
                    Text(n.name).font(Theme.font(14, n.depth == 0 ? .medium : .regular)).foregroundStyle(Theme.text).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(recs.isEmpty ? "empty" : "\(recs.count.formatted()) · \(recs.reduce(0) { $0 + $1.meta.duration }.durationText)")
                        .font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if let recordings, chosen.contains(n.key), !n.own.isEmpty {
                Button(out == 0 ? "Leave out…" : "\(out) left out…") { recordings(n.key) }.buttonStyle(.atQuiet)
                    .help("Choose single recordings this world shouldn't learn from")
            }
            if nested {
                Button {
                    withAnimation(Theme.snappy) { if open { collapsed.insert(n.key) } else { collapsed.remove(n.key) } }
                } label: {
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.muted)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 18, height: 18).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(hasChildren ? 1 : 0)
                .disabled(!hasChildren)
                .accessibilityHidden(!hasChildren)
                .accessibilityLabel(open ? "Close \(n.name)" : "Open \(n.name)")
            }
        }
        .padding(.leading, CGFloat(n.depth) * 22)
    }
}

/// The recordings of one folder, to untick the ones a world shouldn't learn from.
private struct LeaveOutSheet: View {
    let app: AppModel
    let key: String
    @Binding var leftOut: Set<UUID>
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let all = app.library.recordings(in: app.library.folderURL(key))
        let shown = search.isEmpty ? all : all.filter { $0.meta.name.localizedCaseInsensitiveContains(search) }
        let used = all.filter { !leftOut.contains($0.meta.id) }
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(key.isEmpty ? "Unsorted" : (key as NSString).lastPathComponent).displayStyle(30).lineLimit(1)
                Text("Untick recordings this world shouldn't learn from. The recordings themselves aren't changed.").font(Theme.font(13)).foregroundStyle(Theme.muted)
            }
            HStack(spacing: 8) {
                TextField("Search", text: $search).textFieldStyle(DarkFieldStyle())
                Button("Use all") { leftOut.subtract(shown.map(\.meta.id)) }.buttonStyle(ATButtonStyle(kind: .secondary, height: 36))
                Button("Use none") { leftOut.formUnion(shown.map(\.meta.id)) }.buttonStyle(ATButtonStyle(kind: .secondary, height: 36))
            }
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(shown) { r in
                        let on = !leftOut.contains(r.meta.id)
                        Button { if on { leftOut.insert(r.meta.id) } else { leftOut.remove(r.meta.id) } } label: {
                            HStack(spacing: 12) {
                                TriCheck(state: on ? 2 : 0)
                                AsyncThumb(url: r.thumbnail, maxPixel: 240).frame(width: 72, height: 42)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.meta.name).font(Theme.font(13, .medium)).lineLimit(1).truncationMode(.middle)
                                    Text(r.hasNoInputs ? "\(r.meta.duration.durationText) · video without inputs, always skipped" : r.meta.duration.durationText).font(Theme.font(11.5)).foregroundStyle(Theme.muted)
                                }
                                Spacer(minLength: 0)
                            }
                            .opacity(on ? 1 : 0.5)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                        }
                        .buttonStyle(RowButtonStyle())
                    }
                    if shown.isEmpty { Text("No recordings match “\(search)”.").font(Theme.font(13)).foregroundStyle(Theme.muted).padding(.top, 40) }
                }
            }
            .frame(height: 400)
            HStack {
                Text("\(used.count.formatted()) of \(all.count.formatted()) used · \(used.reduce(0) { $0 + $1.meta.duration }.durationText)").font(Theme.font(12.5)).foregroundStyle(Theme.muted).contentTransition(.numericText())
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.atPrimary).keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 620)
        .background(Theme.surface)
        .preferredColorScheme(.dark)
    }
}
