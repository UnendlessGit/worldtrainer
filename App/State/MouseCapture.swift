import AppKit

/// Ties the mouse to the game: the pointer is hidden and stays put while its movement goes to the
/// world. Every way out (Esc, stop, an error, losing focus, quitting) ends in `release()`, which is
/// safe to call any number of times.
@MainActor
final class MouseCapture {
    static let shared = MouseCapture()
    private(set) var isOn = false
    private var observers: [NSObjectProtocol] = []
    private var onRelease: (() -> Void)?

    /// `centre` is in screen points with a top-left origin: the pointer waits there, over the picture.
    func capture(at centre: CGPoint?, onRelease: @escaping () -> Void) {
        guard !isOn else { return }
        isOn = true
        self.onRelease = onRelease
        if let centre { CGWarpMouseCursorPosition(centre) }
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        let c = NotificationCenter.default
        for n in [NSApplication.didResignActiveNotification, NSApplication.willTerminateNotification, NSApplication.didHideNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification, NSWindow.didMiniaturizeNotification] {
            observers.append(c.addObserver(forName: n, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.release() }
            })
        }
    }

    func release() {
        guard isOn else { return }
        isOn = false
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        let f = onRelease; onRelease = nil
        f?()
    }
}
