import AppKit
import Foundation
import Observation
import WTCore
import WTRuntime

/// A shortcut inside WorldTrainer: any key or mouse button, with any modifiers (or none).
struct Hotkey: Codable, Hashable {
    var keyCode: UInt16
    var command = false, shift = false, option = false, control = false
    /// A mouse button instead of a key (2 middle, 3+ side buttons); nil = the key.
    var mouseButton: Int?

    init(keyCode: UInt16, command: Bool = false, shift: Bool = false, option: Bool = false, control: Bool = false, mouseButton: Int? = nil) {
        self.keyCode = keyCode; self.command = command; self.shift = shift; self.option = option; self.control = control; self.mouseButton = mouseButton
    }

    init(_ e: NSEvent) {
        let f = e.modifierFlags
        let button = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(e.type)
        self.init(keyCode: button ? 0 : e.keyCode, command: f.contains(.command), shift: f.contains(.shift), option: f.contains(.option),
                  control: f.contains(.control), mouseButton: button ? e.buttonNumber : nil)
    }

    var hasModifiers: Bool { command || shift || option || control }

    var display: String {
        var s = ""
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        if let b = mouseButton { return (s.isEmpty ? "" : s + " ") + Self.buttonName(b) }
        let symbols: [UInt16: String] = [0x24: "↩", 0x33: "⌫", 0x30: "⇥", 0x31: "Space"]
        return s + (symbols[keyCode] ?? KeyCatalog.byKeyCode[keyCode]?.label.uppercased() ?? "#\(keyCode)")
    }

    static func buttonName(_ b: Int) -> String {
        switch b {
        case 0: "Left Click"
        case 1: "Right Click"
        case 2: "Middle Click"
        default: "Mouse \(b + 1)"
        }
    }
}

/// What a shortcut does.
enum PlayCommand: String, CaseIterable, Identifiable {
    case startStop, pause, restart, rewind, saveMoment, record, quality, keys
    var id: String { rawValue }
    var title: String {
        switch self {
        case .startStop: "Start / stop playing"
        case .pause: "Pause / resume"
        case .restart: "Restart from where you began"
        case .rewind: "Go back 5 seconds"
        case .saveMoment: "Save this moment"
        case .record: "Start / stop recording your play"
        case .quality: "Next picture quality"
        case .keys: "Show / hide the on-screen keys"
        }
    }
    var path: WritableKeyPath<StoredSettings, Hotkey> {
        switch self {
        case .startStop: \.startStopHotkey
        case .pause: \.pauseHotkey
        case .restart: \.restartHotkey
        case .rewind: \.rewindHotkey
        case .saveMoment: \.saveMomentHotkey
        case .record: \.recordHotkey
        case .quality: \.qualityHotkey
        case .keys: \.keysHotkey
        }
    }
}

struct StoredSettings: Codable {
    /// nil = AgentTrainer's own Library, wherever it keeps it.
    var libraryRoot: String?
    var worldsRoot: String?
    var cacheRoot: String?

    var startStopHotkey = Hotkey(keyCode: 0x24, command: true) // ⌘Return
    var pauseHotkey = Hotkey(keyCode: 0x23, command: true) // ⌘P
    var restartHotkey = Hotkey(keyCode: 0x0F, command: true) // ⌘R
    var rewindHotkey = Hotkey(keyCode: 0x7B, command: true) // ⌘←
    var saveMomentHotkey = Hotkey(keyCode: 0x01, command: true) // ⌘S
    var recordHotkey = Hotkey(keyCode: 0x0F, command: true, shift: true) // ⇧⌘R
    var qualityHotkey = Hotkey(keyCode: 0x0B, command: true) // ⌘B
    var keysHotkey = Hotkey(keyCode: 0x28, command: true) // ⌘K

    /// Graphics memory training may use.
    var trainingMemoryGB = StoredSettings.defaultTrainingMemoryGB
    var pausesTrainingWhilePlaying = true

    /// Play options as chosen (the quality is kept apart: until it is chosen, play follows
    /// `PlayOptions`' own default, which can change with the player).
    private var playOptions = PlayOptions()
    private var chosenQuality: PlayQuality?
    var play: PlayOptions {
        get { var o = playOptions; o.quality = chosenQuality ?? PlayOptions().quality; return o }
        set { if newValue.quality != play.quality { chosenQuality = newValue.quality }; playOptions = newValue }
    }
    /// On-screen keys while playing.
    var showsKeys = true
    var recordKind = PlayRecordingKind.video
    /// Play opens as a window of its own, which other apps (AgentTrainer) can play in.
    var playsInWindow = false
    /// How wide that window was last, in points.
    var gameWindowWidth = 1148.0
    /// Where play is saved (nil = the defaults in `AppSettings`).
    var videoFolder: String?
    var recordingFolder: String?

    /// 26 GB on a 36 GB Mac: leaves about a quarter to macOS and everything else.
    static var defaultTrainingMemoryGB: Double {
        let gb = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
        return max(8, (gb * 0.72).rounded())
    }

    func isDuplicate(_ c: PlayCommand) -> Bool { PlayCommand.allCases.filter { self[keyPath: $0.path] == self[keyPath: c.path] }.count > 1 }

    /// Decodes saved settings on top of the defaults, so settings added in later versions (and any
    /// that fail to decode) fall back to their defaults instead of resetting everything.
    static func decodeMerging(_ data: Data) -> StoredSettings? {
        guard let saved = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let defaultsData = try? JSONEncoder().encode(StoredSettings()),
              var merged = try? JSONSerialization.jsonObject(with: defaultsData) as? [String: Any] else { return nil }
        for (k, v) in saved { merged[k] = v }
        if let d = try? JSONSerialization.data(withJSONObject: merged), let s = try? JSONDecoder().decode(StoredSettings.self, from: d) { return s }
        // A bad value: keep the default for each key that doesn't decode.
        guard let defaults = try? JSONSerialization.jsonObject(with: defaultsData) as? [String: Any] else { return nil }
        var result = defaults
        for (k, v) in saved {
            var trial = defaults
            trial[k] = v
            if let d = try? JSONSerialization.data(withJSONObject: trial), (try? JSONDecoder().decode(StoredSettings.self, from: d)) != nil { result[k] = v }
        }
        guard let d = try? JSONSerialization.data(withJSONObject: result) else { return nil }
        return try? JSONDecoder().decode(StoredSettings.self, from: d)
    }
}

/// App-wide preferences, persisted in UserDefaults.
@MainActor @Observable
final class AppSettings {
    var stored: StoredSettings { didSet { save() } }
    /// Snapshot copies of the app never change the user's settings.
    @ObservationIgnored private let persists = !LaunchMode.isHeadless

    init() {
        stored = UserDefaults.standard.data(forKey: "settings").flatMap(StoredSettings.decodeMerging) ?? StoredSettings()
    }

    private func save() {
        guard persists else { return }
        if let d = try? JSONEncoder().encode(stored) { UserDefaults.standard.set(d, forKey: "settings") }
    }

    var paths: AppPaths {
        let std = AppPaths.standard
        func dir(_ s: String?) -> URL? { s.map { URL(fileURLWithPath: $0, isDirectory: true) } }
        return AppPaths(libraryRoot: dir(stored.libraryRoot) ?? Self.agentTrainerLibrary, worldsRoot: dir(stored.worldsRoot) ?? std.worldsRoot,
                        cacheRoot: dir(stored.cacheRoot) ?? std.cacheRoot, pretrainedRoot: dir(LaunchMode.isHeadless ? LaunchMode.value("--pretrained-root") : nil) ?? std.pretrainedRoot)
    }

    /// AgentTrainer's Library, also when it was moved in AgentTrainer's settings (read only).
    static var agentTrainerLibrary: URL {
        let d = UserDefaults(suiteName: WorldTrainerInfo.agentTrainerBundleIdentifier)?.data(forKey: "settings")
        if let d, let s = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let p = s["libraryRoot"] as? String {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        return AppPaths.standard.libraryRoot
    }

    // MARK: Where play is saved

    static let recordingFolderName = "WorldTrainer"
    var videoFolder: URL {
        stored.videoFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0].appendingPathComponent("WorldTrainer", isDirectory: true)
    }
    /// Its own folder in the Library, so made-up play never mixes with real footage.
    var recordingFolder: URL {
        stored.recordingFolder.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? paths.libraryRoot.appendingPathComponent(Self.recordingFolderName, isDirectory: true)
    }
    func folder(for k: PlayRecordingKind) -> URL { k == .video ? videoFolder : recordingFolder }
}

/// How this copy of the app was started.
enum LaunchMode {
    static let isSnapshot = CommandLine.arguments.contains("--ui-snapshot")
    static let isHeadless = isSnapshot || CommandLine.arguments.contains { $0.hasPrefix("--selftest") }
    static func value(_ flag: String) -> String? {
        let a = CommandLine.arguments
        guard let i = a.firstIndex(of: flag), i + 1 < a.count else { return nil }
        return a[i + 1]
    }
    static func has(_ flag: String) -> Bool { CommandLine.arguments.contains(flag) }
}
