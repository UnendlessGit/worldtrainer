import Foundation
import Observation
import WTCore

/// AgentTrainer's recordings library, read only: the folder tree on disk and every recording in it.
/// WorldTrainer never creates, moves, renames, edits or deletes anything in here.
///
/// Scans are one walk of the library with decoded metadata cached by file identity, so a rescan
/// of a thousand recordings is mostly `stat` calls. Everything the Library tab looks up per row
/// (recordings in a folder, folder totals, the flat folder list) is built once per scan.
@MainActor @Observable
final class LibraryStore {
    private(set) var root: URL
    private(set) var tree: LibraryFolder
    /// Every recording in the library, newest first.
    private(set) var all: [LibraryRecording] = []
    private(set) var byURL: [URL: LibraryRecording] = [:]
    /// Recordings directly in each folder (newest first), by standardized folder path.
    private(set) var byFolder: [String: [LibraryRecording]] = [:]
    /// Recordings in each folder and its subfolders, by standardized folder path.
    private(set) var totals: [String: Int] = [:]
    private(set) var totalSeconds = 0.0
    /// False until the first scan lands.
    private(set) var loaded = false
    /// The folder isn't there (AgentTrainer never ran, or the disk isn't connected).
    private(set) var missing = false

    @ObservationIgnored private let cache = LibraryMetaCache()
    /// Bumped by every scan; a background scan only lands if nothing newer started after it.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var watcher: FolderWatcher?

    init(root: URL) {
        let r = root.standardizedFileURL
        self.root = r
        tree = LibraryFolder(url: r, children: [], recordingCount: 0)
        watcher = FolderWatcher(interval: 3) { [weak self] in self?.refreshInBackground() }
        watcher?.watch(r)
        refreshInBackground()
    }

    func setRoot(_ url: URL) {
        guard url.standardizedFileURL != root else { return refreshInBackground() }
        root = url.standardizedFileURL
        loaded = false
        watcher?.watch(root)
        refreshInBackground()
    }

    /// Rescans off the main thread, so no tab ever waits on disk. Only publishes what changed.
    func refreshInBackground() { Task { await refresh() } }

    func refresh() async {
        generation += 1
        let g = generation, root = root, cache = cache
        let r = await Task.detached(priority: .userInitiated) { () -> (tree: LibraryFolder, recordings: [LibraryRecording])? in
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return LibraryFileSystem(root: root).scan(cache: cache)
        }.value
        guard g == generation, root == self.root else { return }
        missing = r == nil
        apply(r ?? (LibraryFolder(url: root, children: [], recordingCount: 0), []))
        loaded = true
    }

    private func apply(_ r: (tree: LibraryFolder, recordings: [LibraryRecording])) {
        if r.tree != tree || !loaded {
            tree = r.tree
            var sums: [String: Int] = [:]
            func walk(_ f: LibraryFolder) -> Int {
                let n = f.recordingCount + f.children.reduce(0) { $0 + walk($1) }
                sums[f.url.standardizedFileURL.path] = n
                return n
            }
            _ = walk(r.tree)
            totals = sums
        }
        if r.recordings != all || !loaded {
            all = r.recordings
            byURL = Dictionary(r.recordings.map { ($0.url, $0) }, uniquingKeysWith: { a, _ in a })
            byFolder = Dictionary(grouping: r.recordings) { $0.folder.standardizedFileURL.path }
            totalSeconds = r.recordings.reduce(0) { $0 + $1.meta.duration }
        }
    }

    // MARK: Lookups

    /// Recordings directly in `folder`, newest first.
    func recordings(in folder: URL) -> [LibraryRecording] { byFolder[folder.standardizedFileURL.path] ?? [] }

    /// Recordings in `folder` and everything inside it, newest first.
    func recordingsInside(_ folder: URL) -> [LibraryRecording] {
        let p = folder.standardizedFileURL.path
        return all.filter { let f = $0.folder.standardizedFileURL.path; return f == p || f.hasPrefix(p + "/") }
    }

    func totalCount(_ folder: URL) -> Int { totals[folder.standardizedFileURL.path] ?? 0 }

    func folder(_ url: URL) -> LibraryFolder? {
        let p = url.standardizedFileURL.path
        if p == root.path { return tree }
        var level = tree.children
        while let f = level.first(where: { let q = $0.url.standardizedFileURL.path; return p == q || p.hasPrefix(q + "/") }) {
            if f.url.standardizedFileURL.path == p { return f }
            level = f.children
        }
        return nil
    }

    /// The folders (as the tree spells their URLs) that must be open for `url` to show.
    func ancestors(of url: URL) -> [URL] {
        let p = url.standardizedFileURL.path
        var out: [URL] = []
        var level = tree.children
        while let f = level.first(where: { p.hasPrefix($0.url.standardizedFileURL.path + "/") }) {
            out.append(f.url)
            level = f.children
        }
        // Loose recordings live in the root, shown as "Unsorted".
        if url.deletingLastPathComponent().standardizedFileURL.path == tree.url.standardizedFileURL.path { out.append(tree.url) }
        return out
    }

    /// A folder as a world stores it: its path inside the library ("" is the root).
    func folderKey(_ url: URL) -> String? {
        let r = root.path, p = url.standardizedFileURL.path
        if p == r { return "" }
        return p.hasPrefix(r + "/") ? String(p.dropFirst(r.count + 1)) : nil
    }

    func folderURL(_ key: String) -> URL { key.isEmpty ? root : root.appendingPathComponent(key, isDirectory: true) }

    func relativeName(_ folder: URL) -> String { folderKey(folder).map { $0.isEmpty ? "Unsorted" : $0 } ?? folder.lastPathComponent }

    /// Recordings in a world's folders that it doesn't leave out, newest first.
    func recordings(for d: WorldDefinition) -> [LibraryRecording] {
        Set(d.folders).sorted().flatMap { recordings(in: folderURL($0)) }.filter { !d.leftOut.contains($0.meta.id) }
    }
}

extension LibraryRecording {
    /// An imported video whose keys nobody has guessed yet: there is nothing to learn the controls from.
    var hasNoInputs: Bool { meta.isVideoOnly && meta.pseudoLabels == nil }
}
