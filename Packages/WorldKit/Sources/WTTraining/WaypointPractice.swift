import Foundation
import MLX
import MLXRandom
import WTCore
import WTModel

/// Stage 2: the fast player learns from its own play.
///
/// Every step the player continues a drive it is already on (real start, then its own pictures),
/// with the recorded controls or with ones borrowed from another recording, so it also practises
/// moves nobody recorded. The teacher and the critic each look at a noised copy of what it drew:
/// the teacher says which way real pictures lie, the critic which way the player's own lie, and
/// the player moves along the difference.
extension WaypointTrainer {
    static let playSchedule = Waypoint.playSchedule(steps: 3)
    private static let controlGuidance: Float = 1.5
    private static let criticStepsPerStep = 2, criticWarmUp = 60

    /// A drive in progress.
    final class Drive {
        var rows: [[Float]], t0: Int, length: Int, position = 0
        /// Chunk number, and its keys and values per layer.
        var memory: [(t: Int, cache: WaypointGraph.Cache)] = []
        /// What was shown so far, as tokens [1, 1, N, 128].
        var pictures: [MLXArray] = []
        init(rows: [[Float]], t0: Int, length: Int) { self.rows = rows; self.t0 = t0; self.length = length }
    }

    final class Practice {
        var critic: Parameters, criticAdam: NamedAdam, playerAdam: NamedAdam, average: MovingAverage
        var merged: Parameters = [:], drive: Drive?
        var passes: [String: ([MLXArray]) -> [MLXArray]] = [:]
        let merge: ([MLXArray]) -> [MLXArray], clean: ([MLXArray]) -> [MLXArray], draw: ([MLXArray]) -> [MLXArray]
        init(critic: Parameters, criticAdam: NamedAdam, playerAdam: NamedAdam, average: MovingAverage, merge: @escaping ([MLXArray]) -> [MLXArray],
             clean: @escaping ([MLXArray]) -> [MLXArray], draw: @escaping ([MLXArray]) -> [MLXArray]) {
            self.critic = critic; self.criticAdam = criticAdam; self.playerAdam = playerAdam; self.average = average
            self.merge = merge; self.clean = clean; self.draw = draw
        }
    }

    // MARK: The player, chunk by chunk

    /// The player's weights baked into the base, for drawing fast.
    private func bake(_ s: Practice) {
        guard tunes else { s.merged = player.mapValues { $0.asType(.bfloat16) }; eval(Array(s.merged.values)); return }
        s.merged = merged(player, s.merge)
    }
    /// A fine-tune's own weights, baked into the parts of the base it changes.
    func merged(_ p: Parameters, _ merge: ([MLXArray]) -> [MLXArray] = WaypointTrainer.bakeLayers) -> Parameters {
        let t = Waypoint.loraTargets
        let out = merge(t.map { base[$0 + ".weight"]! } + t.map { p[$0 + ".A"]! } + t.map { p[$0 + ".B"]! })
        var w = Dictionary(uniqueKeysWithValues: zip(t.map { $0 + ".weight" }, out))
        for n in Waypoint.fullyTrained { w[n] = p[n]!.asType(.bfloat16) }
        eval(Array(w.values))
        return w
    }
    /// (weights, A, B) → weights + B·A.
    static func bakeLayers(_ a: [MLXArray]) -> [MLXArray] {
        let n = a.count / 3
        return (0 ..< n).map { (a[$0].asType(.float32) + matmul(a[2 * n + $0], a[n + $0])).asType(.bfloat16) }
    }

    private func pass(_ s: Practice, _ d: Drive, _ x: MLXArray, _ level: Float) -> (MLXArray, WaypointGraph.Cache) {
        let t = d.t0 + d.position, shape = shape
        var flat: [MLXArray] = [], has: [Bool] = []
        for i in 0 ..< shape.layers {
            let seen = d.memory.filter { shape.isGlobal(i) ? ($0.t % shape.globalDilation == 0 && t - $0.t < shape.globalWindow) : t - $0.t <= shape.localWindow }
            has.append(!seen.isEmpty)
            if !seen.isEmpty { flat.append(concatenated(seen.map { $0.cache[i]!.keys }, axis: 2)); flat.append(concatenated(seen.map { $0.cache[i]!.values }, axis: 2)) }
        }
        let names = s.merged.keys.sorted()
        let key = "\(flat.first?.dim(2) ?? 0)-\(has.count > 3 && has[3] ? flat[(has[0 ..< 3].filter { $0 }.count) * 2].dim(2) : 0)"
        if s.passes[key] == nil {
            s.passes[key] = compile { [unowned self] (a: [MLXArray]) -> [MLXArray] in
                let p = Dictionary(uniqueKeysWithValues: zip(names, a[4 ..< 4 + names.count]))
                var rest = Array(a[(4 + names.count)...])[...], cache: WaypointGraph.Cache = []
                for h in has { if h { let k = rest.removeFirst(), v = rest.removeFirst(); cache.append((k, v)) } else { cache.append(nil) } }
                let (v, kept) = graph(p, x: a[0], sigma: a[1], controls: a[2], positions: a[3], masks: nil, cache: cache, returnsCache: true)
                return [v] + kept.flatMap { [$0!.keys, $0!.values] }
            }
        }
        let out = s.passes[key]!([x, MLXArray(level, dtype: .float32).reshaped(1, 1), MLXArray(d.rows[d.position], [1, 1, ControlVector.width]), MLXArray(Int32(t)).reshaped(1, 1)]
            + names.map { s.merged[$0]! } + flat)
        return (out[0], (0 ..< shape.layers).map { (out[1 + 2 * $0], out[2 + 2 * $0]) })
    }

    private func remember(_ s: Practice, _ d: Drive, _ x: MLXArray) {
        let (_, kept) = pass(s, d, x, 0)
        eval(kept.flatMap { [$0!.keys, $0!.values] })
        d.memory.append((d.t0 + d.position, kept)); d.pictures.append(x)
        if d.memory.count > shape.globalWindow { d.memory.removeFirst() }
        d.position += 1
    }

    /// A real start, then controls for up to half a minute: the recording's own for a while, then
    /// stretches from others. So any recording can start a long drive, however short it is.
    private func newDrive(_ s: Practice) -> Drive {
        let H = history
        var n = min(H + fresh * data.int(1 ..< 7), data.longest); n -= max(0, n - H) % fresh
        while n > H, data.clip(n) == nil { n -= fresh }
        let c = data.clip(max(H, n))!
        var r = rows(c.controls)
        if data.random() < 0.4 { r = Array(r[..<H]) }
        while r.count < H + longestDrive, let other = data.clip(min(data.longest, fresh * data.int(1 ..< 7))) { r += rows(other.controls) }
        let d = Drive(rows: r, t0: data.int(0 ..< 512), length: min(r.count, H + longestDrive)), z = tokens(c.latents[0 ..< H])
        for j in 0 ..< H { remember(s, d, z[j].reshaped(1, 1, N, shape.patchWidth)) }
        return d
    }

    /// Draws the next chunks exactly as Play does. Returns each chunk's input at every noise level.
    private func play(_ s: Practice, _ d: Drive) -> [[MLXArray]] {
        let levels = Self.playSchedule
        return (0 ..< fresh).map { _ in
            var x = MLXRandom.normal([1, 1, N, shape.patchWidth]), seen: [MLXArray] = []
            for k in 0 ..< levels.count - 1 { seen.append(x); x = x + (levels[k + 1] - levels[k]) * pass(s, d, x, levels[k]).0.asType(.float32) }
            remember(s, d, x)
            return seen
        }
    }

    // MARK: Training

    func practise(from begin: Int, to steps: Int) throws {
        job.emit(.phase(.selfPlay, ""))
        if player.isEmpty { player = firstPlayer() }
        if job.control.isStopped { player = [:]; return }
        let frozen = (teacherAverage?.values ?? teacher).mapValues { $0.asType(.bfloat16) }, names = frozen.keys.sorted()
        eval(Array(frozen.values))
        let H = history, K = fresh, P = shape.patchWidth, N = N
        let wide = compile { [unowned self] (a: [MLXArray]) -> [MLXArray] in // what a network thinks the clean picture is
            let p = Dictionary(uniqueKeysWithValues: zip(names, a[6...]))
            return [a[0].asType(.float32) - a[1].reshaped(1, H + K, 1, 1) * graph(p, x: a[0], sigma: a[1], controls: a[2], positions: a[3], masks: (a[4], a[5])).0.asType(.float32)]
        }
        // a: noisy inputs, level, controls, positions, masks, caches
        func guess(_ p: Parameters, _ a: ArraySlice<MLXArray>) -> MLXArray {
            let a = Array(a)
            let cache: WaypointGraph.Cache = (0 ..< shape.layers).map { (a[6 + 2 * $0], a[7 + 2 * $0]) }
            return a[0] - a[1] * graph(p, x: a[0], sigma: broadcast(a[1], to: [1, K]), controls: a[2], positions: a[3], masks: (a[4], a[5]), cache: cache).0.asType(.float32)
        }
        let playerNames = player.keys.sorted()
        let draw = compile { (a: [MLXArray]) -> [MLXArray] in [guess(Dictionary(uniqueKeysWithValues: zip(playerNames, a)), a[playerNames.count...])] }
        let merge = compile(WaypointTrainer.bakeLayers)
        let critic = Self.part(restored, "critic.") ?? (teacherAverage?.values ?? teacher)
        let criticAdam = NamedAdam(critic, beta1: 0, rateShare: share, loss: { [unowned self] p, a in
            let s = a[1].reshaped(1, H + K, 1, 1), v = graph(p, x: (1 - s) * a[0] + s * a[6], sigma: a[1], controls: a[2], positions: a[3], masks: (a[4], a[5])).0.asType(.float32)
            let w = (a[1][0] .> 0).asType(.float32)
            return [sum(mean(square(v - (a[6] - a[0])), axes: [0, 2, 3]) * w) / sum(w)]
        })
        let playerAdam = NamedAdam(player, beta1: 0, rateShare: share, loss: { p, a in [0.5 * mean(square(guess(p, a[1...]) - a[0]))] })
        criticAdam.load(restored, prefix: "critic-adam."); playerAdam.load(restored, prefix: "player-adam.")
        let s = Practice(critic: critic, criticAdam: criticAdam, playerAdam: playerAdam, average: MovingAverage(player, decay: 0.995, share: 0.25, after: begin), merge: merge, clean: wide, draw: draw)
        var gaps = earlierLosses(.selfPlay, done: begin)
        restored = [:]
        bake(s)
        // Everything the teacher trained on (its moments) can go now.
        teacherAdam = nil
        Memory.clearCache()

        func noise() -> Float { let u = Float(0.02 + 0.96 * data.random()); return 2 * u / (1 + u) }
        func clean(_ p: Parameters, _ x: MLXArray, _ rest: [MLXArray]) -> MLXArray { let r = s.clean([x] + rest + names.map { p[$0]! })[0]; eval(r); return r }
        let warm = criticAdam.step == 0 ? Self.criticWarmUp : 0, first = step - begin
        var clock = Date(), timed = 0, dropped = 0
        for k in (begin + 1 - warm) ... steps {
            job.control.wait()
            if job.control.isStopped { break }
            if s.drive == nil || s.drive!.position + K > s.drive!.length || data.random() > 0.8 { s.drive = newDrive(s) }
            let d = s.drive!, fromStart = d.position == H
            let seen = play(s, d), end = d.position, from = end - H - K
            let chunks = (from ..< end).map { $0 + d.t0 }, new = Array(chunks.suffix(K))
            let pick = data.int(0 ..< Self.playSchedule.count - 1), level = Self.playSchedule[pick]
            let x = concatenated(seen.map { $0[pick] }, axis: 1)
            let recent = d.memory.suffix(H + K)
            let caches = (0 ..< shape.layers).flatMap { i in [concatenated(recent.map { $0.cache[i]!.keys }, axis: 2), concatenated(recent.map { $0.cache[i]!.values }, axis: 2)] }
            let controls = MLXArray((from ..< end).flatMap { d.rows[$0] }, [1, H + K, ControlVector.width]), mine = controls[0..., H...]
            let sees = graph.masks(queries: new, kept: chunks, selfOnly: true), m = masks(chunks), at = MLXArray(chunks.map(Int32.init), [1, H + K])
            let inputs = [x, MLXArray(level), mine, MLXArray(new.map(Int32.init), [1, K]), sees.local, sees.global] + caches
            let drawn = s.draw(playerNames.map { player[$0]! } + inputs)[0]
            eval(drawn)
            let whole = concatenated([concatenated(Array(d.pictures[from ..< from + H]), axis: 1).asType(.float32), drawn], axis: 1)
            // Near a real start the history is real. Later it is the player's own, so it gets judged too.
            let known = fromStart ? H : 0
            func levels(_ f: () -> Float) -> MLXArray { MLXArray((0 ..< H + K).map { $0 < known ? 0 : f() }, [1, H + K]) }

            var fellApart = false
            if k > begin {
                let n = noise(), sig = levels { n }, w = sig.reshaped(1, H + K, 1, 1), noisy = (1 - w) * whole + w * MLXRandom.normal(whole.shape)
                let own = clean(s.critic, noisy, [sig, controls, at, m.local, m.global])
                var real = clean(frozen, noisy, [sig, controls, at, m.local, m.global])
                real = real + (Self.controlGuidance - 1) * (real - clean(frozen, noisy, [sig, controls * 0, at, m.local, m.global]))
                let a = own[0..., H...], b = real[0..., H...], off = mean(abs(a - b)).item(Float.self)
                // Now and then a drive falls apart completely. There is nothing to learn from it, and
                // one such correction, dozens of times the usual size, can throw the whole world off.
                let usual = gaps.suffix(50).sorted()
                fellApart = !off.isFinite || (usual.count >= 10 && off > 4 * usual[usual.count / 2])
                if fellApart { s.drive = nil; dropped += 1 } else {
                    let size = maximum(mean(abs(drawn - b), axes: [2, 3], keepDims: true), MLXArray(Float(0.02)))
                    let target = drawn - (a - b) / size
                    // Smaller steps at the end: this kind of learning circles around its goal instead of settling on it.
                    let left = 1 - Double(k) / Double(max(1, steps)), rate = playerRate * min(1, Double(playerAdam.step + 1) / 20) * min(1, 0.15 + 0.85 * left / 0.5)
                    let (p, out) = playerAdam.update(player, rate: Float(rate), inputs: [target] + inputs)
                    player = p; s.average.add(p)
                    eval(out + Array(p.values) + playerAdam.arrays + Array(s.average.values.values))
                    gaps.append(off)
                    bake(s)
                }
            }
            for _ in 0 ..< (fellApart ? 0 : Self.criticStepsPerStep) {
                let n = noise(), same = data.random() < 0.6, sig = levels { same ? n : noise() }
                let (p, out) = criticAdam.update(s.critic, rate: Float(1e-4 * min(1, Double(criticAdam.step + 1) / 20)), inputs: [whole, sig, controls, at, m.local, m.global, MLXRandom.normal(whole.shape)])
                s.critic = p
                eval(out + Array(p.values) + criticAdam.arrays)
            }
            if k <= begin { if k % 10 == 0 { job.emit(.phase(.selfPlay, "Getting ready")) }; continue }
            step = first + k; chunksSeen += Double(K); timed += 1
            if k == begin + 3 { clock = Date(); timed = 0 }
            if k % 10 == 0 { Memory.clearCache() }
            if k % 5 == 0 {
                if timed > 0 { secondsPerStep = Date().timeIntervalSince(clock) / Double(timed) }
                if timed >= 50 { clock = Date(); timed = 0 }
                losses = Array(gaps.suffix(50))
                progress(rate: playerRate, phase: .selfPlay)
            }
            // These steps take about five times as long as the first stage's, so it looks five times as often (in steps).
            let t = self.d.training, checks = k % max(25, t.validateEvery * 2 / 5) == 0 || k == steps, shows = k % max(25, t.previewEvery / 5) == 0 || k == steps
            if checks || shows {
                // Saved first, so stopping during a check loses nothing.
                let saved = checks ? try savePlayer(s, losses: gaps) : nil
                job.emit(.phase(.validating, ""))
                if dropped > 0 { job.emit(.log("\(dropped) drives that fell apart were left out")); dropped = 0 }
                let weights = playable(s.average.values)
                if let saved, let m = longCheck(weights) { job.emit(.validation(m)); try score(saved, m) }
                if shows, !job.control.isStopped { try preview(weights, schedule: Self.playSchedule, seconds: 12) }
                MLXRandom.seed(UInt64(data.int(0 ..< 1 << 40))) // checks always use the same noise; practice shouldn't
                job.emit(.phase(.selfPlay, ""))
                clock = Date(); timed = 0
            }
        }
        if job.control.isStopped, step > first + begin, !isSaved { try savePlayer(s, losses: gaps) }
        player = s.average.values // what Play uses, and what the next stage should see
    }

    /// Where practice begins. The pretrained model draws clean pictures in a few steps but doesn't know
    /// the game; the teacher knows the game but needs many steps. Part of the way from one to the other
    /// beats both, and how far is measured, because it depends on the game and on how much it learned.
    private func firstPlayer() -> Parameters {
        let t = teacherAverage?.values ?? teacher
        guard tunes else { return t } // nothing to blend with: from scratch it starts as its teacher
        job.emit(.phase(.selfPlay, "Finding the best starting point"))
        var best: (blend: Float, score: Double)?
        func look(_ b: Float) {
            guard !job.control.isStopped, let m = longCheck(playable(blend(t, b))) else { return }
            job.emit(.log(String(format: "Starting %.0f%% of the way to the teacher: long-play score %.3f", b * 100, m.heldOut)))
            if best == nil || m.heldOut < best!.score { best = (b, m.heldOut) }
            Memory.clearCache()
        }
        look(0.6); look(0.85)
        look(best?.blend == 0.85 ? 1 : 0.35)
        return blend(t, best?.blend ?? 0.6).mapValues { $0 + 0 }
    }

    /// Part of a fine-tune: 0 = the pretrained model, 1 = all of it.
    func blend(_ p: Parameters, _ share: Float) -> Parameters {
        var p = p
        for (n, v) in p {
            if n.hasSuffix(".B") { p[n] = v * share } else if !n.hasSuffix(".A"), let b = base[n] { p[n] = b.asType(.float32) * (1 - share) + v.asType(.float32) * share }
        }
        eval(Array(p.values))
        return p
    }

    private var d0Rate: Double { d.training.learningRate / 1e-4 }
    /// A world of its own changes every weight it has, a fine-tune only small low-rank parts. At the fine-tune's
    /// rate a world from scratch jumped between better and much worse from one check to the next (1.13, 1.71, 1.12);
    /// at a third it got better at every check, and at a tenth it hardly moved in 400 updates.
    private var playerRate: Double { 3e-5 * d0Rate * (tunes ? 1 : 0.3) }

    @discardableResult
    private func savePlayer(_ s: Practice, losses: [Float]) throws -> CheckpointInfo {
        let trained = player
        player = s.average.values
        defer { player = trained }
        return try save("step-\(step)", score: nil, critic: s.critic, moments: s.criticAdam.state(prefix: "critic-adam.").merging(s.playerAdam.state(prefix: "player-adam.")) { $1 }.merging(place(losses)) { $1 })
    }

    /// Writes a checkpoint's score into it, and keeps a copy as the best one if it is.
    private func score(_ c: CheckpointInfo, _ m: WorldMetrics) throws {
        var c = c
        c.heldOut = m.heldOut; c.scoring = m.realism == nil ? nil : 3
        try job.package.writeInfo(c)
        job.emit(.checkpoint(c))
        let best = job.package.checkpoints().first { $0.isBest && $0.playable != false && $0.scoring == c.scoring }
        guard best?.heldOut == nil || m.heldOut < best!.heldOut! else { return }
        // A copy takes no extra space on this Mac's disk. The optimizers' state stays with the newest one.
        let fm = FileManager.default, dir = job.package.checkpoint(WorldPackage.best), tmp = job.package.checkpoint(".best.partial")
        try? fm.removeItem(at: tmp)
        try fm.copyItem(at: job.package.checkpoint(c.name), to: tmp)
        try? fm.removeItem(at: tmp.appendingPathComponent("optimizer.safetensors"))
        c.name = WorldPackage.best
        try WorldPackage.write(c, to: tmp)
        try? fm.removeItem(at: dir)
        try fm.moveItem(at: tmp, to: dir)
        job.emit(.checkpoint(c))
    }

    /// Plays on from real starts for 24 seconds: the recording's controls for the first ten, then the same
    /// again. How real it looks and how it steers make the score; how far the first ten seconds are from
    /// what really happened is reported too.
    /// nil = stopped, or no recording is long enough to tell.
    func longCheck(_ weights: Parameters, schedule: [Float] = playSchedule, clips: Int = 6) -> WorldMetrics? {
        // Held-out recordings that are too short can't tell; the ones it learned from are better than nothing.
        let least = Int(2 / span), s = held.flatMap { $0.longest >= T + least ? $0 : nil } ?? data!, gen = min(Int(10 / span), s.longest - T)
        guard gen >= least else { return nil }
        if !hasJudge { hasJudge = true; judge = makeJudge(); turns = findTurns(); Memory.clearCache() }
        let f = shape.framesPerChunk, hop = max(1, Int((1 / span).rounded())), far = max(gen, Int(24 / span))
        var errors = [Double](repeating: 0, count: gen), n = 0.0, lively = 0.0, spread = 0.0, unreal = [Double](repeating: 0, count: far / hop)
        for c in longClips(s, T + gen, most: clips) {
            guard goesOn else { return nil }
            let z = c.z
            MLXRandom.seed(UInt64(n) + 100)
            let keys = c.controls + (gen ..< max(gen + 1, far)).map { c.controls[T + $0 % gen] }
            let x = rollout(weights, context: z[0 ..< T], controls: rows(keys), count: far, schedule: schedule), y = z[T...]
            let e = mean(square(x[0 ..< gen] - y), axes: [1, 2, 3]).asArray(Float.self)
            for (j, v) in e.enumerated() { errors[j] += Double(v) }
            let a = decode(x), b = decode(y)
            func detail(_ f: MLXArray) -> Double { Double((mean(abs(f[0..., 1...] - f[0..., ..<(-1)])) + mean(abs(f[0..., 0..., 1...] - f[0..., 0..., ..<(-1)]))).item(Float.self)) }
            lively += detail(a[(far * f * 3 / 4)...].asType(.float32)) / max(1e-6, detail(b[(gen * f * 3 / 4)...].asType(.float32)))
            spread += Double(MLX.variance(y).item(Float.self))
            if let judge { for (k, v) in judge.score(a[.stride(from: f * hop - 1, by: f * hop)]).enumerated() where k < unreal.count { unreal[k] += v } }
            n += 1
        }
        guard n > 0, spread > 0 else { return nil }
        // 1 = no more alike than two random moments of the game
        let scale = 1 / max(1e-6, 2 * spread), curve = errors.map { $0 * scale }, l = lively / n
        let points = [0.25, 1, 3, 6, 10].map { max(1, Int(($0 / span).rounded())) }.filter { $0 <= gen }.map { HorizonError(seconds: Double($0) * span, error: curve[$0 - 1]) }
        var t: (turning: Double, controlUse: Double)?
        if let turns { t = steer(weights, turns, schedule: schedule); if t == nil { return nil } }
        var m = WorldMetrics(step: step, heldOut: curve.reduce(0, +) / Double(gen) * (1 + abs(log(max(l, 0.05)))), controlUse: t?.controlUse ?? 1, longPlay: points, liveliness: l, phase: .selfPlay, turning: t?.turning)
        if judge != nil, !unreal.isEmpty {
            let r = unreal.map { $0 / n }
            m.realism = r.enumerated().map { HorizonError(seconds: Double(($0.offset + 1) * hop) * span, error: $0.element) }
            // 0 = looks and steers like the real game
            m.heldOut = max(0, r.reduce(0, +) / Double(r.count) - 1) + (t.map { 0.2 * min(2, abs(log(max(0.05, $0.turning)))) } ?? 0)
        }
        return m
    }

    func longClips(_ s: ClipSampler, _ want: Int, most: Int = 8) -> [(z: MLXArray, controls: [[Float]])] {
        // Always the same moments: eventful ones from different recordings.
        var out: [(MLXArray, [[Float]])] = []
        let long = s.files.enumerated().filter { $0.element.chunks >= want }.sorted { $0.element.chunks > $1.element.chunks }
        for (f, file) in long where out.count < most {
            // From its middle, or the free stretch nearest to it.
            let middle = (file.chunks - want) / 2
            guard let a = (0 ... file.chunks - want).sorted(by: { abs($0 - middle) < abs($1 - middle) }).first(where: { !s.isLeftOut(file: f, $0 ..< $0 + want) }) else { continue }
            out.append((file.latents(a ..< a + want).asType(.float32).reshaped([want] + shape.latentShape), file.controls(a ..< a + want)))
        }
        return out
    }
}
