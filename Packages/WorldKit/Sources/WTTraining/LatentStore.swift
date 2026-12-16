import Foundation
import MLX
import WTCore
import WTMedia
import WTModel

/// One recording, prepared for training: its pictures in the model's own compact form, its
/// controls, and how eventful each moment is. Read straight from disk, so a library of hundreds
/// of hours needs almost no memory.
///
/// Layout: 64-byte header (`WTLT`, version, chunks, floats per chunk, aspect), pictures (Float16),
/// controls (Float32 × 259 per chunk), activity (Float32), left-out flags (UInt8).
public final class LatentFile: @unchecked Sendable {
    static let magic: UInt32 = 0x544C_5457, version: UInt32 = 1, header = 64
    public let chunks: Int, size: Int, aspect: Double
    private let data: Data
    /// Parts you marked as left out in AgentTrainer, as they are now (they can change after preparing).
    private let leftOutNow: [Bool]?
    private var controlsAt: Int { Self.header + chunks * size * 2 }
    private var activityAt: Int { controlsAt + chunks * ControlVector.width * 4 }
    private var flagsAt: Int { activityAt + chunks * 4 }

    public init(_ url: URL, leftOut: ((Int) -> [Bool]?)? = nil) throws {
        let d = try Data(contentsOf: url, options: .alwaysMapped)
        data = d
        func u32(_ o: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) } }
        guard d.count >= Self.header, u32(0) == Self.magic, u32(4) == Self.version else { throw WorldModelError.noData("Prepared data “\(url.lastPathComponent)” is damaged.") }
        chunks = Int(u32(8)); size = Int(u32(12))
        aspect = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: Double.self) }
        guard d.count == Self.header + chunks * (size * 2 + ControlVector.width * 4 + 4 + 1) else { throw WorldModelError.noData("Prepared data “\(url.lastPathComponent)” is cut short.") }
        leftOutNow = leftOut?(chunks)
    }
    public func latents(_ r: Range<Int>) -> MLXArray {
        let a = Self.header + r.lowerBound * size * 2
        return MLXArray(data[a ..< a + r.count * size * 2], [r.count, size], type: Float16.self)
    }
    public func controls(_ r: Range<Int>) -> [[Float]] {
        data.withUnsafeBytes { b in r.map { j in (0 ..< ControlVector.width).map { b.loadUnaligned(fromByteOffset: controlsAt + (j * ControlVector.width + $0) * 4, as: Float.self) } } }
    }
    public var activity: [Float] { data.withUnsafeBytes { b in (0 ..< chunks).map { b.loadUnaligned(fromByteOffset: activityAt + $0 * 4, as: Float.self) } } }
    public var leftOut: [Bool] { leftOutNow ?? (0 ..< chunks).map { data[flagsAt + $0] != 0 } }

    static func write(_ url: URL, latents: Data, size: Int, controls: [ControlVector], motion: [Float], leftOut: [Bool], aspect: Double) throws {
        let n = controls.count
        var d = Data(capacity: header + latents.count + n * (ControlVector.width * 4 + 5))
        func add<T>(_ v: T) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        add(magic); add(version); add(UInt32(n)); add(UInt32(size)); add(aspect)
        d.append(Data(count: header - d.count)); d.append(latents)
        controls.flatMap(\.values).withUnsafeBytes { d.append(contentsOf: $0) }
        motion.withUnsafeBytes { d.append(contentsOf: $0) }
        d.append(contentsOf: leftOut.map { $0 ? 1 : 0 })
        let tmp = url.appendingPathExtension("partial")
        try d.write(to: tmp)
        _ = try? FileManager.default.removeItem(at: url)
        try FileManager.default.moveItem(at: tmp, to: url)
    }
}

/// Makes and finds prepared recordings. Each is kept once per picture setting and shared by every
/// world that uses the same settings.
public struct LatentStore {
    public let root: URL, picture: PictureSettings, framesPerChunk: Int
    public static let width = 512, height = 256
    /// Each recording is prepared twice, half a chunk apart, so the world sees more in-between moments.
    public static let allPhases = [0.0, 2.5]
    /// Single frames gain nothing from a second, shifted copy.
    public var phases: [Double] { framesPerChunk == 1 ? [0] : Self.allPhases }

    public init(cacheRoot: URL, picture: PictureSettings, framesPerChunk: Int = 4) throws {
        self.picture = picture; self.framesPerChunk = framesPerChunk
        root = cacheRoot.appendingPathComponent("latents/taehv15b-\(Self.width)x\(Self.height)-\(picture.cacheKey)\(framesPerChunk == 4 ? "" : "-f\(framesPerChunk)")", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    public func url(_ id: UUID, phase: Int) -> URL { root.appendingPathComponent("\(id.uuidString)-\(phase).wtl") }

    /// Opens a prepared recording, with the parts left out as they are marked today.
    func open(_ recording: URL, id: UUID, phase: Int) throws -> LatentFile {
        let out = RecordingIO.readAnnotations(recording).excluded
        return try LatentFile(url(id, phase: phase)) { n in
            guard !out.isEmpty else { return [Bool](repeating: false, count: n) }
            guard let v = try? RecordingView(recording, picture: picture) else { return nil }
            let start = v.first + phases[phase] / picture.fps, span = Double(framesPerChunk) / picture.fps
            return (0 ..< n).map { v.isLeftOut(from: start + Double($0) * span, to: start + Double($0 + 1) * span) }
        }
    }

    /// Ready, and not older than the recording's controls (AgentTrainer can read those again from a video).
    func isReady(_ recording: URL, id: UUID, phase: Int) -> Bool {
        func date(_ u: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: u.path))?[.modificationDate] as? Date }
        guard let made = date(url(id, phase: phase)) else { return false }
        return [RecordingPackage.events, RecordingPackage.pseudoEvents].compactMap { date(recording.appendingPathComponent($0)) }.allSatisfy { $0 <= made }
    }

    /// A recording being decoded, piece by piece, so even hours of it take little memory.
    private final class Decoding: @unchecked Sendable {
        var view: RecordingView!, start = 0.0
        private let cond = NSCondition(), room = 12
        private var pieces: [[UInt8]] = [], ended = false, dropped = false, error: Error?
        /// false = nobody wants it any more.
        func add(_ p: [UInt8]) -> Bool { cond.lock(); defer { cond.unlock() }; while pieces.count >= room, !dropped { cond.wait() }; pieces.append(p); cond.broadcast(); return !dropped }
        func finish(_ e: Error?) { cond.lock(); ended = true; error = e; cond.broadcast(); cond.unlock() }
        func drop() { cond.lock(); dropped = true; cond.broadcast(); while !ended { cond.wait() }; cond.unlock() }
        func next() throws -> [UInt8]? {
            cond.lock(); defer { cond.unlock() }
            while pieces.isEmpty, !ended { cond.wait() }
            if !pieces.isEmpty { cond.broadcast(); return pieces.removeFirst() }
            if let error { throw error }
            return nil
        }
    }

    /// Decodes videos on a few threads and encodes on the GPU. Skips what is already there.
    public func prepare(_ recordings: [URL], codec: TinyCodec, cancelled: () -> Bool, progress: (PreparationProgress) -> Void, problem: (String) -> Void) throws {
        struct Job { var url: URL; var id: UUID; var phase: Int }
        var jobs: [Job] = []
        for r in recordings {
            guard let m = try? RecordingIO.readMeta(r) else { problem("“\(r.deletingPathExtension().lastPathComponent)” can't be read and was skipped."); continue }
            for p in phases.indices where !isReady(r, id: m.id, phase: p) { jobs.append(Job(url: r, id: m.id, phase: p)) }
        }
        let total = recordings.count * phases.count, before = total - jobs.count
        let w = Self.width, h = Self.height, n = framesPerChunk, least = 32 / framesPerChunk, frame = w * h * 3, piece = 16 * n * frame
        let picture = picture, phases = phases
        func decode(_ j: Job, into d: Decoding) throws {
            let v = try RecordingView(j.url, picture: picture)
            d.view = v; d.start = v.first + phases[j.phase] / picture.fps
            let frames = v.chunks(from: d.start, framesPerChunk: n) * n
            guard frames >= least * n else { return }
            var px = [UInt8](); px.reserveCapacity(piece)
            try v.frames(from: d.start, width: w, height: h) { i, b in
                px.append(contentsOf: b)
                if px.count == piece { guard d.add(px) else { return false }; px.removeAll(keepingCapacity: true) }
                return i + 1 < frames
            }
            px.removeLast(px.count % (n * frame)) // only whole chunks
            if !px.isEmpty { _ = d.add(px) }
        }
        // A few recordings are decoded ahead while the GPU encodes.
        let ahead = 3
        var pending: [(Job, Decoding)] = [], next = 0
        func fill() {
            while pending.count < ahead, next < jobs.count {
                let j = jobs[next], d = Decoding()
                next += 1
                Thread.detachNewThread { do { try decode(j, into: d); d.finish(nil) } catch { d.finish(error) } }
                pending.append((j, d))
            }
        }
        fill()
        var done = 0
        while !pending.isEmpty {
            let (j, d) = pending.removeFirst()
            let name = j.url.deletingPathExtension().lastPathComponent
            var parts: [MLXArray] = [], chunks = 0, stopped = false
            do {
                while let px = try d.next() {
                    if cancelled() { stopped = true; break }
                    let count = px.count / frame, x = px.withUnsafeBufferPointer { MLXArray($0, [count, h, w, 3]) }.asType(.float32) / 255
                    if parts.isEmpty { codec.primeEncoder(x[0]) }
                    let z = codec.encode(x, framesPerChunk: n).reshaped(count / n, -1).asType(.float16)
                    eval(z); parts.append(z); chunks += count / n
                }
                if stopped || cancelled() { d.drop(); pending.forEach { $0.1.drop() }; return }
                fill()
                if chunks < least {
                    if j.phase == 0 { problem("“\(name)” is shorter than \(Int((32 / picture.fps).rounded())) seconds and was skipped.") }
                } else {
                    let z = concatenated(parts, axis: 0), f = z.asType(.float32), move = mean(square(f[1...] - f[..<(-1)]), axis: -1)
                    eval(z, move)
                    let span = Double(n) / picture.fps, v = d.view!
                    try LatentFile.write(url(j.id, phase: j.phase), latents: z.asData(access: .copy).data, size: z.dim(1),
                                         controls: v.controls(from: d.start, chunks: chunks, framesPerChunk: n), motion: [0] + move.asArray(Float.self),
                                         leftOut: (0 ..< chunks).map { v.isLeftOut(from: d.start + Double($0) * span, to: d.start + Double($0 + 1) * span) }, aspect: v.aspect)
                }
            } catch {
                fill()
                // A full disk stops everything; one broken recording doesn't.
                if (error as NSError).domain == NSCocoaErrorDomain, (error as NSError).code == NSFileWriteOutOfSpaceError { pending.forEach { $0.1.drop() }; throw error }
                problem("“\(name)” was skipped: \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
            }
            done += 1
            progress(PreparationProgress(done: before + done, total: total, current: name))
            if done % 20 == 0 { Memory.clearCache() }
        }
    }
}

public struct Clip { public var latents: MLXArray; public var controls: [[Float]]; public var file: Int; public var start: Int }

/// Picks training clips. Eventful moments (key changes, steering, moving pictures) come up more
/// often than a parked car. Works the same for ten minutes and for hundreds of hours.
public final class ClipSampler {
    public let files: [LatentFile]
    public private(set) var totalChunks = 0
    /// The longest clip any recording can give without touching a part that is left out.
    public private(set) var longest = 0
    public let mouseScale: Float, controls: [UsedControl], usesMouse: Bool, aspect: Double
    private var activity: [[Float]] = [], blocked: [[Int32]] = [] // running totals
    private var rng: SeededRandom
    private var tables: [Int: [Double]] = [:]

    public init(_ files: [LatentFile], mouseScale: Float? = nil, seed: UInt64) {
        self.files = files; rng = SeededRandom(seed)
        var held = [Double](repeating: 0, count: 256), sq = 0.0, moves = 0.0, n = 0.0, motions: [Float] = []
        var rows: [(motion: [Float], event: [Float])] = []
        for f in files {
            let c = f.controls(0 ..< f.chunks), m = f.activity
            var ev = [Float](repeating: 0, count: f.chunks)
            for j in 0 ..< f.chunks {
                for b in 0 ..< 256 where c[j][b] > 0 { held[b] += Double(c[j][b]) }
                sq += Double(c[j][256] * c[j][256] + c[j][257] * c[j][257]); n += 1
                if abs(c[j][256]) + abs(c[j][257]) > 0.5 { moves += 1 }
                if j > 0, (0 ..< 256).contains(where: { (c[j][$0] > 0.3) != (c[j - 1][$0] > 0.3) }) { ev[j] += 0.5 }
                // one direction without its opposite: turning
                if abs(c[j][65] - c[j][68]) > 0.3 || abs(c[j][37] - c[j][39]) > 0.3 || abs(c[j][256]) > 40 { ev[j] += 0.5 }
            }
            rows.append((m, ev)); motions += m.dropFirst()
        }
        let med = max(1e-5, motions.sorted()[safe: motions.count / 2] ?? 1)
        for (f, r) in zip(files, rows) {
            var a: [Float] = [0], b: [Int32] = [0]
            for (j, out) in f.leftOut.enumerated() { a.append(a[j] + r.event[j] + min(1, r.motion[j] / med)); b.append(b[j] + (out ? 1 : 0)) }
            activity.append(a); blocked.append(b)
            var run = 0
            for j in 0 ..< f.chunks { run = b[j + 1] == b[j] ? run + 1 : 0; longest = max(longest, run) }
        }
        totalChunks = Int(n)
        self.mouseScale = mouseScale ?? Float(1 / max(1e-3, 3 * (sq / max(1, 2 * n)).squareRoot()))
        usesMouse = moves / max(1, n) > 0.02
        controls = held.enumerated().filter { $0.element / max(1, n) > 0.0005 }.map { UsedControl(index: $0.offset, share: $0.element / max(1, n)) }.sorted { $0.share > $1.share }
        aspect = files.map(\.aspect).sorted()[safe: files.count / 2] ?? 1.6
    }

    public func random(_ r: Range<Double> = 0 ..< 1) -> Double { r.lowerBound + rng.unit() * (r.upperBound - r.lowerBound) }
    public func int(_ r: Range<Int>) -> Int { min(r.upperBound - 1, r.lowerBound + Int(rng.unit() * Double(r.count))) }

    func reseed(_ s: UInt64) { rng = SeededRandom(s) }
    /// Where the random picks are. Kept in checkpoints, so going on picks new clips instead of the first ones again.
    var place: UInt64 { get { rng.state } set { rng.state = newValue } }
    /// How likely a clip of `T` chunks starts at `j` (never when it touches a part that is left out).
    private func weight(_ f: Int, _ j: Int, _ T: Int) -> Double {
        blocked[f][j + T] == blocked[f][j] ? 0.1 + Double(activity[f][j + T] - activity[f][j]) / Double(T) : 0
    }

    public func clip(_ T: Int) -> Clip? {
        if tables[T] == nil {
            // weight of each file = the summed weight of its clip starts
            var t = [0.0]
            for (i, f) in files.enumerated() {
                var s = 0.0
                if f.chunks >= T { for j in 0 ... f.chunks - T { s += weight(i, j, T) } }
                t.append(t.last! + s)
            }
            tables[T] = t
        }
        let t = tables[T]!
        guard let total = t.last, total > 0 else { return nil }
        var x = rng.unit() * total, lo = 0, hi = files.count
        while lo + 1 < hi { let m = (lo + hi) / 2; if t[m] <= x { lo = m } else { hi = m } }
        while files[lo].chunks < T || t[lo + 1] <= t[lo] { lo = lo + 1 < files.count ? lo + 1 : 0 } // only after rounding
        x -= t[lo]
        let f = files[lo]
        var start = 0
        for j in 0 ... f.chunks - T { let w = weight(lo, j, T); if w > 0 { start = j; x -= w; if x <= 0 { break } } }
        return Clip(latents: f.latents(start ..< start + T), controls: f.controls(start ..< start + T), file: lo, start: start)
    }
    public func isLeftOut(file: Int, _ r: Range<Int>) -> Bool { blocked[file][r.upperBound] != blocked[file][r.lowerBound] }
}

extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }

public struct SeededRandom {
    public var state: UInt64
    public init(_ seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    public mutating func bits() -> UInt64 {
        state = state &+ 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// 0 ..< 1
    public mutating func unit() -> Double { Double(bits() >> 11) * 0x1p-53 }
}
