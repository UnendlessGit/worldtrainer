import Foundation

public enum WorldTrainerInfo {
    public static let appName = "WorldTrainer"
    public static let bundleIdentifier = "com.unendless.WorldTrainer"
    public static let engineBundleIdentifier = "com.unendless.WorldTrainer.Engine"
    public static let agentTrainerBundleIdentifier = "com.unendless.AgentTrainer"
    public static let formatVersion = 1
}

/// Where WorldTrainer keeps data. The Library is AgentTrainer's own folder (linked, never copied);
/// worlds, caches and downloads live in `~/Library/Application Support/WorldTrainer`.
public struct AppPaths: Sendable {
    public var libraryRoot: URL
    public var worldsRoot: URL
    public var cacheRoot: URL
    public var pretrainedRoot: URL

    static var support: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0] }
    public static var defaultBase: URL { support.appendingPathComponent("WorldTrainer", isDirectory: true) }
    public static var agentTrainerBase: URL { support.appendingPathComponent("AgentTrainer", isDirectory: true) }

    public static var standard: AppPaths {
        let b = defaultBase
        return AppPaths(libraryRoot: agentTrainerBase.appendingPathComponent("Library", isDirectory: true),
                        worldsRoot: b.appendingPathComponent("Worlds", isDirectory: true),
                        cacheRoot: b.appendingPathComponent("Cache", isDirectory: true),
                        pretrainedRoot: b.appendingPathComponent("Pretrained", isDirectory: true))
    }

    public init(libraryRoot: URL, worldsRoot: URL, cacheRoot: URL, pretrainedRoot: URL) {
        self.libraryRoot = libraryRoot; self.worldsRoot = worldsRoot; self.cacheRoot = cacheRoot; self.pretrainedRoot = pretrainedRoot
    }

    /// Creates WorldTrainer's own folders. The Library belongs to AgentTrainer and is never created here.
    public func ensureExists() throws {
        for u in [worldsRoot, cacheRoot, pretrainedRoot] {
            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
    }

    public var latentsRoot: URL { cacheRoot.appendingPathComponent("latents", isDirectory: true) }
}
