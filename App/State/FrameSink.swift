import AppKit
import CoreVideo
import QuartzCore

/// Puts the world's pictures on screen. Frames arrive on the world's own thread and go straight into
/// the layer there, so a busy main thread never delays a picture.
final class FrameSink: @unchecked Sendable {
    private let lock = NSLock()
    private weak var layer: CALayer?
    /// The pictures on screen and just before it, so their memory isn't reused while still shown.
    private var recent: [CVPixelBuffer] = []
    private var still: CGImage?
    private var isOpen = false
    /// Pictures shown since play started.
    private(set) var shown = 0

    func attach(_ l: CALayer) {
        lock.lock(); defer { lock.unlock() }
        layer = l
        put(recent.last.flatMap { CVPixelBufferGetIOSurface($0)?.takeUnretainedValue() } ?? still)
    }

    /// Pictures count only between `open` and `close`, so a world that is still closing never draws
    /// over the next one.
    func open() { lock.withLock { isOpen = true; shown = 0; recent = [] } }
    func close() { lock.withLock { isOpen = false; recent = [] } }

    func show(_ pb: CVPixelBuffer) {
        lock.lock(); defer { lock.unlock() }
        guard isOpen else { return }
        shown += 1
        recent.append(pb)
        if recent.count > 3 { recent.removeFirst() }
        guard let s = CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue() else { return }
        // Without a colour space the picture would look too vivid on a wide-colour display.
        if IOSurfaceCopyValue(s, kIOSurfaceColorSpace) == nil, let c = Self.sRGB { IOSurfaceSetValue(s, kIOSurfaceColorSpace, c) }
        put(s)
    }

    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)?.copyPropertyList()

    /// A picture to show before the first frame arrives (where play starts).
    func show(_ image: CGImage?) {
        lock.lock(); defer { lock.unlock() }
        still = image; recent = []
        put(image)
    }

    func clear() { show(nil as CGImage?) }
    var last: CVPixelBuffer? { lock.withLock { recent.last } }
    var hasFrames: Bool { lock.withLock { !recent.isEmpty } }

    private func put(_ contents: Any?) {
        guard let layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = contents
        CATransaction.commit()
        // Off the main thread nothing else commits the change.
        if !Thread.isMainThread { CATransaction.flush() }
    }
}
