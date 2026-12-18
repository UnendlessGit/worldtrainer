import Foundation
import MLX
import MLXRandom
import Testing
import WTCore
@testable import WTModel
@testable import WTRuntime
@testable import WTTraining

/// A small world with the real architecture, to test behaviour without gigabytes of weights.
private let shape = WorldShape.scratch(dim: 128, layers: 4, memory: 4)
private func weights() -> [String: MLXArray] {
    var w = Waypoint.fresh(shape)
    // the zero starts would hide mistakes
    for (k, v) in w where v.ndim == 2 { w[k] = MLXRandom.normal(v.shape, key: MLXRandom.key(UInt64(abs(k.utf8.reduce(7) { $0 &* 31 &+ Int($1) })))) * 0.05 }
    return w.mapValues { $0.asType(.bfloat16) }
}

struct EngineTests {
    /// Playing chunk by chunk must equal seeing the whole sequence at once, past the end of the memory.
    @Test func playMatchesTraining() {
        let w = weights(), T = 12, g = WaypointGraph(base: [:], shape: shape), p = WaypointPlayer(weights: w, shape: shape)
        let z = MLXRandom.normal([T, 32, 16, 32], key: MLXRandom.key(1)), c = (0 ..< T).map { j -> [Float] in var r = [Float](repeating: 0, count: 259); r[2 + 60 + j] = 1; return r }
        for j in 0 ..< T - 1 { p.observe(z[j], control: c[j]) }
        let noise = MLXRandom.normal([1, shape.tokens, shape.patchWidth], key: MLXRandom.key(2))
        let drawn = p.next(control: c[T - 1], schedule: [1, 0], noise: noise)
        let x = concatenated([Waypoint.toTokens(z[0 ..< (T - 1)]), noise], axis: 0).expandedDimensions(axis: 0)
        let m = g.masks(queries: Array(0 ..< T))
        let v = g(w, x: x, sigma: MLXArray([Float](repeating: 0, count: T - 1) + [1], [1, T]), controls: MLXArray(c.flatMap { $0 }, [1, T, 259]),
                  positions: MLXArray((0 ..< T).map(Int32.init), [1, T]), masks: m).0
        let want = Waypoint.toLatent(noise[0] - v[0, T - 1].asType(.float32))
        let e = (sqrt(mean(square(drawn - want))) / sqrt(mean(square(want - Waypoint.toLatent(noise[0]))))).item(Float.self)
        #expect(e < 0.06, "relative difference \(e)")
    }
    /// Going back and drawing again must give the same picture.
    @Test func rewindIsExact() {
        let p = WaypointPlayer(weights: weights(), shape: shape, schedule: [1, 0.5, 0]), c = [Float](repeating: 0, count: 259)
        var seen: [Int: MLXArray] = [:]
        for j in 0 ..< 6 { let z = MLXRandom.normal([32, 16, 32], key: MLXRandom.key(UInt64(j))); seen[j] = z; p.observe(z, control: c) }
        let noise = MLXRandom.normal([1, shape.tokens, shape.patchWidth], key: MLXRandom.key(9)), a = p.next(control: c, schedule: [1, 0.5, 0], noise: noise)
        p.rebuild(latents: seen, controls: seen.mapValues { _ in c }, position: 6)
        let b = p.next(control: c, schedule: [1, 0.5, 0], noise: noise)
        #expect(max(abs(a - b)).item(Float.self) < 0.02 * max(abs(a)).item(Float.self))
    }
    @Test func tokensRoundTrip() {
        let z = MLXRandom.normal([3, 32, 16, 32])
        #expect(max(abs(Waypoint.toLatent(Waypoint.toTokens(z)) - z)).item(Float.self) == 0)
    }
    @Test func masksFollowTheMemoryRules() {
        let g = WaypointGraph(base: [:]), m = g.masks(queries: [8, 9, 30]), N = 128
        func sees(_ x: MLXArray, _ a: Int, _ b: Int) -> Bool { x[a * N, b * N].item(Float.self) == 0 }
        #expect(sees(m.local, 1, 0) && !sees(m.local, 0, 1) && sees(m.local, 2, 2)) // the past, never the future
        #expect(!sees(m.local, 2, 0)) // 22 chunks back is out of short-term reach
        #expect(sees(m.global, 2, 0) && !sees(m.global, 2, 1)) // long memory keeps every 8th chunk
    }
    @Test func optimizerLearns() {
        let target = MLXArray([1, -2, 3] as [Float])
        var p = ["x": MLXArray.zeros([3])]
        let o = NamedAdam(p, loss: { p, _ in [sum(square(p["x"]! - target))] })
        for _ in 0 ..< 400 { let (q, l) = o.update(p, rate: 0.03, inputs: []); p = q; eval(l + [p["x"]!] + o.arrays) }
        #expect(max(abs(p["x"]! - target)).item(Float.self) < 0.05)
    }
    @Test func preparedDataRoundTrip() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtl"), n = 40, size = 32 * 16 * 32
        defer { try? FileManager.default.removeItem(at: u) }
        let z = MLXRandom.normal([n, size]).asType(.float16)
        var c = (0 ..< n).map { _ in ControlVector() }
        for j in 20 ..< 30 { c[j].buttons[65] = 1 }
        try LatentFile.write(u, latents: z.asData(access: .copy).data, size: size, controls: c, motion: [Float](repeating: 1, count: n), leftOut: (0 ..< n).map { $0 < 4 }, aspect: 1.64)
        let f = try LatentFile(u)
        #expect(f.chunks == n && f.aspect == 1.64 && f.leftOut[3] && !f.leftOut[4])
        #expect(max(abs(f.latents(5 ..< 9) - z[5 ..< 9])).item(Float.self) == 0)
        let s = ClipSampler([f], seed: 3)
        var turning = 0
        for _ in 0 ..< 200 { let k = s.clip(8)!; #expect(k.start >= 4); if k.start + 8 > 20, k.start < 30 { turning += 1 } }
        #expect(turning > 100) // eventful moments come up more often than their share (17 of 29 starts)
        #expect(s.controls.first?.index == 65)
    }
    /// Stopping and going on must not pick the first clips again, nor forget what a usual gradient is.
    @Test func goingOnPicksUpWhereItStopped() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtl"), n = 400, size = 8
        defer { try? FileManager.default.removeItem(at: u) }
        try LatentFile.write(u, latents: Data(count: n * size * 2), size: size, controls: (0 ..< n).map { _ in ControlVector() }, motion: [Float](repeating: 1, count: n),
                             leftOut: [Bool](repeating: false, count: n), aspect: 1.6)
        let f = try LatentFile(u), a = ClipSampler([f], seed: 1), b = ClipSampler([f], seed: 1)
        let first = (0 ..< 20).map { _ in a.clip(8)!.start }
        b.place = a.place
        let next = (0 ..< 20).map { _ in a.clip(8)!.start }
        #expect((0 ..< 20).map { _ in b.clip(8)!.start } == next && next != first)

        func loss(_ p: [String: MLXArray], _ x: [MLXArray]) -> [MLXArray] { [sum(p["x"]! * x[0])] } // its gradient is the input
        var p = ["x": MLXArray.zeros([1])], one = NamedAdam(["x": MLXArray.zeros([1])], loss: loss)
        for _ in 0 ..< 20 { let (q, l) = one.update(p, rate: 0, inputs: [MLXArray([0.01] as [Float])]); p = q; eval(l + one.arrays) }
        let saved = one.state(prefix: "a."), before = one.v[0].item(Float.self)
        one = NamedAdam(p, loss: loss); one.load(saved, prefix: "a.")
        let (_, l) = one.update(p, rate: 0, inputs: [MLXArray([1] as [Float])]); eval(l + one.arrays)
        #expect(one.v[0].item(Float.self) < before * 2) // a gradient 100 times the usual counts as three times, not a hundred
    }
    /// Going on after a stop keeps averaging slowly: a few noisy updates must not outweigh the average they start from.
    @Test func averageGoesOnAfterAStop() {
        var fresh = MovingAverage(["x": MLXArray([0] as [Float])], decay: 0.995, share: 0.25), later = MovingAverage(["x": MLXArray([0] as [Float])], decay: 0.995, share: 0.25, after: 1000)
        for _ in 0 ..< 4 { fresh.add(["x": MLXArray([1] as [Float])]); later.add(["x": MLXArray([1] as [Float])]) }
        #expect(fresh.values["x"]!.item(Float.self) > 0.9 && later.values["x"]!.item(Float.self) < 0.03)
    }
    /// The first loss after a stop is an average that goes on, not one lucky or unlucky step.
    @Test func lossGoesOnAfterAStop() throws {
        let w = WorldPackage(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtworld"))
        defer { try? FileManager.default.removeItem(at: w.url) }
        try FileManager.default.createDirectory(at: w.url, withIntermediateDirectories: true)
        func line(_ step: Int, _ loss: Double, _ phase: TrainingPhase) throws -> Data {
            try TrainingJSON.encoder().encode(WorldLogLine(progress: WorldProgress(step: step, totalSteps: 900, runStart: 0, loss: loss, learningRate: 0, secondsPerStep: 1, gameSecondsPerSecond: 1, passes: 0, peakMemoryGB: 1, phase: phase))) + [10]
        }
        try (line(90, 0.8, .training) + line(195, 0.3, .selfPlay) + line(205, 0.4, .selfPlay)).write(to: w.logURL)
        let job = WorldTrainer(WorldTrainingRequest(world: w.url, trainRecordings: [], heldOutRecordings: [], cacheRoot: w.url, pretrainedRoot: w.url), control: TrainingControl()) { _ in }
        let t = WaypointTrainer(job, WorldDefinition(name: "City", engine: .scratch))
        t.step = 198
        #expect(t.earlierLosses(.selfPlay, done: 98) == [Float](repeating: 0.3, count: 50))
        #expect(t.earlierLosses(.selfPlay, done: 8).count == 8 && t.earlierLosses(.selfPlay, done: 0).isEmpty)
        #expect(t.earlierLosses(.training, done: 98).isEmpty) // too long ago to mean anything
        t.restored["run.losses"] = MLXArray([0.1, 0.5] as [Float])
        #expect(t.earlierLosses(.selfPlay, done: 98) == [0.1, 0.5])
    }
    @Test func tapsReachTheWorld() {
        let i = PlayInput()
        _ = i.read(spanSeconds: 0.25, sensitivity: 1)
        i.key(13, down: true); usleep(30000); i.key(13, down: false); i.key(0, down: true)
        let c = i.read(spanSeconds: 0.25, sensitivity: 1)
        #expect(c.buttons[87] >= 0.08 && c.buttons[87] < 0.6 && c.buttons[65] == 1)
        #expect(i.read(spanSeconds: 0.25, sensitivity: 1).buttons[87] == 0)
        i.releaseAll(); #expect(i.heldButtons.isEmpty)
    }
    /// A recording of your play must never hold a key you let go of behind a shortcut.
    @Test func lettingGoReachesTheRecording() {
        let i = PlayInput()
        var events: [InputEventRecord] = []
        i.onEvent = { events.append($0) }
        i.key(13, down: true); i.modifier(0x38, down: true); i.button(0, down: true)
        i.releaseAll(); i.releaseAll()
        #expect(events.count == 6)
        #expect(events.contains { $0.kind == .keyUp && $0.code == 13 } && events.contains { $0.kind == .buttonUp && $0.code == 0 })
        #expect(events.contains { $0.kind == .flagsChanged && $0.code == 0x38 && $0.flags & 2 == 0 })
    }
    /// Parts marked as left out after a recording was prepared are left out too, and footage with nothing left is refused, not a crash.
    @Test func leftOutPartsAreReadLive() throws {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wtl"), n = 40, size = 32 * 16 * 32
        defer { try? FileManager.default.removeItem(at: u) }
        try LatentFile.write(u, latents: Data(count: n * size * 2), size: size, controls: (0 ..< n).map { _ in ControlVector() }, motion: [Float](repeating: 1, count: n),
                             leftOut: [Bool](repeating: false, count: n), aspect: 1.6)
        #expect(ClipSampler([try LatentFile(u)], seed: 1).longest == n)
        let half = ClipSampler([try LatentFile(u, leftOut: { n in (0 ..< n).map { $0 >= 10 } })], seed: 1)
        #expect(half.longest == 10 && half.clip(11) == nil)
        for _ in 0 ..< 50 { #expect(half.clip(8)!.start <= 2) }
    }
}
