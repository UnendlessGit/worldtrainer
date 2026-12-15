import AppKit
import SwiftUI
import WTCore

@main
struct WorldTrainerMain {
    static func main() {
        if CommandLine.arguments.contains("--smoke-test") { SmokeTest.runAndExit() }
        WorldTrainerApp.main()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard LaunchMode.isHeadless else { return }
        // Test runs say what went wrong and end, instead of leaving a crash alert on the screen.
        NSSetUncaughtExceptionHandler { e in print("exception: \(e.name.rawValue): \(e.reason ?? "")"); fflush(stdout); _exit(86) }
        Task { @MainActor in
            await SelfTest.runIfRequested(app: .shared)
            await UISnapshotter.runIfRequested(app: .shared)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Clicking the Dock icon brings the window back after it was closed.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool { true }

    /// Quitting saves what is running: a recording of your play is finished, and training stops at a checkpoint.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard !LaunchMode.isHeadless || LaunchMode.has("--selftest-play") else { return .terminateNow }
            let app = AppModel.shared
            app.player.letGo()
            if app.training.isActive {
                let a = NSAlert()
                a.messageText = "A world is still training"
                a.informativeText = "Quitting stops it. What it learned so far is saved, and you can continue from there."
                a.addButton(withTitle: "Stop and Quit")
                a.addButton(withTitle: "Cancel")
                guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            }
            guard app.training.isActive || app.player.holdsGraphics else { return .terminateNow }
            Task {
                await app.player.stop()
                await app.player.waitUntilClosed()
                await app.training.stopAndWait(timeout: 60)
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.player.stopNow() }
    }
}

struct WorldTrainerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppModel.shared

    var body: some Scene {
        Window("WorldTrainer", id: "main") {
            RootView(app: app)
                // A world opened from Finder. (Handled here, not in the app delegate: this way SwiftUI
                // also opens the window when the app wasn't running.)
                .onOpenURL { u in
                    guard u.pathExtension == WorldPackage.fileExtension else { return }
                    Task { if let w = await app.worlds.open(u) { app.edit(w, section: .general) } }
                }
        }
            .defaultSize(width: 1280, height: 860)
            .commands { AppCommands(app: app) }
    }
}

struct AppCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New World…") { app.tab = .worlds; app.newWorld = NewWorldRequest() }.keyboardShortcut("n")
                .disabled(app.tab == .play && app.player.isActive)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { app.tab = .settings }.keyboardShortcut(",")
        }
        CommandGroup(before: .sidebar) {
            ForEach(Array(AppTab.allCases.enumerated()), id: \.element) { i, t in
                Button(t.title) { app.tab = t }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: [.command, .option])
            }
            Divider()
        }
        CommandMenu("Play") {
            let p = app.player, st = app.settings.stored
            // While playing, ShortcutMonitor takes these keys first; the menu shows what they are.
            ForEach(PlayCommand.allCases) { c in
                Button(title(c, p)) { if c == .startStop { app.tab = .play }; p.perform(c) }
                    .keyboardShortcut(st[keyPath: c.path].menuShortcut)
                    .disabled(c == .startStop ? !p.isActive && p.blocked != nil : !(p.isPlaying || p.isPaused) || !(app.tab == .play || p.inWindow))
                if c == .pause || c == .rewind { Divider() }
            }
        }
    }

    private func title(_ c: PlayCommand, _ p: PlayController) -> String {
        switch c {
        case .startStop: p.isActive ? "Stop Playing" : "Start Playing"
        case .pause: p.isPaused ? "Resume" : "Pause"
        case .restart: "Restart"
        case .rewind: "Go Back 5 Seconds"
        case .saveMoment: "Save This Moment"
        case .record: p.isRecording ? "Stop Recording" : "Record Your Play"
        case .quality: "Next Picture Quality"
        case .keys: p.settings.stored.showsKeys ? "Hide On-Screen Keys" : "Show On-Screen Keys"
        }
    }
}

extension Hotkey {
    /// How a menu shows it (nil for keys and mouse buttons a menu can't have).
    var menuShortcut: KeyboardShortcut? {
        guard mouseButton == nil, hasModifiers, let k = KeyCatalog.byKeyCode[keyCode] else { return nil }
        let special: [String: KeyEquivalent] = ["left": .leftArrow, "right": .rightArrow, "up": .upArrow, "down": .downArrow, "return": .return,
                                                "space": .space, "escape": .escape, "delete": .delete, "tab": .tab, "home": .home, "end": .end, "pageup": .pageUp, "pagedown": .pageDown]
        guard let key = special[k.id] ?? k.character.map({ KeyEquivalent($0) }) else { return nil }
        var m = EventModifiers()
        if command { m.insert(.command) }; if shift { m.insert(.shift) }; if option { m.insert(.option) }; if control { m.insert(.control) }
        return KeyboardShortcut(key, modifiers: m)
    }
}

/// Headless check used by scripts: the app runs and reaches its training engine.
enum SmokeTest {
    static func runAndExit() -> Never {
        let c = NSXPCConnection(serviceName: EngineXPC.serviceName)
        c.remoteObjectInterface = NSXPCInterface(with: EngineServiceProtocol.self)
        c.setCodeSigningRequirement(EngineXPC.serviceRequirement)
        c.resume()
        let done = DispatchSemaphore(value: 0)
        var ok = false
        let proxy = c.remoteObjectProxyWithErrorHandler { e in
            print("engine error: \(e)")
            done.signal()
        } as? EngineServiceProtocol
        proxy?.ping { s in
            print("engine: " + s)
            ok = !s.isEmpty
            done.signal()
        }
        _ = done.wait(timeout: .now() + 60)
        exit(ok ? 0 : 1)
    }
}
