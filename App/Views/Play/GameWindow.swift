import AppKit

/// The world in a window like any game's: a normal title bar with the world's name, the picture and
/// nothing else. Other apps can choose it as their target, so AgentTrainer's agents can play here.
@MainActor
final class GameWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    var onClose: () -> Void = {}
    var onResize: (Double) -> Void = { _ in }
    private let game: GameNSView
    private var aspect: Double
    private var closing = false
    /// The bar of a game's window in the recordings. New apps get a taller one from macOS, so this
    /// window draws its own bar behind the usual buttons and title.
    static let barHeight = 28.0
    private static let smallest = 320.0
    static var pretendsToBeInFront = false

    init(player: PlayController, title: String, aspect: Double, width: Double) {
        self.aspect = aspect
        game = GameNSView(player: player, place: .window)
        let room = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 860)
        let size = Self.size(width: width, aspect: aspect, room: room)
        let w = BarWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window = w
        super.init()
        w.title = title
        w.isReleasedWhenClosed = false
        w.backgroundColor = .black
        w.appearance = NSAppearance(named: .darkAqua)
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.acceptsMouseMovedEvents = true
        w.tabbingMode = .disallowed
        w.minSize = Self.size(width: Self.smallest, aspect: aspect, room: room)
        game.aspect = aspect
        let content = Content(game: game)
        w.contentView = content
        w.initialFirstResponder = game
        w.delegate = self
        w.center()
        w.placeBar()
    }

    /// The asked width with its picture and the bar, or as much as the screen has room for.
    private static func size(width: Double, aspect: Double, room: NSSize) -> NSSize {
        let w = min(max(smallest, width), room.width, (room.height - barHeight) * aspect).rounded()
        return NSSize(width: w, height: (w / aspect).rounded() + barHeight)
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(game)
    }

    func setAspect(_ a: Double) {
        aspect = a
        game.aspect = a
        let room = window.screen?.visibleFrame.size ?? window.frame.size, old = window.frame
        window.minSize = Self.size(width: Self.smallest, aspect: a, room: room)
        guard !window.styleMask.contains(.fullScreen) else { return }
        let s = Self.size(width: old.width, aspect: a, room: room)
        window.setFrame(NSRect(x: old.minX, y: old.maxY - s.height, width: s.width, height: s.height), display: true)
    }

    func close() {
        closing = true
        game.detach()
        window.close()
    }

    // MARK: The picture's shape is kept

    func windowWillResize(_ sender: NSWindow, to s: NSSize) -> NSSize {
        guard !sender.styleMask.contains(.fullScreen) else { return s }
        let now = sender.frame.size
        // Dragging the bottom edge alone changes the height; anything else goes by the width.
        let w = abs(s.width - now.width) < 0.5 ? (s.height - Self.barHeight) * aspect : s.width
        return Self.size(width: w, aspect: aspect, room: NSSize(width: 100_000, height: 100_000))
    }

    func windowWillUseStandardFrame(_ window: NSWindow, defaultFrame f: NSRect) -> NSRect {
        let s = Self.size(width: f.width, aspect: aspect, room: f.size)
        return NSRect(x: f.midX - s.width / 2, y: f.maxY - s.height, width: s.width, height: s.height)
    }

    func windowDidEndLiveResize(_ notification: Notification) { if !window.styleMask.contains(.fullScreen) { onResize(window.frame.width) } }
    func windowWillClose(_ notification: Notification) { if !closing { onClose() } }

    /// Keeps the buttons and the title in a 28-point bar; macOS puts them back on every layout.
    private final class BarWindow: NSWindow {
        func placeBar() {
            guard !styleMask.contains(.fullScreen), let close = standardWindowButton(.closeButton), let bar = close.superview, let box = bar.superview, let theme = box.superview else { return }
            let h = GameWindow.barHeight
            let f = NSRect(x: 0, y: theme.bounds.height - h, width: theme.bounds.width, height: h)
            if box.frame != f { box.frame = f }
            for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap(standardWindowButton) {
                let y = ((bar.bounds.height - b.frame.height) / 2).rounded()
                if b.frame.minY != y { b.setFrameOrigin(NSPoint(x: b.frame.minX, y: y)) }
            }
        }
        /// Self-tests can't always bring the window to the front (an alert on screen is enough).
        override var isKeyWindow: Bool { super.isKeyWindow || GameWindow.pretendsToBeInFront }
        override func layoutIfNeeded() { super.layoutIfNeeded(); placeBar() }
    }

    /// The bar's colour on top, the picture below it.
    private final class Content: NSView {
        private let game: GameNSView, bar = NSView()
        init(game: GameNSView) {
            self.game = game
            super.init(frame: .zero)
            wantsLayer = true
            bar.wantsLayer = true
            bar.layer?.backgroundColor = NSColor(srgbRed: 0.16, green: 0.16, blue: 0.17, alpha: 1).cgColor
            addSubview(bar); addSubview(game)
        }
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func layout() {
            super.layout()
            // In full screen the bar hides by itself and the picture has the whole screen.
            let h = window?.styleMask.contains(.fullScreen) == true ? 0 : GameWindow.barHeight
            bar.frame = NSRect(x: 0, y: 0, width: bounds.width, height: h)
            game.frame = NSRect(x: 0, y: h, width: bounds.width, height: max(0, bounds.height - h))
        }
    }
}
