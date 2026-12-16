import Foundation
import MLX
import MLXNN
import MLXRandom
import WTCore
import WTMedia
import WTModel

/// Fine-tunes the part that turns a world's compact pictures into real ones, on this game's own
/// footage: roads, window grids, the dashboard and text come out sharper. Half of the time it sees
/// compact pictures the world has redrawn, next to the real ones they should become, so it also learns
/// to clean up the world's own habits (a faint grid on smooth surfaces). The world itself doesn't
/// change, so this can't make play less stable.
extension WaypointTrainer {
    /// Short moments from all over the recordings, read straight from the videos while training.
    final class MomentReader: @unchecked Sendable {
        private let recordings: [URL], picture: PictureSettings, frames: Int
        private let cond = NSCondition()
        private var ready: [Moment] = [], closed = false, views: [URL: RecordingView] = [:]
        private var rng = SeededRandom(21), lengths: [Double] = []
        static let width = LatentStore.width, height = LatentStore.height
        struct Moment { var pixels: [UInt8]; var controls: [[Float]] }
        private let perChunk: Int

        init?(_ recordings: [URL], picture: PictureSettings, frames: Int, perChunk: Int) {
            self.perChunk = perChunk
            let long = recordings.compactMap { u -> (URL, Double)? in (try? RecordingIO.readMeta(u)).flatMap { $0.duration > Double(frames + 8) / picture.fps ? (u, $0.duration) : nil } }
            guard !long.isEmpty else { return nil }
            self.recordings = long.map(\.0); self.picture = picture; self.frames = frames
            var t = 0.0
            lengths = long.map { t += $0.1; return t }
            for _ in 0 ..< 4 { Thread.detachNewThread { [self] in while fill() {} } }
        }
        private func fill() -> Bool {
            cond.lock()
            while ready.count >= 12, !closed { cond.wait() }
            if closed { cond.unlock(); return false }
            let x = rng.unit() * lengths.last!, i = lengths.firstIndex { $0 >= x } ?? 0, at = rng.unit(), u = recordings[i], known = views[u]
            cond.unlock()
            guard let v = known ?? (try? RecordingView(u, picture: picture)) else { return true }
            let need = Double(frames + 2) / picture.fps, start = v.first + at * max(0, v.last - v.first - need)
            var px = [UInt8]()
            px.reserveCapacity(frames * Self.width * Self.height * 3)
            try? v.frames(from: start, width: Self.width, height: Self.height) { [frames] k, b in px.append(contentsOf: b); return k + 1 < frames }
            cond.lock()
            if views.count > 400 { views = [:] }
            views[u] = v
            if px.count == frames * Self.width * Self.height * 3, !v.isLeftOut(from: start, to: start + need) {
                ready.append(Moment(pixels: px, controls: v.controls(from: start, chunks: frames / perChunk, framesPerChunk: perChunk).map(\.values)))
            }
            cond.broadcast(); cond.unlock()
            return true
        }
        func next() -> Moment? {
            cond.lock(); defer { cond.unlock() }
            let limit = Date().addingTimeInterval(60)
            while ready.isEmpty { if !cond.wait(until: limit) { return nil } }
            let r = ready.removeFirst()
            cond.broadcast()
            return r
        }
        func close() { cond.lock(); closed = true; cond.broadcast(); cond.unlock() }
    }

    static let pictureSteps = 1500

    func sharpen(steps: Int) throws {
        // 5 chunks: the first two only warm the codec's own memory up.
        let n = shape.framesPerChunk, chunks = n == 1 ? 8 : 5, skip = n == 1 ? 2 : 2, lag = RecordingView.lag(framesPerChunk: n)
        guard let reader = MomentReader(job.request.trainRecordings, picture: d.picture, frames: chunks * n, perChunk: n) else { return }
        defer { reader.close() }
        job.emit(.phase(.picture, ""))
        let encoder = codec.w.filter { $0.key.hasPrefix("encoder.") }.mapValues { $0.asType(.float32) }
        var p = codec.decoderWeights, average = MovingAverage(p, decay: 0.995)
        let W = LatentStore.width, H = LatentStore.height
        func conv(_ n: String, _ x: MLXArray, stride: Int = 1, pad: Int = 1) -> MLXArray {
            let y = conv2d(x, encoder[n + ".weight"]!, stride: IntOrPair(stride), padding: IntOrPair(pad))
            return encoder[n + ".bias"].map { y + $0 } ?? y
        }
        /// What the codec's own first layers see: edges and textures, not just pixels.
        func features(_ x: MLXArray) -> [MLXArray] {
            let t = x.dim(0)
            let f0 = relu(conv("encoder.0", x.reshaped([t, H / 2, 2, W / 2, 2, 3]).transposed(0, 1, 3, 5, 2, 4).reshaped(t, H / 2, W / 2, 12)))
            let f1 = conv("encoder.3", conv("encoder.2.conv", concatenated([f0, f0], axis: -1), pad: 0), stride: 2)
            return [f0, f1, relu(conv("encoder.4.conv.0", concatenated([f1, f1], axis: -1)))]
        }
        func across(_ x: MLXArray) -> [MLXArray] { [x[0..., 1...] - x[0..., ..<(-1)], x[0..., 0..., 1...] - x[0..., 0..., ..<(-1)]] }
        func distance(_ a: MLXArray, _ b: MLXArray) -> MLXArray {
            var l = mean(abs(a - b))
            for (x, y) in zip(across(a), across(b)) { l = l + mean(abs(x - y)) }
            for (x, y) in zip(features(a), features(b)) { l = l + 0.05 * mean(abs(x - y)) / (mean(abs(y)) + 1e-3) }
            return l
        }
        func draw(_ p: Parameters, _ z: MLXArray) -> MLXArray {
            var st = TinyCodec.State()
            let y = TinyCodec.decode(z, weights: p, state: &st)
            return n == 1 ? y.reshaped([z.dim(0), 4] + y.shape.dropFirst())[skip..., 3] : y[(skip * n)...]
        }
        // The world's own hand: real pictures, blurred with noise to the level of its last step, then
        // finished by the world.
        let hand: Parameters = tunes ? (player.isEmpty ? [:] : merged(player)) : (player.isEmpty ? teacherAverage?.values ?? teacher : player).mapValues { $0.asType(.bfloat16) }
        eval(Array(hand.values))
        let names = hand.keys.sorted(), places = Array(0 ..< chunks), m = masks(places), last = Self.playSchedule[Self.playSchedule.count - 2], P = shape.patchWidth, N = N
        let finish = compile { [unowned self] (a: [MLXArray]) -> [MLXArray] in
            [a[0] - a[1].reshaped(1, chunks, 1, 1) * graph(Dictionary(uniqueKeysWithValues: zip(names, a[6...])), x: a[0], sigma: a[1], controls: a[2], positions: a[3], masks: (a[4], a[5])).0.asType(.float32)]
        }
        func redrawn(_ z: MLXArray, _ controls: [[Float]], _ level: Float) -> MLXArray {
            let t = Waypoint.toTokens(z).expandedDimensions(axis: 0), s = MLXArray(places.map { $0 < skip ? Float(0) : level }, [1, chunks]), w = s.reshaped(1, chunks, 1, 1)
            let x = (1 - w) * t + w * MLXRandom.normal([1, chunks, N, P])
            return Waypoint.toLatent(finish([x, s, MLXArray(rows(controls).flatMap { $0 }, [1, chunks, ControlVector.width]), MLXArray(places.map(Int32.init), [1, chunks]), m.local, m.global] + names.map { hand[$0]! })[0][0])
        }
        let adam = NamedAdam(p, loss: { p, a in [distance(draw(p, a[0]), a[1])] })
        let first = step
        var clock = Date(), timed = 0, recent: [Float] = []
        for k in 1 ... steps {
            job.control.wait()
            if job.control.isStopped { break }
            guard let moment = reader.next() else { break }
            let f = MLXArray(moment.pixels, [chunks * n, H, W, 3]).asType(.float32) / 255
            codec.encoderState = TinyCodec.State()
            var z = codec.encode(f, framesPerChunk: n).asType(.float32)
            if !hand.isEmpty, data.random() < 0.5 { z = redrawn(z, moment.controls, last * Float(data.random(0.7 ..< 1.2))) }
            // worlds draw slightly rougher pictures than the encoder does
            z = z + MLXRandom.normal(z.shape) * Float(0.08 * data.random())
            let target = f[(skip * n - lag) ..< (chunks * n - lag)]
            let rate = 2e-4 * min(1, Double(k) / 50) * (0.05 + 0.95 * 0.5 * (1 + cos(.pi * Double(k) / Double(steps))))
            let (q, out) = adam.update(p, rate: Float(rate), inputs: [z, target])
            p = q; average.add(q)
            eval(out + Array(q.values) + adam.arrays + Array(average.values.values))
            step = first + k; timed += 1
            recent.append(out[0].item(Float.self))
            if k == 3 { clock = Date(); timed = 0 }
            if k % 10 == 0 {
                if timed > 0 { secondsPerStep = Date().timeIntervalSince(clock) / Double(timed) }
                job.emit(.progress(WorldProgress(step: step, totalSteps: max(total, step), runStart: runStart, loss: Double(recent.suffix(50).reduce(0, +)) / Double(min(50, recent.count)), learningRate: rate,
                                                 secondsPerStep: secondsPerStep, gameSecondsPerSecond: secondsPerStep > 0 ? Double(chunks) * span / secondsPerStep : 0,
                                                 passes: chunksSeen / Double(max(1, data.totalChunks)), peakMemoryGB: Double(Memory.peakMemory) / 1e9, phase: .picture)))
            }
        }
        guard step > first else { return }
        // Keep it only if it really draws held-out footage better.
        let tuned = average.values, held = MomentReader(job.request.heldOutRecordings.isEmpty ? job.request.trainRecordings : job.request.heldOutRecordings, picture: d.picture, frames: chunks * n, perChunk: n)
        defer { held?.close() }
        var before = 0.0, after = 0.0, looked = 0.0
        for k in 0 ..< 24 {
            guard let moment = held?.next() else { break }
            looked += 1
            let f = MLXArray(moment.pixels, [chunks * n, H, W, 3]).asType(.float32) / 255
            codec.encoderState = TinyCodec.State()
            let real = codec.encode(f, framesPerChunk: n).asType(.float32), z = hand.isEmpty || k % 2 == 0 ? real : redrawn(real, moment.controls, last), target = f[(skip * n - lag) ..< (chunks * n - lag)]
            before += Double(distance(draw(codec.decoderWeights, z), target).item(Float.self)); after += Double(distance(draw(tuned, z), target).item(Float.self))
        }
        job.emit(.log(String(format: "Picture error on held-out footage: %.4f before, %.4f after", before / max(1, looked), after / max(1, looked))))
        if after < before {
            let tmp = job.package.url.appendingPathComponent("picture.partial.safetensors")
            try MLX.save(arrays: tuned.mapValues { $0.asType(.float16) }, url: tmp)
            try? FileManager.default.removeItem(at: job.package.pictureURL)
            try FileManager.default.moveItem(at: tmp, to: job.package.pictureURL)
        }
        Memory.clearCache()
    }
}
