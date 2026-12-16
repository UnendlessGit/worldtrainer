import Foundation
import MLX
import WTCore
import WTModel

extension WorldTrainer {
    /// The long-drive test for any checkpoint, always on the same held-out moments. Entries are `name[:teacher][@blend]`.
    public func judge(_ entries: [String], steps: [Int], preview: Bool, clips: Int = 12, report: (String, Int, WorldMetrics) -> Void) throws {
        Memory.cacheLimit = 1 << 30
        let t = WaypointTrainer(self, try package.read())
        try t.prepareJudging()
        let judge = t.makeJudge()
        if judge == nil { print("not enough held-out footage for the realism test") }
        for e in entries {
            let w = try t.weights(for: e)
            for n in steps {
                let schedule = Waypoint.playSchedule(steps: n)
                if let judge {
                    let r = t.realism(w, judge, schedule: schedule, clips: clips, seconds: 12), v = t.steering(w, schedule: schedule, clips: clips)
                    print(e, n, "steps: distance from real footage (1 = real)", r.map { String(format: "%.2f", $0) }.joined(separator: " "), String(format: "average %.3f", r.reduce(0, +) / Double(r.count)),
                          String(format: "| turns %.0f px/s, the real game %.0f", v.made, v.real))
                }
                if let m = t.longCheck(w, schedule: schedule) { report(e, n, m) }
                if preview { t.step += 1; try t.preview(w, schedule: schedule, seconds: 12, moment: 0) }
                Memory.clearCache()
            }
        }
    }
}

extension WaypointTrainer {
    func prepareJudging() throws {
        let decoder = FileManager.default.fileExists(atPath: job.package.pictureURL.path) ? job.package.pictureURL : nil
        codec = try TinyCodec(url: job.pretrained(.codec), decoder: decoder)
        (data, held) = try job.prepareData(d, codec: codec)
        if tunes { base = try Waypoint.loadBase(job.pretrained(.waypoint)) }
        graph = WaypointGraph(base: base, shape: shape)
    }

    func weights(for entry: String) throws -> Parameters {
        let halves = entry.split(separator: "@").map(String.init), parts = halves[0].split(separator: ":").map(String.init)
        let blend = halves.count > 1 ? Float(halves[1]) ?? 1 : 1, dir = job.package.checkpoint(parts[0])
        let own = parts.count > 1 && parts[1] == "teacher" ? Self.part(try loadArrays(url: dir.appendingPathComponent("trainer.safetensors")), "teacher.") : try loadArrays(url: job.package.weights(parts[0]))
        guard var p = own?.mapValues({ $0.asType(.float32) }) else { throw WorldModelError.missing("The teacher in \(parts[0])") }
        if tunes, blend != 1 { p = self.blend(p, blend) }
        return playable(p)
    }
}
