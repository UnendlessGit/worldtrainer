import Foundation
import WTCore
import WTRuntime

enum PlayTest {
    /// Makes an empty world (the pretrained model as it comes) for tests.
    static func make(_ folder: String, name: String, options o: (String) -> String?) throws {
        var d = WorldDefinition(name: name, engine: WorldEngine(rawValue: o("engine") ?? "waypoint")!)
        d.folders = (o("folders") ?? "Car Driving with map").split(separator: ",").map(String.init)
        if let v = o("steps").flatMap(Int.init) { d.training.steps = v }
        if let v = o("selfplay").flatMap(Double.init) { d.training.selfPlayShare = v }
        if let v = o("validate").flatMap(Int.init) { d.training.validateEvery = v; d.training.previewEvery = v }
        if let v = o("size")?.split(separator: "x").compactMap({ Int($0) }), v.count == 3 { d.scratch = ScratchArchitecture(dim: v[0], layers: v[1], heads: v[0] / 64, context: v[2]) }
        let u = URL(fileURLWithPath: folder).appendingPathComponent(name).appendingPathExtension(WorldPackage.fileExtension)
        try WorldPackage(url: u).write(d)
        print(u.path)
    }

    /// Replays a recording's keys in the world next to the real footage, and prints how long it stays true.
    static func compare(world: String, recording: String, at: Double, steps: Int, pretrained: URL) async throws {
        var o = PlayOptions(); o.quality = steps == 2 ? .fast : steps == 3 ? .balanced : .full; o.seed = 1
        let s = PlaySession(.init(world: URL(fileURLWithPath: world), start: .recording(URL(fileURLWithPath: recording), seconds: at), options: o, pretrainedRoot: pretrained, compares: true))
        var last = PlaySession.Comparison(), failed = false, real = 0
        s.onReal = { _ in real += 1 }
        s.onPhase = { if case .failed(let m) = $0 { print("failed:", m); failed = true } }
        s.onComparison = { last = $0 }
        s.start()
        while !last.ended, !failed { try await Task.sleep(for: .milliseconds(100)) }
        let m = last.match
        print(String(format: "stays true for %.1f s of %.1f, %d real pictures; match at", last.trueSeconds, last.seconds.last ?? 0, real), stride(from: 3, to: m.count, by: 8).map { String(format: "%.0fs %.2f", last.seconds[$0], m[$0]) }.joined(separator: "  "))
        s.stop(); try await Task.sleep(for: .seconds(1))
    }

    /// Plays a world without a window: holds the given keys in turn, optionally records, prints the pace.
    static func run(world: String, recording: String, at: Double, seconds: Double, keys: [String], record: PlayRecordingKind?, out: String, steps: Int, pretrained: URL) async throws {
        var o = PlayOptions()
        o.quality = steps == 2 ? .fast : steps == 3 ? .balanced : .full
        o.seed = 1; o.smoothMotion = CommandLine.arguments.contains("--smooth")
        let s = PlaySession(.init(world: URL(fileURLWithPath: world), start: .recording(URL(fileURLWithPath: recording), seconds: at), options: o, pretrainedRoot: pretrained))
        var frames: [Double] = [], stats = PlayStats(), phase = PlayPhase.idle
        let lock = NSLock()
        s.onFrame = { _ in lock.withLock { frames.append(Double(HostClock.now()) / 1e9) } }
        s.onPhase = { phase = $0; print("phase:", $0) }
        s.onStats = { stats = $0 }
        let t0 = Date()
        s.start()
        while phase != .playing { try await Task.sleep(for: .milliseconds(50)); if case .failed = phase { return } }
        print(String(format: "ready in %.1f s", Date().timeIntervalSince(t0)))
        try await Task.sleep(for: .seconds(1.5))
        if let record { try s.startRecording(record, to: URL(fileURLWithPath: out), name: "Test play") }
        lock.withLock { frames = [] }
        for k in keys {
            let codes = k.compactMap { c in KeyCatalog.info(String(c))?.keyCode }
            for c in codes { s.input.key(c, down: true) }
            try await Task.sleep(for: .seconds(seconds / Double(keys.count)))
            for c in codes { s.input.key(c, down: false) }
            print(String(format: "keys %@: %.1f fps, speed %.2f, chunk %.0f ms, delay %.0f ms, played %.1f s", k, stats.fps, stats.speed, stats.chunkMilliseconds, stats.delayMilliseconds, stats.playedSeconds))
        }
        let f = lock.withLock { frames }
        let gaps = zip(f.dropFirst(), f).map { ($0 - $1) * 1000 }.sorted()
        if gaps.count > 4 { print(String(format: "%d pictures, gap median %.1f ms, 95%% %.1f ms, worst %.1f ms", f.count, gaps[gaps.count / 2], gaps[gaps.count * 95 / 100], gaps.last!)) }
        if record != nil { print("saved", try await s.stopRecording().path) }
        let m = try await s.saveMoment(name: "Test moment")
        print("moment", m.id)
        s.rewind(seconds: 5)
        let before = stats.playedSeconds
        try await Task.sleep(for: .seconds(6))
        print(String(format: "rewound: %.1f → %.1f s", before, stats.playedSeconds))
        s.pause(); try await Task.sleep(for: .seconds(0.6)); print("paused:", phase)
        s.stop(); try await Task.sleep(for: .seconds(1)); print("end:", phase)
    }
}
