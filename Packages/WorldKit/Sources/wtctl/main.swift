import Foundation
import MLX
import MLXRandom
import WTCore
import WTMedia
import WTModel

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
func option(_ n: String) -> String? { args.firstIndex(of: "--" + n).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
func flag(_ n: String) -> Bool { args.contains("--" + n) }
func fail(_ m: String) -> Never { FileHandle.standardError.write(Data((m + "\n").utf8)); exit(1) }

do {
    switch args.first {
    case "parity": try Parity.run(option("ref") ?? "", weights: option("weights") ?? "", vae: option("vae") ?? "")
    case "bench": try Bench.play(weights: option("weights") ?? "", vae: option("vae") ?? "")
    default: fail("usage: wtctl parity|bench …")
    }
} catch { fail("error: \(error.localizedDescription)") }
