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
    case "make-world": try PlayTest.make(option("folder") ?? ".", name: option("name") ?? "Test")
    case "play":
        try await PlayTest.run(world: option("world") ?? "", recording: option("recording") ?? "", at: Double(option("at") ?? "10")!, seconds: Double(option("seconds") ?? "10")!,
                               keys: (option("keys") ?? "w").split(separator: ",").map(String.init), record: option("record").flatMap(PlayRecordingKind.init), out: option("out") ?? ".",
                               steps: Int(option("steps") ?? "4")!, pretrained: option("pretrained").map { URL(fileURLWithPath: $0) } ?? AppPaths.standard.pretrainedRoot)
    default: fail("usage: wtctl parity|bench …")
    }
} catch { fail("error: \(error.localizedDescription)") }
