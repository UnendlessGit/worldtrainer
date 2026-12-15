import Foundation
import Observation
import WTCore

struct WorldEntry: Identifiable, Hashable {
    var id: UUID { definition.id }
    var url: URL
    var definition: WorldDefinition
    /// The best one first, then newest first.
    var checkpoints: [CheckpointInfo]

    var package: WorldPackage { WorldPackage(url: url) }
    var name: String { definition.name.trimmingCharacters(in: .whitespaces).isEmpty ? "Untitled" : definition.name }
    var isTrained: Bool { !checkpoints.isEmpty }
    var trainedSteps: Int { checkpoints.map(\.step).max() ?? 0 }
    var best: CheckpointInfo? { checkpoints.first(where: \.isBest) }
    /// A pretrained world that is still in "Learning the game": what it learned can't be played yet.
    /// (One from scratch plays what it learned from its first checkpoint on.)
    func stillLearning(_ c: CheckpointInfo?) -> Bool { definition.engine == .waypoint && c?.playable == false }
    /// The checkpoint Play uses: the chosen one, else the best, else the newest.
    var playCheckpoint: CheckpointInfo? { checkpoints.first { $0.name == definition.playsCheckpoint } ?? checkpoints.first }
}

extension CheckpointInfo {
    static let stillLearningNote = "Still learning. Until it has practised long play, this world plays like the untrained model and doesn't know your game yet."
    var label: String { isBest ? "Best · step \(step.formatted())" : "Step \(step.formatted())" }
}

/// Worlds on disk (`<Worlds>/<name>.wtworld`).
@MainActor @Observable
final class WorldStore {
    private(set) var root: URL
    private(set) var worlds: [WorldEntry] = []
    var lastError: String?
    @ObservationIgnored private var watcher: FolderWatcher?

    init(root: URL) {
        self.root = root
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        refresh()
        // Training writes here too (from the engine or the command line).
        watcher = FolderWatcher(interval: 2) { [weak self] in self?.refresh() }
        watcher?.watch(root)
    }

    func setRoot(_ url: URL) {
        root = url
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        watcher?.watch(url)
        refresh()
    }

    func refresh() {
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.addedToDirectoryDateKey], options: .skipsHiddenFiles)) ?? []
        var seen = Set<UUID>()
        let listed = Dictionary(worlds.map { ($0.id, $0.url.lastPathComponent) }, uniquingKeysWith: { a, _ in a })
        func added(_ u: URL) -> Date { (try? u.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate ?? .distantPast }
        let read = items.filter { $0.pathExtension == WorldPackage.fileExtension }.compactMap { u in (try? WorldPackage(url: u).read()).map { (url: u, world: $0) } }
        // The one already listed comes first, then the one that has been here longest.
        let found = read.sorted { a, b in
            let x = listed[a.world.id] == a.url.lastPathComponent, y = listed[b.world.id] == b.url.lastPathComponent
            return x != y ? x : (added(a.url), a.url.path) < (added(b.url), b.url.path)
        }.compactMap { u, world -> WorldEntry? in
            let p = WorldPackage(url: u)
            var d = world
            if !seen.insert(d.id).inserted {
                // A copy made in Finder has its original's id: it becomes a world of its own.
                d.id = UUID(); d.name = u.deletingPathExtension().lastPathComponent
                guard (try? p.write(d)) != nil else { return nil }
                seen.insert(d.id)
            }
            return WorldEntry(url: u, definition: d, checkpoints: p.checkpoints())
        }
        let saved = loadOrder()
        let next = Self.ordered(found, saved: saved)
        if next != worlds { worlds = next }
        if next.map(\.id) != saved { saveOrder() }
    }

    /// Worlds the saved order doesn't have yet on top, newest first, then the user's drag order.
    static func ordered(_ found: [WorldEntry], saved: [UUID]) -> [WorldEntry] {
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        let fresh = found.filter { rank[$0.id] == nil }.sorted { $0.definition.createdAt > $1.definition.createdAt }
        let known = found.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return fresh + known
    }

    func move(_ id: UUID, to target: UUID) {
        guard id != target, let from = worlds.firstIndex(where: { $0.id == id }), let to = worlds.firstIndex(where: { $0.id == target }) else { return }
        worlds.move(fromOffsets: IndexSet(integer: from), toOffset: to > from ? to + 1 : to)
        saveOrder()
    }

    private var orderURL: URL { root.appendingPathComponent(".world-order.json") }
    private func loadOrder() -> [UUID] { (try? Data(contentsOf: orderURL)).flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? [] }
    private func saveOrder() { try? JSONEncoder().encode(worlds.map(\.id)).write(to: orderURL, options: .atomic) }

    func entry(_ id: UUID?) -> WorldEntry? { id.flatMap { i in worlds.first { $0.id == i } } }

    /// Worlds that learn from a library folder.
    func using(folder key: String) -> [WorldEntry] { worlds.filter { $0.definition.folders.contains(key) } }

    private func uniqueURL(_ name: String) -> URL {
        var safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        while safe.hasPrefix(".") { safe.removeFirst() }
        if safe.isEmpty { safe = "World" }
        // File names can hold 255 bytes; long names are cut, the world keeps its full name.
        while safe.utf8.count > 200 { safe.removeLast() }
        var u = root.appendingPathComponent(safe + "." + WorldPackage.fileExtension, isDirectory: true), n = 2
        while FileManager.default.fileExists(atPath: u.path) { u = root.appendingPathComponent("\(safe) \(n)." + WorldPackage.fileExtension, isDirectory: true); n += 1 }
        return u
    }

    @discardableResult
    func create(_ d: WorldDefinition) -> WorldEntry? {
        do {
            try WorldPackage(url: uniqueURL(d.name)).write(d)
            refresh()
            return entry(d.id)
        } catch { lastError = "Couldn't make “\(d.name)”: \(error.localizedDescription)"; return nil }
    }

    /// Changes one thing in a world's settings, on top of what is on disk now.
    func update(_ id: UUID, _ change: (inout WorldDefinition) -> Void) {
        guard let e = entry(id) else { return }
        do {
            var d = (try? e.package.read()) ?? e.definition
            let before = d
            change(&d)
            if d != before { try e.package.write(d) }
            refresh()
        } catch { lastError = "Couldn't save “\(e.name)”: \(error.localizedDescription)" }
    }

    /// Saves settings changed in the editor without undoing what training wrote to disk since the
    /// editor opened: what it learned about the game, and the checkpoint Play uses.
    func saveEdits(_ edited: WorldDefinition) {
        update(edited.id) { disk in
            var d = edited
            d.facts = disk.facts
            d.playsCheckpoint = disk.playsCheckpoint
            disk = d
        }
    }

    /// An exact copy under a new name: settings, checkpoints, history, previews and saved moments.
    /// Files are cloned on APFS, so the copy is quick and takes no extra space until either changes.
    func duplicate(_ e: WorldEntry) async -> WorldEntry? {
        var d = (try? e.package.read()) ?? e.definition
        d.id = UUID(); d.name = e.name + " copy"; d.createdAt = Date()
        let dst = uniqueURL(d.name), src = e.url, def = d
        let failure: String? = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let tmp = dst.deletingLastPathComponent().appendingPathComponent(".duplicating-\(UUID().uuidString)")
            do {
                try fm.copyItem(at: src, to: tmp)
                // half-written checkpoints stay behind
                let ck = tmp.appendingPathComponent("checkpoints")
                for n in (try? fm.contentsOfDirectory(atPath: ck.path)) ?? [] where n.hasPrefix(".") { try fm.removeItem(at: ck.appendingPathComponent(n)) }
                try WorldPackage(url: tmp).write(def)
                try fm.moveItem(at: tmp, to: dst)
                return nil
            } catch {
                try? fm.removeItem(at: tmp)
                return error.localizedDescription
            }
        }.value
        refresh()
        if let failure { lastError = "Couldn't duplicate “\(e.name)”: \(failure)"; return nil }
        return entry(def.id)
    }

    /// Forgets everything the world learned: checkpoints, the sharpened picture, the training log,
    /// previews and saved moments go to the Trash, and every setting can be changed again.
    func reset(_ e: WorldEntry) {
        let p = e.package, fm = FileManager.default
        do {
            // run.json: where the trainer keeps the plan of a run that was stopped halfway
            for u in [p.checkpointsURL, p.pictureURL, p.logURL, p.previewsURL, p.momentsURL, p.seenURL, p.url.appendingPathComponent("run.json")] where fm.fileExists(atPath: u.path) {
                try fm.trashItem(at: u, resultingItemURL: nil)
            }
            lastError = nil
        } catch { lastError = "Couldn't reset “\(e.name)”: \(error.localizedDescription)" }
        update(e.id) { $0.facts = nil; $0.playsCheckpoint = nil }
    }

    func trash(_ e: WorldEntry) {
        do { try FileManager.default.trashItem(at: e.url, resultingItemURL: nil) } catch { lastError = "Couldn't move “\(e.name)” to the Trash: \(error.localizedDescription)" }
        refresh()
    }

    func trash(checkpoint c: CheckpointInfo, of e: WorldEntry) {
        do { try FileManager.default.trashItem(at: e.package.checkpoint(c.name), resultingItemURL: nil) } catch { lastError = "Couldn't delete that checkpoint: \(error.localizedDescription)" }
        update(e.id) { if $0.playsCheckpoint == c.name { $0.playsCheckpoint = nil } }
    }

    /// A world opened from Finder: the one already in the Worlds folder, or a copy of it added there.
    func open(_ url: URL) async -> WorldEntry? {
        if let here = worlds.first(where: { $0.url.sameFile(as: url) }) { return here }
        guard let d = try? WorldPackage(url: url).read() else { lastError = "“\(url.lastPathComponent)” isn't a world WorldTrainer can read."; return nil }
        if let same = entry(d.id) { return same }
        let dst = uniqueURL(d.name)
        let failure: String? = await Task.detached { do { try FileManager.default.copyItem(at: url, to: dst); return nil } catch { return error.localizedDescription } }.value
        refresh()
        if let failure { lastError = "Couldn't add “\(d.name)”: \(failure)"; return nil }
        return entry(d.id)
    }
}

enum DiskUsage {
    /// Space a folder takes (0 when it isn't there).
    static func bytes(_ url: URL) async -> Int64 {
        await Task.detached(priority: .utility) {
            guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
            var n: Int64 = 0
            while let f = e.nextObject() as? URL { n += Int64((try? f.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0) }
            return n
        }.value
    }
}
