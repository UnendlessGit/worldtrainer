import Foundation
import WTCore
import WTMedia

// wtprep <recording.atrec> <width> <height> <fps> <framesPerChunk> <phase> [--info]
// stdout: JSON line (chunks, crop, excluded flags), then controls (Float32, chunks × 259), then RGB frames.
// Frames stream as they decode, so `chunks` is an upper bound; the reader stops at end of file.
let a = CommandLine.arguments
guard a.count >= 7 else { FileHandle.standardError.write(Data("usage: wtprep rec width height fps n phase [--info]\n".utf8)); exit(2) }
let rec = URL(fileURLWithPath: a[1]), w = Int(a[2])!, h = Int(a[3])!, fps = Double(a[4])!, n = Int(a[5])!, phase = Double(a[6])!
let meta = try RecordingIO.readMeta(rec)
let ann = RecordingIO.readAnnotations(rec)
let frames = BinaryRecords.decodeFrames(try Data(contentsOf: rec.appendingPathComponent(RecordingPackage.frames)))
let events = BinaryRecords.decodeEvents((try? Data(contentsOf: rec.appendingPathComponent(RecordingPackage.events))) ?? Data())
guard let f0 = frames.first, let f1 = frames.last else { exit(3) }
let start = Double(f0.timeNs) / 1e9 + phase / fps
let chunks = max(0, Int((Double(f1.timeNs) / 1e9 - start) * fps) / n)
let crop = TitleBarFinder.crop(for: rec)
let controls = ControlTimeline.build(events: events, start: start, fps: fps, framesPerChunk: n, chunks: chunks, lag: n - 1)
let excluded = (0 ..< chunks).map { j in
    let t = start + Double(j * n) / fps, e = t + Double(n) / fps
    return ann.excluded.contains { $0.start < e && $0.end > t } ? 1 : 0
}
let head: [String: Any] = ["id": meta.id.uuidString, "chunks": chunks, "cropTop": crop.top, "excluded": excluded, "duration": meta.duration,
                           "aspect": Double(meta.captureWidth) / (Double(meta.captureHeight) * (1 - crop.top)), "correction": meta.isCorrectionRun]
var line = try JSONSerialization.data(withJSONObject: head); line.append(10)
let out = FileHandle.standardOutput
out.write(line)
if a.contains("--info") { exit(0) }
out.write(controls.flatMap(\.values).withUnsafeBytes { Data($0) })
if a.contains("--controls") { exit(0) }
let total = chunks * n
signal(SIGPIPE, SIG_DFL)
try FrameExtractor(width: w, height: h).extract(rec, fps: fps, start: start, crop: crop) { tick, rgb in
    guard tick < total else { return false }
    out.write(Data(buffer: rgb))
    return tick + 1 < total
}
