import Foundation
import WTCore
import WTTraining

enum TrainCommand {
    static func request(world: String, library: String, cache: String?, pretrained: String?, from: String? = nil) throws -> WorldTrainingRequest {
        let package = WorldPackage(url: URL(fileURLWithPath: world)), d = try package.read(), p = AppPaths.standard
        let fs = LibraryFileSystem(root: URL(fileURLWithPath: library))
        let recs = d.folders.flatMap { fs.recordings(in: $0.isEmpty ? fs.root : fs.root.appendingPathComponent($0), recursive: false) }.filter { !d.leftOut.contains($0.meta.id) }
        let split = HeldOut.split(recs, id: { $0.meta.id }, share: d.training.validationShare)
        return WorldTrainingRequest(world: package.url, trainRecordings: split.train.map(\.url), heldOutRecordings: split.heldOut.map(\.url),
                                     cacheRoot: cache.map { URL(fileURLWithPath: $0) } ?? p.cacheRoot, pretrainedRoot: pretrained.map { URL(fileURLWithPath: $0) } ?? p.pretrainedRoot, resumeFrom: from)
    }

    private static func line(_ m: WorldMetrics) -> String {
        var p = [String(format: "controls %.2f", m.controlUse)]
        if let t = m.turning { p.append(String(format: "turns %.0f%% as fast as the game", t * 100)) }
        if let l = m.liveliness { p.append(String(format: "liveliness %.2f", l)) }
        func curve(_ h: [HorizonError]) -> String { h.map { String(format: "%.2f", $0.error) }.joined(separator: " ") }
        if let r = m.realism { p.append("from real " + curve(r)) }
        if !m.longPlay.isEmpty { p.append("from the truth " + curve(m.longPlay)) }
        return p.joined(separator: ", ")
    }

    /// Scores checkpoints on the long-drive test: `name[:teacher][@blend]`, where blend 0 is the pretrained model and 1 the checkpoint.
    static func judge(world: String, library: String, cache: String?, pretrained: String?, entries: [String], steps: [Int], preview: Bool) throws {
        let r = try request(world: world, library: library, cache: cache, pretrained: pretrained)
        try WorldTrainer(r, control: TrainingControl()) { _ in }.judge(entries, steps: steps, preview: preview) { e, n, m in
            print(String(format: "%@, %d steps: score %.4f | %@", e, n, m.heldOut, line(m)))
        }
    }

    /// Trains a world from the command line, with the same code the app's engine runs.
    static func run(world: String, library: String, cache: String?, pretrained: String?, from: String?, only: String?) throws {
        var r = try request(world: world, library: library, cache: cache, pretrained: pretrained, from: from)
        r.only = only.flatMap { ["learning": .training, "practice": .selfPlay, "picture": .picture][$0] }
        print("\(r.trainRecordings.count) recordings to learn from, \(r.heldOutRecordings.count) held out")
        let control = TrainingControl()
        signal(SIGINT, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global()); s.setEventHandler { print("stopping…"); control.stop() }; s.resume()
        WorldTrainer(r, control: control) { e in
            switch e {
            case .progress(let p) where p.step % 50 == 0: print(String(format: "%d/%d loss %.4f  %.2f s/step  %.1f passes  %.1f GB", p.step, p.totalSteps, p.loss, p.secondsPerStep, p.passes, p.peakMemoryGB))
            case .progress: break
            case .validation(let m): print(String(format: "check %d: held-out %.4f | %@", m.step, m.heldOut, line(m)))
            case .preparation(let p): if p.done % 25 == 0 || p.done == p.total { print("prepared \(p.done)/\(p.total)") }
            default: print(e)
            }
        }.run()
    }
}
