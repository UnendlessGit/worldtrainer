import AppKit
import AVFoundation
import Foundation
import WTCore
import WTMedia

extension WorldPackage {
    public func moments() -> [SavedMoment] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: momentsURL, includingPropertiesForKeys: nil)) ?? []
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return dirs.compactMap { (try? Data(contentsOf: $0.appendingPathComponent("moment.json"))).flatMap { try? d.decode(SavedMoment.self, from: $0) } }.sorted { $0.date > $1.date }
    }
    public func momentFolder(_ m: SavedMoment) -> URL { momentsURL.appendingPathComponent(m.id.uuidString, isDirectory: true) }
    public func momentImage(_ m: SavedMoment) -> URL { momentFolder(m).appendingPathComponent("image.jpg") }
}

/// Pictures of moments in recordings, for choosing where to start.
public enum StartPictures {
    public static func image(recording: URL, seconds: Double, maxWidth: CGFloat = 480) async -> CGImage? {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: recording.appendingPathComponent(RecordingPackage.video)))
        g.maximumSize = CGSize(width: maxWidth, height: maxWidth)
        g.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 4); g.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 4)
        return try? await g.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }
}
