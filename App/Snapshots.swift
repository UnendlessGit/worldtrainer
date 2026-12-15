import AppKit
import SwiftUI
import WTCore
import WTRuntime

/// Debug aid: `--ui-snapshot <dir>` renders the main window to PNGs, then quits. It draws the app's own
/// views, so it needs no screen recording permission, and never saves settings.
///
/// Without `--tab` it renders every tab, world section and settings section. Options:
/// `--library-root`, `--worlds-root`, `--select-world <name>`, `--world-section <name>`,
/// `--settings-section <name>`, `--select-recording <path>`, `--select-folder <key>`,
/// `--library-search <text>`, `--window-size 1100x720`, `--training-phase <phase>`,
/// `--playing playing|paused|loading|recording|comparing|compared|window`, `--new-world`, `--snapshot-wait <seconds>`.
enum UISnapshotter {
    @MainActor static func runIfRequested(app: AppModel) async {
        guard let path = LaunchMode.value("--ui-snapshot") else { return }
        let dir = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // The first scan of the library, and the window.
        for _ in 0 ..< 100 where !app.library.loaded || mainWindow == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard let window = mainWindow else { return fail("no visible window") }
        let frame = window.frame
        // SwiftUI is still sizing a new window for a moment. Resizing it in the middle of that made AppKit
        // throw a few times (only ever here, on slow launches).
        try? await Task.sleep(for: .seconds(0.8))
        if let s = LaunchMode.value("--window-size")?.split(separator: "x").compactMap({ Double($0) }), s.count == 2 {
            // The size of what is below the title bar.
            window.setFrame(NSRect(x: frame.minX, y: frame.minY, width: s[0], height: s[1] + frame.height - window.contentLayoutRect.height), display: true)
        }
        let wait = LaunchMode.value("--snapshot-wait").flatMap(Double.init) ?? 1.6
        if let n = LaunchMode.value("--select-world")?.lowercased(), let w = app.worlds.worlds.first(where: { $0.name.lowercased().contains(n) }) {
            app.selectedWorldID = w.id; app.player.selectedWorldID = w.id
        }
        if let p = LaunchMode.value("--select-recording") {
            let want = URL(fileURLWithPath: p).resolvingSymlinksInPath().standardizedFileURL.path
            if let r = app.library.all.first(where: { $0.url.resolvingSymlinksInPath().standardizedFileURL.path == want }) { app.show(recording: r.url) }
        }
        if let k = LaunchMode.value("--select-folder") {
            app.libraryUI.folder = app.library.folder(app.library.folderURL(k))?.url
            app.libraryUI.selection = []
            if let f = app.libraryUI.folder { app.libraryUI.expanded = [f] }
        }
        if let q = LaunchMode.value("--library-search") { app.libraryUI.search = q }
        if let s = LaunchMode.value("--world-section"), let x = WorldSection.allCases.first(where: { $0.rawValue.lowercased() == s.lowercased() }) { app.worldSection = x }
        if let s = LaunchMode.value("--settings-section"), let x = SettingsSection.allCases.first(where: { $0.rawValue.lowercased() == s.lowercased() }) { app.settingsSection = x }
        if let ph = LaunchMode.value("--training-phase").flatMap(TrainingPhase.init(rawValue:)), let w = app.selectedWorld {
            let stage: TrainingPhase = [.preparing, .training, .selfPlay, .picture].contains(ph) ? ph : .training
            app.training.previewForSnapshot(w, phase: ph, stage: stage, preparation: stage == .preparing ? PreparationProgress(done: 123, total: 329, current: app.library.all.first?.meta.name ?? "Recording") : nil,
                                            logs: ["Reading 313 recordings", "16 held out", "Step 2400 saved"])
        }

        let only = LaunchMode.value("--tab").flatMap(AppTab.init(rawValue:))
        if LaunchMode.has("--new-world") {
            app.tab = .worlds
            app.newWorld = NewWorldRequest(name: "Car Driving with map", folders: app.library.tree.children.first.map { [$0.name] } ?? [])
            try? await Task.sleep(for: .seconds(wait))
            if let v = window.attachedSheet?.contentView { save(v, dir, "new-world") }
            exit(0) // an open sheet holds up a normal quit
        }
        if let s = LaunchMode.value("--playing"), let w = app.worlds.entry(app.player.selectedWorldID) ?? app.worlds.worlds.first(where: \.isTrained) {
            app.tab = .play
            try? await Task.sleep(for: .seconds(0.5))
            var img: CGImage?
            if let r = app.library.recordings(for: w.definition).first { img = await StartPictures.image(recording: r.url, seconds: r.meta.duration / 2, maxWidth: 1024) }
            app.player.previewForSnapshot(w, phase: s == "paused" ? .paused : s == "loading" ? .loading("Loading the world") : .playing, image: img, recording: s == "recording", held: [87, 68, 1])
            if s == "recording" { app.player.say("Moment saved", "bookmark.fill") }
            if s.hasPrefix("compar") {
                var c = PlaySession.Comparison()
                for i in 0 ..< (s == "compared" ? 92 : 38) {
                    let t = Double(i + 1) / 4
                    c.seconds.append(t); c.match.append(min(1, max(0.04, 0.97 / (1 + exp((t - 5.2) * 0.9)) + 0.06 * sin(t * 3))))
                }
                c.trueSeconds = 4.8; c.held = [87, 65]; c.ended = s == "compared"
                app.player.previewForSnapshot(comparing: c, real: img, trained: LaunchMode.value("--trained") != nil)
            }
            if s == "window" {
                let g = app.player.previewWindowForSnapshot(w)
                try? await Task.sleep(for: .seconds(wait))
                if let g { save(root(g), dir, "playing-window-own"); print("window \(g.frame.size)") }
            }
            try? await Task.sleep(for: .seconds(wait))
            save(root(window), dir, "playing-\(s)")
            return finish(window, frame)
        }
        for tab in AppTab.allCases where only == nil || only == tab {
            app.tab = tab
            switch tab {
            case .worlds where LaunchMode.value("--world-section") == nil:
                for s in WorldSection.allCases { app.worldSection = s; try? await Task.sleep(for: .seconds(s == .picture ? wait * 2 : wait)); save(root(window), dir, "worlds-\(s.rawValue.lowercased())") }
            case .settings where LaunchMode.value("--settings-section") == nil:
                for s in SettingsSection.allCases { app.settingsSection = s; try? await Task.sleep(for: .seconds(wait)); save(root(window), dir, "settings-\(s.rawValue.lowercased())") }
            default:
                if let c = LaunchMode.value("--chart") { ChartCard.first = ["loss": .loss, "held": .heldOut, "long": .longPlay, "controls": .controls][c] ?? .loss }
                try? await Task.sleep(for: .seconds(wait))
                save(root(window), dir, tab.rawValue)
            }
        }
        finish(window, frame)
    }

    @MainActor private static var mainWindow: NSWindow? { NSApp.windows.first { $0.isVisible && $0.contentView != nil && $0.styleMask.contains(.titled) } }
    @MainActor private static func root(_ w: NSWindow) -> NSView { w.contentView?.superview ?? w.contentView! }

    @MainActor private static func finish(_ w: NSWindow, _ frame: NSRect) {
        w.setFrame(frame, display: false)
        NSApp.terminate(nil)
    }

    private static func fail(_ s: String) { FileHandle.standardError.write(Data("snapshot: \(s)\n".utf8)); exit(1) }

    @MainActor private static func save(_ view: NSView, _ dir: URL, _ name: String) {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name + ".png"))
        print("snapshot: \(name)")
    }
}
