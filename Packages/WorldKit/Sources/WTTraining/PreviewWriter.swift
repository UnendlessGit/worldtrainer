import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import MLX
import WTCore

/// Writes the side-by-side clips shown while training: the real recording left, the world right.
enum PreviewWriter {
    /// `real`, `made`: RGB frames [n, H, W, 3] in 0…1.
    static func write(real: MLXArray, made: MLXArray, fps: Double, aspect: Double, step: Int, to package: WorldPackage) throws {
        let n = min(real.dim(0), made.dim(0)), H = real.dim(1), W = real.dim(2)
        let h = 400, w = Int((Double(h) * aspect).rounded()) & ~1, gap = 8, total = w * 2 + gap
        try FileManager.default.createDirectory(at: package.previewsURL, withIntermediateDirectories: true)
        let url = package.previewsURL.appendingPathComponent("\(step).mp4"), tmp = package.previewsURL.appendingPathComponent(".\(step).mp4")
        try? FileManager.default.removeItem(at: tmp)
        func bytes(_ x: MLXArray) -> [UInt8] {
            let u = (clip(x[0 ..< n].asType(.float32), min: 0, max: 1) * 255 + 0.5).asType(.uint8)
            return concatenated([u, MLXArray.full([n, H, W, 1], values: MLXArray(UInt8(255)))], axis: -1).asArray(UInt8.self)
        }
        let a = bytes(real), b = bytes(made), space = CGColorSpace(name: CGColorSpace.sRGB)!
        func image(_ x: [UInt8], _ i: Int) -> CGImage {
            let d = Data(x[i * H * W * 4 ..< (i + 1) * H * W * 4])
            return CGImage(width: W, height: H, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: W * 4, space: space,
                           bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: CGDataProvider(data: d as CFData)!, decode: nil, shouldInterpolate: true, intent: .defaultIntent)!
        }
        let writer = try AVAssetWriter(outputURL: tmp, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: total & ~1, AVVideoHeightKey: h,
                                                                          AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000]])
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                                                                                            kCVPixelBufferWidthKey as String: total & ~1, kCVPixelBufferHeightKey as String: h])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        for i in 0 ..< n {
            while !input.isReadyForMoreMediaData { usleep(1000) }
            var pb: CVPixelBuffer?
            guard let pool = ad.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb) == kCVReturnSuccess, let pb else { continue }
            CVPixelBufferLockBaseAddress(pb, [])
            if let c = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: total & ~1, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                c.setFillColor(CGColor(gray: 0, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: total, height: h))
                c.interpolationQuality = .high
                c.draw(image(a, i), in: CGRect(x: 0, y: 0, width: w, height: h)); c.draw(image(b, i), in: CGRect(x: w + gap, y: 0, width: w, height: h))
                if i == n / 2, let still = c.makeImage(), let d = CGImageDestinationCreateWithURL(package.previewsURL.appendingPathComponent("\(step).jpg") as CFURL, "public.jpeg" as CFString, 1, nil) {
                    CGImageDestinationAddImage(d, still, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary); CGImageDestinationFinalize(d)
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])
            ad.append(pb, withPresentationTime: CMTime(value: CMTimeValue(Double(i) / fps * 60000), timescale: 60000))
        }
        input.markAsFinished()
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        sem.wait()
        if let e = writer.error { throw e }
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
    }
}
