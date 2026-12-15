import AppKit
import SwiftUI
import WTCore

/// Shows the world's pictures and sends it the keyboard and mouse.
struct GameView: NSViewRepresentable {
    let player: PlayController
    let aspect: Double
    /// The pointer moved (to show the overlay).
    let onMove: () -> Void

    func makeNSView(context: Context) -> GameNSView { GameNSView(player: player, place: .app) }
    func updateNSView(_ v: GameNSView, context: Context) { v.aspect = aspect; v.onMove = onMove }
    static func dismantleNSView(_ v: GameNSView, coordinator: ()) { v.detach() }
}

/// Pictures only, for the real footage while comparing.
struct PictureView: NSViewRepresentable {
    let frames: FrameSink
    let aspect: Double

    final class Screen: NSView {
        let picture = PictureLayer()
        var aspect = 1.6 { didSet { if aspect != oldValue { needsLayout = true } } }
        override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.addSublayer(picture) }
        required init?(coder: NSCoder) { fatalError() }
        override func layout() { super.layout(); picture.fit(in: bounds, aspect: aspect) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Screen { let s = Screen(); frames.attach(s.picture); return s }
    func updateNSView(_ v: Screen, context: Context) { v.aspect = aspect }
}

/// The layer the world's pictures go into, with every implicit animation off.
final class PictureLayer: CALayer {
    override init() {
        super.init()
        contentsGravity = .resize
        magnificationFilter = .linear
        minificationFilter = .linear
        isOpaque = true
        backgroundColor = .black
        actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    /// As large as the shape allows. A pixel of rounding isn't worth a black line.
    func fit(in b: CGRect, aspect: Double) {
        guard b.width > 0, b.height > 0, aspect > 0 else { return }
        var s = CGSize(width: b.width, height: b.width / aspect)
        if s.height > b.height { s = CGSize(width: b.height * aspect, height: b.height) }
        if b.width - s.width < 3, b.height - s.height < 3 { s = b.size }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = CGRect(x: (b.width - s.width) / 2, y: (b.height - s.height) / 2, width: s.width, height: s.height).integral
        CATransaction.commit()
    }
}

final class GameNSView: NSView {
    /// Inside the app's window, with the overlay around it, or in a window of its own, where other
    /// apps may send the keys and the mouse.
    enum Place { case app, window }
    private let place: Place
    private let player: PlayController
    private let picture = PictureLayer()
    private var observers: [NSObjectProtocol] = []
    private var monitor: Any?
    /// Keys and buttons sent down and not yet up, so a release always matches a press.
    private var down = Set<UInt16>(), buttonsDown = Set<Int>()
    var onMove: () -> Void = {}
    var aspect = 1.6 { didSet { if aspect != oldValue { needsLayout = true } } }

    init(player: PlayController, place: Place) {
        self.player = player
        self.place = place
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.addSublayer(picture)
        player.frames.attach(picture)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { GameWindow.pretendsToBeInFront }

    override func layout() {
        super.layout()
        picture.fit(in: bounds, aspect: aspect)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
        guard let w = window else { return }
        w.makeFirstResponder(self)
        w.acceptsMouseMovedEvents = true
        // Losing focus lets go of everything: no key may stay held in the world.
        for n in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: n == NSWindow.didResignKeyNotification ? w : nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.letGo() }
            })
        }
        // A world nobody can see waits. (Its own window stops it when closed, and keeps going behind
        // others, because something else may be playing.)
        if place == .app { for n in [NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: n, object: w, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.player.pause() }
            })
        } }
        // Movement and releases are followed for the whole app: with the pointer held still, events
        // can belong to whatever lies under it.
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseUp, .rightMouseUp, .otherMouseUp, .keyUp]) { [weak self] e in
                self?.follow(e) ?? e
            }
        }
    }

    func detach() {
        letGo()
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        observers.forEach(NotificationCenter.default.removeObserver); observers = []
    }

    private func letGo() { down = []; buttonsDown = []; player.letGo() }

    /// Marked by the app that made it, as AgentTrainer marks everything its agents do.
    private static func isAgents(_ e: NSEvent) -> Bool { e.cgEvent.map { $0.getIntegerValueField(.eventSourceUserData) != 0 } ?? false }
    /// Made by any app instead of coming from the keyboard or mouse. (Tools that remap a mouse or
    /// keyboard do this too, so Esc never goes by it.)
    private static func isPosted(_ e: NSEvent) -> Bool { isAgents(e) || e.cgEvent.map { $0.getIntegerValueField(.eventSourceUnixProcessID) != 0 } ?? false }

    /// In its own window the mouse counts as soon as it is over the picture, held or not.
    private func pointsHere(_ e: NSEvent) -> Bool {
        guard place == .window, let w = window, w.isKeyWindow, e.window === w || e.window == nil else { return false }
        let p = e.window == nil ? w.convertPoint(fromScreen: e.locationInWindow) : e.locationInWindow
        return bounds.contains(convert(p, from: nil))
    }

    private var live: Bool { player.isPlaying }
    private var captured: Bool { MouseCapture.shared.isOn }

    private func follow(_ e: NSEvent) -> NSEvent? {
        switch e.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if captured {
                if live { player.session?.input.moveMouse(dx: e.deltaX, dy: e.deltaY) }
                return nil
            }
            if pointsHere(e) { if live { player.session?.input.moveMouse(dx: e.deltaX, dy: e.deltaY) } }
            else if e.window === window { onMove() }
            return e
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard buttonsDown.remove(e.buttonNumber) != nil else { return e }
            player.session?.input.button(UInt16(e.buttonNumber), down: false)
            return captured ? nil : e
        case .keyUp:
            // AppKit keeps key-ups from views while ⌘ is down; this one always sees them.
            if down.remove(e.keyCode) != nil { player.session?.input.key(e.keyCode, down: false) }
            return e
        default: return e
        }
    }

    // MARK: Keys

    override func keyDown(with e: NSEvent) {
        // Esc belongs to you: it frees the mouse and pauses. One sent by an agent is a key like any other.
        if e.keyCode == 0x35, !(place == .window && Self.isAgents(e)) { if !e.isARepeat { player.escape() }; return }
        // ⌘ combinations are for the app and macOS, never for the world.
        guard !e.modifierFlags.contains(.command) else { return super.keyDown(with: e) }
        guard live else {
            if e.keyCode == 0x31, player.isPaused, !e.isARepeat, !(place == .window && Self.isAgents(e)) { player.resume() }
            return
        }
        guard !e.isARepeat else { return }
        down.insert(e.keyCode)
        player.session?.input.key(e.keyCode, down: true)
    }

    override func keyUp(with e: NSEvent) {} // see `follow`

    override func flagsChanged(with e: NSEvent) {
        let bits: [UInt16: NSEvent.ModifierFlags] = [0x38: .shift, 0x3C: .shift, 0x3B: .control, 0x3E: .control, 0x3A: .option, 0x3D: .option]
        if e.modifierFlags.contains(.command), e.keyCode == 0x37 || e.keyCode == 0x36 {
            // A shortcut is coming: nothing stays pressed behind it.
            down = []; buttonsDown = []
            player.session?.input.releaseAll()
            return
        }
        guard live, let flag = bits[e.keyCode] else { return }
        // Left and right share a flag: with one still held, the other's release shows in the device bits.
        let device: [UInt16: UInt] = [0x38: 0x2, 0x3C: 0x4, 0x3B: 0x1, 0x3E: 0x2000, 0x3A: 0x20, 0x3D: 0x40]
        let raw = e.modifierFlags.rawValue, anyDevice = raw & 0x206F != 0
        let isDown = e.modifierFlags.contains(flag) && (!anyDevice || raw & (device[e.keyCode] ?? 0) != 0)
        player.session?.input.modifier(e.keyCode, down: isDown)
    }

    // MARK: Mouse

    private func press(_ e: NSEvent) {
        window?.makeFirstResponder(self)
        let posted = place == .window && Self.isPosted(e)
        if player.isPaused, !(place == .window && Self.isAgents(e)) { player.resume(); if player.usesMouse { player.capture(centre: centre) }; return }
        guard live, !player.comparing else { return }
        if place == .window {
            // Here every click counts. Yours also takes the mouse, so you can turn without running out
            // of screen; an agent's doesn't, or it would take the pointer away from you.
            if !captured, player.usesMouse, !posted { player.capture(centre: centre) }
        } else if !captured, player.usesMouse {
            // The click that takes the mouse isn't a click in the game.
            player.capture(centre: centre)
            return
        }
        buttonsDown.insert(e.buttonNumber)
        player.session?.input.button(UInt16(e.buttonNumber), down: true)
    }

    override func mouseDown(with e: NSEvent) { press(e) }
    override func rightMouseDown(with e: NSEvent) { press(e) }
    override func otherMouseDown(with e: NSEvent) { press(e) }

    override func scrollWheel(with e: NSEvent) {
        guard live, captured || !player.usesMouse || pointsHere(e) else { return }
        // The same unit AgentTrainer records: lines, up positive.
        let lines = e.cgEvent?.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) ?? Double(e.deltaY)
        if lines != 0 { player.session?.input.scroll(lines: lines) }
    }

    /// The middle of the picture in global points, top-left origin.
    private var centre: CGPoint? {
        guard let w = window, let screen = NSScreen.screens.first else { return nil }
        let p = w.convertPoint(toScreen: convert(CGPoint(x: bounds.midX, y: bounds.midY), to: nil))
        return CGPoint(x: p.x, y: screen.frame.maxY - p.y)
    }
}
