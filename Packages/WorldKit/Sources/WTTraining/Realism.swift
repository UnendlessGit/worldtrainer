import CoreVideo
import Foundation
import MLX
import MLXRandom
import Vision
import WTCore
import WTModel

/// How much pictures look like the real game, whatever they show. Comparing with what really
/// happened can't tell: worlds invent, and a blur is closer to the truth than a sharp guess. So this
/// asks macOS's own image recognition how far a picture is from the nearest real ones.
final class RealismJudge {
    private var bank: [[Float]] = []
    /// The distance real footage from other recordings has.
    private(set) var real = 1.0
    private static let nearest = 3

    /// `bank` and `fresh`: real pictures [n, H, W, 3] in 0…1, `fresh` from recordings that aren't in `bank`.
    init?(bank: MLXArray, fresh: MLXArray) {
        self.bank = Self.prints(bank)
        guard self.bank.count > 20 else { return nil }
        let d = distances(fresh)
        guard !d.isEmpty else { return nil }
        real = max(1e-4, d.reduce(0, +) / Double(d.count))
    }

    /// 1 = as close to real footage as real footage is; higher = less like the game.
    func score(_ pictures: MLXArray) -> [Double] { distances(pictures).map { $0 / real } }

    private func distances(_ x: MLXArray) -> [Double] {
        Self.prints(x).map { p in
            var best = [Float](repeating: .infinity, count: Self.nearest)
            for b in bank {
                var s: Float = 0
                p.withUnsafeBufferPointer { p in b.withUnsafeBufferPointer { b in for i in 0 ..< min(p.count, b.count) { let d = p[i] - b[i]; s += d * d } } }
                if s < best[Self.nearest - 1] { best[Self.nearest - 1] = s; best.sort() }
            }
            return Double(best.reduce(0) { $0 + $1.squareRoot() }) / Double(Self.nearest)
        }
    }

    /// Image recognition's summary of each picture.
    private static func prints(_ x: MLXArray) -> [[Float]] {
        let n = x.dim(0), h = x.dim(1), w = x.dim(2)
        let u = (clip(x.asType(.float32), min: 0, max: 1) * 255 + 0.5).asType(.uint8)
        let px = concatenated([u[0..., 0..., 0..., .stride(by: -1)], MLXArray.full([n, h, w, 1], values: MLXArray(UInt8(255)))], axis: -1).asArray(UInt8.self)
        var out = [[Float]?](repeating: nil, count: n)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: n) { i in
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            guard let pb else { return }
            CVPixelBufferLockBaseAddress(pb, [])
            px.withUnsafeBytes { s in for y in 0 ..< h { memcpy(CVPixelBufferGetBaseAddress(pb)! + y * CVPixelBufferGetBytesPerRow(pb), s.baseAddress! + (i * h + y) * w * 4, w * 4) } }
            CVPixelBufferUnlockBaseAddress(pb, [])
            let r = VNGenerateImageFeaturePrintRequest()
            r.imageCropAndScaleOption = .scaleFill
            guard (try? VNImageRequestHandler(cvPixelBuffer: pb).perform([r])) != nil, let o = r.results?.first, o.elementType == .float else { return }
            let v = o.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            lock.lock(); out[i] = v; lock.unlock()
        }
        return out.compactMap { $0 }
    }
}

extension WaypointTrainer {
    /// Real pictures from all over the recordings for ``RealismJudge``.
    func makeJudge(_ count: Int = 1200) -> RealismJudge? {
        guard let held else { return nil }
        func pictures(_ s: ClipSampler, _ n: Int) -> MLXArray {
            s.reseed(5)
            var out: [MLXArray] = []
            let per = 4, hop = max(1, Int((1 / span).rounded())), T = per * hop
            while out.count * per < n, let c = s.clip(min(T, s.longest)) {
                let z = c.latents.asType(.float32).reshaped([c.latents.dim(0)] + shape.latentShape)
                let x = decode(z), f = shape.framesPerChunk
                let y = x[.stride(from: f * hop - 1, by: f * hop)]
                eval(y); out.append(y)
            }
            return concatenated(out, axis: 0)
        }
        let train = data!
        return RealismJudge(bank: pictures(train, count), fresh: pictures(held, 160))
    }

    /// Plays `seconds` from held-out moments with their own keys and reports how much it looks like the game over time.
    func realism(_ weights: Parameters, _ j: RealismJudge, schedule: [Float], clips: Int, seconds: Double) -> [Double] {
        let s = held ?? data!, gen = min(Int(seconds / span), s.longest - T), f = shape.framesPerChunk, hop = max(1, Int((1 / span).rounded()))
        var sum = [Double](repeating: 0, count: gen / hop), n = 0.0
        for (i, c) in longClips(s, T + gen, most: clips).enumerated() {
            MLXRandom.seed(UInt64(i) + 300)
            let x = rollout(weights, context: c.z[0 ..< T], controls: rows(c.controls), count: gen, schedule: schedule)
            let y = decode(x)[.stride(from: f * hop - 1, by: f * hop)]
            for (k, v) in j.score(y).enumerated() where k < sum.count { sum[k] += v }
            n += 1
        }
        return sum.map { $0 / max(1, n) }
    }

    /// How hard the car (or camera) turns when left or right is held, compared with the real game:
    /// the sideways speed of the far half of the picture, in pixels per second at 512 wide.
    func steering(_ weights: Parameters, schedule: [Float], clips: Int, left: Int = 65, right: Int = 68) -> (made: Double, real: Double) {
        let s = held ?? data!, n = max(4, Int(2 / span)), f = shape.framesPerChunk
        // the real game: moments where one direction is held
        var turns: [Float: [Double]] = [1: [], -1: []]
        for (i, file) in s.files.enumerated() {
            var j = 1
            while j + 3 < file.chunks {
                let c = file.controls(j ..< j + 3), l = c.allSatisfy { $0[left] > 0.9 && $0[right] < 0.1 }, r = c.allSatisfy { $0[right] > 0.9 && $0[left] < 0.1 }
                if l || r, !s.isLeftOut(file: i, j - 1 ..< j + 3), turns[l ? 1 : -1]!.count < 60 {
                    let x = decode(file.latents(j ..< j + 3).asType(.float32).reshaped([3] + shape.latentShape))
                    turns[l ? 1 : -1]!.append(Self.sideways(x[(f * 2 - 1)...], fps: d.picture.fps))
                    j += 8
                } else { j += 1 }
            }
        }
        func mean(_ a: [Double]) -> Double { a.isEmpty ? 0 : a.reduce(0, +) / Double(a.count) }
        var made: [Double] = []
        for (i, c) in longClips(s, T + n, most: clips).enumerated() {
            var speed: [Double] = []
            for (a, b) in [(left, right), (right, left)] {
                var r = c.controls
                for j in T ..< r.count { r[j] = [Float](repeating: 0, count: r[j].count); r[j][87] = 1; r[j][a] = 1; r[j][b] = 0 }
                MLXRandom.seed(UInt64(i) + 500)
                let x = decode(rollout(weights, context: c.z[0 ..< T], controls: rows(r), count: n, schedule: schedule))
                speed.append(Self.sideways(x[(x.dim(0) / 3)...], fps: d.picture.fps))
            }
            made.append(speed[0] - speed[1])
        }
        return (mean(made), mean(turns[1]!) - mean(turns[-1]!))
    }

    /// Average sideways speed in pixels per second, from pictures 4 frames apart (positive = the scenery moves right).
    private static func sideways(_ x: MLXArray, fps: Double) -> Double {
        let h = x.dim(1), w = x.dim(2)
        // brightness of the band around the horizon, one value per column and row group, without its average
        var g = x[0..., (h / 4) ..< (h * 5 / 8)].asType(.float32).mean(axis: -1)
        let rows = g.dim(1) / 8
        g = g[0..., 0 ..< rows * 8].reshaped(g.dim(0), rows, 8, w).mean(axis: 2)
        g = g - g.mean(axis: -1, keepDims: true)
        let n = g.dim(0), v = g.asArray(Float.self), most = 48, hop = 4
        var total = 0.0, count = 0.0
        var i = 0
        while i + hop < n {
            var best = (Float.infinity, 0)
            for d in -most ... most {
                var e: Float = 0, m: Float = 0
                for r in 0 ..< rows { for c in stride(from: max(0, -d), to: min(w, w - d), by: 2) { e += abs(v[(i * rows + r) * w + c] - v[((i + hop) * rows + r) * w + c + d]); m += 1 } }
                e /= m
                if e < best.0 { best = (e, d) }
            }
            total += Double(best.1); count += 1
            i += hop
        }
        return count > 0 ? total / count * fps / Double(hop) : 0
    }
}
