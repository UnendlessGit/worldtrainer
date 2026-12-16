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

/// A way to turn: two opposite keys, or the mouse.
struct Steering {
    enum Way { case keys(left: Int, right: Int), mouse(Float) }
    let way: Way

    /// -1 = left, 1 = right, 0 = neither (or both). `c`: one chunk's controls.
    func side(_ c: [Float]) -> Int {
        switch way {
        case .keys(let l, let r): c[l] > 0.9 && c[r] < 0.1 ? -1 : c[r] > 0.9 && c[l] < 0.1 ? 1 : 0
        case .mouse(let v): c[256] < -v * 0.5 ? -1 : c[256] > v * 0.5 ? 1 : 0
        }
    }
    /// The same controls with this side held instead.
    func turned(_ c: [Float], _ side: Int) -> [Float] {
        var c = c
        switch way {
        case .keys(let l, let r): c[l] = side < 0 ? 1 : 0; c[r] = side > 0 ? 1 : 0
        case .mouse: c[256] = abs(c[256]) * Float(side)
        }
        return c
    }
}

/// A moment of real play where you turn one way for a second, with what came before it.
struct TurnMoment { var z: MLXArray; var controls: [[Float]]; var side: Int; var speed: Double }

extension WaypointTrainer {
    /// Real pictures from all over the recordings for ``RealismJudge`` (nil = too few recordings to tell).
    func makeJudge(_ count: Int = 1200) -> RealismJudge? {
        guard let held, held.longest >= shape.framesPerChunk else { return nil }
        let f = shape.framesPerChunk, few = f == 1 ? 1 : 2
        func pictures(_ s: ClipSampler, _ n: Int) -> MLXArray? {
            let place = s.place; defer { s.place = place } // training goes on picking where it was
            s.reseed(5)
            var out: [MLXArray] = []
            while out.count < n, goesOn, let c = s.clip(few) {
                let y = decode(c.latents.asType(.float32).reshaped([few] + shape.latentShape))[(-1)...]
                eval(y); out.append(y)
            }
            return out.isEmpty ? nil : concatenated(out, axis: 0)
        }
        guard let bank = pictures(data, count), let fresh = pictures(held, 160), goesOn else { return nil }
        return RealismJudge(bank: bank, fresh: fresh)
    }

    private var turnLength: Int { max(2, Int(1 / span)) }

    /// Up to `most` held-out moments of turning, from as many recordings as possible.
    func findTurns(_ most: Int = 10) -> (steering: Steering, moments: [TurnMoment])? {
        let s = held ?? data!, n = turnLength
        func share(_ k: Int) -> Double { data.controls.first { $0.index == k }?.share ?? 0 }
        let wasd = min(share(65), share(68)), arrows = min(share(37), share(39))
        let steering: Steering
        if max(wasd, arrows) > 0.01 { steering = Steering(way: wasd >= arrows ? .keys(left: 65, right: 68) : .keys(left: 37, right: 39)) }
        else if data.usesMouse { steering = Steering(way: .mouse(1 / data.mouseScale)) }
        else { return nil }
        var found: [[TurnMoment]] = []
        for (i, file) in s.files.enumerated() where found.count < 40 {
            let c = file.controls(0 ..< file.chunks), side = c.map(steering.side)
            var j = T, here: [TurnMoment] = []
            while j + n <= file.chunks, here.count < 4 {
                if side[j] != 0, (j ..< j + n).allSatisfy({ side[$0] == side[j] }), !s.isLeftOut(file: i, j - T ..< j + n) {
                    let z = file.latents(j - T ..< j + n).asType(.float32).reshaped([T + n] + shape.latentShape)
                    let v = sideways(decode(z[(T - 1)...])) * Double(-side[j]) // turning right moves the scenery left
                    if v > 25 { here.append(TurnMoment(z: z, controls: Array(c[j - T ..< j + n]), side: side[j], speed: v)) }
                    j += n * 4
                } else { j += 1 }
            }
            if !here.isEmpty { found.append(here) }
        }
        var out: [TurnMoment] = []
        for k in 0 ..< 4 { for f in found where k < f.count && out.count < most { out.append(f[k]) } }
        return out.count < 3 ? nil : (steering, out)
    }

    /// Plays those moments with the real key held and with the opposite one. How hard it turns next to
    /// the real game, and how much further from the truth the wrong key leads. nil = stopped.
    func steer(_ weights: Parameters, _ t: (steering: Steering, moments: [TurnMoment]), schedule: [Float]) -> (turning: Double, controlUse: Double)? {
        var made = 0.0, real = 0.0, right = 0.0, wrong = 0.0
        for (i, m) in t.moments.enumerated() {
            guard goesOn else { return nil }
            var speed: [Double] = []
            for side in [m.side, -m.side] {
                let r = m.controls.enumerated().map { $0.offset < T ? $0.element : t.steering.turned($0.element, side) }
                MLXRandom.seed(UInt64(i) + 500)
                let x = rollout(weights, context: m.z[0 ..< T], controls: rows(r), count: turnLength, schedule: schedule)
                let e = Double(mean(square(x - m.z[T...])).item(Float.self))
                if side == m.side { right += e } else { wrong += e }
                speed.append(sideways(decode(concatenated([m.z[(T - 1) ..< T], x], axis: 0))))
            }
            made += (speed[0] - speed[1]) / 2 * Double(-m.side); real += m.speed
        }
        return (made / max(1, real), wrong / max(1e-9, right))
    }

    /// Average sideways speed in pixels per second, from pictures a quarter second apart (positive = the
    /// scenery moves right). Looks at the band around the horizon.
    private func sideways(_ x: MLXArray) -> Double {
        let h = x.dim(1), w = x.dim(2), hop = max(1, Int((d.picture.fps / 4).rounded()))
        var g = x[0..., (h / 4) ..< (h * 5 / 8)].asType(.float32).mean(axis: -1)
        let rows = g.dim(1) / 8
        g = g[0..., 0 ..< rows * 8].reshaped(g.dim(0), rows, 8, w).mean(axis: 2)
        g = g - g.mean(axis: -1, keepDims: true)
        let n = g.dim(0), v = g.asArray(Float.self), most = 64
        var total = 0.0, count = 0.0
        for i in stride(from: 0, to: max(0, n - hop), by: hop) {
            var best = (Float.infinity, 0)
            for d in -most ... most {
                var e: Float = 0, m: Float = 0
                for r in 0 ..< rows { for c in stride(from: max(0, -d), to: min(w, w - d), by: 2) { e += abs(v[(i * rows + r) * w + c] - v[((i + hop) * rows + r) * w + c + d]); m += 1 } }
                if e / m < best.0 { best = (e / m, d) }
            }
            total += Double(best.1); count += 1
        }
        return count > 0 ? total / count * d.picture.fps / Double(hop) : 0
    }
}
