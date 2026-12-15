import Foundation
import MLX
import MLXFast
import MLXNN
import MLXRandom

/// Runs a Waypoint world one chunk at a time. Memory is a key/value cache per layer: the last 16
/// chunks for most layers, every 8th of the last 128 for the long-memory ones.
public final class WaypointPlayer {
    public let shape: WorldShape
    private var w: [String: MLXArray]
    private let dtype: DType
    private let rope = WaypointRope()
    /// Per noise level: each layer's shift/scale/gate rows, and the output norm's.
    private struct Level { var rows: [MLXArray]; var out: [MLXArray] }
    private var levels: [Float: Level] = [:]
    /// One compiled pass per cache shape.
    private var passes: [String: @Sendable ([MLXArray]) -> [MLXArray]] = [:]

    /// What the world remembers. Value semantics: keep a copy to come back to this moment.
    public struct Memory {
        var keys: [Int: MLXArray] = [:], values: [Int: MLXArray] = [:]
        /// Chunk numbers held, for ordinary and long-memory layers.
        var local: [Int] = [], global: [Int] = []
        public internal(set) var position = 0
        public init() {}
        public var arrays: [MLXArray] { Array(keys.values) + Array(values.values) }
        public var byteCount: Int { arrays.reduce(0) { $0 + $1.nbytes } }
    }
    public private(set) var memory = Memory()

    /// `schedule`: the noise levels `next` will be asked to draw through, besides Play's own.
    /// `weights`: base weights with the fine-tune already merged (``Waypoint/merge(_:tuned:dtype:)``).
    public init(weights: [String: MLXArray], shape: WorldShape = .waypoint, schedule: [Float] = Waypoint.schedule, dtype: DType = .bfloat16) {
        w = weights; self.shape = shape; self.dtype = dtype
        for s in Set(schedule + Waypoint.playSchedules.flatMap { $0 } + [0]) { levels[s] = makeLevel(s) }
        // A third of the model only turns noise levels into numbers; those are worked out now, so let it go.
        w = w.filter { !$0.key.contains("_cond_head.") && !$0.key.hasPrefix("denoise_step_emb") }
        eval(Array(w.values))
    }

    private func makeLevel(_ s: Float) -> Level {
        let c = WaypointNoise.embed(MLXArray(s), w, dtype: dtype)
        var rows: [MLXArray] = []
        for i in 0 ..< shape.layers { for h in ["attn_cond_head", "mlp_cond_head"] {
            var y = silu(c + w[Waypoint.block(i, h + ".bias_in")]!)
            if let g = w[Waypoint.block(i, h + ".gate")] { y = y * g }
            for j in 0 ..< 3 { rows.append(matmul(y, w[shape.head(i, h + ".cond_proj.\(j).weight")]!.T)) }
        } }
        let o = split(matmul(silu(c), w["out_norm.fc.weight"]!.T), parts: 2, axis: -1)
        eval(rows + o)
        return Level(rows: rows, out: o)
    }

    public func reset() { memory = Memory() }
    public func restore(_ m: Memory) { memory = m }

    private func controls(_ row: [Float]) -> MLXArray {
        let x = MLXArray(row).asType(dtype)
        return rms(matmul(silu(matmul(x, w["ctrl_emb.mlp.fc1.weight"]!.T)), w["ctrl_emb.mlp.fc2.weight"]!.T))
    }

    /// One pass over one chunk's tokens. Inputs: x, control, cos, sin, level rows (144 + 2), caches.
    /// Outputs: velocity, then this chunk's keys and values per layer.
    private func graph(_ a: [MLXArray], cached: Bool) -> [MLXArray] {
        let w = w, shape = shape, N = shape.tokens, D = shape.dim
        var x = matmul(a[0], w["pin"]!)
        let ctrl = a[1], c = a[2], s = a[3], lv = 4, kv = 4 + shape.layers * 6 + 2
        var first: MLXArray?, ks: [MLXArray] = [], vs: [MLXArray] = []
        func lin(_ i: Int, _ n: String, _ x: MLXArray) -> MLXArray { matmul(x, w[Waypoint.block(i, n + ".weight")]!.T) }
        func split(_ x: MLXArray, _ h: Int) -> MLXArray { x.reshaped(1, N, h, shape.headDim).transposed(0, 2, 1, 3) }
        for i in 0 ..< shape.layers {
            let m = { (j: Int) in a[lv + i * 6 + j] }
            let y = rms(x) * (1 + m(0)) + m(1)
            let q = WaypointRope.apply(rms(split(lin(i, "attn.q_proj", y), shape.heads)), c, s)
            var k = WaypointRope.apply(rms(split(lin(i, "attn.k_proj", y), shape.kvHeads)), c, s)
            var v = split(lin(i, "attn.v_proj", y), shape.kvHeads)
            if let f = first { v = v + (f - v) * w[Waypoint.block(i, "attn.v_lamb")]! } else { first = v }
            ks.append(k); vs.append(v)
            if cached { k = concatenated([a[kv + 2 * i], k], axis: 2); v = concatenated([a[kv + 2 * i + 1], v], axis: 2) }
            let o = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: 0.125, mask: .none)
            x = x + m(2) * lin(i, "attn.out_proj", o.transposed(0, 2, 1, 3).reshaped(1, N, D))
            if shape.hasControls(i) {
                x = x + lin(i, "ctrl_mlpfusion.fc2", silu(lin(i, "ctrl_mlpfusion.fc1_x", rms(x)) + lin(i, "ctrl_mlpfusion.fc1_c", ctrl)))
            }
            x = x + m(5) * lin(i, "dit_mlp.fc2", silu(lin(i, "dit_mlp.fc1", rms(x) * (1 + m(3)) + m(4))))
        }
        let o = lv + shape.layers * 6
        x = silu(rms(x) * (1 + a[o]) + a[o + 1])
        return [matmul(x, w["pout"]!) + w["bout"]!] + ks + vs
    }

    private func run(_ x: MLXArray, _ sigma: Float, _ ctrl: MLXArray, _ tables: (MLXArray, MLXArray), _ ctx: [(MLXArray, MLXArray)]) -> [MLXArray] {
        guard let l = levels[sigma] else { preconditionFailure("Noise level \(sigma) has to be in the schedule given to WaypointPlayer") }
        var a = [x, ctrl, tables.0, tables.1] + l.rows + l.out
        for (k, v) in ctx { a.append(k); a.append(v) }
        // (the first chunk of a rebuilt memory is always one the long-memory layers keep)
        let key = ctx.isEmpty ? "0" : "\(ctx[0].0.dim(2))-\(ctx[min(3, ctx.count - 1)].0.dim(2))"
        if passes[key] == nil {
            let cached = !ctx.isEmpty
            passes[key] = compile { [unowned self] in graph($0, cached: cached) }
        }
        return passes[key]!(a)
    }

    /// What each layer attends to besides the chunk being drawn.
    private func context() -> [(MLXArray, MLXArray)] {
        guard !memory.local.isEmpty, !memory.global.isEmpty else { return [] }
        let t = memory.position, N = shape.tokens
        // Chunks that fell out of reach: usually none, or a long-memory one about to be replaced.
        let old = memory.local.prefix { t - $0 > shape.localWindow }.count, oldGlobal = memory.global.prefix { t - $0 >= shape.globalWindow }.count
        return (0 ..< shape.layers).map { i in
            let skip = (shape.isGlobal(i) ? oldGlobal : old) * N
            return skip == 0 ? (memory.keys[i]!, memory.values[i]!) : (memory.keys[i]![0..., 0..., skip...], memory.values[i]![0..., 0..., skip...])
        }
    }

    /// Rebuilds the memory from a session's earlier chunks, ending just before `position`: the far
    /// ones the long-memory layers keep, then everything recent. Used to rewind and to load moments.
    public func rebuild(latents: [Int: MLXArray], controls: [Int: [Float]], position: Int) {
        memory = Memory()
        let recent = position - shape.localWindow
        for t in max(0, position - shape.globalWindow) ..< max(0, position) where t >= recent || t % shape.globalDilation == 0 {
            guard let z = latents[t], let c = controls[t] else { continue }
            memory.position = t
            observe(z, control: c)
        }
        memory.position = position
    }

    private func remember(_ out: [MLXArray]) {
        let t = memory.position, n = shape.layers, N = shape.tokens, most = shape.localWindow, mostGlobal = shape.globalWindow / shape.globalDilation
        let writesGlobal = t % shape.globalDilation == 0
        for i in 0 ..< n {
            if shape.isGlobal(i), !writesGlobal { continue }
            let count = shape.isGlobal(i) ? memory.global.count : memory.local.count
            func add(_ old: MLXArray?, _ new: MLXArray) -> MLXArray {
                guard let old else { return new }
                return concatenated([count >= (shape.isGlobal(i) ? mostGlobal : most) ? old[0..., 0..., N...] : old, new], axis: 2)
            }
            memory.keys[i] = add(memory.keys[i], out[1 + i])
            memory.values[i] = add(memory.values[i], out[1 + n + i])
        }
        memory.local = Array((memory.local + [t]).suffix(most))
        if writesGlobal { memory.global = Array((memory.global + [t]).suffix(mostGlobal)) }
        memory.position = t + 1
    }

    /// Adds a real chunk (its latent) to the world's memory.
    public func observe(_ latent: MLXArray, control: [Float]) {
        let t = MLXArray(Float(memory.position))
        let x = Waypoint.toTokens(latent).expandedDimensions(axis: 0).asType(dtype)
        let out = run(x, 0, controls(control), rope.tables(t, dtype: dtype), context())
        remember(out)
        eval(memory.arrays)
    }

    /// Draws the next chunk for `control` and remembers it. Returns its latent.
    public func next(control: [Float], schedule: [Float] = Waypoint.schedule, noise: MLXArray? = nil) -> MLXArray {
        let t = MLXArray(Float(memory.position)), tables = rope.tables(t, dtype: dtype), c = controls(control), ctx = context()
        var x = noise ?? MLXRandom.normal([1, shape.tokens, shape.patchWidth])
        for k in 0 ..< schedule.count - 1 {
            let v = run(x.asType(dtype), schedule[k], c, tables, ctx)[0]
            x = x + (schedule[k + 1] - schedule[k]) * v.asType(.float32)
        }
        asyncEval(x)
        let out = run(x.asType(dtype), 0, c, tables, ctx)
        remember(out)
        asyncEval(memory.arrays)
        return Waypoint.toLatent(x[0])
    }

    public func settle() { eval(memory.arrays) }
}
