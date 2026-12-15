import Foundation
import MLX
import WTCore
import WTMedia
import WTModel
import WTTraining

enum GraphParity {
    /// Training forward and gradients against the research code.
    static func run(_ ref: String, weights: String) throws {
        let r = try loadArrays(url: URL(fileURLWithPath: ref))
        let g = WaypointGraph(base: try Waypoint.loadBase(URL(fileURLWithPath: weights)))
        let names = r.keys.filter { $0.hasPrefix("p.") }.map { String($0.dropFirst(2)) }.sorted()
        let z = r["z"]!, e = r["e"]!, sig = r["sig"]!, T = z.dim(1), q = Array(6 ..< 6 + T)
        let m = WaypointGraph.masks(queries: q), pos = MLXArray(q.map(Int32.init), [1, T])
        let s = sig.reshaped(1, T, 1, 1), x = (1 - s) * z + s * e
        let f = valueAndGrad({ (a: [MLXArray]) -> [MLXArray] in
            let v = g(Dictionary(uniqueKeysWithValues: zip(names, a)), x: x, sigma: sig, controls: r["c"]!, positions: pos, masks: m).0.asType(.float32)
            return [mean(square(v - (e - z))), v]
        }, argumentNumbers: Array(names.indices))
        let (v, d) = f(names.map { r["p." + $0]! })
        eval(v, d)
        print("loss", v[0].item(Float.self), "reference", r["loss"]!.item(Float.self), " velocity", Parity.diff(v[1], r["v"]!))
        var num = 0.0, den = 0.0, worst = (0.0, "")
        for (n, x) in zip(names, d) {
            let y = r["g." + n]!, a = Double(sum(square(x - y)).item(Float.self)), b = Double(sum(square(y)).item(Float.self))
            num += a; den += b
            if b > 1e-12, (a / b).squareRoot() > worst.0 { worst = ((a / b).squareRoot(), n) }
        }
        print(String(format: "gradients: %.4f relative difference over %d tensors, worst %.3f in %@", (num / den).squareRoot(), names.count, worst.0, worst.1))
    }

    /// Prepares recordings and reports what the sampler sees.
    static func prepare(library: String, cache: String, vae: String, limit: Int) throws {
        let recs = LibraryFileSystem(root: URL(fileURLWithPath: library)).recordings(in: URL(fileURLWithPath: library), recursive: true).prefix(limit).map(\.url)
        let store = try LatentStore(cacheRoot: URL(fileURLWithPath: cache), picture: PictureSettings())
        let t = Date()
        try store.prepare(Array(recs), codec: try TinyCodec(url: URL(fileURLWithPath: vae)), cancelled: { false }, progress: { if $0.done % 20 == 0 { print($0.done, "/", $0.total) } }, problem: { print($0) })
        let ids = recs.compactMap { try? RecordingIO.readMeta($0).id }
        let files = ids.flatMap { id in LatentStore.phases.indices.compactMap { try? LatentFile(store.url(id, phase: $0)) } }
        let s = ClipSampler(files, seed: 1)
        print(String(format: "%d files, %d chunks in %.0f s. mouse scale %.5f, aspect %.3f", files.count, s.totalChunks, Date().timeIntervalSince(t), s.mouseScale, s.aspect))
        print(s.controls.prefix(8).map { "\(ControlMap.label($0.index)) \(Int($0.share * 100))%" })
        let t2 = Date(); var hist = [Int: Int]()
        for _ in 0 ..< 200 { if let c = s.clip(16) { hist[c.file, default: 0] += 1 } }
        print(String(format: "200 clips from %d files in %.2f s", hist.count, Date().timeIntervalSince(t2)))
    }
}
