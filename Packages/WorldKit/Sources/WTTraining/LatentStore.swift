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
    private var controlsAt: Int { Self.header + chunks * size * 2 }
    private var activityAt: Int { controlsAt + chunks * ControlVector.width * 4 }
    private var flagsAt: Int { activityAt + chunks * 4 }

    public init(_ url: URL) throws {
        let d = try Data(contentsOf: url, options: .alwaysMapped)
        data = d
        func u32(_ o: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) } }
        guard d.count >= Self.header, u32(0) == Self.magic, u32(4) == Self.version else { throw WorldModelError.noData("Prepared data “\(url.lastPathComponent)” is damaged.") }
        chunks = Int(u32(8)); size = Int(u32(12))
        aspect = d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 16, as: Double.self) }
        guard d.count == Self.header + chunks * (size * 2 + ControlVector.width * 4 + 4 + 1) else { throw WorldModelError.noData("Prepared data “\(url.lastPathComponent)” is cut short.") }
    }
    public func latents(_ r: Range<Int>) -> MLXArray {
        let a = Self.header + r.lowerBound * size * 2
        return MLXArray(data[a ..< a + r.count * size * 2], [r.count, size], type: Float16.self)
    }
    public func controls(_ r: Range<Int>) -> [[Float]] {
        data.withUnsafeBytes { b in r.map { j in (0 ..< ControlVector.width).map { b.loadUnaligned(fromByteOffset: controlsAt + (j * ControlVector.width + $0) * 4, as: Float.self) } } }
    }
    public var activity: [Float] { data.withUnsafeBytes { b in (0 ..< chunks).map { b.loadUnaligned(fromByteOffset: activityAt + $0 * 4, as: Float.self) } } }
    public var leftOut: [Bool] { (0 ..< chunks).map { data[flagsAt + $0] != 0 } }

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

    /// Decodes videos on a few threads and encodes on the GPU. Skips what is already there.
    public func prepare(_ recordings: [URL], codec: TinyCodec, cancelled: () -> Bool, progress: (PreparationProgress) -> Void, problem: (String) -> Void) throws {
        struct Job { var url: URL; var id: UUID; var phase: Int }
        struct Loaded { var view: RecordingView; var start: Double; var pixels: [UInt8]; var chunks: Int }
        var jobs: [Job] = []
        for r in recordings {
            guard let m = try? RecordingIO.readMeta(r) else { problem("“\(r.deletingPathExtension().lastPathComponent)” can't be read and was skipped."); continue }
            for p in phases.indices where !FileManager.default.fileExists(atPath: url(m.id, phase: p).path) { jobs.append(Job(url: r, id: m.id, phase: p)) }
        }
        let total = recordings.count * phases.count, before = total - jobs.count
        let w = Self.width, h = Self.height, n = framesPerChunk, least = 32 / framesPerChunk, frame = w * h * 3
        let picture = picture, phases = phases
        func load(_ j: Job) throws -> Loaded {
            let v = try RecordingView(j.url, picture: picture), start = v.first + phases[j.phase] / picture.fps
            let chunks = v.chunks(from: start, framesPerChunk: n)
            var px = [UInt8](); px.reserveCapacity(chunks * n * frame)
            if chunks > 0 { try v.frames(from: start, width: w, height: h) { i, b in px.append(contentsOf: b); return i + 1 < chunks * n } }
            let got = px.count / frame / n
            px.removeLast(px.count - got * n * frame)
            return Loaded(view: v, start: start, pixels: px, chunks: got)
        }
        // A small window of recordings is decoded ahead while the GPU encodes; long ones are decoded alone.
        let ahead = 3
        var pending: [(Job, Box<Result<Loaded, Error>>, DispatchSemaphore)] = [], next = 0
        func fill() {
            while pending.count < ahead, next < jobs.count {
                let j = jobs[next], box = Box<Result<Loaded, Error>>(), sem = DispatchSemaphore(value: 0)
                next += 1
                DispatchQueue.global(qos: .userInitiated).async { box.value = Result { try load(j) }; sem.signal() }
                pending.append((j, box, sem))
            }
        }
        fill()
        var done = 0
        while !pending.isEmpty {
            if cancelled() { for p in pending { p.2.wait() }; return }
            let (j, box, sem) = pending.removeFirst()
            sem.wait(); fill()
            let name = j.url.deletingPathExtension().lastPathComponent
            switch box.value! {
            case .failure(let e): problem("“\(name)” was skipped: \((e as? LocalizedError)?.errorDescription ?? "\(e)")")
            case .success(let l) where l.chunks < least: if j.phase == 0 { problem("“\(name)” is shorter than \(Int((32 / picture.fps).rounded())) seconds and was skipped.") }
            case .success(let l):
                var parts: [MLXArray] = []
                let all = l.pixels.withUnsafeBufferPointer { MLXArray($0, [l.chunks * n, h, w, 3]) }
                codec.primeEncoder(all[0].asType(.float32) / 255)
                for a in stride(from: 0, to: l.chunks * n, by: 16 * n) {
                    let z = codec.encode(all[a ..< min(a + 16 * n, l.chunks * n)].asType(.float32) / 255, framesPerChunk: n)
                    eval(z); parts.append(z)
                }
                let z = concatenated(parts, axis: 0).reshaped(l.chunks, -1).asType(.float16)
                let f = z.asType(.float32), move = mean(square(f[1...] - f[..<(-1)]), axis: -1)
                eval(z, move)
                let span = Double(n) / picture.fps
                try LatentFile.write(url(j.id, phase: j.phase), latents: z.asData(access: .copy).data, size: z.dim(1),
                                     controls: l.view.controls(from: l.start, chunks: l.chunks, framesPerChunk: n), motion: [0] + move.asArray(Float.self),
                                     leftOut: (0 ..< l.chunks).map { l.view.isLeftOut(from: l.start + Double($0) * span, to: l.start + Double($0 + 1) * span) }, aspect: l.view.aspect)
            }
            done += 1
            progress(PreparationProgress(done: before + done, total: total, current: name))
            if done % 20 == 0 { MLX.GPU.clearCache() }
        }
    }
}
private final class Box<T>: @unchecked Sendable { var value: T? }

public struct Clip { public var latents: MLXArray; public var controls: [[Float]]; public var file: Int; public var start: Int }

/// Picks training clips. Eventful moments (key changes, steering, moving pictures) come up more
/// often than a parked car. Works the same for ten minutes and for hundreds of hours.
public final class ClipSampler {
    public let files: [LatentFile]
    public private(set) var totalChunks = 0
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
        }
        totalChunks = Int(n)
        self.mouseScale = mouseScale ?? Float(1 / max(1e-3, 3 * (sq / max(1, 2 * n)).squareRoot()))
        usesMouse = moves / max(1, n) > 0.02
        controls = held.enumerated().filter { $0.element / max(1, n) > 0.0005 }.map { UsedControl(index: $0.offset, share: $0.element / max(1, n)) }.sorted { $0.share > $1.share }
        aspect = files.map(\.aspect).sorted()[safe: files.count / 2] ?? 1.6
    }

    /// Longest clip any recording can give.
    public var longest: Int { files.map(\.chunks).max() ?? 0 }
    public func random(_ r: Range<Double> = 0 ..< 1) -> Double { r.lowerBound + rng.next() * (r.upperBound - r.lowerBound) }
    public func int(_ r: Range<Int>) -> Int { min(r.upperBound - 1, r.lowerBound + Int(rng.next() * Double(r.count))) }

    public func clip(_ T: Int) -> Clip? {
        if tables[T] == nil {
            // weight of each file = the summed weight of its clip starts
            var t = [0.0]
            for (f, a) in zip(files, activity) {
                var s = 0.0
                if f.chunks >= T { for j in 0 ... f.chunks - T { s += 0.1 + Double(a[j + T] - a[j]) / Double(T) } }
                t.append(t.last! + s)
            }
            tables[T] = t
        }
        let t = tables[T]!
        guard let total = t.last, total > 0 else { return nil }
        for _ in 0 ..< 200 {
            var x = rng.next() * total, lo = 0, hi = files.count
            while lo + 1 < hi { let m = (lo + hi) / 2; if t[m] <= x { lo = m } else { hi = m } }
            x -= t[lo]
            let f = files[lo], a = activity[lo]
            guard f.chunks >= T else { continue }
            var j = 0
            while j < f.chunks - T { x -= 0.1 + Double(a[j + T] - a[j]) / Double(T); if x <= 0 { break }; j += 1 }
            if blocked[lo][j + T] == blocked[lo][j] { return Clip(latents: f.latents(j ..< j + T), controls: f.controls(j ..< j + T), file: lo, start: j) }
        }
        return nil
    }
    /// Every clip start for checks on held-out recordings, in a fixed order.
    public func isLeftOut(file: Int, _ r: Range<Int>) -> Bool { blocked[file][r.upperBound] != blocked[file][r.lowerBound] }
}

extension Array { subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil } }

public struct SeededRandom {
    private var s: UInt64
    public init(_ seed: UInt64) { s = seed &+ 0x9E37_79B9_7F4A_7C15 }
    public mutating func bits() -> UInt64 {
        s = s &+ 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9; z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// 0 ..< 1
    public mutating func next() -> Double { Double(bits() >> 11) * 0x1p-53 }
}
