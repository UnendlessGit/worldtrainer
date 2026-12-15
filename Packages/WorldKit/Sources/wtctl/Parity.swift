import Foundation
import MLX
import WTCore
import WTModel

/// Checks the Swift model against reference tensors written by the research scripts.
enum Parity {
    static func diff(_ a: MLXArray, _ b: MLXArray) -> Float {
        let x = a.asType(.float32), y = b.asType(.float32)
        return (sqrt(mean(square(x - y))) / sqrt(mean(square(y)))).item(Float.self)
    }

    static func run(_ ref: String, weights: String, vae: String) throws {
        let r = try loadArrays(url: URL(fileURLWithPath: ref))
        let codec = try TinyCodec(url: URL(fileURLWithPath: vae))
        let frames = r["frames"]!.asType(.float32) / 255
        codec.primeEncoder(frames[0])
        print("encoder   ", diff(codec.encode(frames), r["latents"]!))
        codec.primeDecoder(r["latents"]![0])
        print("decoder   ", diff(codec.decode(r["latents"]!), r["decoded"]!))
        let player = WaypointPlayer(weights: try Waypoint.loadBase(URL(fileURLWithPath: weights)))
        let z = r["context"]!, c = r["controls"]!.asType(.float32), n = z.dim(0)
        for j in 0 ..< n { player.observe(z[j], control: c[j].asArray(Float.self)) }
        for j in 0 ..< r["generated"]!.dim(0) {
            let x = player.next(control: c[n + j].asArray(Float.self), noise: r["noise"]![j].expandedDimensions(axis: 0))
            print("chunk \(j)   ", diff(x, r["generated"]![j]))
        }
    }
}

enum Bench {
    static func play(weights: String, vae: String) throws {
        let codec = try TinyCodec(url: URL(fileURLWithPath: vae))
        let player = WaypointPlayer(weights: try Waypoint.loadBase(URL(fileURLWithPath: weights)))
        let c = Waypoint.controlRow([Float](repeating: 0, count: 259), mouseScale: 1)
        for _ in 0 ..< 17 { player.observe(MLXArray.zeros(Waypoint.latentShape), control: c) }
        for steps in [4, 3, 2] {
            let s: [Float] = steps == 4 ? Waypoint.schedule : steps == 3 ? [1, 0.9, 0.6, 0] : [1, 0.75, 0]
            eval(player.next(control: c, schedule: s)); player.settle()
            let t = Date()
            for _ in 0 ..< 10 { let z = player.next(control: c, schedule: s); eval(codec.decode(z.expandedDimensions(axis: 0))); player.settle() }
            let d = Date().timeIntervalSince(t) / 10
            print(String(format: "%d steps: %.0f ms per chunk, %.1f fps", steps, d * 1000, 4 / d))
        }
        print("memory", player.memory.byteCount / 1_000_000, "MB, GPU peak", MLX.GPU.peakMemory / 1_000_000, "MB")
    }
}
