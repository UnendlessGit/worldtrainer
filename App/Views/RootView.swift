import SwiftUI
import WTCore

struct RootView: View {
    @Bindable var app: AppModel

    /// The world fills the whole window while it is being played.
    private var immersed: Bool { app.tab == .play && app.player.isActive && !app.player.inWindow }
    /// The tabs come back while play is paused, so you can look at something else and return.
    private var hidesBar: Bool { immersed && !app.player.isPaused }

    var body: some View {
        // SwiftUI may resize a window in the middle of a layout when its content's smallest size
        // changes (the toolbar appearing is enough), and AppKit can throw on that. So SwiftUI is told
        // any size will do, and the window's real smallest size is set in AppKit (`WindowStyler`).
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { content }
            .preferredColorScheme(.dark)
            .sheet(item: $app.newWorld) { NewWorldSheet(app: app, request: $0) }
            .alert("Something went wrong", isPresented: Binding(get: { app.worlds.lastError != nil }, set: { if !$0 { app.worlds.lastError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(app.worlds.lastError ?? "") }
            .navigationTitle("")
            .toolbar(removing: .title)
            .toolbar {
                ToolbarItem(placement: .navigation) { TabStrip(app: app).opacity(hidesBar ? 0 : 1).allowsHitTesting(!hidesBar).animation(.easeOut(duration: 0.25), value: hidesBar) }
                    .sharedBackgroundVisibility(.hidden)
                ToolbarSpacer(.flexible)
                ToolbarItem(placement: .primaryAction) { StatusCluster(app: app).opacity(hidesBar ? 0 : 1).allowsHitTesting(!hidesBar).animation(.easeOut(duration: 0.25), value: hidesBar) }
                    .sharedBackgroundVisibility(.hidden)
            }
            // The bar stays see-through over the app's own black (in full screen the toolbar moves
            // into a separate overlay that would otherwise draw the system grey). While playing it only
            // turns invisible: taking it away would change the window's smallest size too.
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
            .windowToolbarFullScreenVisibility(immersed ? .onHover : .automatic)
            .background(WindowStyler())
            .background(TrafficLights(hidden: hidesBar && !app.player.overlayShown))
    }

    private var content: some View {
        ZStack(alignment: .top) {
            Theme.ground.ignoresSafeArea()
            Group {
                switch app.tab {
                case .library: LibraryView(app: app)
                case .worlds: WorldsView(app: app)
                case .training: TrainingView(app: app)
                case .play: PlayView(app: app)
                case .settings: SettingsView(app: app)
                }
            }
            .id(app.tab)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !immersed { Rectangle().fill(Theme.hairline).frame(height: 1) }
        }
        .foregroundStyle(Theme.text)
        .tint(Theme.text)
    }
}

/// The tabs, built into the window's title bar: plain labels with a white underline that
/// glides to the selected tab.
struct TabStrip: View {
    @Bindable var app: AppModel
    @Namespace private var ns
    @State private var hover: AppTab?

    var body: some View {
        HStack(spacing: 0) {
            Text("WorldTrainer").font(Theme.font(14, .semibold)).foregroundStyle(Theme.text).padding(.leading, 6).padding(.trailing, 26)
            ForEach(AppTab.allCases) { t in
                let on = app.tab == t
                Button { app.tab = t } label: {
                    Text(t.title)
                        .font(Theme.font(13.5, on ? .semibold : .medium))
                        .foregroundStyle(on ? Theme.text : hover == t ? Theme.text2 : Theme.muted)
                        .padding(.horizontal, 12)
                        .frame(height: 34)
                        .overlay(alignment: .bottom) {
                            if on {
                                Capsule().fill(Theme.text).frame(height: 2).padding(.horizontal, 12)
                                    .matchedGeometryEffect(id: "underline", in: ns)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hover = $0 ? t : (hover == t ? nil : hover) }
                .animation(.easeOut(duration: 0.15), value: hover)
            }
        }
        .animation(Theme.spring, value: app.tab)
    }
}

/// Live activity on the right of the title bar, plus the way to AgentTrainer.
struct StatusCluster: View {
    let app: AppModel
    var body: some View {
        // Both lines at once have to fit the smallest window, or the toolbar hides them behind a » menu.
        let room: CGFloat = app.training.footerLine != nil && app.player.footerLine != nil ? 150 : 260
        HStack(spacing: 16) {
            if let line = app.training.footerLine {
                Button {
                    if let w = app.training.jobWorldID { app.selectedWorldID = w }
                    app.tab = .training
                } label: { status(color: app.training.phase == .paused ? Theme.warning : Theme.live, line, room) }.buttonStyle(.plain)
            }
            if let line = app.player.footerLine {
                Button { app.tab = .play } label: { status(color: app.player.isPaused ? Theme.warning : Theme.live, line, room) }.buttonStyle(.plain)
            }
            if app.training.footerLine == nil, app.player.footerLine == nil {
                Text(verbatim: "\(SystemInfo.chipName) · \(ProcessInfo.processInfo.physicalMemory / 1_073_741_824) GB").font(Theme.font(12.5)).foregroundStyle(Theme.muted)
            }
            if AgentTrainerApp.isInstalled {
                Rectangle().fill(Theme.hairlineStrong).frame(width: 1, height: 16)
                AgentTrainerButton()
            }
        }
        .padding(.trailing, 4)
        .animation(Theme.spring, value: app.training.isActive)
        .animation(Theme.spring, value: app.player.isActive)
    }

    func status(color: Color, _ text: String, _ room: CGFloat) -> some View {
        HStack(spacing: 8) {
            LiveDot(color: color, size: 6)
            Text(text).font(Theme.font(12.5)).monospacedDigit().foregroundStyle(Theme.text2).lineLimit(1).truncationMode(.tail).frame(maxWidth: room)
                .fixedSize(horizontal: true, vertical: false)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.9)))
    }
}

private struct AgentTrainerButton: View {
    @State private var hover = false
    var body: some View {
        Button { AgentTrainerApp.open() } label: {
            Image(systemName: "brain").font(.system(size: 14, weight: .medium))
                .foregroundStyle(hover ? Theme.text : Theme.muted)
                .frame(width: 30, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help("Open AgentTrainer")
        .accessibilityLabel("Open AgentTrainer")
    }
}

enum SystemInfo {
    static let chipName: String = {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf)
    }()
}

/// Fades the close, minimise and zoom buttons together with the rest of the overlay while playing.
struct TrafficLights: NSViewRepresentable {
    let hidden: Bool
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ v: NSView, context: Context) {
        let hidden = hidden
        DispatchQueue.main.async {
            for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { v.window?.standardWindowButton(b)?.animator().alphaValue = hidden ? 0 : 1 }
        }
    }
}

/// Paints the window itself black, so nothing grey shows behind the title bar. In full screen
/// AppKit moves the toolbar into its own window with a frosted backing; that backing is removed
/// so the bar stays true black.
struct WindowStyler: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ v: NSView, context: Context) {}

    final class Probe: NSView {
        static let smallest = NSSize(width: 1100, height: 772)
        private var observers: [NSObjectProtocol] = []
        private var minimum: NSKeyValueObservation?
        override var acceptsFirstResponder: Bool { true }

        /// Keeps the window at least `smallest`, also after SwiftUI sets its own limit.
        private func limit(_ w: NSWindow) {
            minimum = w.observe(\.contentMinSize, options: [.initial, .new]) { w, _ in
                MainActor.assumeIsolated { if w.minSize.width < Self.smallest.width || w.minSize.height < Self.smallest.height { w.minSize = Self.smallest } }
            }
            // a window remembered smaller than that, after this layout is over
            DispatchQueue.main.async {
                guard !w.styleMask.contains(.fullScreen), w.frame.width < Self.smallest.width || w.frame.height < Self.smallest.height else { return }
                var f = w.frame
                f.origin.y -= max(0, Self.smallest.height - f.height)
                f.size = NSSize(width: max(f.width, Self.smallest.width), height: max(f.height, Self.smallest.height))
                w.setFrame(f, display: true)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            w.backgroundColor = .black
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            w.appearance = NSAppearance(named: .darkAqua)
            limit(w)
            // Without this the first text field (the Library's search) takes the keyboard at launch, and
            // macOS hangs its one-time-code popover on it.
            w.initialFirstResponder = self
            DispatchQueue.main.async { [weak self] in if let self, w.firstResponder is NSTextView { w.makeFirstResponder(self) } }
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = [NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: w, queue: .main) { _ in
                    MainActor.assumeIsolated {
                        Self.blackenToolbars()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { Self.blackenToolbars() }
                    }
                }
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }

        @MainActor static func blackenToolbars() {
            for w in NSApp.windows {
                let name = String(describing: type(of: w))
                guard name.contains("FullScreen") || name.contains("Toolbar") || w.styleMask.contains(.fullScreen) else { continue }
                w.backgroundColor = .black
                w.appearance = NSAppearance(named: .darkAqua)
                if let root = w.contentView?.superview ?? w.contentView { hideBackdrops(in: root) }
            }
        }

        @MainActor static func hideBackdrops(in view: NSView) {
            for v in view.subviews {
                let name = String(describing: type(of: v))
                if v is NSVisualEffectView || name.contains("TitlebarBackground") || name.contains("BackdropView") {
                    v.isHidden = true
                } else {
                    hideBackdrops(in: v)
                }
            }
        }
    }
}
