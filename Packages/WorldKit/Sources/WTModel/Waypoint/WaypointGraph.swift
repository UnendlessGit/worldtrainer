import Foundation
import MLX
import MLXFast
import MLXNN

/// Waypoint over whole sequences at once, every chunk at its own noise level: what training uses.
/// Agrees with ``WaypointPlayer`` drawing the same chunks one by one.
public final class WaypointGraph {
    public let base: [String: MLXArray], shape: WorldShape
    private let rope = WaypointRope()
    private let dtype = DType.bfloat16
    public typealias Parameters = [String: MLXArray]
    /// Keys and values of chunks kept from earlier, per layer.
    public typealias Cache = [(keys: MLXArray, values: MLXArray)?]

    /// `base`: pretrained weights (bf16), never changed; empty for a from-scratch world. What
    /// training changes comes in with each call.
    public init(base: [String: MLXArray], shape: WorldShape = .waypoint) { self.base = base; self.shape = shape; eval(Array(base.values)) }

    private func weight(_ p: Parameters, _ n: String) -> MLXArray { p[n]?.asType(dtype) ?? base[n]! }
    private func lin(_ p: Parameters, _ n: String, _ x: MLXArray) -> MLXArray {
        let y = matmul(x, weight(p, n + ".weight").T)
        guard let a = p[n + ".A"], let b = p[n + ".B"] else { return y }
        return y + matmul(matmul(x, a.T.asType(dtype)), b.T.asType(dtype))
    }

    /// - x: noisy tokens [B, T, 128, 128]; sigma: noise levels [B, T]; controls: [B, T, 259]; positions: [B, T] chunk numbers.
    /// - masks: additive, for ordinary and long-memory layers, [T·N, (kept + T)·N].
    /// Returns the velocity (noise − picture), and each layer's keys and values when asked.
    public func callAsFunction(_ p: Parameters, x xIn: MLXArray, sigma: MLXArray, controls: MLXArray, positions: MLXArray,
                               masks: (local: MLXArray, global: MLXArray)?, cache: Cache? = nil, returnsCache: Bool = false) -> (MLXArray, Cache) {
        let B = xIn.dim(0), T = xIn.dim(1), N = shape.tokens, D = shape.dim, TN = T * N
        let noise = p["denoise_step_emb.mlp.fc1.weight"] == nil ? base : p
        let cond = WaypointNoise.embed(sigma, noise, dtype: dtype).reshaped(B, T, 1, D)
        let c = matmul(silu(matmul(controls.asType(dtype), weight(p, "ctrl_emb.mlp.fc1.weight").T)), weight(p, "ctrl_emb.mlp.fc2.weight").T)
        let ctrl = rms(c).reshaped(B, T, 1, D)
        let tables = rope.tables(positions, dtype: dtype)
        let co = tables.0.reshaped(B, 1, TN, 32), si = tables.1.reshaped(B, 1, TN, 32)
        var x = matmul(xIn.asType(dtype), weight(p, "pin")), first: MLXArray?, kept: Cache = []
        func split(_ y: MLXArray, _ h: Int) -> MLXArray { y.reshaped(B, TN, h, shape.headDim).transposed(0, 2, 1, 3) }
        for i in 0 ..< shape.layers {
            func head(_ h: String) -> [MLXArray] {
                var y = silu(cond + weight(p, Waypoint.block(i, h + ".bias_in")))
                if shape.sharesHeads { y = y * weight(p, Waypoint.block(i, h + ".gate")) }
                return (0 ..< 3).map { matmul(y, weight(p, shape.head(i, h + ".cond_proj.\($0).weight")).T) }
            }
            let a = head("attn_cond_head"), m = head("mlp_cond_head")
            let y = (rms(x) * (1 + a[0]) + a[1]).reshaped(B, TN, D)
            let q = WaypointRope.apply(rms(split(lin(p, Waypoint.block(i, "attn.q_proj"), y), shape.heads)), co, si)
            var k = WaypointRope.apply(rms(split(lin(p, Waypoint.block(i, "attn.k_proj"), y), shape.kvHeads)), co, si)
            var v = split(lin(p, Waypoint.block(i, "attn.v_proj"), y), shape.kvHeads)
            if let f = first { v = v + (f - v) * weight(p, Waypoint.block(i, "attn.v_lamb")) } else { first = v }
            if returnsCache { kept.append((k, v)) }
            if let old = cache?[i] { k = concatenated([old.keys, k], axis: 2); v = concatenated([old.values, v], axis: 2) }
            let o = attend(q, repeated(k, count: shape.heads / shape.kvHeads, axis: 1), repeated(v, count: shape.heads / shape.kvHeads, axis: 1),
                           mask: masks.map { shape.isGlobal(i) ? $0.global : $0.local }, chunks: T)
            x = x + a[2] * lin(p, Waypoint.block(i, "attn.out_proj"), o.transposed(0, 2, 1, 3).reshaped(B, TN, D)).reshaped(B, T, N, D)
            if shape.hasControls(i) {
                let f = "ctrl_mlpfusion."
                x = x + lin(p, Waypoint.block(i, f + "fc2"), silu(lin(p, Waypoint.block(i, f + "fc1_x"), rms(x)) + lin(p, Waypoint.block(i, f + "fc1_c"), ctrl)))
            }
            x = x + m[2] * lin(p, Waypoint.block(i, "dit_mlp.fc2"), silu(lin(p, Waypoint.block(i, "dit_mlp.fc1"), rms(x) * (1 + m[0]) + m[1])))
        }
        let f = MLX.split(matmul(silu(cond), weight(p, "out_norm.fc.weight").T), parts: 2, axis: -1)
        x = silu(rms(x) * (1 + f[0]) + f[1])
        return (matmul(x, weight(p, "pout")) + weight(p, "bout"), kept)
    }

    /// Attention where no chunk sees a later one. Done in a few blocks of chunks that each read only
    /// the past (the mask would throw the rest away): the same result for half the work and memory.
    private func attend(_ q: MLXArray, _ k: MLXArray, _ v: MLXArray, mask: MLXArray?, chunks T: Int) -> MLXArray {
        guard let mask else { return MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: 0.125, mask: .none) }
        let N = shape.tokens, blocks = k.dim(2) == T * N && T >= 8 ? 4 : 1
        if blocks == 1 { return MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: 0.125, mask: .array(mask)) }
        return concatenated((0 ..< blocks).map { b in
            let a = T * b / blocks * N, z = T * (b + 1) / blocks * N
            return MLXFast.scaledDotProductAttention(queries: q[0..., 0..., a ..< z], keys: k[0..., 0..., ..<z], values: v[0..., 0..., ..<z], scale: 0.125, mask: .array(mask[a ..< z, ..<z]))
        }, axis: 2)
    }

    /// Who sees whom. `queries` and `keys` are chunk numbers; the first `keys.count`
    /// entries are kept chunks and each query chunk sees those before it plus itself.
    public func masks(queries: [Int], kept: [Int] = [], selfOnly: Bool = false) -> (local: MLXArray, global: MLXArray) {
        func make(_ global: Bool) -> MLXArray {
            let shape = shape, N = shape.tokens, cols = kept + queries
            var rows = [Float](repeating: -1e9, count: queries.count * cols.count)
            for (i, t) in queries.enumerated() { for (j, u) in cols.enumerated() {
                let own = j == kept.count + i, d = t - u
                let reach = global ? (u % shape.globalDilation == 0 && d < shape.globalWindow) : d <= shape.localWindow
                if own || (d > 0 && reach && (j < kept.count || !selfOnly)) { rows[i * cols.count + j] = 0 }
            } }
            let m = MLXArray(rows, [queries.count, cols.count])
            return repeated(repeated(m, count: N, axis: 0), count: N, axis: 1).asType(.bfloat16)
        }
        let r = (make(false), make(true))
        eval(r.0, r.1)
        return r
    }
}
