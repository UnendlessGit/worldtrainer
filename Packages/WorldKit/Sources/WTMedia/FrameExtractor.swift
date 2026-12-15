import Accelerate
import AVFoundation
import CoreGraphics
import Foundation
import WTCore

/// The part of a captured frame that shows the game, as shares of the frame (top-left origin).
public struct PictureCrop: Codable, Hashable, Sendable {
    public var top = 0.0, left = 0.0, bottom = 0.0, right = 0.0
    public init(top: Double = 0, left: Double = 0, bottom: Double = 0, right: Double = 0) { self.top = top; self.left = left; self.bottom = bottom; self.right = right }
    public static let none = PictureCrop()
}

public enum MediaError: Error, LocalizedError {
    case noVideo(String), decode(String)
    public var errorDescription: String? {
        switch self {
        case .noVideo(let n): "“\(n)” has no readable video."
        case .decode(let m): "Couldn't decode the video: \(m)"
        }
    }
}

/// Decodes a recording once, start to end, and hands out frames on a fixed clock: for every tick
/// the latest frame that was on screen, cropped and scaled (Lanczos, antialiased) to `width`×`height` RGB.
public final class FrameExtractor {
    public let width: Int, height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }

    /// Calls `body(tick, rgb)` for ticks 0, 1, 2… at `start + tick / fps`. Return false to stop early.
    /// Consecutive ticks that show the same frame reuse the scaled picture.
    public func extract(_ recording: URL, fps: Double, start: Double = 0, crop: PictureCrop, body: (Int, UnsafeBufferPointer<UInt8>) throws -> Bool) throws {
        let name = recording.deletingPathExtension().lastPathComponent
        let asset = AVURLAsset(url: recording.appendingPathComponent(RecordingPackage.video))
        guard let track = asset.tracks(withMediaType: .video).first else { throw MediaError.noVideo(name) }
        let times = BinaryRecords.decodeFrames((try? Data(contentsOf: recording.appendingPathComponent(RecordingPackage.frames))) ?? Data()).map { Double($0.timeNs) / 1e9 }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        out.alwaysCopiesSampleData = false
        reader.add(out)
        // Frames carry their own times; the first frame's recording time ties them to the input events.
        let origin = times.first ?? 0, videoStart = Self.firstFrameTime(asset, track)
        if start - origin > 4 { reader.timeRange = CMTimeRange(start: CMTime(seconds: videoStart + start - origin - 0.3, preferredTimescale: 60000), duration: .positiveInfinity) }
        guard reader.startReading() else { throw MediaError.decode(reader.error?.localizedDescription ?? name) }
        var rgb = [UInt8](repeating: 0, count: width * height * 3)
        var bgra = [UInt8](repeating: 0, count: width * height * 4)
        var tick = 0, last = 0.0
        var pending: CVPixelBuffer?
        func emit(until t: Double) throws -> Bool {
            // every tick before `t` shows the pending frame
            var scaled = false
            while start + Double(tick) / fps < t - 1e-6 {
                guard let pb = pending else { tick += 1; continue }
                if !scaled { scale(pb, crop, &bgra, &rgb); scaled = true }
                if try !rgb.withUnsafeBufferPointer({ try body(tick, $0) }) { return false }
                tick += 1
            }
            return true
        }
        while let sb = out.copyNextSampleBuffer() {
            guard let pb = sb.imageBuffer else { continue }
            let t = origin + sb.presentationTimeStamp.seconds - videoStart
            last = t
            if pending == nil { while start + Double(tick) / fps < t - 1e-6 { tick += 1 } } // before the first frame
            if try !emit(until: t) { reader.cancelReading(); return }
            pending = pb
        }
        if reader.status == .failed { throw MediaError.decode(reader.error?.localizedDescription ?? name) }
        // the last frame stays up for one tick
        if pending != nil { _ = try emit(until: last + 0.5 / fps) }
    }

    /// Presentation time of the first picture in the file (parts split from a longer recording don't start at 0).
    private static func firstFrameTime(_ asset: AVAsset, _ track: AVAssetTrack) -> Double {
        guard let r = try? AVAssetReader(asset: asset) else { return 0 }
        let o = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        r.add(o)
        guard r.startReading() else { return 0 }
        defer { r.cancelReading() }
        while let sb = o.copyNextSampleBuffer() { if sb.numSamples > 0 { return sb.presentationTimeStamp.seconds } }
        return 0
    }

    private func scale(_ pb: CVPixelBuffer, _ c: PictureCrop, _ bgra: inout [UInt8], _ rgb: inout [UInt8]) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb)
        let x0 = Int((Double(w) * c.left).rounded()), y0 = Int((Double(h) * c.top).rounded())
        let cw = max(8, w - x0 - Int((Double(w) * c.right).rounded())), ch = max(8, h - y0 - Int((Double(h) * c.bottom).rounded()))
        var src = vImage_Buffer(data: CVPixelBufferGetBaseAddress(pb)! + y0 * row + x0 * 4, height: vImagePixelCount(ch), width: vImagePixelCount(cw), rowBytes: row)
        bgra.withUnsafeMutableBytes { d in
            var dst = vImage_Buffer(data: d.baseAddress!, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
            vImageScale_ARGB8888(&src, &dst, nil, vImage_Flags(kvImageHighQualityResampling))
            rgb.withUnsafeMutableBytes { r in
                var o = vImage_Buffer(data: r.baseAddress!, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 3)
                vImageConvert_BGRA8888toRGB888(&dst, &o, vImage_Flags(kvImageNoFlags))
            }
        }
    }
}

/// Finds the window's title bar (and the menu bar above it) by its traffic-light buttons, so
/// recordings of a display and of a window both end up showing just the game.
public enum TitleBarFinder {
    public static func crop(for recording: URL) -> PictureCrop {
        guard let meta = try? RecordingIO.readMeta(recording), meta.sourceRect.height > 0 else { return .none }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: recording.appendingPathComponent(RecordingPackage.video)))
        gen.requestedTimeToleranceBefore = .positiveInfinity
        gen.requestedTimeToleranceAfter = .positiveInfinity
        var found: [Double] = []
        for s in [0.1, 0.35, 0.6, 0.85] {
            guard let im = try? gen.copyCGImage(at: CMTime(seconds: meta.duration * s, preferredTimescale: 600), actualTime: nil) else { continue }
            // the bar ends 14 points below the buttons' centre
            if let y = lights(in: im, pointsTall: meta.sourceRect.height) { found.append(y + 14.5) }
            // while a window is being captured macOS covers its buttons with a purple pill
            else if meta.target.kind == .window, let y = flatBar(in: im, pointsTall: meta.sourceRect.height) { found.append(y + 0.5) }
        }
        guard found.count >= 2 else { return .none }
        return PictureCrop(top: min(0.12, found.sorted()[found.count / 2] / meta.sourceRect.height))
    }

    /// Bottom edge of a flat title bar at the very top, in points: the first row whose colour
    /// differs from the bar's across most of its width.
    static func flatBar(in im: CGImage, pointsTall: Double) -> Double? {
        let k = Double(im.height) / pointsTall
        let w = 256, h = min(im.height, Int(60 * k))
        guard h > 8, let part = im.cropping(to: CGRect(x: 0, y: 0, width: im.width, height: h)) else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        // the middle of the bar is empty (the title sits at the left)
        let cols = Array(stride(from: w / 4, to: w * 9 / 10, by: 2)), ref = max(2, Int(8 * k))
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) { let o = (y * w + x) * 4; return (Int(px[o]), Int(px[o + 1]), Int(px[o + 2])) }
        let c = rgb(w / 2, ref)
        func flat(_ y: Int) -> Double {
            Double(cols.filter { let p = rgb($0, y); return abs(p.0 - c.0) + abs(p.1 - c.1) + abs(p.2 - c.2) < 14 }.count) / Double(cols.count)
        }
        guard flat(ref) > 0.97, let edge = (ref ..< h).first(where: { flat($0) < 0.6 }) else { return nil }
        let pt = Double(edge) / k
        return pt > 20 && pt < 40 ? pt : nil
    }

    /// Centre of the red button, in points from the top, if red, yellow and green sit where macOS puts them.
    static func lights(in im: CGImage, pointsTall: Double) -> Double? {
        let k = Double(im.height) / pointsTall // pixels per point
        let w = min(im.width, Int(90 * k)), h = min(im.height, Int(75 * k))
        guard w > 8, h > 8, let part = im.cropping(to: CGRect(x: 0, y: 0, width: w, height: h)) else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        func centre(_ test: (Int, Int, Int) -> Bool) -> (Double, Double)? {
            var sx = 0.0, sy = 0.0, n = 0.0
            for y in 0 ..< h { for x in 0 ..< w {
                let o = (y * w + x) * 4
                if test(Int(px[o]), Int(px[o + 1]), Int(px[o + 2])) { sx += Double(x); sy += Double(y); n += 1 }
            } }
            return n >= max(4, 20 * k * k) ? (sx / n / k, sy / n / k) : nil
        }
        guard let r = centre({ $0 > 200 && $1 < 130 && $2 < 125 }), let g = centre({ $0 < 120 && $1 > 160 && $2 < 120 }) else { return nil }
        guard abs(r.1 - g.1) < 4, g.0 - r.0 > 25, g.0 - r.0 < 60, r.0 < 45 else { return nil }
        return r.1
    }
}
