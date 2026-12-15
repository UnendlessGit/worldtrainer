import Foundation

/// How a world is made.
public enum WorldEngine: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    /// Waypoint 1.5 (pretrained on 100,000 h of gameplay), fine-tuned on your recordings.
    case waypoint
    /// A smaller model that learns only from your recordings, one frame at a time.
    case scratch
    public var id: String { rawValue }
    public var title: String { self == .waypoint ? "Pretrained" : "From scratch" }
    public var detail: String {
        switch self {
        case .waypoint: "Waypoint 1.5, pretrained on 100,000 h of gameplay, then taught your game. Best picture and most stable."
        case .scratch: "A smaller model that learns only from your recordings. Answers keys on every frame."
        }
    }
    /// Frames the model draws at a time.
    public var framesPerChunk: Int { self == .waypoint ? 4 : 1 }
}

/// Which part of a recording's picture the world learns.
public struct PictureSettings: Codable, Hashable, Sendable {
    /// Cut the title bar and menu bar off by finding them in each recording.
    public var findsTitleBar = true
    /// Extra to cut off each side, as shares of the picture (after the title bar).
    public var cropTop = 0.0, cropLeft = 0.0, cropBottom = 0.0, cropRight = 0.0
    /// Parts painted black (chat, names), as shares of the cropped picture, top-left origin.
    public var masks: [CodableRect] = []
    /// Frames per second the world runs at. The pretrained model draws 16 in real time on an M3 Max.
    public var fps = 16.0
    public init() {}
    /// Changes whenever prepared training data must be made again.
    public var cacheKey: String {
        let m = masks.map { String(format: "%.3f,%.3f,%.3f,%.3f", $0.x, $0.y, $0.width, $0.height) }.joined(separator: ";")
        let s = String(format: "%d|%.4f|%.4f|%.4f|%.4f|%@|%g", findsTitleBar ? 1 : 0, cropTop, cropLeft, cropBottom, cropRight, m, fps)
        var h: UInt64 = 14695981039346656037
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return String(h, radix: 36)
    }
}

public struct WorldTraining: Codable, Hashable, Sendable {
    /// Training steps in one run. 0 = chosen from how much data there is.
    public var steps = 0
    public var learningRate = 1e-4
    /// Size of the low-rank update to the pretrained model (64 = standard, 256 = for lots of data).
    public var rank = 64
    /// Share of clips that reach far back in time, which teaches the world to remember places.
    public var longMemoryShare = 0.3
    /// Share of training spent learning from the world's own pictures, which keeps long play stable.
    public var selfPlayShare = 0.3
    /// Share of clips whose controls are hidden.
    public var controlDropout = 0.05
    /// Share of recordings held out to measure the world honestly.
    public var validationShare = 0.05
    public var validateEvery = 250
    public var previewEvery = 500
    /// Checkpoints kept besides the best one.
    public var keepCheckpoints = 3
    /// Fine-tune the part that draws the picture, for sharper roads, edges and text.
    public var sharpensPicture = true
    public init() {}

    /// Steps for `seconds` of recordings: enough passes to learn a small set, without endless hours on a big one.
    public static func automaticSteps(seconds: Double, clipSeconds: Double) -> Int {
        let clips = seconds / max(clipSeconds, 0.1)
        let passes = min(12, max(3, 60 / (seconds / 3600 + 1).squareRoot() / 6))
        return max(1000, min(40000, Int(clips * passes / 100) * 100))
    }
}

/// Size of a from-scratch world.
public struct ScratchArchitecture: Codable, Hashable, Sendable {
    public var dim = 640
    public var layers = 12
    public var heads = 10
    /// Frames it remembers.
    public var context = 32
    public init() {}
    public init(dim: Int, layers: Int, heads: Int, context: Int) { self.dim = dim; self.layers = layers; self.heads = heads; self.context = context }
}

public struct StartingWorld: Codable, Hashable, Sendable {
    public var worldID: UUID
    /// nil = the checkpoint that world plays with.
    public var checkpoint: String?
    public init(worldID: UUID, checkpoint: String? = nil) { self.worldID = worldID; self.checkpoint = checkpoint }
}

/// A control the recordings use, and how often.
public struct UsedControl: Codable, Hashable, Sendable, Identifiable {
    /// Virtual-key code (see ``ControlMap``).
    public var index: Int
    /// Share of the time it is held.
    public var share: Double
    public var id: Int { index }
    public init(index: Int, share: Double) { self.index = index; self.share = share }
}

/// What a world learned about its game while preparing the data. Play uses the same numbers.
public struct WorldFacts: Codable, Hashable, Sendable {
    /// Multiplies mouse movement (points per chunk) into the model's units.
    public var mouseScale: Float
    /// Width ÷ height of the real picture (the model works on a fixed 2:1 picture).
    public var aspect: Double
    public var controls: [UsedControl]
    public var usesMouse: Bool
    public var seconds: Double
    public var recordings: Int
    public init(mouseScale: Float, aspect: Double, controls: [UsedControl], usesMouse: Bool, seconds: Double, recordings: Int) {
        self.mouseScale = mouseScale; self.aspect = aspect; self.controls = controls; self.usesMouse = usesMouse; self.seconds = seconds; self.recordings = recordings
    }
}

public struct WorldDefinition: Codable, Hashable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    public var notes = ""
    public var createdAt = Date()
    public var formatVersion = WorldTrainerInfo.formatVersion
    public var engine: WorldEngine
    public var startFrom: StartingWorld?
    /// Library folders it learns from (paths inside the Library, "" = the Library's loose recordings).
    public var folders: [String] = []
    /// Recordings in those folders it leaves out.
    public var leftOut: Set<UUID> = []
    public var picture = PictureSettings()
    public var training = WorldTraining()
    public var scratch = ScratchArchitecture()
    public var facts: WorldFacts?
    /// Checkpoint Play uses (nil = best, else newest).
    public var playsCheckpoint: String?
    public init(name: String, engine: WorldEngine) { self.name = name; self.engine = engine }
    /// Seconds of game one training clip covers.
    public var clipSeconds: Double { engine == .waypoint ? 64 / picture.fps : Double(scratch.context) / picture.fps }
}
