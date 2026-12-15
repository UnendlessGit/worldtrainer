import SwiftUI
import WTCore

/// Worlds › Checkpoints: every saved version of the world, and which one Play uses.
struct CheckpointsSection: View {
    let app: AppModel
    let entry: WorldEntry
    @State private var sizes: [String: Int64] = [:]
    @State private var confirm: CheckpointInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if entry.checkpoints.isEmpty {
                Panel {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No checkpoints yet").font(Theme.font(14, .semibold))
                        Text("While the world trains, it is saved here again and again. You can play any of these versions, or go on training from one.").font(Theme.font(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                        Button { app.tab = .training } label: { Label("Go to Training", systemImage: "chart.line.uptrend.xyaxis") }.buttonStyle(.atSmall).padding(.top, 2)
                    }
                }
            } else {
                let playing = entry.playCheckpoint?.name
                if entry.stillLearning(entry.playCheckpoint) {
                    NoteBanner(text: CheckpointInfo.stillLearningNote + " Go on training: practising comes right after learning the game.", symbol: "hourglass")
                }
                Rows(footer: "Play uses the best one unless you choose another. The long-play score says how far it drifts from the real game in up to ten seconds on its own: 0 is identical, 1 is two random moments. Deleted checkpoints go to the Trash.") {
                    ForEach(entry.checkpoints) { c in row(c, used: c.name == playing) }
                }
                HStack(spacing: 8) {
                    Button { NSWorkspace.shared.activateFileViewerSelecting([entry.package.checkpointsURL]) } label: { Label("Show in Finder", systemImage: "folder") }.buttonStyle(.atSmall)
                    if entry.definition.playsCheckpoint != nil {
                        Button("Let Play use the best one") { app.worlds.update(entry.id) { $0.playsCheckpoint = nil } }.buttonStyle(.atSmall)
                    }
                }
            }
        }
        .task(id: entry.checkpoints) {
            for c in entry.checkpoints where sizes[c.name] == nil { sizes[c.name] = await DiskUsage.bytes(entry.package.checkpoint(c.name)) }
        }
        .confirmationDialog("Delete “\(confirm?.label ?? "")”?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), titleVisibility: .visible, presenting: confirm) { c in
            Button("Move to Trash", role: .destructive) { withAnimation(Theme.spring) { app.worlds.trash(checkpoint: c, of: entry) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(entry.checkpoints.count == 1 ? "It is the only one: without it the world has to be trained again. You can restore it from the Trash." : "You can restore it from the Trash.")
        }
    }

    private func row(_ c: CheckpointInfo, used: Bool) -> some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    Text(c.label).font(Theme.font(14, .semibold)).foregroundStyle(c.isBest ? Theme.live : Theme.text)
                    if used { Pill(text: "Used by Play") }
                    if entry.stillLearning(c) { Pill(text: "Still learning", color: Theme.warning).help(CheckpointInfo.stillLearningNote) }
                }
                Text(detail(c)).font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if !used { Button("Use in Play") { withAnimation(Theme.spring) { app.worlds.update(entry.id) { $0.playsCheckpoint = c.name } } }.buttonStyle(.atSmall) }
                Button { app.tab = .training; app.training.start(entry, resumeFrom: c.name) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.atSmall).disabled(app.training.blocked(entry) != nil).help("Go on training from here").accessibilityLabel("Go on training from here")
                Button { confirm = c } label: { Image(systemName: "trash") }
                    .buttonStyle(.atSmallDestructive).disabled(app.isBusy(entry)).help(app.isBusy(entry) ? "Stop training or playing this world first." : "Delete").accessibilityLabel("Delete")
            }
        }
    }

    private func detail(_ c: CheckpointInfo) -> String {
        var p: [String] = []
        if let h = c.heldOut, h.isFinite { p.append(String(format: "long-play score %.3f", h)) }
        p.append(c.date.formatted(date: .abbreviated, time: .shortened))
        if let b = sizes[c.name] { p.append(b.bytesText) }
        return p.joined(separator: " · ")
    }
}

/// The downloads a way of making worlds needs, with their buttons. Nothing once they are all here.
struct DownloadsInline: View {
    let app: AppModel
    let engine: WorldEngine
    /// In its own panel already, so it needs no background.
    var bare = false
    var body: some View {
        let missing = app.downloads.missing(for: engine)
        if missing.isEmpty {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.live).font(.system(size: 12))
                Text("Everything it needs is downloaded").font(Theme.font(12.5)).foregroundStyle(Theme.muted)
            }
        } else {
            VStack(alignment: .leading, spacing: 12) {
                if bare { Text("Needed once before you go on").font(Theme.font(14, .semibold)) }
                ForEach(missing) { DownloadRow(app: app, item: $0) }
            }
            .padding(bare ? 0 : 14)
            .background(Theme.raised.opacity(bare ? 0 : 0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

/// One download with its size, licence and progress.
struct DownloadRow: View {
    let app: AppModel
    let item: DownloadCenter.Item
    var canDelete = false
    @State private var confirm = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title).font(Theme.font(14)).foregroundStyle(Theme.text)
                    Text(line).font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                switch item.state {
                case .done:
                    Text("Downloaded").font(Theme.font(13)).foregroundStyle(Theme.live)
                    if canDelete { Button("Delete") { confirm = true }.buttonStyle(.atSmallDestructive).disabled(app.training.isActive || app.player.isActive) }
                case .downloading:
                    Button("Pause") { app.downloads.pause(item.id) }.buttonStyle(.atSmall)
                case .paused:
                    Button("Resume") { app.downloads.start(item.id) }.buttonStyle(.atSmallPrimary)
                case .failed:
                    Button(item.received > 0 ? "Resume" : "Try again") { app.downloads.start(item.id) }.buttonStyle(.atSmallPrimary)
                case .notStarted:
                    Button("Download") { app.downloads.start(item.id) }.buttonStyle(.atSmallPrimary)
                }
            }
            if item.state != .done, item.received > 0 {
                GeometryReader { g in
                    ZStack(alignment: .leading) { Capsule().fill(Theme.track); Capsule().fill(Theme.text).frame(width: max(4, g.size.width * item.fraction)) }
                }
                .frame(height: 4)
            }
            if case .failed(let m) = item.state { Text(m).font(Theme.font(12)).foregroundStyle(Theme.warning).fixedSize(horizontal: false, vertical: true) }
        }
        .confirmationDialog("Delete \(item.title)?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { app.downloads.delete(item.id) }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Worlds that need it can't be trained or played until it is downloaded again (\(item.expectedBytes.bytesText)).") }
    }

    private var line: String {
        switch item.state {
        case .downloading:
            "\(item.received.bytesText) of \(item.expectedBytes.bytesText)" + (item.bytesPerSecond > 1000 ? " · \(Int64(item.bytesPerSecond).bytesText)/s" : "") + (item.secondsLeft.map { " · \($0.roughDuration) left" } ?? "")
        case .paused, .failed:
            item.received > 0 ? "\(item.received.bytesText) of \(item.expectedBytes.bytesText) so far · \(item.licence)" : "\(item.purpose) · \(item.expectedBytes.bytesText) · \(item.licence)"
        default: "\(item.purpose) · \(item.expectedBytes.bytesText) · \(item.licence)"
        }
    }
}
