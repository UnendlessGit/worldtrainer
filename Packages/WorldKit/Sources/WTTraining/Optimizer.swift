import Foundation
import MLX

/// Adam with bias correction and gradient clipping, compiled together with the loss and its
/// gradient into one graph. Parameters are named; each name can learn at its own share of the rate.
/// A gradient far larger than usual is scaled down to three times the usual size, so one odd example
/// can't undo hours of training.
public final class NamedAdam {
    public let names: [String]
    public private(set) var m: [MLXArray], v: [MLXArray]
    public private(set) var step = 0
    private let beta1: Float, beta2: Float, clip: Float
    /// Running average of the gradient's size.
    private var usual: Float = 0, counted = 0
    private let run: ([MLXArray]) -> [MLXArray]
    public private(set) var gradientNorm: MLXArray = MLXArray(Float(0))

    /// `loss`: (named parameters, inputs) → [loss, extra outputs…].
    public init(_ parameters: [String: MLXArray], beta1: Float = 0.9, beta2: Float = 0.99, clip: Float = 1,
                rateShare: @escaping (String) -> Float = { _ in 1 }, loss: @escaping ([String: MLXArray], [MLXArray]) -> [MLXArray]) {
        let names = parameters.keys.sorted(), n = names.count
        self.names = names; self.beta1 = beta1; self.beta2 = beta2; self.clip = clip
        m = names.map { MLXArray.zeros(like: parameters[$0]!) }; v = names.map { MLXArray.zeros(like: parameters[$0]!) }
        let shares = names.map(rateShare)
        let vg = valueAndGrad({ (a: [MLXArray]) -> [MLXArray] in
            loss(Dictionary(uniqueKeysWithValues: zip(names, a.prefix(n))), Array(a.dropFirst(n)))
        }, argumentNumbers: Array(0 ..< n))
        // a: parameters, m, v, [rate, 1/(1−β1ᵗ), 1/(1−β2ᵗ), largest gradient], inputs
        run = compile { (a: [MLXArray]) -> [MLXArray] in
            let p = Array(a[0 ..< n]), m = a[n ..< 2 * n], v = a[2 * n ..< 3 * n], rate = a[3 * n], c1 = a[3 * n + 1], c2 = a[3 * n + 2], most = a[3 * n + 3]
            let (out, g) = vg(p + a[(3 * n + 4)...])
            let norm = sqrt(g.reduce(MLXArray(Float(0))) { $0 + sum(square($1.asType(.float32))) })
            let scale = minimum(MLXArray(Float(1)), most / (norm + 1e-6))
            var P: [MLXArray] = [], M: [MLXArray] = [], V: [MLXArray] = []
            for i in 0 ..< n {
                let x = g[i].asType(.float32) * scale
                let mi = beta1 * m[m.startIndex + i] + (1 - beta1) * x, vi = beta2 * v[v.startIndex + i] + (1 - beta2) * square(x)
                P.append(p[i] - rate * shares[i] * (mi * c1) / (sqrt(vi * c2) + 1e-8)); M.append(mi); V.append(vi)
            }
            return P + M + V + [norm] + out
        }
    }

    /// One update. Returns the new parameters and the loss outputs (not evaluated yet).
    public func update(_ parameters: [String: MLXArray], rate: Float, inputs: [MLXArray]) -> ([String: MLXArray], [MLXArray]) {
        // The last gradient's size (worked out by now).
        if counted > 0 { let g = gradientNorm.item(Float.self); if g.isFinite { usual = counted == 1 ? g : usual * 0.95 + min(g, usual * 3) * 0.05 } }
        counted += 1; step += 1
        let n = names.count, most = counted > 10 ? min(clip, usual * 3) : clip
        let c1 = beta1 > 0 ? 1 / (1 - pow(beta1, Float(step))) : 1, c2 = 1 / (1 - pow(beta2, Float(step)))
        let out = run(names.map { parameters[$0]! } + m + v + [MLXArray(rate), MLXArray(c1), MLXArray(c2), MLXArray(most)] + inputs)
        m = Array(out[n ..< 2 * n]); v = Array(out[2 * n ..< 3 * n]); gradientNorm = out[3 * n]
        return (Dictionary(uniqueKeysWithValues: zip(names, out[0 ..< n])), Array(out[(3 * n + 1)...]))
    }
    public var arrays: [MLXArray] { m + v + [gradientNorm] }

    /// Moments in half precision: plenty for resuming, and half the disk space.
    public func state(prefix: String) -> [String: MLXArray] {
        var s: [String: MLXArray] = [prefix + "step": MLXArray(Int32(step)), prefix + "usual": MLXArray([usual, Float(counted)])]
        for (i, n) in names.enumerated() { s[prefix + "m." + n] = m[i].asType(.bfloat16); s[prefix + "v." + n] = v[i].asType(.float32) }
        return s
    }
    public func load(_ s: [String: MLXArray], prefix: String) {
        guard let k = s[prefix + "step"] else { return }
        for (i, n) in names.enumerated() {
            guard let a = s[prefix + "m." + n], let b = s[prefix + "v." + n], a.shape == m[i].shape else { return }
            m[i] = a.asType(.float32); v[i] = b.asType(.float32)
        }
        step = Int(k.item(Int32.self))
        // Without this, the first steps after a stop would let an odd example through.
        if let u = s[prefix + "usual"]?.asArray(Float.self), u.count == 2 { usual = u[0]; counted = Int(u[1]); gradientNorm = MLXArray(usual) }
        eval(m + v)
    }
}

/// A slowly moving average of the weights; steadier than the weights themselves.
struct MovingAverage {
    var values: [String: MLXArray]
    let decay: Float, start: Float
    private var n = 0
    /// Averages over about the last 1 / (1 - decay) updates, or over the last `share` of them while there are fewer.
    /// `after`: updates already averaged before a stop. Without it, going on would let the next few updates outweigh
    /// everything before them, and a few noisy ones are far from the average.
    init(_ v: [String: MLXArray], decay: Float, share: Float = 0.1, after: Int = 0) { values = v; self.decay = decay; start = 1 / share; n = after }
    mutating func add(_ p: [String: MLXArray]) {
        n += 1
        let d = min(decay, 1 - 1 / (Float(n) / start + 1.1))
        values = values.reduce(into: [:]) { $0[$1.key] = d * $1.value + (1 - d) * p[$1.key]! }
    }
}
