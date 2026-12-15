import AppKit
import Foundation
import Observation
import WTCore

enum AppTab: String, CaseIterable, Identifiable {
    case library, worlds, training, play, settings
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// Root state shared by every tab.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()
    let settings: AppSettings
    let library: LibraryStore
    let worlds: WorldStore
    let downloads: DownloadCenter
    let training: TrainingController
    let player: PlayController
    /// Leaving Play pauses the world, unless it has a window of its own.
    var tab: AppTab = .library { didSet { if oldValue == .play, tab != .play, !player.inWindow { player.pause() } } }
    /// The world shown in Worlds and Training.
    var selectedWorldID: UUID?
    /// The section open in Worlds (kept when switching worlds, set by links from other tabs).
    var worldSection = WorldSection.general
    var settingsSection = SettingsSection.storage
    /// Library tab state kept here so it survives switching tabs.
    var libraryUI = LibraryUIState()
    /// Opens the New World sheet, with these folders already chosen.
    var newWorld: NewWorldRequest?
    /// The Picture section's frame, kept so switching sections doesn't decode it again.
    let picture = PictureFrameLoader()

    init() {
        let s = AppSettings()
        // Snapshot copies can look at scratch folders; nothing of that is saved.
        if LaunchMode.isHeadless {
            if let p = LaunchMode.value("--library-root") { s.stored.libraryRoot = p }
            if let p = LaunchMode.value("--worlds-root") { s.stored.worldsRoot = p }
            if let p = LaunchMode.value("--cache-root") { s.stored.cacheRoot = p }
        }
        settings = s
        let p = s.paths
        try? p.ensureExists()
        library = LibraryStore(root: p.libraryRoot)
        worlds = WorldStore(root: p.worldsRoot)
        downloads = DownloadCenter(root: p.pretrainedRoot)
        training = TrainingController(settings: s, worlds: worlds, library: library, downloads: downloads)
        player = PlayController(settings: s, worlds: worlds, library: library, training: training, downloads: downloads)
        training.playIsOpen = { [weak player] in player?.isActive == true }
        player.isSeen = { [weak self] in LaunchMode.isHeadless || (self?.tab == .play && NSApp.windows.contains { $0.identifier?.rawValue.hasPrefix("main") == true && $0.isVisible }) }
        selectedWorldID = worlds.worlds.first?.id
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAll(); self?.training.seen() }
        }
        ShortcutMonitor.shared.start(self)
    }

    private func refreshAll() {
        // AgentTrainer's Library can have been moved in its settings since.
        if settings.paths.libraryRoot.standardizedFileURL != library.root.standardizedFileURL { applyStorageRoots() }
        library.refreshInBackground()
        worlds.refresh()
        downloads.refresh()
    }

    var selectedWorld: WorldEntry? { worlds.entry(selectedWorldID) }

    func applyStorageRoots() {
        let p = settings.paths
        try? p.ensureExists()
        library.setRoot(p.libraryRoot)
        worlds.setRoot(p.worldsRoot)
        if selectedWorld == nil { selectedWorldID = worlds.worlds.first?.id }
        player.settle()
    }

    // MARK: Going somewhere

    func show(recording url: URL) {
        tab = .library
        libraryUI.search = ""
        libraryUI.folder = nil
        libraryUI.selection = [url]
        libraryUI.anchor = url
        libraryUI.expanded.formUnion(library.ancestors(of: url))
    }

    func edit(_ w: WorldEntry, section: WorldSection) {
        selectedWorldID = w.id
        worldSection = section
        tab = .worlds
    }

    func play(_ w: WorldEntry) {
        if !player.isActive { player.selectedWorldID = w.id }
        tab = .play
    }

    func showSettings(_ s: SettingsSection) { settingsSection = s; tab = .settings }

    /// Trained worlds that learn from the folder a recording is in (Library › Play from here).
    func playableWorlds(for r: LibraryRecording) -> [WorldEntry] {
        guard let k = library.folderKey(r.folder) else { return [] }
        return worlds.using(folder: k).filter(\.isTrained)
    }

    func playFromHere(_ r: LibraryRecording, at seconds: Double, in w: WorldEntry) {
        guard !player.isActive else { tab = .play; return }
        player.choose(recording: r.url, at: min(max(0, seconds), max(0, r.meta.duration - 1)), in: w)
        tab = .play
    }
}

/// What the Library tab is showing: kept on the app model so leaving the tab and coming back restores it.
struct LibraryUIState {
    var selection = Set<URL>()
    var anchor: URL?
    /// The folder shown on the right when no recording is selected.
    var folder: URL?
    var expanded = Set<URL>()
    var search = ""
}

struct NewWorldRequest: Identifiable, Equatable {
    let id = UUID()
    var name = ""
    var folders: [String] = []
}

/// The sibling app that records the gameplay.
@MainActor
enum AgentTrainerApp {
    static var url: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: WorldTrainerInfo.agentTrainerBundleIdentifier) }
    static var isInstalled: Bool { url != nil }
    static func open() {
        guard let u = url else { return }
        NSWorkspace.shared.openApplication(at: u, configuration: NSWorkspace.OpenConfiguration())
    }
}

/// The app's shortcuts. They work only while WorldTrainer is in front, so no permission is needed.
@MainActor
final class ShortcutMonitor {
    static let shared = ShortcutMonitor()
    /// Set while a shortcut is being chosen in Settings.
    var paused = false
    private var monitor: Any?

    func start(_ app: AppModel) {
        guard monitor == nil, !LaunchMode.isHeadless else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown]) { [weak self, weak app] e in
            guard let self, let app, !self.paused, app.tab == .play || app.player.inWindow, e.window?.attachedSheet == nil, e.window?.sheetParent == nil else { return e }
            let h = Hotkey(e)
            let st = app.settings.stored
            guard let c = PlayCommand.allCases.first(where: { st[keyPath: $0.path] == h }) else { return e }
            // Everything but starting needs a running world.
            guard app.player.isActive || (c == .startStop && app.player.blocked == nil) else { return e }
            if e.type != .keyDown || !e.isARepeat { app.player.perform(c) }
            return nil
        }
    }
}
