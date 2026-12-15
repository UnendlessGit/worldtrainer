import SwiftUI
import WTCore

enum SettingsSection: String, CaseIterable {
    case storage = "Storage", downloads = "Downloads", performance = "Performance", shortcuts = "Shortcuts", about = "About"
    var symbol: String {
        switch self {
        case .storage: "externaldrive"
        case .downloads: "arrow.down.circle"
        case .performance: "gauge.with.dots.needle.67percent"
        case .shortcuts: "command"
        case .about: "info.circle"
        }
    }
}

struct SettingsView: View {
    @Bindable var app: AppModel
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(SettingsSection.allCases, id: \.self) { s in
                    let on = app.settingsSection == s
                    Button { withAnimation(Theme.spring) { app.settingsSection = s } } label: {
                        HStack(spacing: 10) {
                            Image(systemName: s.symbol).font(.system(size: 13)).frame(width: 18)
                            Text(s.rawValue).font(Theme.font(14, on ? .semibold : .medium))
                            Spacer()
                        }
                        .foregroundStyle(on ? Theme.text : Theme.muted)
                        .padding(.horizontal, 12).frame(height: 38)
                        .background {
                            if on { RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.raised).matchedGeometryEffect(id: "sel", in: ns) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 28)
            .frame(width: 240)
            .riseIn()
            Rectangle().fill(Theme.hairline).frame(width: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text(app.settingsSection.rawValue).displayStyle(42)
                    VStack(alignment: .leading, spacing: 18) { content }.frame(maxWidth: 720, alignment: .leading)
                }
                .id(app.settingsSection)
                .transition(.opacity.combined(with: .offset(y: 8)))
                .padding(.horizontal, 52).padding(.vertical, 32)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.never)
            .animation(Theme.spring, value: app.settingsSection)
        }
        .onAppear { app.downloads.refresh() }
    }

    @ViewBuilder
    private var content: some View {
        @Bindable var settings = app.settings
        switch app.settingsSection {
        case .storage: storage
        case .downloads:
            Rows(footer: "Saved in \(app.downloads.root.tildePath). Downloads can be paused, and go on where they stopped even after a restart. Nothing is ever uploaded.") {
                ForEach(app.downloads.items) { DownloadRow(app: app, item: $0, canDelete: true) }
            }
        case .performance:
            Rows(footer: "\(SystemInfo.chipName) · \(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GB unified memory · \(ProcessInfo.processInfo.activeProcessorCount) CPU cores") {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledSlider(title: "Memory for training", value: $settings.stored.trainingMemoryGB, range: 8 ... max(16, Double(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) - 4), step: 1, format: { "\(Int($0)) GB" })
                    Text("The most the training engine may use. Too high and macOS slows everything down; too low and training gets slower. Counts from the next run.").font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Toggle(isOn: $settings.stored.pausesTrainingWhilePlaying) { Row(title: "Pause training while I play", detail: "Both need the graphics chip. Training goes on by itself when you stop playing.") }
            }
            .toggleStyle(.oled)
        case .shortcuts:
            Rows(footer: "They work in the Play tab, while WorldTrainer is in front. Click one, then press any key or mouse button with ⌘ ⌥ ⌃ ⇧. Esc lets go of the mouse, then pauses; ⌥⌘1 to ⌥⌘5 switch tabs.") {
                ForEach(PlayCommand.allCases) { c in HotkeyRow(command: c, settings: settings) }
            }
            if PlayCommand.allCases.contains(where: { settings.stored[keyPath: $0.path] != StoredSettings()[keyPath: $0.path] }) {
                Button("Back to the defaults") { for c in PlayCommand.allCases { settings.stored[keyPath: c.path] = StoredSettings()[keyPath: c.path] } }.buttonStyle(.atSmall)
            }
        case .about: about
        }
    }

    // MARK: Storage

    @ViewBuilder private var storage: some View {
        @Bindable var settings = app.settings
        let lib = app.library
        Rows(title: "Library", footer: "WorldTrainer only reads the Library. Recordings are made, renamed and deleted in AgentTrainer. The one thing WorldTrainer can add is your own play, if you record it as an AgentTrainer recording.") {
            PathRow(title: settings.stored.libraryRoot == nil ? "AgentTrainer's Library" : "Your own folder", url: settings.paths.libraryRoot) { settings.stored.libraryRoot = $0.path; app.applyStorageRoots() }
            Row(title: "In it now") {
                if lib.missing {
                    Text("The folder isn't there").font(Theme.font(13)).foregroundStyle(Theme.warning)
                } else { value(lib.loaded ? "\(lib.all.count.formatted()) recordings · \(lib.totalSeconds.durationText)" : "Reading…") }
            }
            if settings.stored.libraryRoot != nil {
                Row(title: "Use AgentTrainer's Library", detail: AppSettings.agentTrainerLibrary.tildePath) {
                    Button("Use") { settings.stored.libraryRoot = nil; app.applyStorageRoots() }.buttonStyle(.atSmallPrimary)
                }
            }
        }
        Rows(title: "Worlds", footer: "Changing a location doesn't move existing files; move them in Finder to keep them.") {
            PathRow(title: "Worlds and checkpoints", url: settings.paths.worldsRoot, locked: busy) { settings.stored.worldsRoot = $0.path; app.applyStorageRoots() }
            PathRow(title: "Prepared recordings", url: settings.paths.cacheRoot, locked: busy) { settings.stored.cacheRoot = $0.path; app.applyStorageRoots() }
            CacheRow(cacheRoot: settings.paths.latentsRoot, inUse: app.training.isActive)
            if settings.stored.worldsRoot != nil || settings.stored.cacheRoot != nil {
                Row(title: "Default locations") {
                    Button("Reset") { settings.stored.worldsRoot = nil; settings.stored.cacheRoot = nil; app.applyStorageRoots() }.buttonStyle(.atSmall).disabled(busy)
                }
            }
        }
    }

    private var busy: Bool { app.training.isActive || app.player.isActive }

    // MARK: About

    @ViewBuilder private var about: some View {
        Rows {
            Row(title: "Version") { value(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–") }
            Row(title: "Bundle ID") { value(Bundle.main.bundleIdentifier ?? "–") }
            Row(title: "Runs on") { value("This Mac only, nothing is uploaded") }
        }
        Rows(title: "Made with") {
            Row(title: "Waypoint 1.5", detail: "The pretrained world model, by Overworld") { value("Apache 2.0") }
            Row(title: "TAEHV", detail: "Turns pictures into what the models work with, and back") { value("MIT") }
            Row(title: "MLX", detail: "Runs and trains the models on Apple Silicon, by Apple") { value("MIT") }
        }
    }

    private func value(_ s: String) -> some View { Text(s).font(Theme.font(13)).monospacedDigit().foregroundStyle(Theme.text2) }
}

struct PathRow: View {
    let title: String
    let url: URL
    var locked = false
    let choose: (URL) -> Void
    var body: some View {
        Row(title: title, detail: url.tildePath) {
            HStack(spacing: 8) {
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
                    panel.directoryURL = url
                    if panel.runModal() == .OK, let u = panel.url { choose(u) }
                }
                .buttonStyle(.atSmall).disabled(locked).help(locked ? "Stop training and playing first." : "")
                Button { NSWorkspace.shared.activateFileViewerSelecting([url]) } label: { Image(systemName: "folder") }.buttonStyle(.atSmall).help("Show in Finder").accessibilityLabel("Show in Finder")
            }
            .fixedSize()
        }
    }
}

/// Click, then press the new shortcut: any key or mouse button with ⌘ ⌥ ⌃ ⇧. A plain click cancels.
struct HotkeyRow: View {
    let command: PlayCommand
    @Bindable var settings: AppSettings
    @State private var recording = false
    @State private var monitor: Any?

    private var hotkey: Hotkey { settings.stored[keyPath: command.path] }
    private var conflict: Bool { settings.stored.isDuplicate(command) }

    var body: some View {
        Row(title: command.title, detail: detail) {
            Button { recording ? stop() : start() } label: {
                Text(recording ? "Press a key…" : hotkey.display).font(Theme.font(13, .semibold)).tracking(recording ? 0 : 1).frame(minWidth: 110)
                    .foregroundStyle(recording ? Color.black : conflict ? Theme.warning : Theme.text)
            }
            .buttonStyle(ATButtonStyle(kind: recording ? .primary : .secondary, height: 32))
            .animation(Theme.snappy, value: recording)
        }
        .onDisappear { stop() }
    }

    private var detail: String? {
        if recording { return "Hold ⌘, ⌥ or ⌃ with a key, or press an extra mouse button. Click to cancel." }
        return conflict ? "Another shortcut uses this too." : nil
    }

    private func start() {
        recording = true
        ShortcutMonitor.shared.paused = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { e in
            if e.type == .leftMouseDown || e.type == .rightMouseDown { stop(); return e }
            let h = Hotkey(e)
            // A bare key would be taken away from the game.
            guard h.mouseButton != nil || h.command || h.option || h.control else { if e.keyCode == 0x35 { stop() } else { NSSound.beep() }; return nil }
            settings.stored[keyPath: command.path] = h
            stop()
            return nil
        }
    }

    private func stop() {
        guard recording else { return }
        recording = false
        ShortcutMonitor.shared.paused = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }
}

/// How big the prepared recordings are, and a button to empty them. Recordings are never touched;
/// whatever is needed is made again the next time a world trains.
struct CacheRow: View {
    /// WorldTrainer's own folder inside the chosen one, so clearing never touches anything else there.
    let cacheRoot: URL
    /// Training reads the cache: clearing waits until it finishes.
    var inUse = false
    @State private var bytes: Int64?
    @State private var clearing = false
    @State private var confirm = false
    var body: some View {
        Row(title: bytes.map { "Space used: \($0 == 0 ? "none" : $0.bytesText)" } ?? "Space used", detail: "Recordings turned into what training reads. Made again when needed; your recordings are never touched.") {
            Button(clearing ? "Clearing…" : "Clear") { confirm = true }
                .buttonStyle(.atSmallDestructive)
                .disabled(clearing || (bytes ?? 0) == 0 || inUse)
                .help(inUse ? "Training uses it now. Clear it when training is finished." : "Delete the prepared recordings")
        }
        .confirmationDialog("Clear the prepared recordings?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { clear() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Frees \((bytes ?? 0).bytesText). The next training run prepares its recordings again, which takes a while.") }
        .task(id: cacheRoot) { bytes = await DiskUsage.bytes(cacheRoot) }
    }

    private func clear() {
        clearing = true
        let root = cacheRoot
        Task {
            await Task.detached {
                for u in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: u) }
            }.value
            bytes = await DiskUsage.bytes(root)
            clearing = false
        }
    }
}
