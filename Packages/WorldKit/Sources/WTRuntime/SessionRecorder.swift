import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import WTCore

/// Saves play as a video, or as an AgentTrainer recording: the same package its recorder writes,
/// with your inputs lined up to the pictures you saw. Time is the world's own, so a world that
/// runs a little slower than the game still saves at the game's speed.
final class SessionRecorder {
    private let kind: PlayRecordingKind, fps: Double, width: Int, height: Int
    let url: URL
    private let writer: AVAssetWriter, input: AVAssetWriterInput, adaptor: AVAssetWriterInputPixelBufferAdaptor
    private let queue = DispatchQueue(label: "worldtrainer.session-recorder", qos: .userInitiated)
    private var frames = Data(), events = Data(), count = 0, eventCount = 0
    private var lastHost: UInt64 = 0
    private var pending: [InputEventRecord] = []
    private let lock = NSLock()
    private var thumbnail: CGImage?
    private var meta: RecordingMeta
    /// Something is wrong and recording should end now: what to tell the player. Comes at most once.
    var onTrouble: ((String) -> Void)?
    private var troubled = false
    private static let leastSpace: Int64 = 500 << 20

    init(kind: PlayRecordingKind, folder: URL, name: String, fps: Double, width: Int, height: Int, worldName: String, appVersion: String, held: [InputEventRecord]) throws {
        self.kind = kind; self.fps = fps; self.width = width; self.height = height
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: ".")
        let ext = kind == .video ? "mp4" : RecordingPackage.fileExtension
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var u = folder.appendingPathComponent(safe).appendingPathExtension(ext), n = 2
        while FileManager.default.fileExists(atPath: u.path) { u = folder.appendingPathComponent("\(safe) \(n)").appendingPathExtension(ext); n += 1 }
        url = u
        if kind == .recording { try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        writer = try AVAssetWriter(outputURL: kind == .video ? u : u.appendingPathComponent(RecordingPackage.video), fileType: kind == .video ? .mp4 : .mov)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: Int(Double(width * height) * fps * 0.22), AVVideoExpectedSourceFrameRateKey: Int(fps),
                                              AVVideoMaxKeyFrameIntervalKey: Int(fps * 2), AVVideoAllowFrameReorderingKey: false],
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        var inputs = InputCaptureOptions()
        inputs.onlyWhenTargetFocused = true
        meta = RecordingMeta(name: u.deletingPathExtension().lastPathComponent, appVersion: appVersion,
                             target: CaptureTargetInfo(kind: .window, appBundleID: WorldTrainerInfo.bundleIdentifier, appName: WorldTrainerInfo.appName, title: worldName),
                             captureWidth: width, captureHeight: height, sourceRect: CodableRect(x: 0, y: 0, width: Double(width), height: Double(height)),
                             captureFPS: Int(fps.rounded()), showsCursor: false, input: inputs, task: "", tags: ["generated"])
        // Keys already down when recording starts count as pressed from its first moment.
        if kind == .recording { for e in held { events.append(BinaryRecords.encode(e)); eventCount += 1 } }
    }

    func add(_ e: InputEventRecord) { guard kind == .recording else { return }; lock.withLock { pending.append(e) } }

    /// A picture that just went on screen.
    func add(_ pb: CVPixelBuffer) {
        let host = HostClock.now()
        lock.lock()
        let k = count
        count += 1
        // Inputs since the previous picture belong between it and this one, on the world's clock;
        // those before the first picture happen at its very start.
        let a = Double(max(0, k - 1)) / fps, gap = Double(max(1, host - lastHost))
        for var e in pending {
            let s = k == 0 ? 0 : min(1, max(0, (Double(e.timeNs) - Double(lastHost)) / gap))
            e.timeNs = Int64((a + s / fps) * 1e9)
            events.append(BinaryRecords.encode(e)); eventCount += 1
        }
        pending = []
        lastHost = host
        frames.append(BinaryRecords.encode(FrameRecord(index: UInt32(k), timeNs: Int64(Double(k) / fps * 1e9), hostNs: host)))
        lock.unlock()
        queue.async { [self] in
            let deadline = Date().addingTimeInterval(1)
            while !input.isReadyForMoreMediaData, writer.status == .writing, Date() < deadline { usleep(2000) }
            if writer.status != .writing { trouble("The recording stopped working: \(writer.error?.localizedDescription ?? "the video couldn't be written").") }
            else if k % 80 == 0, let free = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage, free > 0, free < Self.leastSpace {
                trouble("The disk is almost full, so recording stopped.")
            }
            if input.isReadyForMoreMediaData, writer.status == .writing { adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(Double(k) / fps * 60000), timescale: 60000)) }
            if thumbnail == nil, Double(k) > fps / 2 { thumbnail = Self.image(pb, maxWidth: 480) }
        }
    }

    private func trouble(_ m: String) { if !troubled { troubled = true; onTrouble?(m) } }

    /// Nothing half-written stays behind when it can't be saved.
    func finish() async throws -> URL {
        do { return try await save() } catch { try? FileManager.default.removeItem(at: url); throw error }
    }

    private func save() async throws -> URL {
        await withCheckedContinuation { c in queue.async { c.resume() } }
        input.markAsFinished()
        await writer.finishWriting()
        if let e = writer.error { throw e }
        guard kind == .recording else { return url }
        try frames.write(to: url.appendingPathComponent(RecordingPackage.frames)); try events.write(to: url.appendingPathComponent(RecordingPackage.events))
        meta.duration = Double(max(0, count - 1)) / fps; meta.frameCount = count; meta.eventCount = eventCount
        try RecordingIO.writeAnnotations(RecordingAnnotations(), to: url); try RecordingIO.writeMeta(meta, to: url)
        if let t = thumbnail { Self.writeJPEG(t, to: url.appendingPathComponent(RecordingPackage.thumbnail)) }
        return url
    }

    static func image(_ pb: CVPixelBuffer, maxWidth: Int) -> CGImage? {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb), space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let src = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: space, bitmapInfo: info)?.makeImage() else { return nil }
        let tw = min(w, maxWidth), th = h * tw / w
        guard let c = CGContext(data: nil, width: tw, height: th, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info) else { return nil }
        c.interpolationQuality = .high
        c.draw(src, in: CGRect(x: 0, y: 0, width: tw, height: th))
        return c.makeImage()
    }
    static func writeJPEG(_ image: CGImage, to url: URL) {
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(d)
    }
}
