import Foundation
import MLX
import WTCore
import WTModel

extension WorldTrainer {
    /// The long-drive test for any checkpoint, always on the same held-out moments. Entries are `name[:teacher][@blend]`,
    /// or `a+b+c` for the average of several.
    public func judge(_ entries: [String], steps: [Int], preview: Bool, clips: Int = 12, report: (String, Int, WorldMetrics) -> Void) throws {
        Memory.cacheLimit = 1 << 30
        let t = WaypointTrainer(self, try package.read())
        try t.prepareJudging()
        for e in entries {
            let w = try t.weights(for: e)
            for n in steps {
                let schedule = Waypoint.playSchedule(steps: n)
                if let m = t.longCheck(w, schedule: schedule, clips: clips) { report(e, n, m) }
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

    func weights(for entry: String) throws -> Parameters { playable(try tuned(entry)) }

    private func tuned(_ entry: String) throws -> Parameters {
        let several = entry.split(separator: "+").map(String.init)
        if several.count > 1 {
            let all = try several.map(tuned)
            let p = Dictionary(uniqueKeysWithValues: all[0].keys.map { k in (k, all.dropFirst().reduce(all[0][k]!) { $0 + $1[k]! } / Float(all.count)) })
            eval(Array(p.values))
            return p
        }
        let halves = entry.split(separator: "@").map(String.init), parts = halves[0].split(separator: ":").map(String.init)
        let blend = halves.count > 1 ? Float(halves[1]) ?? 1 : 1, dir = job.package.checkpoint(parts[0])
        let own = parts.count > 1 && parts[1] == "teacher" ? Self.part(try loadArrays(url: dir.appendingPathComponent("trainer.safetensors")), "teacher.") : try loadArrays(url: job.package.weights(parts[0]))
        guard var p = own?.mapValues({ $0.asType(.float32) }) else { throw WorldModelError.missing("The teacher in \(parts[0])") }
        if tunes, blend != 1 { p = self.blend(p, blend) }
        return p
    }
}
