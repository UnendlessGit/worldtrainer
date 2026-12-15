import SwiftUI
import WTCore

/// The Play tab while the world has a window of its own: what is pressed there, and its controls.
struct WindowPanel: View {
    let app: AppModel
    private var p: PlayController { app.player }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "macwindow").font(.system(size: 18)).foregroundStyle(Theme.text2).frame(width: 40, height: 40).background(Theme.raised, in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Text("Playing in its own window").font(Theme.font(16, .semibold))
                        if let since = p.recordingSince { RecordingChip(since: since) }
                    }
                    Text("AgentTrainer can play here: choose this window in its Run tab. Keys and the mouse work while the window is in front. Esc frees your mouse, and closing the window stops the world.")
                        .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                HStack(spacing: 8) {
                    if AgentTrainerApp.isInstalled { Button("Open AgentTrainer") { AgentTrainerApp.open() }.buttonStyle(.atSmall) }
                    Button("Show window") { p.showWindow() }.buttonStyle(.atSmallPrimary)
                }
                .fixedSize()
            }
            Rectangle().fill(Color.white.opacity(0.06)).frame(height: 1)
            if case .loading(let m) = p.phase {
                HStack(spacing: 10) { ProgressView().controlSize(.small); Text(m + "…").font(Theme.font(13)).foregroundStyle(Theme.text2) }.frame(minHeight: 70)
            } else {
                HeldKeys(app: app)
                HStack {
                    PlayBar(app: app, onPage: true)
                    Spacer(minLength: 12)
                    if let n = p.notice { Label(n.text, systemImage: n.symbol).font(Theme.font(12.5)).foregroundStyle(Theme.text2).lineLimit(1).transition(.opacity) }
                }
            }
        }
        .padding(18)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(p.isPaused ? Theme.warning.opacity(0.35) : Theme.live.opacity(0.35)))
        .animation(Theme.snappy, value: p.notice)
    }
}

/// The world's keys and mouse, lighting up as they are pressed in its window, by you or by an agent.
private struct HeldKeys: View {
    let app: AppModel
    @State private var held = Set<Int>()
    var body: some View {
        let c = WorldControls(app.player.playing?.definition.facts)
        HStack(alignment: .bottom, spacing: 18) {
            if !c.keys.isEmpty {
                KeyboardHUD(seen: c.keys, pressed: WorldControls.keys(of: held), unit: c.unit(fitting: 400, upTo: 30), fill: Theme.text, ink: .black, anchor: .bottomLeading, emptyText: "")
            }
            if c.mouse || !c.buttons.isEmpty { MouseHUD(velocity: .zero, buttons: WorldControls.buttons(of: held), scroll: .zero, fill: Theme.text, scale: 0.9) }
            if c.keys.isEmpty, !c.mouse { Text("This world uses no keys.").font(Theme.font(13)).foregroundStyle(Theme.muted) }
        }
        .task {
            while !Task.isCancelled {
                let h = app.player.heldButtons
                if h != held { held = h }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
    }
}
