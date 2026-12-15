import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Draws the picture halfway between two others (Apple's low-latency frame interpolation), which
/// doubles the frame rate on screen. The world draws several pictures at a time, so the in-between
/// ones are ready without waiting for anything.
final class SmoothMotion {
    private let width: Int, height: Int
    private let processor = VTFrameProcessor()
    private let pool: CVPixelBufferPool, outPool: CVPixelBufferPool
    private var transfer: VTPixelTransferSession?
    private var previous: CVPixelBuffer?
    private var time = 0

    init?(width: Int, height: Int) {
        self.width = width; self.height = height
        guard VTLowLatencyFrameInterpolationConfiguration.isSupported,
              let c = VTLowLatencyFrameInterpolationConfiguration(frameWidth: width, frameHeight: height, numberOfInterpolatedFrames: 1) else { return nil }
        func makePool(_ a: [String: Any]) -> CVPixelBufferPool? {
            var a = a
            a[kCVPixelBufferWidthKey as String] = width; a[kCVPixelBufferHeightKey as String] = height
            a[kCVPixelBufferIOSurfacePropertiesKey as String] = [:] as [String: Any]
            if let f = a[kCVPixelBufferPixelFormatTypeKey as String] as? [NSNumber] { a[kCVPixelBufferPixelFormatTypeKey as String] = f.first }
            var p: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, a as CFDictionary, &p)
            return p
        }
        guard let p = makePool(c.sourcePixelBufferAttributes), let o = makePool(c.destinationPixelBufferAttributes) else { return nil }
        pool = p; outPool = o
        do { try processor.startSession(configuration: c) } catch { return nil }
        VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &transfer)
    }
    deinit { processor.endSession() }

    /// Forgets the last picture (after a jump in time).
    func reset() { previous = nil }

    private func bgraBuffer(_ bytes: UnsafeRawPointer) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        guard let pb else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        let row = CVPixelBufferGetBytesPerRow(pb), base = CVPixelBufferGetBaseAddress(pb)!
        for y in 0 ..< height { memcpy(base + y * row, bytes + y * width * 4, width * 4) }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }

    /// `bgra`: one new picture. Returns the one between the last picture and this one, as BGRA bytes,
    /// or nil for the first picture.
    func between(_ bgra: UnsafeRawPointer) -> [UInt8]? {
        guard let transfer, let b = bgraBuffer(bgra) else { return nil }
        var cur: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &cur)
        guard let cur, VTPixelTransferSessionTransferImage(transfer, from: b, to: cur) == noErr else { return nil }
        defer { previous = cur; time += 1 }
        guard let last = previous else { return nil }
        var mid: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, outPool, &mid)
        func t(_ x: Double) -> CMTime { CMTime(value: CMTimeValue(x * 1000), timescale: 16000) }
        guard let mid, let src = VTFrameProcessorFrame(buffer: cur, presentationTimeStamp: t(Double(time))),
              let prev = VTFrameProcessorFrame(buffer: last, presentationTimeStamp: t(Double(time - 1))),
              let dst = VTFrameProcessorFrame(buffer: mid, presentationTimeStamp: t(Double(time) - 0.5)),
              let p = VTLowLatencyFrameInterpolationParameters(sourceFrame: src, previousFrame: prev, interpolationPhase: [0.5], destinationFrames: [dst]) else { return nil }
        let sem = DispatchSemaphore(value: 0)
        var failed = false
        processor.process(parameters: p) { _, e in failed = e != nil; sem.signal() }
        sem.wait()
        guard !failed, let out = bgraBuffer(bgra), VTPixelTransferSessionTransferImage(transfer, from: mid, to: out) == noErr else { return nil }
        CVPixelBufferLockBaseAddress(out, .readOnly); defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let row = CVPixelBufferGetBytesPerRow(out), base = CVPixelBufferGetBaseAddress(out)!
        var r = [UInt8](repeating: 255, count: width * height * 4)
        r.withUnsafeMutableBytes { d in for y in 0 ..< height { memcpy(d.baseAddress! + y * width * 4, base + y * row, width * 4) } }
        return r
    }
}

/// Developer check: how close in-between pictures come to the real ones of a 32 fps recording.
public enum SmoothMotionCheck {
    public static func run(frames f: [[UInt8]], width: Int, height: Int) {
        guard let s = SmoothMotion(width: width, height: height) else { print("not supported"); return }
        func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
            var e = 0.0, n = 0.0
            for i in a.indices where i % 4 != 3 { let d = Double(a[i]) - Double(b[i]); e += d * d; n += 1 }
            return 10 * log10(255 * 255 / max(1e-9, e / n))
        }
        var a = 0.0, b = 0.0, h = 0.0, n = 0.0, ms = 0.0
        for k in stride(from: 0, to: f.count - 2, by: 2) {
            s.reset()
            _ = f[k].withUnsafeBytes { s.between($0.baseAddress!) }
            let t = Date()
            guard let m = f[k + 2].withUnsafeBytes({ s.between($0.baseAddress!) }) else { print("failed at", k); return }
            ms += Date().timeIntervalSince(t) * 1000
            a += psnr(m, f[k + 1]); h += psnr(f[k], f[k + 1])
            b += psnr(zip(f[k], f[k + 2]).map { UInt8((Int($0) + Int($1)) / 2) }, f[k + 1]); n += 1
        }
        print(String(format: "in-between pictures: %.1f dB (repeating the last: %.1f, blending: %.1f), %.1f ms each", a / n, h / n, b / n, ms / n))
    }
}
