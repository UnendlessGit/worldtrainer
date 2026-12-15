import Foundation
import MLX
import WTCore
import WTMedia
import WTModel

/// Pause, resume and stop, from any thread.
public final class TrainingControl: @unchecked Sendable {
    private let cond = NSCondition()
    private var paused = false, stopped = false
    public init() {}
    public func pause() { cond.lock(); paused = true; cond.unlock() }
    public func resume() { cond.lock(); paused = false; cond.broadcast(); cond.unlock() }
    public func stop() { cond.lock(); stopped = true; paused = false; cond.broadcast(); cond.unlock() }
    public var isStopped: Bool { cond.lock(); defer { cond.unlock() }; return stopped }
    public var isPaused: Bool { cond.lock(); defer { cond.unlock() }; return paused }
    /// Blocks while paused.
    func wait() { cond.lock(); while paused, !stopped { cond.wait() }; cond.unlock() }
}

/// Runs one training job from prepared recordings to a playable world. Blocking; call it on its own thread.
public final class WorldTrainer {
    let request: WorldTrainingRequest, control: TrainingControl
    private let emitEvent: (TrainingEvent) -> Void
    let package: WorldPackage
    private var log: FileHandle?

    public init(_ r: WorldTrainingRequest, control: TrainingControl, emit: @escaping (TrainingEvent) -> Void) {
        request = r; self.control = control; emitEvent = emit; package = WorldPackage(url: r.world)
    }

    func emit(_ e: TrainingEvent) {
        switch e {
        case .progress(let p): write(WorldLogLine(progress: p))
        case .validation(let m): write(WorldLogLine(metrics: m))
        default: break
        }
        emitEvent(e)
    }
    private func write(_ l: WorldLogLine) {
        guard var d = try? TrainingJSON.encoder().encode(l) else { return }
        d.append(10)
        if log == nil {
            if !FileManager.default.fileExists(atPath: package.logURL.path) { FileManager.default.createFile(atPath: package.logURL.path, contents: nil) }
            log = try? FileHandle(forWritingTo: package.logURL)
            _ = try? log?.seekToEnd()
        }
        try? log?.write(contentsOf: d)
    }

    /// Writes what the data says about the game, leaving everything else in `world.json` as the app has it.
    func save(facts: WorldFacts) {
        if var d = try? package.read() { d.facts = facts; try? package.write(d) }
        emit(.facts(facts))
    }

    public func run() {
        do {
            let d = try package.read()
            guard let lock = TrainingLock.take(package) else { throw WorldModelError.noData("Another process is training this world right now. Wait until it finishes.") }
            defer { withExtendedLifetime(lock) {} }
            Memory.memoryLimit = Int(request.memoryLimitGB * 1_073_741_824)
            Memory.cacheLimit = 2 << 30
            try WaypointTrainer(self, d).run()
            emit(.phase(control.isStopped ? .stopped : .finished, ""))
        } catch is CancellationError {
            emit(.phase(.stopped, ""))
        } catch {
            let m = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            emit(.failed(m)); emit(.phase(.failed, m))
        }
        try? log?.close()
        Memory.clearCache()
    }

    func pretrained(_ f: PretrainedFile) throws -> URL {
        let u = request.pretrainedRoot.appendingPathComponent(f.name)
        guard FileManager.default.fileExists(atPath: u.path) else { throw WorldModelError.missing("The download “\(f.name)” (Settings › Downloads)") }
        return u
    }

    /// Prepares every recording (skipping what is ready) and opens it for sampling.
    func prepareData(_ d: WorldDefinition, codec: TinyCodec) throws -> (train: ClipSampler, held: ClipSampler?) {
        emit(.phase(.preparing, ""))
        let n = d.engine.framesPerChunk, least = d.engine == .waypoint ? 16 : d.scratch.context + 16
        let store = try LatentStore(cacheRoot: request.cacheRoot, picture: d.picture, framesPerChunk: n)
        let held = Set(request.heldOutRecordings)
        try store.prepare(request.trainRecordings + request.heldOutRecordings, codec: codec, cancelled: { self.control.wait(); return self.control.isStopped },
                          progress: { self.emit(.preparation($0)) }, problem: { self.emit(.log($0)) })
        if control.isStopped { throw CancellationError() }
        var ids: [URL: UUID] = [:]
        func open(_ urls: [URL], phases: Range<Int>) -> [LatentFile] {
            urls.flatMap { u -> [LatentFile] in
                guard let id = try? RecordingIO.readMeta(u).id else { return [] }
                ids[u] = id
                return phases.compactMap { try? store.open(u, id: id, phase: $0) }
            }
        }
        let train = ClipSampler(open(request.trainRecordings.filter { !held.contains($0) }, phases: 0 ..< store.phases.count), mouseScale: d.facts?.mouseScale, seed: 1)
        guard train.totalChunks > 0, train.longest >= least else { throw WorldModelError.noData("There isn't enough footage to learn from. Record at least a few clips longer than \(Int((Double(least * n) / d.picture.fps).rounded(.up))) seconds (without parts you left out).") }
        let h = open(request.heldOutRecordings, phases: 0 ..< 1)
        var heldOut: ClipSampler? = h.isEmpty ? nil : ClipSampler(h, mouseScale: train.mouseScale, seed: 2)
        if let l = heldOut?.longest, l < least { heldOut = nil }
        package.remember(learned: request.trainRecordings.filter { !held.contains($0) }.compactMap { ids[$0] }, heldOut: request.heldOutRecordings.compactMap { ids[$0] })
        save(facts: WorldFacts(mouseScale: train.mouseScale, aspect: train.aspect, controls: train.controls, usesMouse: train.usesMouse,
                               seconds: Double(train.totalChunks * n) / Double(store.phases.count) / d.picture.fps, recordings: request.trainRecordings.count))
        return (train, heldOut)
    }
}
