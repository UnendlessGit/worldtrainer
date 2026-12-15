import Foundation

/// What was pressed while one chunk of frames played. Buttons use Windows virtual-key codes
/// (the layout Waypoint was pretrained with), each 0...1: the share of the time it was held, so a
/// quick tap and a long press are different things to the world.
public struct ControlVector: Hashable, Sendable {
    public static let buttonCount = 256
    /// buttons, mouse dx, mouse dy (points, y down), scroll lines (y up).
    public static let width = buttonCount + 3
    public var buttons = [Float](repeating: 0, count: buttonCount)
    public var dx: Float = 0
    public var dy: Float = 0
    public var scroll: Float = 0
    public init() {}
    public var values: [Float] { buttons + [dx, dy, scroll] }
    public init(values v: [Float]) {
        buttons = Array(v[0 ..< Self.buttonCount]); dx = v[256]; dy = v[257]; scroll = v[258]
    }
}

public enum ControlMap {
    /// AgentTrainer key id → Windows virtual-key code.
    public static let virtualKey: [String: Int] = {
        var m: [String: Int] = [
            "escape": 27, "delete": 8, "tab": 9, "return": 13, "space": 32, "capslock": 20,
            "shift": 16, "rshift": 161, "control": 17, "rcontrol": 163, "option": 18, "roption": 165, "command": 91, "rcommand": 92,
            "left": 37, "up": 38, "right": 39, "down": 40, "pageup": 33, "pagedown": 34, "end": 35, "home": 36, "forwarddelete": 46,
            "semicolon": 186, "equal": 187, "comma": 188, "minus": 189, "period": 190, "slash": 191, "grave": 192,
            "lbracket": 219, "backslash": 220, "rbracket": 221, "quote": 222, "fn": 255,
        ]
        for c in "abcdefghijklmnopqrstuvwxyz" { m[String(c)] = Int(c.asciiValue!) - 32 }
        for c in "0123456789" { m[String(c)] = Int(c.asciiValue!) }
        for i in 1 ... 12 { m["f\(i)"] = 111 + i }
        return m
    }()
    public static let keyID: [Int: String] = Dictionary(uniqueKeysWithValues: virtualKey.map { ($1, $0) })
    /// macOS mouse button number → virtual-key code (left, right, middle, back, forward).
    public static let mouseButton: [UInt16: Int] = [0: 1, 1: 2, 2: 4, 3: 5, 4: 6]
    public static func index(keyCode: UInt16) -> Int? { KeyCatalog.byKeyCode[keyCode].flatMap { virtualKey[$0.id] } }

    public static func label(_ index: Int) -> String {
        switch index {
        case 1: "Left click"
        case 2: "Right click"
        case 4: "Middle click"
        case 5: "Back button"
        case 6: "Forward button"
        default: keyID[index].flatMap { KeyCatalog.info($0)?.label } ?? "#\(index)"
        }
    }
}

/// Turns a recording's input events into one ``ControlVector`` per chunk of frames.
public enum ControlTimeline {
    /// Chunk `j` is made from frames `j·n ..< (j+1)·n` at `fps`, the first one at `start` seconds,
    /// and shows frames `lag` earlier (the video codec's output runs 3 frames behind its input).
    /// Its controls are the inputs since the last frame the previous chunk shows, up to the last
    /// one it shows itself: exactly the inputs whose effect you see in it.
    public static func build(events: [InputEventRecord], start firstFrame: Double, fps: Double, framesPerChunk n: Int, chunks: Int, lag: Int) -> [ControlVector] {
        let span = Double(n) / fps, start = firstFrame - Double(lag) / fps
        var out: [ControlVector] = []
        out.reserveCapacity(chunks)
        var held: [Int: Double] = [:] // button → time it went down
        var e = 0
        let first = start - 1 / fps
        func button(_ ev: InputEventRecord) -> (Int, Bool)? {
            switch ev.kind {
            case .keyDown: ControlMap.index(keyCode: ev.code).map { ($0, true) }
            case .keyUp: ControlMap.index(keyCode: ev.code).map { ($0, false) }
            case .flagsChanged: ControlMap.index(keyCode: ev.code).map { ($0, ev.flags & 2 != 0) }
            case .buttonDown: ControlMap.mouseButton[ev.code].map { ($0, true) }
            case .buttonUp: ControlMap.mouseButton[ev.code].map { ($0, false) }
            default: nil
            }
        }
        while e < events.count, Double(events[e].timeNs) / 1e9 <= first {
            if let (b, down) = button(events[e]) { if down { if held[b] == nil { held[b] = first } } else { held[b] = nil } }
            e += 1
        }
        for j in 0 ..< chunks {
            let a = first + Double(j) * span, z = a + span
            var c = ControlVector()
            while e < events.count, Double(events[e].timeNs) / 1e9 <= z {
                let ev = events[e], t = Double(ev.timeNs) / 1e9
                if let (b, down) = button(ev) {
                    if down { if held[b] == nil { held[b] = t } }
                    else if let s = held.removeValue(forKey: b) { c.buttons[b] += Float((t - max(s, a)) / span) }
                } else if ev.kind == .mouseMove { c.dx += ev.dx; c.dy += ev.dy }
                else if ev.kind == .scroll { c.scroll += ev.dy }
                e += 1
            }
            for (b, s) in held { c.buttons[b] += Float((z - max(s, a)) / span) }
            for (b, v) in c.buttons.enumerated() where v > 0 { c.buttons[b] = min(1, max(0.08, v)) }
            out.append(c)
        }
        return out
    }
}
