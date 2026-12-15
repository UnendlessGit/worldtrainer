import Foundation
import MLX
import MLXFast
import MLXNN
import MLXRandom

/// Waypoint 1.5 (360p): an autoregressive diffusion transformer that draws one chunk (4 frames) at
/// a time from its memory of earlier chunks and the controls. Written from the published
/// architecture and weights (Overworld, Apache 2.0).
public struct WorldShape: Hashable, Sendable, Codable {
    public var dim = 2048, layers = 24
    /// Queries get twice the heads of keys and values.
    public var headDim = 64
    public var heads: Int { dim / headDim }
    public var kvHeads: Int { max(1, heads / 2) }
    public var mlpRatio = 4
    public var gridHeight = 8, gridWidth = 16
    /// Frames drawn at a time.
    public var framesPerChunk = 4
    /// Every layer but the long-memory ones sees this many chunks back.
    public var localWindow = 16
    /// Every 4th layer instead sees each 8th chunk of the last 128.
    public var globalWindow = 128, globalDilation = 8
    /// One set of noise-level heads for all layers (smaller models) instead of one per layer.
    public var sharesHeads = false
    public init() {}
    /// Waypoint 1.5 (360p), as released.
    public static let waypoint = WorldShape()
    /// A from-scratch world: one frame at a time.
    public static func scratch(dim: Int, layers: Int, memory: Int) -> WorldShape {
        var s = WorldShape()
        s.dim = dim; s.layers = layers; s.framesPerChunk = 1; s.localWindow = memory; s.globalWindow = memory * 8; s.sharesHeads = true
        return s
    }
    public var tokens: Int { gridHeight * gridWidth }
    public var patchWidth: Int { Waypoint.latentChannels * Waypoint.patch * Waypoint.patch }
    public var latentShape: [Int] { [Waypoint.latentChannels, gridHeight * Waypoint.patch, gridWidth * Waypoint.patch] }
    public func isGlobal(_ layer: Int) -> Bool { (layer + 1) % 4 == 0 }
    public func hasControls(_ layer: Int) -> Bool { layer % 3 == 0 }
    func head(_ layer: Int, _ name: String) -> String { sharesHeads ? "heads.\(name)" : Waypoint.block(layer, name) }
}

public enum Waypoint {
    public static let latentChannels = 32, patch = 2
    static let gridHeight = 8, gridWidth = 16, tokens = 128, patchWidth = 128
    /// Noise levels the pretrained model draws through (1 = pure noise, 0 = clean).
    public static let schedule: [Float] = [1.0, 0.9, 0.75, 0.3, 0.0]

    /// Noise levels Play draws through, by number of steps.
    public static let playSchedules: [[Float]] = [[1, 0.9, 0.75, 0.3, 0], [1, 0.75, 0.3, 0], [1, 0.75, 0]]
    public static func playSchedule(steps: Int) -> [Float] { playSchedules.first { $0.count == steps + 1 } ?? playSchedules[0] }

    static let latentShape = [32, 16, 32]

    static func block(_ i: Int, _ name: String) -> String { "transformer.blocks.\(i).\(name)" }

    /// Linear layers a fine-tune adapts with low-rank updates.
    public static let loraTargets: [String] = (0 ..< WorldShape.waypoint.layers).flatMap { i -> [String] in
        var t = ["attn.q_proj", "attn.k_proj", "attn.v_proj", "attn.out_proj", "dit_mlp.fc1", "dit_mlp.fc2"]
        if WorldShape.waypoint.hasControls(i) { t += ["ctrl_mlpfusion.fc1_x", "ctrl_mlpfusion.fc1_c", "ctrl_mlpfusion.fc2"] }
        return t.map { block(i, $0) }
    }
    /// Small parts a fine-tune trains whole: the control input, and the way in and out of the latents.
    public static let fullyTrained = ["ctrl_emb.mlp.fc1.weight", "ctrl_emb.mlp.fc2.weight", "pin", "pout", "bout", "out_norm.fc.weight"]
        + (0 ..< WorldShape.waypoint.layers).map { block($0, "attn.v_lamb") }

    /// Loads the released checkpoint. The convolutions in and out of the latents become plain matrices.
    public static func loadBase(_ url: URL, dtype: DType = .bfloat16) throws -> [String: MLXArray] {
        var w = try loadArrays(url: url).mapValues { $0.asType(dtype) }
        guard let pin = w.removeValue(forKey: "patchify.weight"), let pout = w.removeValue(forKey: "unpatchify.weight"),
              let bout = w.removeValue(forKey: "unpatchify.bias") else { throw WorldModelError.badWeights(url.lastPathComponent) }
        let dim = WorldShape.waypoint.dim
        w["pin"] = pin.reshaped(dim, patchWidth).T
        w["pout"] = pout.reshaped(dim, patchWidth)
        w["bout"] = repeated(bout, count: patch * patch)
        w["ctrl_cfg.null_emb"] = nil
        return w
    }

    /// The base weights with a fine-tune baked in (no extra cost while playing).
    public static func merge(_ base: [String: MLXArray], tuned p: [String: MLXArray], dtype: DType = .bfloat16) -> [String: MLXArray] {
        var w = base
        for n in loraTargets {
            guard let a = p[n + ".A"], let b = p[n + ".B"], let old = base[n + ".weight"] else { continue }
            w[n + ".weight"] = (old.asType(.float32) + matmul(b.asType(.float32), a.asType(.float32))).asType(dtype)
        }
        for n in fullyTrained { if let x = p[n] { w[n] = x.asType(dtype) } }
        return w
    }

    /// New low-rank updates: A random, B zero, so the world starts exactly as the pretrained one.
    public static func makeTunable(_ base: [String: MLXArray], rank: Int, seed: UInt64 = 0) -> [String: MLXArray] {
        var p: [String: MLXArray] = [:]
        var key = MLXRandom.key(seed)
        for n in loraTargets {
            let s = base[n + ".weight"]!.shape
            let (a, b) = MLXRandom.split(key: key); key = a
            p[n + ".A"] = MLXRandom.normal([rank, s[1]], key: b) / Float(s[1]).squareRoot()
            p[n + ".B"] = MLXArray.zeros([s[0], rank])
        }
        for n in fullyTrained { p[n] = base[n]!.asType(.float32) }
        return p
    }

    /// Starting weights of a from-scratch world. Every layer's way out starts at zero, so training
    /// begins from a model that changes nothing and learns from there.
    public static func fresh(_ s: WorldShape, seed: UInt64 = 0) -> [String: MLXArray] {
        var w: [String: MLXArray] = [:], key = MLXRandom.key(seed)
        func add(_ n: String, _ out: Int, _ inp: Int, zero: Bool = false) {
            let (a, b) = MLXRandom.split(key: key); key = a
            w[n + ".weight"] = zero ? MLXArray.zeros([out, inp]) : MLXRandom.normal([out, inp], key: b) / Float(inp).squareRoot()
        }
        let D = s.dim, kv = s.kvHeads * s.headDim
        add("ctrl_emb.mlp.fc1", D * 4, ControlWidth.value); add("ctrl_emb.mlp.fc2", D, D * 4)
        add("denoise_step_emb.mlp.fc1", D * 4, 512); add("denoise_step_emb.mlp.fc2", D, D * 4)
        add("out_norm.fc", 2 * D, D, zero: true)
        for i in 0 ..< s.layers {
            add(block(i, "attn.q_proj"), s.heads * s.headDim, D); add(block(i, "attn.k_proj"), kv, D); add(block(i, "attn.v_proj"), kv, D)
            add(block(i, "attn.out_proj"), D, D, zero: true)
            add(block(i, "dit_mlp.fc1"), D * s.mlpRatio, D); add(block(i, "dit_mlp.fc2"), D, D * s.mlpRatio, zero: true)
            if s.hasControls(i) { add(block(i, "ctrl_mlpfusion.fc1_x"), D, D); add(block(i, "ctrl_mlpfusion.fc1_c"), D, D); add(block(i, "ctrl_mlpfusion.fc2"), D, D, zero: true) }
            w[block(i, "attn.v_lamb")] = MLXArray(Float(0.5))
            for h in ["attn_cond_head", "mlp_cond_head"] {
                w[block(i, h + ".bias_in")] = MLXArray.zeros([D])
                // each layer's own gate keeps shared heads flexible
                w[block(i, h + ".gate")] = MLXArray.ones([D])
            }
        }
        for h in ["attn_cond_head", "mlp_cond_head"] { for j in 0 ..< 3 { add("heads.\(h).cond_proj.\(j)", D, D, zero: j < 2) } }
        let (a, b) = MLXRandom.split(key: key)
        w["pin"] = MLXRandom.normal([s.patchWidth, D], key: a) / Float(s.patchWidth).squareRoot()
        _ = b
        w["pout"] = MLXArray.zeros([D, s.patchWidth]); w["bout"] = MLXArray.zeros([s.patchWidth])
        return w
    }

    // MARK: Latents ↔ tokens

    /// […, 32, 16, 32] → […, 128, 128]
    public static func toTokens(_ z: MLXArray) -> MLXArray {
        let lead = Array(z.shape.dropLast(3))
        return z.reshaped([-1, latentChannels, gridHeight, patch, gridWidth, patch]).transposed(0, 2, 4, 1, 3, 5).reshaped(lead + [tokens, patchWidth])
    }
    public static func toLatent(_ x: MLXArray) -> MLXArray {
        let lead = Array(x.shape.dropLast(2))
        return x.reshaped([-1, gridHeight, gridWidth, latentChannels, patch, patch]).transposed(0, 3, 1, 4, 2, 5).reshaped(lead + latentShape)
    }

    /// Controls in the order the model was pretrained with: mouse x, y, buttons, scroll direction.
    /// `mouseScale` brings this game's usual mouse speed to about ±1.
    public static func controlRow(_ c: some Collection<Float>, mouseScale: Float) -> [Float] {
        let v = Array(c)
        func m(_ x: Float) -> Float { max(-3, min(3, x * mouseScale)) }
        let s = v[258]
        return [m(v[256]), m(v[257])] + v[0 ..< 256] + [s > 0 ? 1 : s < 0 ? -1 : 0]
    }
}

public enum WorldModelError: Error, LocalizedError {
    case badWeights(String), missing(String), noData(String), unsupported(String)
    public var errorDescription: String? {
        switch self {
        case .badWeights(let n): "“\(n)” isn't a world model WorldTrainer can read."
        case .missing(let n): "\(n) is missing."
        case .noData(let m): m
        case .unsupported(let m): m
        }
    }
}

/// RMS normalisation without learned weights.
func rms(_ x: MLXArray) -> MLXArray { MLXFast.rmsNorm(x, weight: MLXArray.ones([x.dim(-1)], dtype: x.dtype), eps: 1e-6) }

/// Rotary positions over (x, y, time), applied to interleaved pairs.
struct WaypointRope {
    let space: MLXArray // [tokens, 16]
    let time: MLXArray // [16]
    init() {
        let h = Waypoint.gridHeight, w = Waypoint.gridWidth, n = 4
        let maxFreq = Double(min(h, w)) * 0.8
        let f = (0 ..< n).flatMap { i -> [Double] in let v = (1 + (maxFreq / 2 - 1) * Double(i) / Double(n - 1)) * .pi; return [v, v] }
        var rows: [Float] = []
        for y in 0 ..< h { for x in 0 ..< w {
            let px = (2 * Double(x) + 1) / Double(w) - 1, py = (2 * Double(y) + 1) / Double(h) - 1
            rows += f.map { Float(px * $0) } + f.map { Float(py * $0) }
        } }
        space = MLXArray(rows, [h * w, 16])
        time = MLXArray((0 ..< 8).flatMap { i -> [Float] in let v = Float(1 / pow(10000, Double(2 * i) / 16)); return [v, v] })
    }
    /// `t`: [...] chunk positions → cos, sin of shape [..., tokens, 32].
    func tables(_ t: MLXArray, dtype: DType) -> (MLXArray, MLXArray) {
        let lead = t.shape
        let a = broadcast(space, to: lead + [Waypoint.tokens, 16])
        let b = broadcast((t.asType(.float32).expandedDimensions(axis: -1) * time).expandedDimensions(axis: -2), to: lead + [Waypoint.tokens, 16])
        let f = concatenated([a, b], axis: -1)
        return (cos(f).asType(dtype), sin(f).asType(dtype))
    }
    static func apply(_ x: MLXArray, _ c: MLXArray, _ s: MLXArray) -> MLXArray {
        let a = x[.ellipsis, .stride(from: 0, by: 2)], b = x[.ellipsis, .stride(from: 1, by: 2)]
        return concatenated([a * c - b * s, b * c + a * s], axis: -1)
    }
}

enum WaypointNoise {
    static let frequencies = MLXArray((0 ..< 256).map { Float(pow(10000.0, -Double($0) / 255)) })
    /// Noise level → embedding, always computed in fp32 as in pretraining. [...] → [..., 2048]
    static func embed(_ sigma: MLXArray, _ w: [String: MLXArray], dtype: DType) -> MLXArray {
        let p = sigma.asType(.float32).expandedDimensions(axis: -1) * 1000 * frequencies
        let e = concatenated([sin(p), cos(p)], axis: -1) * Float(2).squareRoot()
        let h = silu(matmul(e, w["denoise_step_emb.mlp.fc1.weight"]!.asType(.float32).T))
        return matmul(h, w["denoise_step_emb.mlp.fc2.weight"]!.asType(.float32).T).asType(dtype)
    }
}

enum ControlWidth { static let value = 259 }
