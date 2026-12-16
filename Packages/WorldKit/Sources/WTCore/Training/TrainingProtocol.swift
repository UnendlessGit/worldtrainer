import Foundation

public enum TrainingPhase: String, Codable, Sendable {
    case preparing, training, selfPlay, picture, validating, paused, saving, finished, stopped, failed
    public var title: String {
        switch self {
        case .preparing: "Preparing recordings"
        case .training: "Learning the game"
        case .selfPlay: "Practising long play"
        case .picture: "Sharpening the picture"
        case .validating: "Checking on held-out recordings"
        case .paused: "Paused"
        case .saving: "Saving"
        case .finished: "Finished"
        case .stopped: "Stopped"
        case .failed: "Failed"
        }
    }
    public var isActive: Bool { ![.finished, .stopped, .failed].contains(self) }
}

/// A training job for the engine.
public struct WorldTrainingRequest: Codable, Sendable {
    public var jobID = UUID()
    public var world: URL
    public var trainRecordings: [URL]
    public var heldOutRecordings: [URL]
    public var cacheRoot: URL
    public var pretrainedRoot: URL
    /// Checkpoint to go on from (nil = the newest, or a fresh start).
    public var resumeFrom: String?
    /// Another world's weights to start from.
    public var startWeights: URL?
    public var memoryLimitGB: Double
    /// Only this stage (nil = all of them).
    public var only: TrainingPhase?
    public init(world: URL, trainRecordings: [URL], heldOutRecordings: [URL], cacheRoot: URL, pretrainedRoot: URL,
                resumeFrom: String? = nil, startWeights: URL? = nil, memoryLimitGB: Double = 26) {
        self.world = world; self.trainRecordings = trainRecordings; self.heldOutRecordings = heldOutRecordings; self.cacheRoot = cacheRoot
        self.pretrainedRoot = pretrainedRoot; self.resumeFrom = resumeFrom; self.startWeights = startWeights; self.memoryLimitGB = memoryLimitGB
    }
}

public struct WorldProgress: Codable, Hashable, Sendable {
    public var step: Int
    public var totalSteps: Int
    /// Step this run began at (steps count over the world's whole life).
    public var runStart: Int
    public var loss: Double
    public var learningRate: Double
    public var secondsPerStep: Double
    /// Seconds of gameplay learned from per second of training.
    public var gameSecondsPerSecond: Double
    /// Passes over the recordings so far in this run.
    public var passes: Double
    public var peakMemoryGB: Double
    /// The stage this step belongs to. `loss` measures something else in each, so never mix them.
    public var phase: TrainingPhase?
    public init(step: Int, totalSteps: Int, runStart: Int, loss: Double, learningRate: Double, secondsPerStep: Double, gameSecondsPerSecond: Double, passes: Double, peakMemoryGB: Double, phase: TrainingPhase? = nil) {
        self.phase = phase
        self.step = step; self.totalSteps = totalSteps; self.runStart = runStart; self.loss = loss; self.learningRate = learningRate
        self.secondsPerStep = secondsPerStep; self.gameSecondsPerSecond = gameSecondsPerSecond; self.passes = passes; self.peakMemoryGB = peakMemoryGB
    }
    public var fraction: Double { Double(step - runStart) / Double(max(1, totalSteps - runStart)) }
    public var secondsLeft: Double { Double(max(0, totalSteps - step)) * secondsPerStep }
}

/// How good the world is on recordings it never learned from.
public struct WorldMetrics: Codable, Hashable, Sendable {
    public var step: Int
    /// Error of the next frames, averaged over noise levels (lower is better).
    public var heldOut: Double
    /// How much worse it gets with the wrong keys: 1 = it ignores them, higher = it listens.
    public var controlUse: Double
    /// Picture error after playing this many seconds on its own with the recorded controls.
    public var longPlay: [HorizonError]
    /// How alive the picture still is at the end of long play: 1 = like the real game, below = washed out.
    public var liveliness: Double?
    /// The stage it was measured in. `heldOut` is a next-picture error while learning the game, and
    /// a long-play score while practising.
    public var phase: TrainingPhase?
    /// How far its pictures are from real footage after this many seconds on its own, whatever they
    /// show: 1 = as close as footage from other recordings.
    public var realism: [HorizonError]?
    /// How fast the view turns with left or right held, next to the real game at the same moments: 1 = the same.
    public var turning: Double?
    public init(step: Int, heldOut: Double, controlUse: Double, longPlay: [HorizonError], liveliness: Double?, phase: TrainingPhase? = nil, realism: [HorizonError]? = nil, turning: Double? = nil) {
        self.phase = phase; self.realism = realism; self.turning = turning
        self.step = step; self.heldOut = heldOut; self.controlUse = controlUse; self.longPlay = longPlay; self.liveliness = liveliness
    }
}
public struct HorizonError: Codable, Hashable, Sendable { public var seconds: Double; public var error: Double; public init(seconds: Double, error: Double) { self.seconds = seconds; self.error = error } }

public struct PreparationProgress: Codable, Hashable, Sendable {
    public var done: Int
    public var total: Int
    public var current: String
    public init(done: Int, total: Int, current: String) { self.done = done; self.total = total; self.current = current }
}

/// Events from the engine to the app (JSON over XPC).
public enum TrainingEvent: Codable, Sendable {
    case phase(TrainingPhase, String)
    case preparation(PreparationProgress)
    case facts(WorldFacts)
    case progress(WorldProgress)
    case validation(WorldMetrics)
    case checkpoint(CheckpointInfo)
    case preview(step: Int)
    case log(String)
    case failed(String)
    public func encoded() -> Data { (try? TrainingJSON.encoder().encode(self)) ?? Data() }
    public static func decode(_ d: Data) -> TrainingEvent? { try? TrainingJSON.decoder().decode(TrainingEvent.self, from: d) }
}

/// One line of `training-log.jsonl`.
public struct WorldLogLine: Codable, Sendable {
    public var date = Date()
    public var progress: WorldProgress?
    public var metrics: WorldMetrics?
    public init(progress: WorldProgress? = nil, metrics: WorldMetrics? = nil) { self.progress = progress; self.metrics = metrics }
}

/// JSON that survives NaN and infinite losses.
public enum TrainingJSON {
    public static func encoder() -> JSONEncoder {
        let e = JSONEncoder(); e.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"); return e
    }
    public static func decoder() -> JSONDecoder {
        let d = JSONDecoder(); d.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan"); return d
    }
}
