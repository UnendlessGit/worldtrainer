import Foundation
import WTCore

/// How a world sees a recording: the crop, the clock and the controls, the same everywhere
/// (preparing data, starting play, comparing with the real thing).
public struct RecordingView {
    public let url: URL
    public let meta: RecordingMeta
    public let annotations: RecordingAnnotations
    public let events: [InputEventRecord]
    public let crop: PictureCrop
    /// First and last frame, in recording time.
    public let first: Double, last: Double
    public let picture: PictureSettings

    public init(_ url: URL, picture: PictureSettings) throws {
        self.url = url; self.picture = picture
        meta = try RecordingIO.readMeta(url)
        annotations = RecordingIO.readAnnotations(url)
        let frames = BinaryRecords.decodeFrames(try Data(contentsOf: url.appendingPathComponent(RecordingPackage.frames)))
        events = (try? RecordingIO.readTrainingEvents(url, meta: meta)) ?? []
        guard let a = frames.first, let b = frames.last, b.timeNs > a.timeNs else { throw MediaError.noVideo(meta.name) }
        first = Double(a.timeNs) / 1e9; last = Double(b.timeNs) / 1e9
        crop = picture.crop(for: url)
    }

    /// Width ÷ height of the part of the picture the world learns.
    public var aspect: Double {
        Double(meta.captureWidth) * (1 - crop.left - crop.right) / max(1, Double(meta.captureHeight) * (1 - crop.top - crop.bottom))
    }
    public func chunks(from start: Double, framesPerChunk n: Int) -> Int { max(0, Int((last - start) * picture.fps) / n) }
    public func controls(from start: Double, chunks: Int, framesPerChunk n: Int) -> [ControlVector] {
        ControlTimeline.build(events: events, start: start, fps: picture.fps, framesPerChunk: n, chunks: chunks, lag: Self.lag(framesPerChunk: n))
    }
    /// How many frames behind its input the codec shows: 3 for chunks of 4, none when each frame is coded alone.
    public static func lag(framesPerChunk n: Int) -> Int { n - 1 }
    public func isLeftOut(from a: Double, to b: Double) -> Bool { annotations.excluded.contains { $0.start < b && $0.end > a } }

    /// Frames at the world's size and rate, masks painted black.
    public func frames(from start: Double, width: Int, height: Int, body: (Int, UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        let boxes = picture.masks.map { m in
            (x0: max(0, Int(m.x * Double(width))), y0: max(0, Int(m.y * Double(height))),
             x1: min(width, Int(((m.x + m.width) * Double(width)).rounded(.up))), y1: min(height, Int(((m.y + m.height) * Double(height)).rounded(.up))))
        }.filter { $0.x1 > $0.x0 && $0.y1 > $0.y0 }
        var copy = [UInt8]()
        try FrameExtractor(width: width, height: height).extract(url, fps: picture.fps, start: start, crop: crop) { i, px in
            guard !boxes.isEmpty else { return try body(i, px) }
            copy = Array(px)
            for b in boxes { for y in b.y0 ..< b.y1 { for k in (y * width + b.x0) * 3 ..< (y * width + b.x1) * 3 { copy[k] = 0 } } }
            return try copy.withUnsafeBufferPointer { try body(i, $0) }
        }
    }
}

extension PictureSettings {
    public func crop(for recording: URL) -> PictureCrop {
        var c = findsTitleBar ? TitleBarFinder.crop(for: recording) : .none
        let h = 1 - c.top
        c.top += cropTop * h; c.bottom = cropBottom * h; c.left = cropLeft; c.right = cropRight
        return c
    }
}
