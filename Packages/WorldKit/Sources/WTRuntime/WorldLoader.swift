import Foundation
import MLX
import WTCore
import WTMedia
import WTModel

/// One running world, whichever engine draws it: chunks of frames in, chunks of frames out.
public protocol WorldDrawer: AnyObject {
    var framesPerChunk: Int { get }
    var width: Int { get }
    var height: Int { get }
    /// Chunks of real footage it wants to see before it starts drawing.
    var contextChunks: Int { get }
    /// Shows it real footage: `frames` [n·chunks, H, W, 3] uint8 and the controls of each chunk.
    func begin(frames: MLXArray, controls: [ControlVector])
    /// Draws the next chunk. Returns its frames as BGRA bytes [n, H, W, 4].
    func draw(_ control: ControlVector, steps: Int) -> MLXArray
    /// Lets the world finish remembering the chunk just drawn.
    func settle()
    /// Chunks drawn or seen so far.
    var position: Int { get }
    func rewind(to position: Int)
    func export() -> [String: MLXArray]
    func restore(_ state: [String: MLXArray])
}

public enum WorldLoader {
    /// Loads the world's weights for playing. Takes a few seconds.
    public static func drawer(world: URL, checkpoint: String?, pretrainedRoot: URL) throws -> WorldDrawer {
        let package = WorldPackage(url: world), d = try package.read()
        let name = checkpoint ?? package.playCheckpoint(d)?.name
        func need(_ f: PretrainedFile) throws -> URL {
            let u = pretrainedRoot.appendingPathComponent(f.name)
            guard FileManager.default.fileExists(atPath: u.path) else { throw WorldModelError.missing("The download “\(f.name)” (Settings › Downloads)") }
            return u
        }
        let picture = FileManager.default.fileExists(atPath: package.pictureURL.path) ? package.pictureURL : nil
        switch d.engine {
        case .waypoint:
            var w = try Waypoint.loadBase(need(.waypoint))
            if let name { w = Waypoint.merge(w, tuned: try loadArrays(url: package.weights(name))) }
            return WaypointDrawer(player: WaypointPlayer(weights: w), codec: try TinyCodec(url: need(.codec), decoder: picture),
                                  mouseScale: d.facts?.mouseScale ?? 0.02)
        case .scratch:
            guard let name else { throw WorldModelError.noData("“\(d.name)” has to be trained before you can play it.") }
            let a = d.scratch, shape = WorldShape.scratch(dim: a.dim, layers: a.layers, memory: a.context)
            return WaypointDrawer(player: WaypointPlayer(weights: try loadArrays(url: package.weights(name)).mapValues { $0.asType(.bfloat16) }, shape: shape),
                                  codec: try TinyCodec(url: need(.codec), decoder: picture), mouseScale: d.facts?.mouseScale ?? 0.02)
        }
    }
}

final class WaypointDrawer: WorldDrawer {
    let width = 512, height = 256
    var framesPerChunk: Int { player.shape.framesPerChunk }
    var contextChunks: Int { player.shape.localWindow }
    private let player: WaypointPlayer, codec: TinyCodec, mouseScale: Float
    /// Everything seen and drawn lately, so play can rewind and moments can be saved.
    private var latents: [Int: MLXArray] = [:], rows: [Int: [Float]] = [:]
    private static let kept = 2400

    init(player: WaypointPlayer, codec: TinyCodec, mouseScale: Float) { self.player = player; self.codec = codec; self.mouseScale = mouseScale }

    var position: Int { player.memory.position }

    func begin(frames: MLXArray, controls: [ControlVector]) {
        player.reset(); latents = [:]; rows = [:]
        let f = frames.asType(.float32) / 255
        codec.primeEncoder(f[0])
        let z = codec.encode(f, framesPerChunk: framesPerChunk)
        eval(z)
        for j in 0 ..< z.dim(0) {
            let r = Waypoint.controlRow(controls[j].values, mouseScale: mouseScale)
            latents[j] = z[j]; rows[j] = r
            player.observe(z[j], control: r)
        }
        codec.primeDecoder(z[0])
        eval(codec.decode(z))
    }

    func draw(_ control: ControlVector, steps: Int) -> MLXArray {
        let t = position, r = Waypoint.controlRow(control.values, mouseScale: mouseScale)
        let z = player.next(control: r, schedule: Waypoint.playSchedule(steps: steps))
        latents[t] = z; rows[t] = r
        latents[t - Self.kept] = nil; rows[t - Self.kept] = nil
        return Self.bgra(codec.decode(z.expandedDimensions(axis: 0), framesPerChunk: framesPerChunk))
    }
    func settle() { player.settle() }

    static func bgra(_ rgb: MLXArray) -> MLXArray {
        let x = (rgb.asType(.float32) * 255 + 0.5).asType(.uint8)
        return concatenated([x[.ellipsis, 2 ..< 3], x[.ellipsis, 1 ..< 2], x[.ellipsis, 0 ..< 1], MLXArray.full(x.shape.dropLast() + [1], values: MLXArray(UInt8(255)))], axis: -1)
    }

    func rewind(to p: Int) {
        let p = max(p, (latents.keys.min() ?? 0) + 1)
        for k in latents.keys where k >= p { latents[k] = nil; rows[k] = nil }
        player.rebuild(latents: latents, controls: rows, position: p)
        // the picture decoder's own memory: the last few chunks
        let recent = (max(0, p - 4) ..< p).compactMap { latents[$0] }
        if let a = recent.first { codec.primeDecoder(a); eval(codec.decode(stacked(recent))) }
    }

    func export() -> [String: MLXArray] {
        let p = position
        let keep = latents.keys.filter { $0 < p && (p - $0 <= player.shape.localWindow * 2 || ($0 % player.shape.globalDilation == 0 && p - $0 <= player.shape.globalWindow + player.shape.localWindow * 2)) }.sorted()
        return ["position": MLXArray(Int32(p)), "index": MLXArray(keep.map(Int32.init)), "latents": stacked(keep.map { latents[$0]! }).asType(.float16),
                "controls": MLXArray(keep.flatMap { rows[$0]! }, [keep.count, ControlVector.width])]
    }
    func restore(_ s: [String: MLXArray]) {
        guard let ix = s["index"]?.asArray(Int32.self), let z = s["latents"], let c = s["controls"], let p = s["position"]?.item(Int32.self) else { return }
        latents = [:]; rows = [:]
        for (k, t) in ix.enumerated() { latents[Int(t)] = z[k].asType(.float32); rows[Int(t)] = c[k].asArray(Float.self) }
        rewind(to: Int(p))
    }
}
