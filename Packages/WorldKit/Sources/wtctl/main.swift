import Foundation
import MLX
import MLXRandom
import WTCore
import WTMedia
import WTModel
import WTRuntime

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
func option(_ n: String) -> String? { args.firstIndex(of: "--" + n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func flag(_ n: String) -> Bool { args.contains("--" + n) }
func fail(_ m: String) -> Never { FileHandle.standardError.write(Data((m + "\n").utf8)); exit(1) }

do {
    switch args.first {
    case "parity": try Parity.run(option("ref") ?? "", weights: option("weights") ?? "", vae: option("vae") ?? "")
    case "bench": try Bench.play(weights: option("weights") ?? "", vae: option("vae") ?? "")
    case "train": try TrainCommand.run(world: option("world") ?? "", library: option("library") ?? AppPaths.standard.libraryRoot.path, cache: option("cache"), pretrained: option("pretrained"), from: option("from"), only: option("only"))
    case "judge": try TrainCommand.judge(world: option("world") ?? "", library: option("library") ?? AppPaths.standard.libraryRoot.path, cache: option("cache"), pretrained: option("pretrained"),
                                        entries: (option("checkpoints") ?? "best").split(separator: ",").map(String.init), steps: (option("steps") ?? "3").split(separator: ",").compactMap { Int($0) }, preview: flag("preview"))
    case "graph-parity": try GraphParity.run(option("ref") ?? "", weights: option("weights") ?? "")
    case "prep": try GraphParity.prepare(library: option("library") ?? "", cache: option("cache") ?? "", vae: option("vae") ?? "", limit: Int(option("limit") ?? "10")!)
    case "smooth":
        var ps = PictureSettings(); ps.fps = 30
        let v = try RecordingView(URL(fileURLWithPath: option("recording") ?? ""), picture: ps)
        var f: [[UInt8]] = []
        try v.frames(from: v.first + Double(option("at") ?? "10")!, width: 512, height: 256) { i, p in
            var b = [UInt8](repeating: 255, count: 512 * 256 * 4)
            for k in 0 ..< 512 * 256 { b[k * 4] = p[k * 3 + 2]; b[k * 4 + 1] = p[k * 3 + 1]; b[k * 4 + 2] = p[k * 3] }
            f.append(b); return i < 60
        }
        SmoothMotionCheck.run(frames: f, width: 512, height: 256)
    case "make-world": try PlayTest.make(option("folder") ?? ".", name: option("name") ?? "Test", options: option)
    case "compare":
        try await PlayTest.compare(world: option("world") ?? "", recording: option("recording") ?? "", at: Double(option("at") ?? "10")!, steps: Int(option("steps") ?? "3")!,
                                   pretrained: option("pretrained").map { URL(fileURLWithPath: $0) } ?? AppPaths.standard.pretrainedRoot)
    case "play":
        try await PlayTest.run(world: option("world") ?? "", recording: option("recording") ?? "", at: Double(option("at") ?? "10")!, seconds: Double(option("seconds") ?? "10")!,
                               keys: (option("keys") ?? "w").split(separator: ",").map(String.init), record: option("record").flatMap(PlayRecordingKind.init), out: option("out") ?? ".",
                               steps: Int(option("steps") ?? "4")!, pretrained: option("pretrained").map { URL(fileURLWithPath: $0) } ?? AppPaths.standard.pretrainedRoot)
    default: fail("""
        wtctl make-world --folder <dir> --name <name> [--engine waypoint|scratch] [--folders a,b] [--steps n] [--selfplay 0...1]
        wtctl train --world <w.wtworld> [--library <dir>] [--cache <dir>] [--from <checkpoint>] [--only learning|practice|picture]
                                                                                the same training the app runs
        wtctl play --world <w> --recording <r.atrec> --at <s> --keys w,wa,s     plays without a window and prints the pace
        wtctl compare --world <w> --recording <r> --at <s>                      how long it stays true to the recording
        wtctl judge --world <w> [--checkpoints a,b:teacher@0.5] [--steps 3,4] [--preview]   the long-drive test on held-out recordings
        wtctl bench | parity | graph-parity | smooth | prep                     developer checks
        """)
    }
} catch { fail("error: \(error.localizedDescription)") }
