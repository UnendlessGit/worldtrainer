import CoreVideo
import Foundation
import WTCore

/// How much time the world takes over each picture.
public enum PlayQuality: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case full, balanced, fast
    public var id: String { rawValue }
    public var title: String { switch self { case .full: "Careful"; case .balanced: "Balanced"; case .fast: "Fast" } }
    public var steps: Int { switch self { case .full: 4; case .balanced: 3; case .fast: 2 } }
}

public struct PlayOptions: Codable, Hashable, Sendable {
    /// Worlds practise with three steps, so that is what they play best and in real time.
    public var quality = PlayQuality.balanced
    /// Draws an in-between picture for every frame, doubling the frame rate on screen.
    public var smoothMotion = false
    /// Sharper full-size picture (MetalFX).
    public var upscales = true
    public var mouseSensitivity = 1.0
    /// nil = a different world every time.
    public var seed: UInt64?
    public init() {}
}

public struct PlayStats: Hashable, Sendable {
    /// Pictures the world drew per second (before smoothing).
    public var fps = 0.0
    /// 1 = the world runs at real speed; below 1 it plays in slow motion.
    public var speed = 1.0
    public var chunkMilliseconds = 0.0
    /// From a key press to the first picture that can show it, on average: the wait for the next
    /// chunk to begin (half a chunk) plus the time it takes to draw.
    public var delayMilliseconds = 0.0
    public var playedSeconds = 0.0
    public init() {}
}

public enum PlayPhase: Hashable, Sendable {
    case idle
    case loading(String)
    case playing, paused
    case failed(String)
    public var isActive: Bool { switch self { case .loading, .playing, .paused: true; default: false } }
}

/// Keyboard and mouse state, fed by the game view (any thread) and read by the world once per chunk.
public final class PlayInput: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [Int: UInt64] = [:]
    /// Held time (ns) of buttons let go since the last read.
    private var tapped: [Int: UInt64] = [:]
    private var dx = 0.0, dy = 0.0, scroll = 0.0
    private var lastRead = HostClock.now()
    /// Every event, for recording play (same format as AgentTrainer's recordings).
    public var onEvent: ((InputEventRecord) -> Void)?
    public init() {}

    private func set(_ b: Int, _ down: Bool) {
        let now = HostClock.now()
        lock.withLock {
            if down { if held[b] == nil { held[b] = now } }
            else if let t = held.removeValue(forKey: b) { tapped[b, default: 0] += now - max(t, lastRead) }
        }
    }
    private func send(_ kind: InputEventKind, flags: UInt8 = 0, code: UInt16 = 0, dx: Double = 0, dy: Double = 0) {
        onEvent?(InputEventRecord(timeNs: Int64(HostClock.now()), kind: kind, flags: flags, code: code, dx: Float(dx), dy: Float(dy)))
    }
    public func key(_ code: UInt16, down: Bool) {
        guard let b = ControlMap.index(keyCode: code) else { return }
        set(b, down); send(down ? .keyDown : .keyUp, code: code)
    }
    public func modifier(_ code: UInt16, down: Bool) {
        guard let b = ControlMap.index(keyCode: code) else { return }
        set(b, down); send(.flagsChanged, flags: down ? 2 : 0, code: code)
    }
    /// `number`: 0 left, 1 right, 2 middle, 3 back, 4 forward.
    public func button(_ number: UInt16, down: Bool) {
        guard let b = ControlMap.mouseButton[number] else { return }
        set(b, down); send(down ? .buttonDown : .buttonUp, code: number)
    }
    /// Points, y down.
    public func moveMouse(dx x: Double, dy y: Double) { lock.withLock { dx += x; dy += y }; send(.mouseMove, dx: x, dy: y) }
    public func scroll(lines: Double) { lock.withLock { scroll += lines }; send(.scroll, dy: lines) }
    /// Lets go of everything (the window lost focus, or play paused). A recording gets the releases too,
    /// or it would hold those keys until their next press.
    public func releaseAll() {
        let down: [Int] = lock.withLock { let d = held.keys.sorted(); held = [:]; tapped = [:]; dx = 0; dy = 0; scroll = 0; return d }
        let now = Int64(HostClock.now())
        for b in down { if let e = Self.event(b, down: false, at: now) { onEvent?(e) } }
    }
    /// Buttons down right now (virtual-key codes), for the on-screen keys.
    public var heldButtons: Set<Int> { lock.withLock { Set(held.keys) } }

    /// Everything down right now, as events at time 0 (for a recording that starts mid-press).
    var heldEvents: [InputEventRecord] {
        heldButtons.sorted().compactMap { Self.event($0, down: true, at: 0) }
    }
    private static func event(_ b: Int, down: Bool, at t: Int64) -> InputEventRecord? {
        if let n = ControlMap.mouseButton.first(where: { $0.value == b })?.key { return InputEventRecord(timeNs: t, kind: down ? .buttonDown : .buttonUp, code: n) }
        guard let k = ControlMap.keyID[b].flatMap({ KeyCatalog.info($0) }) else { return nil }
        return k.category == .modifier ? InputEventRecord(timeNs: t, kind: .flagsChanged, flags: down ? 2 : 0, code: k.keyCode) : InputEventRecord(timeNs: t, kind: down ? .keyDown : .keyUp, code: k.keyCode)
    }

    /// Controls for the next chunk. A button that is down counts as held for all of it, so the world
    /// answers right away; one tapped since the last read counts for as long as it was held.
    func read(spanSeconds: Double, sensitivity: Double) -> ControlVector {
        lock.withLock {
            let now = HostClock.now()
            var c = ControlVector()
            for (b, t) in tapped { c.buttons[b] = min(1, max(0.08, Float(Double(t) / 1e9 / spanSeconds))) }
            for b in held.keys { c.buttons[b] = 1 }
            // movement per chunk, even when a read covers more or less time than one chunk
            let k = spanSeconds / max(0.02, Double(now - lastRead) / 1e9)
            c.dx = Float(dx * sensitivity * min(k, 2)); c.dy = Float(dy * sensitivity * min(k, 2)); c.scroll = Float(scroll)
            tapped = [:]; dx = 0; dy = 0; scroll = 0; lastRead = now
            return c
        }
    }
}

public enum PlayRecordingKind: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// A video file.
    case video
    /// An AgentTrainer recording (video + keyboard and mouse), usable for training.
    case recording
    public var id: String { rawValue }
}
