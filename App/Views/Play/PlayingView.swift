import SwiftUI
import WTCore
import WTRuntime

/// The world, filling the window on black, with an overlay that gets out of the way.
struct PlayingView: View {
    let app: AppModel
    @State private var shown = true
    @State private var lastMove = Date()
    @State private var held = Set<Int>()
    @State private var overBar = false
    private var p: PlayController { app.player }

    /// Seconds without moving the mouse until the overlay fades.
    private static let linger = 3.0

    var body: some View {
        let visible = (shown && !p.isCaptured) || p.isPaused
        ZStack {
            Color.black
            GameView(player: p, aspect: p.aspect) { lastMove = Date(); if !shown { shown = true } }
                .accessibilityLabel("The world")
            if case .loading(let m) = p.phase { loading(m) }
            if p.isPaused {
                Color.black.opacity(0.55).allowsHitTesting(false)
                // The tabs come back over the picture.
                VStack { LinearGradient(colors: [.black, .black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom).frame(height: 90); Spacer() }.allowsHitTesting(false)
                paused
            }
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    status.opacity(visible && !isLoading ? 1 : 0)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 10) {
                        // Stays up the whole time, so it is always clear that play is being recorded.
                        if let since = p.recordingSince { RecordingChip(since: since) }
                        if p.isPlaying, !p.isCaptured { TrainingNote(app: app, overlay: true).opacity(visible ? 1 : 0) }
                    }
                }
                Spacer()
                HStack(alignment: .bottom) {
                    if app.settings.stored.showsKeys, !isLoading {
                        // Above the bar while it shows, in the corner once it is gone.
                        keys.opacity(p.isPaused ? 0.35 : 1).padding(.bottom, visible ? 62 : 0)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 24).padding(.top, p.isPaused ? 66 : 46).padding(.bottom, 24)
            VStack(spacing: 14) {
                Spacer()
                if let n = p.notice { PlayNotice(notice: n) }
                if !isLoading {
                    VStack(spacing: 10) {
                        if p.isPlaying, p.usesMouse {
                            Text("Click the picture to play with the mouse · Esc lets it go").font(Theme.font(12)).foregroundStyle(Theme.text2)
                                .padding(.horizontal, 12).padding(.vertical, 5).background(Color.black.opacity(0.62), in: Capsule())
                                .allowsHitTesting(false)
                        }
                        PlayBar(app: app).onHover { overBar = $0 }
                    }
                    .opacity(visible ? 1 : 0).allowsHitTesting(visible)
                }
            }
            .padding(.bottom, 24)
        }
        .ignoresSafeArea()
        .animation(.easeOut(duration: 0.3), value: visible)
        .animation(Theme.snappy, value: p.notice)
        .animation(Theme.spring, value: p.isRecording)
        .task {
            // The on-screen keys follow what is held; the overlay fades once the mouse rests.
            while !Task.isCancelled {
                let h = p.heldButtons
                if h != held { held = h }
                if shown, !overBar, Date().timeIntervalSince(lastMove) > Self.linger, p.isPlaying, !LaunchMode.isSnapshot {
                    shown = false
                    if !p.isCaptured { NSCursor.setHiddenUntilMouseMoves(true) }
                }
                try? await Task.sleep(for: .milliseconds(33))
            }
        }
        .onChange(of: visible, initial: true) { _, v in p.overlayShown = v }
        .onChange(of: p.phase) { _, n in if n == .playing { lastMove = Date(); shown = true } }
        .onChange(of: p.isCaptured) { _, c in if !c { lastMove = Date(); shown = true } }
    }

    private var isLoading: Bool { if case .loading = p.phase { true } else { false } }

    // MARK: States

    private func loading(_ m: String) -> some View {
        ZStack {
            Color.black.opacity(0.6)
            OpeningNote(name: p.playing?.name ?? "", message: m) { Task { await p.stop() } }
        }
    }

    private var paused: some View {
        VStack(spacing: 16) {
            Text("Paused").displayStyle(40)
            Text("Click the picture or press Space to go on").font(Theme.font(13)).foregroundStyle(Theme.text2)
        }
        .allowsHitTesting(false)
    }

    // MARK: Overlay

    private var status: some View {
        let s = p.stats
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                LiveDot(color: p.isPaused ? Theme.warning : Theme.live)
                Text(p.playing?.name ?? "").font(Theme.font(14, .semibold)).lineLimit(1).truncationMode(.tail).frame(maxWidth: 420, alignment: .leading).fixedSize(horizontal: true, vertical: false)
                Text(s.playedSeconds.durationText).font(Theme.font(13)).monospacedDigit().foregroundStyle(Theme.text2)
            }
            Text(String(format: "%.1f pictures/s · %.0f ms to draw · %.0f ms key delay", s.fps, s.chunkMilliseconds, s.delayMilliseconds) + (s.speed > 0 && s.speed < 0.95 ? " · plays at \(Int(s.speed * 100))% speed" : ""))
                .font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.text2)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color.black.opacity(0.62), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline))
        .allowsHitTesting(false)
    }

    private var keys: some View {
        let c = WorldControls(p.playing?.definition.facts)
        return HStack(alignment: .bottom, spacing: 16) {
            if !c.keys.isEmpty {
                KeyboardHUD(seen: c.keys, pressed: WorldControls.keys(of: held), unit: c.unit(fitting: 290, upTo: 26), fill: Theme.text, ink: .black, anchor: .bottomLeading, emptyText: "")
            }
            if c.mouse || !c.buttons.isEmpty {
                MouseHUD(velocity: .zero, buttons: WorldControls.buttons(of: held), scroll: .zero, fill: Theme.text, scale: 0.9)
            }
        }
        .shadow(color: .black.opacity(0.5), radius: 6)
        .allowsHitTesting(false)
    }
}

/// The row of controls for a running world.
struct PlayBar: View {
    let app: AppModel
    /// On a page instead of over the picture.
    var onPage = false
    private var p: PlayController { app.player }

    var body: some View {
        let st = app.settings.stored
        func key(_ c: PlayCommand) -> String { " (\(st[keyPath: c.path].display))" }
        return HStack(spacing: 4) {
            BarButton(symbol: p.isPaused ? "play.fill" : "pause.fill", label: p.isPaused ? "Resume" : "Pause", help: (p.isPaused ? "Resume" : "Pause") + key(.pause), prominent: true) { p.togglePause() }
            BarButton(symbol: "arrow.counterclockwise", label: "Restart", help: "Back to where you began" + key(.restart)) { p.restart() }
            BarButton(symbol: "gobackward.5", label: "Go back 5 seconds", help: "Go back 5 seconds" + key(.rewind)) { p.rewind() }
            BarButton(symbol: "bookmark", label: "Save this moment", help: "Save this moment, to play from it again" + key(.saveMoment)) { p.saveMoment() }
            split
            BarButton(symbol: p.isRecording ? "stop.circle.fill" : "record.circle", label: p.isRecording ? "Stop recording" : "Record", help: (p.isRecording ? "Stop and save the recording" : p.comparing ? "Record the world's side" : "Record your play") + key(.record), color: Theme.dangerText) { p.toggleRecording() }
                .disabled(p.savingRecording)
            split
            Segmented(options: PlayQuality.allCases.map { ($0, $0.title) }, selection: Binding(get: { p.options.quality }, set: { p.options.quality = $0 }), compact: true)
                .help("How much time the world takes for each picture" + key(.quality))
            split
            if !onPage {
                if !p.comparing { BarButton(symbol: "keyboard", label: st.showsKeys ? "Hide the keys" : "Show the keys", help: (st.showsKeys ? "Hide" : "Show") + " the on-screen keys" + key(.keys), color: st.showsKeys ? Theme.text : Theme.muted) { app.settings.stored.showsKeys.toggle() } }
                BarButton(symbol: "arrow.up.left.and.arrow.down.right", label: "Full screen", help: "Full screen (⌃⌘F)") { NSApp.mainWindow?.toggleFullScreen(nil) }
            }
            BarButton(symbol: "xmark", label: "Stop", help: "Stop" + key(.startStop)) { Task { await p.stop() } }
        }
        .padding(6)
        .background(Color(hex: 0x0E0E10, opacity: 0.92), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Theme.hairlineStrong))
        .fixedSize()
    }

    private var split: some View { Rectangle().fill(Theme.hairlineStrong).frame(width: 1, height: 20).padding(.horizontal, 6) }
}

/// The little message over the picture ("Moment saved").
struct PlayNotice: View {
    let notice: PlayController.Notice
    var body: some View {
        Label(notice.text, systemImage: notice.symbol).font(Theme.font(13, .medium)).foregroundStyle(Theme.text).lineLimit(2)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color.black.opacity(0.72), in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairlineStrong))
            .id(notice.id)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
            .allowsHitTesting(false)
    }
}

/// Red and always in view while play is being recorded.
struct RecordingChip: View {
    let since: Date
    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { ctx in
            HStack(spacing: 7) {
                LiveDot(color: Theme.danger, size: 7)
                Text("REC \(ctx.date.timeIntervalSince(since).durationText)").font(Theme.font(12, .bold)).monospacedDigit()
            }
            .foregroundStyle(Theme.dangerText)
            .padding(.horizontal, 11).padding(.vertical, 6)
            .background(Color.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.danger.opacity(0.4)))
        }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
        .allowsHitTesting(false)
    }
}

/// What a world is doing while it opens.
struct OpeningNote: View {
    let name: String
    let message: String
    let cancel: () -> Void
    var body: some View {
        VStack(spacing: 14) {
            ProgressView().controlSize(.small).tint(Theme.text)
            Text(name).displayStyle(26).lineLimit(1)
            Text(message.hasSuffix("…") ? message : message + "…").font(Theme.font(13)).foregroundStyle(Theme.text2)
            Button("Cancel", action: cancel).buttonStyle(.atSmall).keyboardShortcut(.cancelAction).padding(.top, 6)
        }
        .padding(24)
    }
}

private struct BarButton: View {
    let symbol: String
    let label: String
    let help: String
    var prominent = false
    var color: Color = Theme.text
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 14, weight: .semibold))
                .foregroundStyle(prominent ? .black : color)
                .frame(width: 38, height: 34)
                .background(prominent ? (hover ? Color.white : Theme.text) : (hover ? Theme.raisedHover : .clear), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .contentShape(Rectangle())
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.4)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityLabel(label)
    }
}
