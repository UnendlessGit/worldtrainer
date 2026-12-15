import Foundation

public struct CheckpointInfo: Codable, Hashable, Sendable, Identifiable {
    public var name: String
    public var step: Int
    public var date: Date
    /// Held-out score when it was saved (lower is better).
    public var heldOut: Double?
    /// false while a pretrained world is still "Learning the game": it plays like the untrained
    /// model until "Practising long play" has begun. nil or true = plays what it learned.
    public var playable: Bool?
    public var id: String { name }
    public init(name: String, step: Int, date: Date = Date(), heldOut: Double? = nil, playable: Bool? = nil) {
        self.name = name; self.step = step; self.date = date; self.heldOut = heldOut; self.playable = playable
    }
    public var isBest: Bool { name == WorldPackage.best }
}

/// A clip of the world playing held-out controls, made during training.
public struct WorldPreview: Hashable, Sendable, Identifiable {
    public var step: Int
    /// Real footage on the left, the world on the right.
    public var video: URL
    public var image: URL
    public var id: Int { step }
}

/// A world on disk (`<name>.wtworld`):
/// - `world.json`                      ``WorldDefinition``
/// - `checkpoints/<name>/`             `weights.safetensors`, `optimizer.safetensors`, `info.json`
/// - `picture.safetensors`             the fine-tuned picture decoder (optional)
/// - `training-log.jsonl`              ``WorldLogLine`` per update
/// - `previews/<step>.mp4`, `.jpg`     side-by-side clips made while training
/// - `moments/<id>/`                   saved moments you can play from
public struct WorldPackage: Hashable, Sendable {
    public static let fileExtension = "wtworld"
    public static let best = "best"
    public let url: URL
    public init(url: URL) { self.url = url }

    public var definitionURL: URL { url.appendingPathComponent("world.json") }
    public var checkpointsURL: URL { url.appendingPathComponent("checkpoints", isDirectory: true) }
    public var pictureURL: URL { url.appendingPathComponent("picture.safetensors") }
    public var logURL: URL { url.appendingPathComponent("training-log.jsonl") }
    public var previewsURL: URL { url.appendingPathComponent("previews", isDirectory: true) }
    public var momentsURL: URL { url.appendingPathComponent("moments", isDirectory: true) }
    public func checkpoint(_ name: String) -> URL { checkpointsURL.appendingPathComponent(name, isDirectory: true) }
    public func weights(_ name: String) -> URL { checkpoint(name).appendingPathComponent("weights.safetensors") }
    public func optimizer(_ name: String) -> URL { checkpoint(name).appendingPathComponent("optimizer.safetensors") }

    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601; return e }()
    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public func read() throws -> WorldDefinition { try Self.decoder.decode(WorldDefinition.self, from: Data(contentsOf: definitionURL)) }
    public func write(_ d: WorldDefinition) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Self.encoder.encode(d).write(to: definitionURL, options: .atomic)
    }

    /// Newest first, the best one at the top.
    public func checkpoints() -> [CheckpointInfo] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: checkpointsURL, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return dirs.compactMap { d -> CheckpointInfo? in
            guard FileManager.default.fileExists(atPath: d.appendingPathComponent("weights.safetensors").path),
                  let data = try? Data(contentsOf: d.appendingPathComponent("info.json")) else { return nil }
            return try? Self.decoder.decode(CheckpointInfo.self, from: data)
        }.sorted { $0.isBest != $1.isBest ? $0.isBest : $0.step > $1.step }
    }
    public func writeInfo(_ i: CheckpointInfo) throws { try Self.encoder.encode(i).write(to: checkpoint(i.name).appendingPathComponent("info.json"), options: .atomic) }

    /// The checkpoint Play and new runs use: the chosen one, else the best, else the newest.
    public func playCheckpoint(_ d: WorldDefinition) -> CheckpointInfo? {
        let all = checkpoints()
        return all.first { $0.name == d.playsCheckpoint } ?? all.first
    }

    public func previews() -> [WorldPreview] {
        let files = (try? FileManager.default.contentsOfDirectory(at: previewsURL, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "mp4" }.compactMap { f in
            Int(f.deletingPathExtension().lastPathComponent).map { WorldPreview(step: $0, video: f, image: f.deletingPathExtension().appendingPathExtension("jpg")) }
        }.sorted { $0.step > $1.step }
    }

    public func log() -> [WorldLogLine] {
        guard let s = try? String(contentsOf: logURL, encoding: .utf8) else { return [] }
        let d = TrainingJSON.decoder()
        return s.split(separator: "\n").compactMap { try? d.decode(WorldLogLine.self, from: Data($0.utf8)) }
    }
}
