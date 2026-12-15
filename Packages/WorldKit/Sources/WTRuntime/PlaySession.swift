import CoreVideo
import Foundation
import MLX
import MLXRandom
import WTCore
import WTMedia
import WTModel

/// Plays one world: loads it, draws chunks on its own thread and hands out pictures exactly when
/// they should appear. All callbacks arrive on the main thread except `onFrame`.
public final class PlaySession: @unchecked Sendable {
    public struct Setup: Sendable {
        public var world: URL
        /// nil = the checkpoint the world plays with.
        public var checkpoint: String?
        public var start: StartMoment
        public var options: PlayOptions
        public var pretrainedRoot: URL
        /// Compare: the recording's own keys drive the world (yours are ignored) and its real
        /// pictures arrive in step through ``PlaySession/onReal``. Needs a `.recording` start.
        public var compares = false
        public init(world: URL, checkpoint: String? = nil, start: StartMoment, options: PlayOptions = .init(), pretrainedRoot: URL, compares: Bool = false) {
            self.world = world; self.checkpoint = checkpoint; self.start = start; self.options = options; self.pretrainedRoot = pretrainedRoot; self.compares = compares
        }
    }
    public let setup: Setup
    public let input = PlayInput()
    /// A finished picture (IOSurface-backed BGRA) to show now. Called on a background thread.
    public var onFrame: ((CVPixelBuffer) -> Void)?
    /// Compare: what really happened at the moment `onFrame` shows. Called right before it, on the same thread.
    public var onReal: ((CVPixelBuffer) -> Void)?
    /// Compare: how alike the two are so far. Main thread.
    public var onComparison: ((Comparison) -> Void)?
    public var onPhase: ((PlayPhase) -> Void)?
    public var onStats: ((PlayStats) -> Void)?
    /// The running recording has to end now, and why. Main thread.
    public var onRecordingTrouble: ((String) -> Void)?
    /// A session that ends by itself finishes its recording first: where it is, or why it couldn't be saved. Main thread.
    public var onRecordingEnded: ((Result<URL, Error>) -> Void)?
    /// Width ÷ height the picture should be shown at (known once loading is done).
    public private(set) var aspect = 1.6

    public struct Comparison: Hashable, Sendable {
        /// Seconds since the world went on alone, and how alike each moment was: 1 = the same
        /// picture, 0 = no more alike than two random moments of the recording.
        public var seconds: [Double] = [], match: [Double] = []
        /// How long it stayed clearly the same place (match above one half).
        public var trueSeconds = 0.0
        /// Buttons the recording holds right now (virtual-key codes), for the on-screen keys.
        public var held: Set<Int> = []
        /// The recording has no more footage: play has stopped here.
        public var ended = false
        public init() {}
    }
    /// Real footage and controls after the start, for comparing.
    private struct Truth { var controls: [ControlVector]; var frames: [UInt8]; var count: Int; var baseline: Double }
    private static let longestComparison = 40.0

    private enum Command { case restart, rewind(Double), save(String, CheckedContinuation<SavedMoment, Error>) }
    private let lock = NSLock()
    private var options: PlayOptions
    private var paused = false, stopped = false, started = false
    private var commands: [Command] = []
    private let wake = DispatchSemaphore(value: 0)
    private var recorder: SessionRecorder?
    private var lastFrame: CVPixelBuffer?
    private var frameSize = (width: 0, height: 0)
    private var fps = 16.0, worldName = "", phase = PlayPhase.idle
    private let shower = Shower()

    public init(_ setup: Setup) { self.setup = setup; options = setup.options }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard !started else { return }
        started = true
        shower.show = { [weak self] in self?.show($0, own: $1, truth: $2) }
        let t = Thread { [self] in run() }
        t.name = "WorldTrainer world"; t.qualityOfService = .userInteractive; t.stackSize = 16 << 20
        t.start()
    }
    public func pause() { input.releaseAll(); lock.withLock { paused = true } }
    public func resume() { lock.withLock { paused = false }; wake.signal() }
    /// Ends play and frees the GPU memory. Finishes a running recording first.
    public func stop() { input.releaseAll(); lock.withLock { stopped = true }; wake.signal() }
    /// Back to where this session began.
    public func restart() { send(.restart) }
    /// Goes back this many seconds of play (up to what is kept, about ten minutes).
    public func rewind(seconds: Double) { send(.rewind(seconds)) }
    /// Takes effect from the next chunk.
    public func setOptions(_ o: PlayOptions) { lock.withLock { options = o } }
    /// Saves this moment into the world's package.
    public func saveMoment(name: String) async throws -> SavedMoment { try await withCheckedThrowingContinuation { send(.save(name, $0)) } }
    private func send(_ c: Command) {
        let late: Bool = lock.withLock { if stopped || !started { return true }; commands.append(c); return false }
        if late, case .save(_, let k) = c { k.resume(throwing: CancellationError()) }
        wake.signal()
    }

    public var isRecording: Bool { lock.withLock { recorder != nil } }
    /// Records play from now on into `folder`. A `.recording` becomes an `.atrec` AgentTrainer can open.
    public func startRecording(_ kind: PlayRecordingKind, to folder: URL, name: String) throws {
        let (w, h, f, n): (Int, Int, Double, String) = lock.withLock { (frameSize.width, frameSize.height, fps, worldName) }
        guard w > 0 else { throw WorldModelError.unsupported("The world hasn't started yet.") }
        guard !isRecording else { return }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let r = try SessionRecorder(kind: kind, folder: folder, name: name, fps: f, width: w, height: h, worldName: n, appVersion: "WorldTrainer \(version)", held: input.heldEvents)
        r.onTrouble = { [weak self] m in DispatchQueue.main.async { self?.onRecordingTrouble?(m) } }
        input.onEvent = { [weak r] in r?.add($0) }
        lock.withLock { recorder = r }
    }
    /// Returns the finished file.
    public func stopRecording() async throws -> URL {
        let r: SessionRecorder? = lock.withLock { let r = recorder; recorder = nil; return r }
        input.onEvent = nil
        guard let r else { throw CancellationError() }
        return try await r.finish()
    }

    // MARK: The world's thread

    private func set(_ p: PlayPhase) { guard p != phase else { return }; phase = p; DispatchQueue.main.async { [weak self] in self?.onPhase?(p) } }

    private func show(_ pb: CVPixelBuffer, own: Bool, truth: CVPixelBuffer?) {
        let r: SessionRecorder? = lock.withLock { lastFrame = pb; return recorder }
        if let truth { onReal?(truth) }
        if own { r?.add(pb) } // recordings keep the world's own pictures only
        onFrame?(pb)
    }

    private func run() {
        var end = PlayPhase.idle
        do { try play() } catch { end = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)") }
        // However it ended, what was recorded is kept.
        if isRecording {
            let g = DispatchGroup()
            g.enter()
            Task {
                let r: Result<URL, Error>
                do { r = .success(try await self.stopRecording()) } catch { r = .failure(error) }
                DispatchQueue.main.async { [weak self] in self?.onRecordingEnded?(r) }
                g.leave()
            }
            g.wait()
        }
        set(end)
        let left: [Command] = lock.withLock { stopped = true; let c = commands; commands = []; return c }
        for c in left { if case .save(_, let k) = c { k.resume(throwing: CancellationError()) } }
        shower.stop()
        Memory.clearCache()
    }

    private func play() throws {
        set(.loading("Loading the world"))
        Memory.cacheLimit = 1 << 30
        let package = WorldPackage(url: setup.world), d = try package.read()
        let drawer = try WorldLoader.drawer(world: setup.world, checkpoint: setup.checkpoint, pretrainedRoot: setup.pretrainedRoot)
        let opts = lock.withLock { options }
        MLXRandom.seed(opts.seed ?? UInt64.random(in: 0 ... UInt64.max / 2))
        set(.loading("Setting the scene"))
        try begin(drawer, package, d)
        let truth = setup.compares ? try self.truth(drawer, d) : nil
        var comparison = Comparison()
        if lock.withLock({ stopped }) { return }
        aspect = d.facts?.aspect ?? aspect
        var painter = FramePainter(sourceWidth: drawer.width, sourceHeight: drawer.height, aspect: aspect, targetHeight: 960, sharp: opts.upscales)
        lock.withLock { fps = d.picture.fps; worldName = d.name; frameSize = (painter?.width ?? 0, painter?.height ?? 0) }
        let n = drawer.framesPerChunk, period = Double(n) / d.picture.fps
        let origin = drawer.position
        var smooth: SmoothMotion?
        var upscales = opts.upscales, nextShow = 0.0, drawTime = period * 0.9, stats = PlayStats(), lastStats = 0.0, rate = 0.0
        func now() -> Double { Double(HostClock.now()) / 1e9 }
        set(.playing)
        // two chunks to warm the compiled passes up before anything is timed
        while true {
            let (o, isPaused, isStopped, todo): (PlayOptions, Bool, Bool, [Command]) = lock.withLock { let c = commands; commands = []; return (options, paused, stopped, c) }
            if isStopped { for c in todo { if case .save(_, let k) = c { k.resume(throwing: CancellationError()) } }; break }
            for c in todo {
                shower.clear(); smooth?.reset()
                switch c {
                case .restart: try begin(drawer, package, d); comparison = Comparison()
                case .rewind(let s):
                    drawer.rewind(to: max(origin, drawer.position - Int((s / period).rounded(.up))))
                    let k = drawer.position - origin
                    comparison.seconds = Array(comparison.seconds.prefix(k)); comparison.match = Array(comparison.match.prefix(k)); comparison.ended = false
                case .save(let name, let k):
                    do { k.resume(returning: try save(name, drawer, package, Double(drawer.position - origin) * period)) } catch { k.resume(throwing: error) }
                }
                nextShow = 0
            }
            if isPaused { set(.paused); shower.clear(); nextShow = 0; _ = wake.wait(timeout: .now() + 0.25); continue }
            set(.playing)
            if o.upscales != upscales || painter == nil {
                upscales = o.upscales
                painter = FramePainter(sourceWidth: drawer.width, sourceHeight: drawer.height, aspect: aspect, targetHeight: 960, sharp: upscales)
            }
            // Read the keys as late as possible: just in time to finish before the last chunk's pictures run out.
            let wait = nextShow - drawTime - now() - 0.012
            if wait > 0.001 { HostClock.sleep(untilNanoseconds: HostClock.now() + UInt64(min(wait, period) * 1e9)) }
            let chunk = drawer.position - origin
            if let truth, chunk >= truth.controls.count {
                // the real footage ends here
                if !comparison.ended { comparison.ended = true; let c = comparison; DispatchQueue.main.async { [weak self] in self?.onComparison?(c) } }
                nextShow = 0; _ = wake.wait(timeout: .now() + 0.25); continue
            }
            let t0 = now()
            let typed = input.read(spanSeconds: period, sensitivity: o.mouseSensitivity), control = truth?.controls[chunk] ?? typed
            let px = drawer.draw(control, steps: o.quality.steps)
            let bytes = px.asData(access: .copy).data
            let stride = drawer.width * drawer.height * 4
            if o.smoothMotion, smooth == nil { smooth = SmoothMotion(width: drawer.width, height: drawer.height) } else if !o.smoothMotion { smooth = nil }
            // each picture, and when smoothing the one halfway to it from the picture before
            var pictures: [(CVPixelBuffer, Double, Bool, CVPixelBuffer?)] = []
            bytes.withUnsafeBytes { b in
                for i in 0 ..< n {
                    let p = b.baseAddress! + i * stride
                    if smooth != nil, let m = smooth?.between(p), let a = m.withUnsafeBytes({ painter?.paint($0.baseAddress!) }) { pictures.append((a, Double(i), false, nil)) }
                    let real = truth.flatMap { t in t.frames.withUnsafeBytes { painter?.paint($0.baseAddress! + (chunk * n + i) * stride) } }
                    if let a = painter?.paint(p) { pictures.append((a, Double(i) + (smooth == nil ? 0 : 0.5), true, real)) }
                }
            }
            let ready = now(), at = max(ready, nextShow)
            for (p, i, own, real) in pictures { shower.add(p, at: at + i * period / Double(n), own: own, truth: real) }
            if let truth {
                let e = bytes.withUnsafeBytes { a in truth.frames.withUnsafeBytes { b in Self.difference(a.baseAddress! + (n - 1) * stride, b.baseAddress! + (chunk * n + n - 1) * stride, drawer.width, drawer.height) } }
                comparison.seconds.append(Double(chunk + 1) * period); comparison.match.append(max(0, 1 - e / truth.baseline))
                comparison.held = Set(control.buttons.indices.filter { control.buttons[$0] > 0.2 })
                // smoothed over a second, so one odd moment doesn't end it
                let w = max(1, Int(1 / period)), m = comparison.match
                let lost = m.indices.first { i in i + 1 >= w && m[(i + 1 - w) ... i].reduce(0, +) / Double(w) < 0.5 }
                comparison.trueSeconds = lost.map { Double($0 + 1 - w) * period } ?? comparison.seconds.last!
                let c = comparison
                DispatchQueue.main.async { [weak self] in self?.onComparison?(c) }
            }
            drawer.settle()
            let late = nextShow > 0 && ready > nextShow
            nextShow = at + period
            let took = now() - t0
            // `drawTime` covers drawing and the remembering that has to finish before the next chunk
            drawTime = drawTime * 0.8 + (ready - t0) * 0.2
            if took > period { nextShow = max(nextShow, now() + 0.001) }
            let each = late || took > period ? max(took, period) : period
            rate = rate == 0 ? Double(n) / each : rate * 0.85 + Double(n) / each * 0.15
            stats.fps = rate; stats.speed = min(1, rate / d.picture.fps); stats.chunkMilliseconds = took * 1000
            stats.delayMilliseconds = (at - t0 + max(period, took) / 2) * 1000; stats.playedSeconds = Double(drawer.position - origin) * period
            if now() - lastStats > 0.25 { lastStats = now(); let s = stats; DispatchQueue.main.async { [weak self] in self?.onStats?(s) } }
        }
    }

    /// The least a world has to see before it can go on: two seconds.
    public static let leastSeen = 2.0
    /// The stretch of a recording the world sees before it takes over at `seconds`: as much as it can
    /// remember, or less near the recording's start.
    private static func before(_ seconds: Double, _ v: RecordingView, _ drawer: WorldDrawer, _ period: Double) -> (from: Double, chunks: Int) {
        let n = drawer.framesPerChunk, least = min(drawer.contextChunks, Int((leastSeen / period).rounded(.up)))
        let chunks = min(drawer.contextChunks, max(least, Int((seconds / period + 0.01).rounded(.down))), v.chunks(from: v.first, framesPerChunk: n))
        let from = max(v.first, min(v.first + seconds, v.last) - Double(chunks) * period)
        return (from, min(chunks, v.chunks(from: from, framesPerChunk: n)))
    }

    private func begin(_ drawer: WorldDrawer, _ package: WorldPackage, _ d: WorldDefinition) throws {
        let n = drawer.framesPerChunk, period = Double(n) / d.picture.fps
        switch setup.start {
        case .saved(let folder):
            drawer.restore(try loadArrays(url: folder.appendingPathComponent("state.safetensors")))
        case .recording(let url, let seconds):
            let v = try RecordingView(url, picture: d.picture)
            aspect = v.aspect
            let (start, chunks) = Self.before(seconds, v, drawer, period)
            guard chunks > 0 else { throw WorldModelError.noData("This recording is too short to start from.") }
            var px = [UInt8](); px.reserveCapacity(chunks * n * drawer.width * drawer.height * 3)
            try v.frames(from: start, width: drawer.width, height: drawer.height) { i, b in px.append(contentsOf: b); return i + 1 < chunks * n }
            let got = px.count / (drawer.width * drawer.height * 3) / n
            guard got > 0 else { throw WorldModelError.noData("This recording has no readable pictures there.") }
            px.removeLast(px.count - got * n * drawer.width * drawer.height * 3)
            drawer.begin(frames: MLXArray(px, [got * n, drawer.height, drawer.width, 3]), controls: Array(v.controls(from: start, chunks: got, framesPerChunk: n)))
        }
    }

    /// What really happened after the start, lined up with what the world will draw.
    private func truth(_ drawer: WorldDrawer, _ d: WorldDefinition) throws -> Truth {
        guard case .recording(let url, let seconds) = setup.start else { throw WorldModelError.unsupported("Comparing needs to start from a recording.") }
        let v = try RecordingView(url, picture: d.picture), n = drawer.framesPerChunk, period = Double(n) / d.picture.fps
        let (from, seen) = Self.before(seconds, v, drawer, period), all = v.chunks(from: from, framesPerChunk: n)
        let count = min(all - seen, Int(Self.longestComparison / period))
        guard count > 0 else { throw WorldModelError.noData("The recording ends here. Pick an earlier moment to compare.") }
        let lag = RecordingView.lag(framesPerChunk: n), size = drawer.width * drawer.height
        var px = [UInt8](repeating: 255, count: count * n * size * 4)
        try v.frames(from: from + Double(seen * n - lag) / d.picture.fps, width: drawer.width, height: drawer.height) { i, b in
            let o = i * size * 4
            for k in 0 ..< size { px[o + k * 4] = b[k * 3 + 2]; px[o + k * 4 + 1] = b[k * 3 + 1]; px[o + k * 4 + 2] = b[k * 3] }
            return i + 1 < count * n
        }
        // How different two moments far apart in this recording are, as the measure of "nothing alike".
        var base = 0.0, m = 0.0
        px.withUnsafeBytes { p in
            let f = count * n, hop = max(1, f / 12)
            for i in stride(from: 0, to: f, by: hop) { let j = (i + f / 2) % f; if i != j { base += Self.difference(p.baseAddress! + i * size * 4, p.baseAddress! + j * size * 4, drawer.width, drawer.height); m += 1 } }
        }
        return Truth(controls: Array(v.controls(from: from, chunks: seen + count, framesPerChunk: n).dropFirst(seen)), frames: px, count: count, baseline: max(1e-4, base / max(1, m)))
    }

    /// Mean squared difference of two BGRA pictures seen small (32 × 16 blocks), so tiny shifts don't count as a different place.
    private static func difference(_ a: UnsafeRawPointer, _ b: UnsafeRawPointer, _ w: Int, _ h: Int) -> Double {
        let bw = w / 32, bh = h / 16, x = a.assumingMemoryBound(to: UInt8.self), y = b.assumingMemoryBound(to: UInt8.self)
        var total = 0.0
        for v in 0 ..< 16 { for u in 0 ..< 32 { for c in 0 ..< 3 {
            var s = 0
            for j in Swift.stride(from: 0, to: bh, by: 2) { let row = ((v * bh + j) * w + u * bw) * 4 + c; for i in Swift.stride(from: 0, to: bw, by: 2) { s += Int(x[row + i * 4]) - Int(y[row + i * 4]) } }
            let e = Double(s) / Double((bh / 2) * (bw / 2)) / 255
            total += e * e
        } } }
        return total / (16 * 32 * 3)
    }

    private func save(_ name: String, _ drawer: WorldDrawer, _ package: WorldPackage, _ played: Double) throws -> SavedMoment {
        let m = SavedMoment(name: name, checkpoint: setup.checkpoint, playedSeconds: played), dir = package.momentFolder(m)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try MLX.save(arrays: drawer.export(), url: dir.appendingPathComponent("state.safetensors"))
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
        try e.encode(m).write(to: dir.appendingPathComponent("moment.json"), options: .atomic)
        if let pb = lock.withLock({ lastFrame }), let im = SessionRecorder.image(pb, maxWidth: 640) { SessionRecorder.writeJPEG(im, to: package.momentImage(m)) }
        return m
    }
}

/// Puts pictures on screen at their exact times.
private final class Shower: @unchecked Sendable {
    var show: ((CVPixelBuffer, Bool, CVPixelBuffer?) -> Void)?
    private let cond = NSCondition()
    private var queue: [(CVPixelBuffer, Double, Bool, CVPixelBuffer?)] = []
    private var done = false
    private var thread: Thread?

    func add(_ p: CVPixelBuffer, at t: Double, own: Bool, truth: CVPixelBuffer?) {
        cond.lock()
        queue.append((p, t, own, truth))
        if thread == nil {
            let th = Thread { [self] in loop() }
            th.name = "WorldTrainer pictures"; th.qualityOfService = .userInteractive
            thread = th; th.start()
        }
        cond.signal(); cond.unlock()
    }
    func clear() { cond.lock(); queue = []; cond.unlock() }
    func stop() { cond.lock(); done = true; queue = []; cond.signal(); cond.unlock() }

    private func loop() {
        while true {
            cond.lock()
            while queue.isEmpty, !done { cond.wait() }
            if done { cond.unlock(); return }
            let t = queue[0].1
            cond.unlock()
            let wait = t - Double(HostClock.now()) / 1e9
            if wait > 0.0005 { HostClock.sleep(untilNanoseconds: HostClock.now() + UInt64(wait * 1e9)) }
            cond.lock()
            let next = !queue.isEmpty && queue[0].1 == t ? queue.removeFirst() : nil
            cond.unlock()
            if let next { show?(next.0, next.2, next.3) }
        }
    }
}
