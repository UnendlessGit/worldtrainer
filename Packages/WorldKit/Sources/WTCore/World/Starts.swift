import Foundation

/// Where a play session begins: a moment in a real recording, or a moment saved while playing.
public enum StartMoment: Hashable, Sendable, Codable {
    case recording(URL, seconds: Double)
    case saved(URL)
}

/// A moment saved while playing (`moments/<id>/`: `state.safetensors`, `moment.json`, `image.jpg`).
public struct SavedMoment: Codable, Hashable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    public var date = Date()
    public var checkpoint: String?
    /// Seconds played when it was saved.
    public var playedSeconds: Double
    public init(name: String, checkpoint: String?, playedSeconds: Double) { self.name = name; self.checkpoint = checkpoint; self.playedSeconds = playedSeconds }
}

/// Downloads a world engine needs, with where they come from and their licences.
public struct PretrainedFile: Sendable, Hashable, Identifiable {
    public let name: String, url: URL, bytes: Int64, licence: String
    public var id: String { name }
    public static let waypoint = PretrainedFile(name: "waypoint-1.5-360p.safetensors",
        url: URL(string: "https://huggingface.co/Overworld/Waypoint-1.5-1B-360P/resolve/main/model.safetensors")!, bytes: 3_721_694_304, licence: "Apache 2.0")
    public static let codec = PretrainedFile(name: "taehv-1.5.safetensors",
        url: URL(string: "https://huggingface.co/Overworld/Waypoint-1.5-1B/resolve/main/vae/diffusion_pytorch_model.safetensors")!, bytes: 22_755_856, licence: "MIT")
    public static func needed(for e: WorldEngine) -> [PretrainedFile] { e == .waypoint ? [.waypoint, .codec] : [.codec] }
}
