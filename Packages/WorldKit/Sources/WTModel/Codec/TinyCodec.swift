import Foundation
import MLX
import MLXNN

/// The tiny video codec (TAEHV for HunyuanVideo 1.5 latents, MIT): 4 frames of 512×256 ↔ one
/// 32×16×32 latent. Causal, so every chunk decodes as soon as it is drawn. The decoder can be
/// fine-tuned on a game to make its roads, text and edges sharper.
public final class TinyCodec {
    public private(set) var w: [String: MLXArray]
    private let dtype: DType
    /// Each memory block's previous input.
    public struct State { var past: [String: MLXArray] = [:]; public init() {} }
    public var encoderState = State(), decoderState = State()

    public init(url: URL, decoder: URL? = nil, dtype: DType = .float16) throws {
        self.dtype = dtype
        var all = try loadArrays(url: url)
        // convolution weights: PyTorch's (out, in, h, w) → MLX's (out, h, w, in)
        all = all.mapValues { ($0.ndim == 4 ? $0.transposed(0, 2, 3, 1) : $0).asType(dtype) }
        if let decoder { for (k, v) in try loadArrays(url: decoder) { all[k] = v.asType(dtype) } }
        w = all
        eval(Array(w.values))
    }

    /// Decoder weights in fp32, for fine-tuning.
    public var decoderWeights: [String: MLXArray] { w.filter { $0.key.hasPrefix("decoder.") }.mapValues { $0.asType(.float32) } }

    public func reset() { encoderState = State(); decoderState = State() }

    private static func conv(_ w: [String: MLXArray], _ n: String, _ x: MLXArray, stride: Int = 1, pad: Int = 1) -> MLXArray {
        let y = conv2d(x, w[n + ".weight"]!.asType(x.dtype), stride: IntOrPair(stride), padding: IntOrPair(pad))
        return w[n + ".bias"].map { y + $0.asType(x.dtype) } ?? y
    }
    /// Residual block that also sees the previous frame's input. `x` is [time, h, w, c].
    private static func memBlock(_ w: [String: MLXArray], _ n: String, _ x: MLXArray, _ st: inout State) -> MLXArray {
        let T = x.dim(0)
        let past = st.past[n] ?? MLXArray.zeros(like: x[0 ..< 1])
        let p = T > 1 ? concatenated([past, x[0 ..< (T - 1)]], axis: 0) : past
        st.past[n] = x[(T - 1) ..< T]
        var y = relu(conv(w, n + ".conv.0", concatenated([x, p], axis: -1)))
        y = relu(conv(w, n + ".conv.2", y))
        return relu(conv(w, n + ".conv.4", y) + x)
    }

    /// RGB frames [4n, H, W, 3] in 0…1 → latents [n, 32, H/16, W/16].
    public func encode(_ frames: MLXArray) -> MLXArray {
        let f = frames.asType(dtype), T = f.dim(0), H = f.dim(1), W = f.dim(2)
        var x = f.reshaped([T, H / 2, 2, W / 2, 2, 3]).transposed(0, 1, 3, 5, 2, 4).reshaped(T, H / 2, W / 2, 12)
        x = relu(Self.conv(w, "encoder.0", x))
        for (base, r) in [(2, 2), (7, 2), (12, 1)] {
            let t = x.dim(0), h = x.dim(1), wd = x.dim(2), c = x.dim(3)
            let pooled = x.reshaped([t / r, r, h, wd, c]).transposed(0, 2, 3, 1, 4).reshaped(t / r, h, wd, r * c)
            x = Self.conv(w, "encoder.\(base).conv", pooled, pad: 0)
            x = Self.conv(w, "encoder.\(base + 1)", x, stride: 2)
            for i in 2 ... 4 { x = Self.memBlock(w, "encoder.\(base + i)", x, &encoderState) }
        }
        return Self.conv(w, "encoder.17", x).transposed(0, 3, 1, 2)
    }

    /// Latents [n, 32, h, w] → RGB [4n, H, W, 3] in 0…1, with explicit weights and state (fine-tuning uses this too).
    public static func decode(_ z: MLXArray, weights w: [String: MLXArray], state st: inout State) -> MLXArray {
        var x = tanh(z.transposed(0, 2, 3, 1) / 3) * 3
        x = relu(conv(w, "decoder.1", x))
        func up(_ x: MLXArray) -> MLXArray { repeated(repeated(x, count: 2, axis: 1), count: 2, axis: 2) }
        /// One frame's channels become `r` frames.
        func grow(_ n: String, _ x: MLXArray, _ r: Int) -> MLXArray {
            let y = conv(w, n, x, pad: 0), s = y.shape
            return r == 1 ? y : y.reshaped([s[0], s[1], s[2], r, s[3] / r]).transposed(0, 3, 1, 2, 4).reshaped(s[0] * r, s[1], s[2], s[3] / r)
        }
        for i in 3 ... 5 { x = memBlock(w, "decoder.\(i)", x, &st) }
        x = conv(w, "decoder.8", grow("decoder.7.conv", up(x), 1))
        for i in 9 ... 11 { x = memBlock(w, "decoder.\(i)", x, &st) }
        x = conv(w, "decoder.14", grow("decoder.13.conv", up(x), 2))
        for i in 15 ... 17 { x = memBlock(w, "decoder.\(i)", x, &st) }
        x = relu(conv(w, "decoder.20", grow("decoder.19.conv", up(x), 2)))
        x = conv(w, "decoder.22", x)
        let s = x.shape
        return x.reshaped([s[0], s[1], s[2], 3, 2, 2]).transposed(0, 1, 4, 2, 5, 3).reshaped(s[0], s[1] * 2, s[2] * 2, 3)
    }

    public func decode(_ z: MLXArray) -> MLXArray { clip(Self.decode(z.asType(dtype), weights: w, state: &decoderState), min: 0, max: 1) }

    // MARK: One frame at a time (each coded as a tiny still clip, no delay)

    /// RGB frames [n, H, W, 3] → one latent each.
    public func encodeStills(_ frames: MLXArray) -> MLXArray { encode(repeated(frames, count: 4, axis: 0)) }
    /// One latent per frame → RGB frames [n, H, W, 3].
    public func decodeStills(_ z: MLXArray) -> MLXArray {
        let x = decode(z)
        return x.reshaped([z.dim(0), 4] + x.shape.dropFirst())[0..., 3]
    }
    public func encode(_ f: MLXArray, framesPerChunk n: Int) -> MLXArray { n == 1 ? encodeStills(f) : encode(f) }
    public func decode(_ z: MLXArray, framesPerChunk n: Int) -> MLXArray { n == 1 ? decodeStills(z) : decode(z) }

    /// Gets the decoder's memory ready before the first chunk of a session (its first pictures are wrong without it).
    public func primeDecoder(_ z: MLXArray) {
        decoderState = State()
        let z = z.ndim == 3 ? z.expandedDimensions(axis: 0) : z
        for _ in 0 ..< 2 { eval(decode(z)) }
    }
    public func primeEncoder(_ firstFrame: MLXArray) {
        encoderState = State()
        eval(encode(repeated(firstFrame.expandedDimensions(axis: 0), count: 8, axis: 0)))
    }
}
