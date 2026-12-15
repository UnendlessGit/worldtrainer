import SwiftUI
import WTCore

extension ScratchArchitecture {
    var parameters: Double { Double(12 * layers + 16) * Double(dim * dim) }
    /// Widths have to be a multiple of this.
    static let widthStep = 128
    static let presets: [(name: String, detail: String, arch: ScratchArchitecture)] = [
        ("Small", "Quick to train and play", .init(dim: 384, layers: 10, heads: 6, context: 32)),
        ("Medium", "A good start", .init(dim: 640, layers: 12, heads: 10, context: 32)),
        ("Large", "For many hours of footage", .init(dim: 768, layers: 14, heads: 12, context: 32)),
        ("Huge", "Slow, and needs a lot of data", .init(dim: 1024, layers: 16, heads: 16, context: 32)),
    ]
}

/// Worlds › Model: how deep a pretrained world is fine-tuned, or how big one from scratch is.
struct ModelSection: View {
    @Binding var def: WorldDefinition
    let locked: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if locked { LockBanner() } else if def.startFrom != nil {
                NoteBanner(text: "This world starts from another one, so it keeps that world's size. Choose a different starting point in General to change it.", symbol: "lock.fill", color: Theme.text2)
            }
            if def.engine == .waypoint { waypoint } else { scratch }
        }
        // A width from before they came in steps of 128.
        .onAppear {
            let s = ScratchArchitecture.widthStep
            if !fixed, def.scratch.dim % s != 0 { def.scratch.dim = max(256, (def.scratch.dim + s / 2) / s * s); def.scratch.heads = def.scratch.dim / 64 }
        }
    }

    private var fixed: Bool { locked || def.startFrom != nil }

    // MARK: Pretrained

    private var waypoint: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("Fine-tune depth")
                HStack(spacing: 10) {
                    rank(32, "Light", "Under 30 minutes of footage")
                    rank(64, "Standard", "Fits most worlds")
                    rank(128, "Deep", "Several hours of footage")
                    rank(256, "Deepest", "Ten hours and more")
                }
                Text("How much of the pretrained model your recordings can change. Deeper learns more detail when there is a lot of footage, but with little it starts to memorise your recordings instead of the game. It also takes more memory.")
                    .font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            Rows(title: "About this model") {
                Row(title: "Waypoint 1.5", detail: "Open weights by Overworld, pretrained on 100,000 hours of keyboard and mouse gameplay.") { value("Apache 2.0") }
                Row(title: "Draws at once", detail: "So a key press shows up after about 0.2 to 0.5 seconds.") { value("4 frames") }
                Row(title: "Remembers clearly", detail: "Plus a looser memory of what came before.") { value(String(format: "%.0f s", 64 / def.picture.fps)) }
                Row(title: "Remembers loosely") { value(String(format: "%.0f s", 512 / def.picture.fps)) }
            }
        }
    }

    private func rank(_ r: Int, _ name: String, _ detail: String) -> some View {
        PresetCard(big: "\(r)", title: name, detail: detail, on: def.training.rank == r, locked: fixed) { def.training.rank = r }
    }

    // MARK: From scratch

    private var scratch: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("Size")
                HStack(spacing: 10) {
                    ForEach(ScratchArchitecture.presets, id: \.name) { p in
                        PresetCard(big: "\(Int((p.arch.parameters / 1e6).rounded()))M", title: p.name, detail: p.detail,
                                   on: def.scratch.dim == p.arch.dim && def.scratch.layers == p.arch.layers, locked: fixed) {
                            let c = def.scratch.context
                            def.scratch = p.arch
                            def.scratch.context = c
                        }
                    }
                }
            }
            Rows(title: "Shape", footer: "About \(Int((def.scratch.parameters / 1e6).rounded())) million parameters. Bigger worlds keep more detail but train slower, draw fewer pictures a second and need more footage to be worth it.") {
                Row(title: "Width") {
                    NumberStepper(value: Binding(get: { def.scratch.dim }, set: { def.scratch.dim = $0; def.scratch.heads = max(1, $0 / 64) }), range: 256 ... 1280, step: ScratchArchitecture.widthStep)
                }
                Row(title: "Layers") { NumberStepper(value: $def.scratch.layers, range: 4 ... 24) }
            }
            .disabled(fixed)
            .opacity(fixed ? 0.55 : 1)
            Rows(title: "Memory", footer: "What is further back is forgotten: turn around after that and the place may look different. Longer memory costs speed and graphics memory.") {
                VStack(alignment: .leading, spacing: 4) {
                    LabeledSlider(title: "Frames it remembers", value: Binding(get: { Double(def.scratch.context) }, set: { def.scratch.context = Int($0) }), range: 16 ... 128, step: 8,
                                  format: { String(format: "%.1f s", $0 / def.picture.fps) })
                    Text("\(def.scratch.context) frames at \(Int(def.picture.fps)) a second").font(Theme.font(12)).foregroundStyle(Theme.muted)
                }
            }
            .disabled(fixed)
            .opacity(fixed ? 0.55 : 1)
        }
    }

    private func value(_ s: String) -> some View { Text(s).font(Theme.font(13)).monospacedDigit().foregroundStyle(Theme.text2) }
}
