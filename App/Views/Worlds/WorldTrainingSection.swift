import SwiftUI
import WTCore

/// Worlds › Training: every training setting, with what it does.
struct WorldTrainingSection: View {
    let app: AppModel
    @Binding var def: WorldDefinition

    var body: some View {
        let set = app.training.data(for: def)
        let plan = app.training.plan(def), time = app.training.duration(def)
        let auto = WorldTraining.automaticSteps(seconds: set.seconds, clipSeconds: def.clipSeconds, engine: def.engine)
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 18) {
                Rows(title: "Length") {
                    Toggle(isOn: Binding(get: { def.training.steps == 0 }, set: { on in withAnimation(Theme.spring) { def.training.steps = on ? 0 : auto } })) {
                        Row(title: "Automatic", detail: set.train.isEmpty ? "Chosen from how much footage there is. Choose folders in Data first." : "\(auto.formatted()) steps for \(set.seconds.roughDuration) of footage. More footage gets a longer run, but not an endless one.")
                    }
                    .toggleStyle(.oled)
                    if def.training.steps != 0 {
                        Row(title: "Steps") { NumberStepper(value: $def.training.steps, range: 100 ... 200_000, step: def.training.steps >= 5000 ? 1000 : 100, format: { $0.formatted() }) }
                    }
                    if let time {
                        Row(title: "Time it takes", detail: stages(plan)) {
                            Text(time).font(Theme.font(14, .semibold)).foregroundStyle(Theme.text).contentTransition(.numericText()).multilineTextAlignment(.trailing)
                        }
                    }
                    Row(title: "Learning rate", detail: "How big each correction is. Too high falls apart, too low barely learns; 1e-4 is a safe start.") {
                        TextField("", value: $def.training.learningRate, format: .number.notation(.scientific)).textFieldStyle(.plain)
                            .font(Theme.font(14)).multilineTextAlignment(.trailing).frame(width: 90)
                            .onChange(of: def.training.learningRate) { _, v in if !(v > 0 && v <= 0.1) { def.training.learningRate = 1e-4 } }
                    }
                }
                Rows(title: "Checks and checkpoints", footer: "The world is checked on recordings it never learned from. The one that does best is always kept, and Play uses it.") {
                    slider("Recordings held out", $def.training.validationShare, 0.01 ... 0.3, 0.01, percent,
                           set.heldOut.isEmpty ? "Needs at least three recordings." : "\(set.heldOut.count) of \((set.train.count + set.heldOut.count).formatted()) now. Which ones depends on the recording, not on how many there are.")
                    Row(title: "Check every", detail: def.training.selfPlayShare > 0 ? "Every \(max(25, def.training.validateEvery * 2 / 5)) while practising long play, whose steps take longer." : nil) { NumberStepper(value: $def.training.validateEvery, range: 50 ... 5000, step: 50, format: { "\($0) steps" }) }
                    Row(title: "Preview video every", detail: def.training.selfPlayShare > 0 ? "Every \(max(25, def.training.previewEvery / 5)) while practising long play." : nil) { NumberStepper(value: $def.training.previewEvery, range: 50 ... 10000, step: 50, format: { "\($0) steps" }) }
                    Row(title: "Checkpoints to keep", detail: "Besides the best one.") { NumberStepper(value: $def.training.keepCheckpoints, range: 1 ... 20) }
                }
            }
            Rows(title: "What it practises", footer: "These can be changed between runs. The defaults work well for most games.") {
                slider("Long memory", $def.training.longMemoryShare, 0 ... 0.8, 0.05, percent,
                       "Share of clips that reach far back in time, which teaches the world to remember places you drove or walked past.")
                slider("Practising long play", $def.training.selfPlayShare, 0 ... 0.8, 0.05, { $0 == 0 ? "off" : percent($0) },
                       "Share of the training time spent going on from its own pictures, after learning the game. This is what keeps long play sharp and stable." + (def.engine == .waypoint && def.training.selfPlayShare == 0 ? " A pretrained world needs it: without it, Play never shows what it learned." : ""))
                slider("Hidden keys", $def.training.controlDropout, 0 ... 0.3, 0.01, { $0 == 0 ? "off" : percent($0) },
                       "Share of clips where the keys are hidden, so it also learns how the game moves by itself.")
                Toggle(isOn: $def.training.sharpensPicture) {
                    Row(title: "Sharpen the picture at the end", detail: "Teaches the part that draws the final picture your game's look, for clearer edges, roads and text.")
                }
                .toggleStyle(.oled)
            }
            HStack {
                Spacer()
                Button("Back to the defaults") {
                    withAnimation(Theme.spring) { let r = def.training.rank; def.training = WorldTraining(); def.training.rank = r }
                }
                .buttonStyle(.atQuiet)
                .disabled({ var d = WorldTraining(); d.rank = def.training.rank; return d == def.training }())
            }
        }
    }

    private func stages(_ p: RunPlan) -> String {
        var s = ["\(p.learning.formatted()) steps learning the game"]
        if p.practising > 0 { s.append("\(p.practising.formatted()) practising long play") }
        if p.sharpening > 0 { s.append("\(p.sharpening.formatted()) sharpening the picture") }
        return s.joined(separator: ", ") + "."
    }

    private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }

    private func slider(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double, _ format: @escaping (Double) -> String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledSlider(title: title, value: value, range: range, step: step, format: format)
            Text(detail).font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}
