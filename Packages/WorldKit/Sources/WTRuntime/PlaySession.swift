import CoreVideo
import Foundation
import WTCore

/// Plays one world: loads it, draws chunks on its own thread and hands out pictures exactly when
/// they should appear. All callbacks arrive on the main thread except `onFrame`.
public final class PlaySession: @unchecked Sendable {
    public struct Setup: Sendable {
        public var world: URL
        /// nil = the checkpoint the world plays with.
        public var checkpoint: String?
        public var start: StartMoment
        public var options: PlayOptions
        public var pretrainedRoot: URL
        public init(world: URL, checkpoint: String? = nil, start: StartMoment, options: PlayOptions = .init(), pretrainedRoot: URL) {
            self.world = world; self.checkpoint = checkpoint; self.start = start; self.options = options; self.pretrainedRoot = pretrainedRoot
        }
    }
    public let setup: Setup
    public let input = PlayInput()
    /// A finished picture (IOSurface-backed BGRA) to show now. Called on a background thread.
    public var onFrame: ((CVPixelBuffer) -> Void)?
    public var onPhase: ((PlayPhase) -> Void)?
    public var onStats: ((PlayStats) -> Void)?
    /// Width ÷ height the picture should be shown at.
    public private(set) var aspect = 1.6

    public init(_ setup: Setup) { self.setup = setup }

    public func start() {}
    public func pause() {}
    public func resume() {}
    /// Ends play and frees the GPU memory. Finishes a running recording first.
    public func stop() {}
    /// Back to where this session began.
    public func restart() {}
    /// Goes back this many seconds of play (up to what is kept, about two minutes).
    public func rewind(seconds: Double) {}
    /// Takes effect from the next chunk.
    public func setOptions(_ o: PlayOptions) {}
    /// Saves this moment into the world's package.
    public func saveMoment(name: String) async throws -> SavedMoment { throw CancellationError() }

    public var isRecording: Bool { false }
    /// Records play from now on into `folder`. A `.recording` becomes an `.atrec` AgentTrainer can open.
    public func startRecording(_ kind: PlayRecordingKind, to folder: URL, name: String) throws {}
    /// Returns the finished file.
    public func stopRecording() async throws -> URL { throw CancellationError() }
}
