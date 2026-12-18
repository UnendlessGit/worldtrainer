import Foundation
import MLX
import MLXNN
import MLXRandom
import WTCore
import WTMedia
import WTModel

/// Teaches the pretrained model a game, in two stages that share one frozen copy of it:
///
/// 1. **Teacher** ("Learning the game"). Learns to clean up noisy pictures of your recordings, given
///    what came before and the controls. Accurate, but needs many steps per picture.
/// 2. **Player** ("Practising long play"). Draws in a few steps and learns from its *own* play:
///    a critic tracks how its pictures differ from real ones as the teacher sees them, and the
///    player moves to close that gap (distribution matching with self-forcing). This keeps the
///    speed and sharpness of the original, adds your game, and stops errors from piling up.
final class WaypointTrainer {
    typealias Parameters = [String: MLXArray]
    let job: WorldTrainer, d: WorldDefinition
    let shape: WorldShape, N: Int
    /// true = fine-tuning the pretrained model with small updates; false = learning every weight from nothing.
    let tunes: Bool
    /// Chunks in a training clip.
    let T: Int
    /// The player stage looks at this many earlier chunks and this many new ones.
    let history: Int, fresh: Int, longestDrive: Int
    let levels = Array(Waypoint.schedule.dropLast())

    var base: Parameters = [:]
    var graph: WaypointGraph!
    var codec: TinyCodec!
    var data: ClipSampler!, held: ClipSampler?
    var teacher: Parameters = [:], teacherAverage: MovingAverage!, teacherAdam: NamedAdam!
    var rng = SeededRandom(7)
    private var maskCache: [String: (local: MLXArray, global: MLXArray)] = [:]
    /// Steps over the world's whole life, and where this run began.
    var step = 0, runStart = 0, total = 0
    var secondsPerStep = 0.0, losses: [Float] = []
    let started = Date()
    /// What the long-play checks compare with, made once, at the first of them.
    var hasJudge = false, judge: RealismJudge?, turns: (steering: Steering, moments: [TurnMoment])?
    /// Chunks learned from in this run.
    var chunksSeen = 0.0

    init(_ job: WorldTrainer, _ d: WorldDefinition) {
        self.job = job; self.d = d
        tunes = d.engine == .waypoint
        shape = tunes ? .waypoint : .scratch(dim: d.scratch.dim, layers: d.scratch.layers, memory: d.scratch.context)
        N = shape.tokens
        T = tunes ? 16 : d.scratch.context + 16
        history = tunes ? 8 : d.scratch.context; fresh = tunes ? 8 : 16; longestDrive = tunes ? 128 : 384
    }
    /// Seconds of game per chunk.
    var span: Double { Double(shape.framesPerChunk) / d.picture.fps }
    func newTeacher() -> Parameters { tunes ? Waypoint.makeTunable(base, rank: d.training.rank) : Waypoint.fresh(shape) }
    /// Weights ready to play with a fine-tune (or a from-scratch world's own weights).
    func playable(_ p: Parameters) -> Parameters { tunes ? Waypoint.merge(base, tuned: p) : p.mapValues { $0.asType(.bfloat16) } }
    func share(_ n: String) -> Float { !tunes || n.hasSuffix(".A") || n.hasSuffix(".B") ? 1 : 0.1 }

    // MARK: Run

    func run() throws {
        codec = try TinyCodec(url: job.pretrained(.codec), decoder: FileManager.default.fileExists(atPath: job.package.pictureURL.path) ? job.package.pictureURL : nil)
        let weights = tunes ? try job.pretrained(.waypoint) : nil
        (data, held) = try job.prepareData(d, codec: codec)
        Memory.clearCache()
        if let weights { base = try Waypoint.loadBase(weights) }
        graph = WaypointGraph(base: base, shape: shape)
        try load()
        var run = plan()
        // A run that was stopped halfway goes on where it was; anything else is a new run from here.
        let file = job.package.url.appendingPathComponent("run.json"), dec = JSONDecoder()
        if let old = (try? Data(contentsOf: file)).flatMap({ try? dec.decode(Run.self, from: $0) }), old.settings == run.settings, step >= old.start, step < old.end { run = old }
        try? JSONEncoder().encode(run).write(to: file, options: .atomic)
        runStart = run.start; total = run.end
        let done = step - run.start
        if done < run.teacher { try learnGame(from: done, to: run.teacher) }
        if run.player > 0, done < run.teacher + run.player, !job.control.isStopped { try practise(from: max(0, done - run.teacher), to: run.player) }
        if run.picture > 0, !job.control.isStopped { try sharpen(steps: run.picture) }
        if !job.control.isStopped { try? FileManager.default.removeItem(at: file) }
    }

    /// One run: where it began and how many steps each stage gets.
    struct Run: Codable { var start: Int, teacher: Int, player: Int, picture: Int, settings: String; var end: Int { start + teacher + player + picture } }

    /// How this run splits its steps. Player steps cost about five times as much as teacher steps.
    private func plan() -> Run {
        let t = d.training
        // One stage by itself, for going over a finished world.
        if let only = job.request.only {
            let n = t.steps > 0 ? t.steps : only == .picture ? Self.pictureSteps : 400
            return Run(start: step, teacher: only == .training ? n : 0, player: only == .selfPlay ? n : 0, picture: only == .picture ? n : 0, settings: "only \(only) \(n)")
        }
        let all = t.steps > 0 ? t.steps : WorldTraining.automaticSteps(seconds: Double(data.totalChunks) * span / (tunes ? 2 : 1), clipSeconds: d.clipSeconds, engine: d.engine)
        let player = t.selfPlaySteps(of: all)
        let key = "\(t.steps)|\(t.learningRate)|\(t.selfPlayShare)|\(t.sharpensPicture)|\(t.longMemoryShare)|\(d.folders.sorted())"
        return Run(start: step, teacher: max(0, all - player), player: player, picture: t.sharpensPicture ? min(Self.pictureSteps, max(20, all / 2)) : 0, settings: key)
    }

    // MARK: Checkpoints

    func load() throws {
        let last = job.package.checkpoints().filter { job.request.resumeFrom == nil || $0.name == job.request.resumeFrom }.max { ($0.date, $0.isBest ? 0 : 1) < ($1.date, $1.isBest ? 0 : 1) }
        if let last {
            step = last.step
            let dir = job.package.checkpoint(last.name)
            let t = (try? loadArrays(url: dir.appendingPathComponent("trainer.safetensors"))) ?? [:]
            let weights = try loadArrays(url: job.package.weights(last.name)).mapValues { $0.asType(.float32) }
            teacher = Self.part(t, "teacher.") ?? (tunes ? newTeacher() : weights)
            restored = t.merging((try? loadArrays(url: job.package.optimizer(last.name))) ?? [:]) { $1 }
            // Before the second stage there is no player yet, only a teacher.
            if t["stage.player"] != nil { player = weights }
        } else if let u = job.request.startWeights {
            let weights = try loadArrays(url: u).mapValues { $0.asType(.float32) }
            let t = (try? loadArrays(url: u.deletingLastPathComponent().appendingPathComponent("trainer.safetensors"))) ?? [:]
            teacher = Self.part(t, "teacher.") ?? (tunes ? newTeacher() : weights)
            if t["stage.player"] != nil { player = weights }
        } else {
            teacher = newTeacher()
        }
        teacher = teacher.mapValues { $0.asType(.float32) }
        eval(Array(teacher.values) + Array(player.values))
        runStart = step
        if let r = restored["run.random"], r.size == 2 { let v = r.asArray(UInt64.self); data.place = v[0]; rng.state = v[1] }
        else if step > 0 { data.reseed(UInt64(step) + 1); rng = SeededRandom(UInt64(step) + 7) } // an older checkpoint: at least not the first clips again
    }
    var restored: Parameters = [:]

    /// What going on later needs besides the optimizers' state: where the random picks are, and the latest losses.
    func place(_ losses: [Float]) -> Parameters {
        var p = ["run.random": MLXArray([data.place, rng.state])]
        if !losses.isEmpty { p["run.losses"] = MLXArray(Array(losses.suffix(50))) }
        return p
    }
    /// The latest losses of a stage that was stopped after `done` steps, so their average goes on instead
    /// of starting over from a single step. An older checkpoint doesn't have them, but the log has their average.
    func earlierLosses(_ phase: TrainingPhase, done: Int) -> [Float] {
        guard done > 0 else { return [] }
        if let l = restored["run.losses"] { return l.asArray(Float.self) }
        guard let p = job.package.log().last(where: { $0.progress.map { $0.phase == phase && $0.step <= step } ?? false })?.progress, step - p.step < 10, p.loss.isFinite else { return [] }
        return [Float](repeating: Float(p.loss), count: min(50, done))
    }
    /// What Play uses. Empty until the second stage starts: then the pretrained model plays as it came.
    var player: Parameters = [:]

    static func part(_ a: Parameters, _ prefix: String) -> Parameters? {
        let p = a.filter { $0.key.hasPrefix(prefix) }
        return p.isEmpty ? nil : Dictionary(uniqueKeysWithValues: p.map { (String($0.key.dropFirst(prefix.count)), $0.value) })
    }

    /// `critic`: what else the next run needs. `moments`: the optimizers' state, big, so only the newest checkpoint keeps it.
    @discardableResult
    func save(_ name: String, score: Double?, critic: Parameters = [:], moments: Parameters = [:]) throws -> CheckpointInfo {
        job.emit(.phase(.saving, ""))
        let fm = FileManager.default, dir = job.package.checkpoint(name), tmp = job.package.checkpoint("." + name + ".partial")
        try? fm.removeItem(at: tmp)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        let p = player.isEmpty ? (tunes ? newTeacher() : teacherAverage?.values ?? teacher) : player
        try MLX.save(arrays: p.mapValues { $0.asType(.bfloat16) }, url: tmp.appendingPathComponent("weights.safetensors"))
        var t = Dictionary(uniqueKeysWithValues: (teacherAverage?.values ?? teacher).map { ("teacher." + $0.key, $0.value.asType(.bfloat16)) })
        for (k, v) in critic { t["critic." + k] = v.asType(.bfloat16) }
        if !player.isEmpty { t["stage.player"] = MLXArray(Int32(1)) }
        try MLX.save(arrays: t, url: tmp.appendingPathComponent("trainer.safetensors"))
        if !moments.isEmpty {
            try MLX.save(arrays: moments, url: tmp.appendingPathComponent("optimizer.safetensors"))
            for c in job.package.checkpoints() { try? fm.removeItem(at: job.package.optimizer(c.name)) }
        }
        try? fm.removeItem(at: dir)
        try fm.moveItem(at: tmp, to: dir)
        let info = CheckpointInfo(name: name, step: step, heldOut: score, playable: tunes ? !player.isEmpty : nil)
        try job.package.writeInfo(info)
        job.emit(.checkpoint(info))
        // Keep the newest few (by date: going on from an older checkpoint makes lower steps newer), and
        // always the best one and the one the user picked for Play.
        let chosen = (try? job.package.read())?.playsCheckpoint
        for c in job.package.checkpoints().filter({ !$0.isBest && $0.name != chosen }).sorted(by: { $0.date > $1.date }).dropFirst(max(1, d.training.keepCheckpoints)) {
            try? fm.removeItem(at: job.package.checkpoint(c.name))
        }
        return info
    }

    // MARK: Stage 1 - the teacher

    struct Batch { var z: MLXArray; var controls: MLXArray; var positions: [Int]; var clean: Int }

    func rows(_ c: [[Float]]) -> [[Float]] { c.map { Waypoint.controlRow($0, mouseScale: data.mouseScale) } }
    func tokens(_ z: MLXArray) -> MLXArray { Waypoint.toTokens(z.asType(.float32).reshaped([z.dim(0)] + shape.latentShape)) }

    /// A stretch of play, or a few far-back glimpses followed by a stretch, which teaches long memory.
    func batch() -> Batch {
        let half = T / 2
        if data.random() < d.training.longMemoryShare {
            var n = data.int(half ..< max(half, shape.globalWindow / 8) + 1)
            while n * 8 + half > data.longest, n > half { n -= 1 }
            if n * 8 + half <= data.longest, let c = data.clip(n * 8 + half) {
                let back = (0 ..< n).map { $0 * 8 }.shuffled(using: &rng).prefix(half).sorted()
                let ix = back + (0 ..< half).map { n * 8 + $0 }, t0 = data.int(0 ..< 64) * 8, r = rows(c.controls)
                return Batch(z: tokens(c.latents[MLXArray(ix.map(Int32.init))]), controls: MLXArray(ix.flatMap { r[$0] }, [T, ControlVector.width]), positions: ix.map { t0 + $0 }, clean: half)
            }
        }
        let c = data.clip(T)!, t0 = data.int(0 ..< 512)
        let clean = data.random() < 0.6 ? data.int(0 ..< T - 3) : 0
        return Batch(z: tokens(c.latents), controls: MLXArray(rows(c.controls).flatMap { $0 }, [T, ControlVector.width]), positions: (0 ..< T).map { t0 + $0 }, clean: clean)
    }

    /// One noise level per chunk: mostly the levels Play draws through, sometimes shared by the whole stretch.
    func noise(clean: Int) -> (levels: [Float], history: [Float]) {
        func level() -> Float { data.random() < 0.6 ? levels[data.int(0 ..< levels.count)] : Float(data.random()) }
        var s = (0 ..< T).map { _ in data.random() < 0.2 ? 0 : level() }
        if data.random() < 0.35 { let one = level(); s = s.map { _ in one } }
        for i in 0 ..< clean { s[i] = 0 }
        if s.allSatisfy({ $0 == 0 }) { s[T - 1] = level() }
        let h = (0 ..< T).map { i -> Float in i < clean && data.random() < 0.5 ? Float(data.random() * 0.1) : 0 }
        return (s, h)
    }

    func masks(_ positions: [Int]) -> (local: MLXArray, global: MLXArray) {
        let key = positions.map { String($0 - positions[0]) }.joined(separator: ",") + "|\(positions[0] % 8)"
        if let m = maskCache[key] { return m }
        if maskCache.count > 48 { maskCache = [:] }
        let m = graph.masks(queries: positions)
        maskCache[key] = m
        return m
    }

    /// Velocity error on the noisy chunks. Inputs: pictures, controls, positions, levels, history noise, two noises, masks.
    func teacherLoss(_ p: Parameters, _ a: [MLXArray]) -> [MLXArray] {
        let z = a[0], s = a[3].reshaped(1, T, 1, 1), h = a[4].reshaped(1, T, 1, 1), e = a[5]
        let seen = (1 - h) * z + h * a[6]
        let v = graph(p, x: (1 - s) * seen + s * e, sigma: a[3], controls: a[1], positions: a[2], masks: (a[7], a[8])).0.asType(.float32)
        let each = mean(square(v - (e - z)), axes: [0, 2, 3]), w = (a[3][0] .> 0).asType(.float32)
        return [sum(each * w) / maximum(sum(w), MLXArray(Float(1)))]
    }

    private func learnGame(from begin: Int, to steps: Int) throws {
        job.emit(.phase(.training, ""))
        if teacherAdam == nil {
            teacherAverage = MovingAverage(teacher, decay: 0.998, after: begin)
            teacherAdam = NamedAdam(teacher, rateShare: share, loss: { [unowned self] in self.teacherLoss($0, $1) })
            teacherAdam.load(restored, prefix: "teacher-adam.")
        }
        losses = earlierLosses(.training, done: begin)
        let first = step - begin
        var clock = Date(), timed = 0
        for k in begin + 1 ... steps {
            job.control.wait()
            if job.control.isStopped { break }
            let b = batch(), n = noise(clean: b.clean), m = masks(b.positions)
            let c = data.random() < d.training.controlDropout ? b.controls * 0 : b.controls
            let rate = d.training.learningRate * (tunes ? 1 : 3) * min(1, Double(teacherAdam.step + 1) / (tunes ? 100 : 500)) * (0.05 + 0.95 * 0.5 * (1 + cos(.pi * Double(k) / Double(steps))))
            let shape = [1, T, N, shape.patchWidth]
            let (p, out) = teacherAdam.update(teacher, rate: Float(rate), inputs: [
                b.z.expandedDimensions(axis: 0), c.expandedDimensions(axis: 0), MLXArray(b.positions.map(Int32.init), [1, T]),
                MLXArray(n.levels, [1, T]), MLXArray(n.history, [1, T]), MLXRandom.normal(shape), MLXRandom.normal(shape), m.local, m.global])
            teacher = p
            teacherAverage.add(p)
            eval(out + Array(p.values) + teacherAdam.arrays + Array(teacherAverage.values.values))
            step = first + k; chunksSeen += Double(T)
            losses.append(out[0].item(Float.self)); timed += 1
            if k == begin + 3 { clock = Date(); timed = 0; Memory.peakMemory = 0 } // leave compiling out of the pace
            if k % 10 == 0 {
                if timed > 0 { secondsPerStep = Date().timeIntervalSince(clock) / Double(timed) }
                if timed >= 100 { clock = Date(); timed = 0 }
                progress(rate: rate)
            }
            let checks = k % d.training.validateEvery == 0 || k == steps, shows = k % d.training.previewEvery == 0 || k == steps
            if checks || shows {
                // Saved first, so stopping during a check loses nothing.
                if checks { try saveTeacher() }
                job.emit(.phase(.validating, ""))
                if checks, let m = check(teacherAverage.values) { job.emit(.validation(m)) }
                if shows, !job.control.isStopped { try preview(playable(teacherAverage.values), schedule: (0 ... 16).map { 1 - Float($0) / 16 }, seconds: 6) }
                job.emit(.phase(.training, ""))
                clock = Date(); timed = 0
            }
        }
        if job.control.isStopped, step > first + begin, !isSaved { try saveTeacher() }
    }
    private func saveTeacher() throws { try save("step-\(step)", score: nil, moments: teacherAdam.state(prefix: "teacher-adam.").merging(place(losses)) { $1 }) }

    /// This very step is already in a checkpoint.
    var isSaved: Bool { job.package.checkpoints().contains { $0.name == "step-\(step)" && $0.step == step && $0.date > started } }

    func progress(rate: Double, phase: TrainingPhase = .training) {
        let recent = losses.suffix(50)
        let perStep = Double(T) * span
        job.emit(.progress(WorldProgress(step: step, totalSteps: max(total, step), runStart: runStart, loss: Double(recent.reduce(0, +)) / Double(max(1, recent.count)), learningRate: rate,
                                         secondsPerStep: secondsPerStep, gameSecondsPerSecond: secondsPerStep > 0 ? perStep / secondsPerStep : 0,
                                         passes: chunksSeen / Double(max(1, data.totalChunks)), peakMemoryGB: Double(Memory.peakMemory) / 1e9, phase: phase)))
        if losses.count > 400 { losses.removeFirst(200) }
    }

    // MARK: Checks

    private var checkClips: [(z: MLXArray, c: [[Float]])] = [], turnClips: [(z: MLXArray, c: [[Float]])] = []
    private lazy var checkLoss: ([MLXArray]) -> [MLXArray] = {
        let names = teacher.keys.sorted()
        return compile { [unowned self] (a: [MLXArray]) -> [MLXArray] in
            let p = Dictionary(uniqueKeysWithValues: zip(names, a[6...])), s = a[3].reshaped(1, T, 1, 1)
            let v = graph(p, x: (1 - s) * a[0] + s * a[4], sigma: a[3], controls: a[1], positions: a[2], masks: (a[5][0], a[5][1])).0.asType(.float32)
            return [mean(square(v[0, -1] - (a[4] - a[0])[0, -1]))]
        }
    }()

    private func pickClips() {
        guard checkClips.isEmpty else { return }
        let s = held ?? data!
        for _ in 0 ..< 16 { if let c = s.clip(T) { checkClips.append((tokens(c.latents), c.controls)) } }
        // Turning clips: one direction held for most of the last second.
        for (f, file) in s.files.enumerated() where turnClips.count < 24 && file.chunks >= T {
            let c = file.controls(0 ..< file.chunks)
            var e = T
            while e <= file.chunks, turnClips.count < 24 {
                let turn = abs((e - 16 / shape.framesPerChunk ..< e).reduce(Float(0)) { $0 + c[$1][65] - c[$1][68] + c[$1][37] - c[$1][39] })
                if turn > Float(9 / shape.framesPerChunk), !s.isLeftOut(file: f, e - T ..< e) { turnClips.append((tokens(file.latents(e - T ..< e)), Array(c[e - T ..< e]))); e += max(T, file.chunks / 3) } else { e += 1 }
            }
        }
    }

    /// Pausing waits here too, and stopping ends a check at once.
    var goesOn: Bool { job.control.wait(); return !job.control.isStopped }

    /// Next-chunk error on held-out clips, and how much worse it gets when left and right are swapped. nil = stopped.
    func check(_ p: Parameters) -> WorldMetrics? {
        pickClips()
        let names = teacher.keys.sorted(), m = masks(Array(0 ..< T)), both = stacked([m.local, m.global])
        func error(_ z: MLXArray, _ c: [[Float]], _ level: Float, _ i: Int) -> Double {
            let s = [Float](repeating: 0, count: T - 1) + [level]
            return Double(checkLoss([z.expandedDimensions(axis: 0), MLXArray(rows(c).flatMap { $0 }, [1, T, ControlVector.width]), MLXArray((0 ..< T).map(Int32.init), [1, T]), MLXArray(s, [1, T]),
                                     MLXRandom.normal([1, T, N, shape.patchWidth], key: MLXRandom.key(UInt64(i))), both] + names.map { p[$0]! })[0].item(Float.self))
        }
        var all = 0.0, n = 0.0
        for (i, c) in checkClips.enumerated() where goesOn { for l in levels { all += error(c.z, c.c, l, i); n += 1 } }
        var right = 0.0, wrong = 0.0
        for (i, c) in turnClips.enumerated() where goesOn {
            var w = c.c
            for j in T - 16 / shape.framesPerChunk ..< T { w[j].swapAt(65, 68); w[j].swapAt(37, 39); w[j][256] = -w[j][256] }
            right += error(c.z, c.c, 1, i); wrong += error(c.z, w, 1, i)
        }
        guard goesOn else { return nil }
        return WorldMetrics(step: step, heldOut: all / max(1, n), controlUse: right > 0 ? wrong / right : 1, longPlay: [], liveliness: nil, phase: .training)
    }

    /// A side-by-side clip on held-out footage: the world starts from real pictures, then plays on its own with the recorded keys.
    /// `moment` picks the same one every time, for comparing; otherwise it is a new one each time.
    func preview(_ weights: Parameters, schedule: [Float], seconds: Double, moment: UInt64? = nil) throws {
        let s = held ?? data!, want = min(s.longest, T + Int(seconds / span))
        if let moment { s.reseed(moment); MLXRandom.seed(moment) }
        guard want > T + 4, let c = s.clip(want) else { return }
        let z = c.latents.asType(.float32).reshaped([want] + shape.latentShape), r = rows(c.controls)
        let made = rollout(weights, context: z[0 ..< T], controls: r, count: want - T, schedule: schedule)
        let real = decode(z), gen = decode(concatenated([z[0 ..< T], made], axis: 0))
        let from = (T - 4 / min(4, shape.framesPerChunk) * 4 / 4) * shape.framesPerChunk
        try PreviewWriter.write(real: real[from...], made: gen[from...], fps: d.picture.fps, aspect: data.aspect, step: step, to: job.package)
        job.emit(.preview(step: step))
    }

    func rollout(_ weights: Parameters, context: MLXArray, controls: [[Float]], count: Int, schedule: [Float]) -> MLXArray {
        let p = WaypointPlayer(weights: weights, shape: shape, schedule: schedule), n = context.dim(0)
        for j in 0 ..< n { p.observe(context[j], control: controls[j]) }
        let out = (0 ..< count).map { j -> MLXArray in let x = p.next(control: controls[n + j], schedule: schedule); eval(x); p.settle(); return x }
        return stacked(out)
    }
    func decode(_ z: MLXArray) -> MLXArray {
        codec.primeDecoder(z[0])
        var out: [MLXArray] = []
        for a in stride(from: 0, to: z.dim(0), by: 8) { let x = codec.decode(z[a ..< min(a + 8, z.dim(0))], framesPerChunk: shape.framesPerChunk); eval(x); out.append(x) }
        return concatenated(out, axis: 0)
    }
}

extension SeededRandom: RandomNumberGenerator { public mutating func next() -> UInt64 { bits() } }
