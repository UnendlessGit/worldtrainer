import Foundation
import WTCore
import WTTraining

enum TrainCommand {
    /// Trains a world from the command line, with the same code the app's engine runs.
    static func run(world: String, library: String, cache: String?, pretrained: String?) throws {
        let package = WorldPackage(url: URL(fileURLWithPath: world)), d = try package.read(), p = AppPaths.standard
        let fs = LibraryFileSystem(root: URL(fileURLWithPath: library))
        let recs = d.folders.flatMap { fs.recordings(in: $0.isEmpty ? fs.root : fs.root.appendingPathComponent($0), recursive: false) }.filter { !d.leftOut.contains($0.meta.id) }
        // the same split the app makes: a stable hash of the recording's id
        func share(_ id: UUID) -> Double { var h: UInt64 = 14695981039346656037; for b in id.uuidString.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }; return Double(h % 10000) / 10000 }
        var held = recs.filter { share($0.meta.id) < d.training.validationShare }
        if held.isEmpty, recs.count >= 3 { held = [recs.min { share($0.meta.id) < share($1.meta.id) }!] }
        let ids = Set(held.map(\.url))
        let r = WorldTrainingRequest(world: package.url, trainRecordings: recs.map(\.url).filter { !ids.contains($0) }, heldOutRecordings: held.map(\.url),
                                     cacheRoot: cache.map { URL(fileURLWithPath: $0) } ?? p.cacheRoot, pretrainedRoot: pretrained.map { URL(fileURLWithPath: $0) } ?? p.pretrainedRoot)
        print("\(r.trainRecordings.count) recordings to learn from, \(held.count) held out")
        let control = TrainingControl()
        signal(SIGINT, SIG_IGN)
        let s = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global()); s.setEventHandler { print("stopping…"); control.stop() }; s.resume()
        WorldTrainer(r, control: control) { e in
            switch e {
            case .progress(let p) where p.step % 50 == 0: print(String(format: "%d/%d loss %.4f  %.2f s/step  %.1f passes  %.1f GB", p.step, p.totalSteps, p.loss, p.secondsPerStep, p.passes, p.peakMemoryGB))
            case .progress: break
            case .validation(let m): print(String(format: "check %d: held-out %.4f, controls %.2f, long play %@", m.step, m.heldOut, m.controlUse, m.longPlay.map { String(format: "%.0fs %.3f", $0.seconds, $0.error) }.joined(separator: " ")))
            case .preparation(let p): if p.done % 25 == 0 || p.done == p.total { print("prepared \(p.done)/\(p.total)") }
            default: print(e)
            }
        }.run()
    }
}
