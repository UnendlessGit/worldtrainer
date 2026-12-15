import AVFoundation
import SwiftUI
import WTCore

/// The newest clip of the world playing next to the real recording, looping; older ones can be
/// scrubbed through to see how it learned.
struct PreviewCard: View {
    let app: AppModel
    let entry: WorldEntry
    @State private var previews: [WorldPreview] = []
    /// The step being looked at (nil = always the newest).
    @State private var pinned: Int?

    var body: some View {
        // Oldest first, so the slider runs from the beginning of training to now.
        let all = Array(previews.reversed())
        let i = pinned.flatMap { s in all.firstIndex { $0.step == s } } ?? all.count - 1
        Panel(padding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Live preview").font(Theme.font(14, .semibold))
                    Text(all.isEmpty ? "" : pinned == nil ? "newest · step \(all[i].step.formatted())" : "step \(all[i].step.formatted())").font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.muted)
                    Spacer()
                    if pinned != nil { Button("Newest") { withAnimation(Theme.snappy) { pinned = nil } }.buttonStyle(.atQuiet) }
                    if !all.isEmpty {
                        Button { NSWorkspace.shared.activateFileViewerSelecting([all[i].video]) } label: { Image(systemName: "folder") }.buttonStyle(.atQuiet).help("Show in Finder").accessibilityLabel("Show in Finder")
                    }
                }
                if all.isEmpty {
                    HStack(spacing: 14) {
                        Placeholder(symbol: "play.rectangle", radius: 10).frame(width: 120, height: 60)
                        Text("While the world trains, it plays a held-out recording with the same keys every \(entry.definition.training.previewEvery.formatted()) steps. The clips show up here: the real game on the left, the world on the right.")
                            .font(Theme.font(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    LoopingClip(preview: all[i]).id(all[i].step)
                    if all.count > 1 {
                        HStack(spacing: 12) {
                            Text("Step \(all.first!.step.formatted())").font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.faint)
                            Slider(value: Binding(get: { Double(i) }, set: { v in
                                let n = Int(v.rounded())
                                pinned = n >= all.count - 1 ? nil : all[n].step
                            }), in: 0 ... Double(all.count - 1), step: 1).tint(Theme.text).accessibilityLabel("Preview step")
                            Text("Step \(all.last!.step.formatted())").font(Theme.font(12)).monospacedDigit().foregroundStyle(Theme.faint)
                        }
                    }
                }
            }
        }
        .task(id: Key(world: entry.id, revision: app.training.previewRevision, checkpoints: entry.checkpoints.count)) {
            let p = entry.package
            let found = await Task.detached { p.previews() }.value
            if found != previews { withAnimation(Theme.spring) { previews = found } }
            if let s = pinned, !found.contains(where: { $0.step == s }) { pinned = nil }
        }
        .onChange(of: entry.id) { _, _ in pinned = nil; previews = [] }
    }

    private struct Key: Hashable { let world: UUID, revision: Int, checkpoints: Int }
}

/// One side-by-side clip on repeat, with what each half is.
private struct LoopingClip: View {
    let preview: WorldPreview
    @State private var aspect: CGFloat = 4
    @State private var still: NSImage?

    var body: some View {
        ZStack {
            if let still { Image(nsImage: still).resizable() } else { Theme.raised }
            if !LaunchMode.isSnapshot { LoopingVideo(url: preview.video) }
        }
        .aspectRatio(aspect, contentMode: .fit)
        .overlay {
            HStack(spacing: 0) { tag("Real game"); tag("World") }
        }
        .overlay { Rectangle().fill(Color.black.opacity(0.6)).frame(width: 1.5) }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairlineStrong))
        .task {
            let u = preview.image, v = preview.video
            let img = await Task.detached { NSImage(contentsOf: u) }.value
            if let img, img.size.height > 0 { still = img; aspect = img.size.width / img.size.height }
            else if let t = try? await AVURLAsset(url: v).loadTracks(withMediaType: .video).first, let s = try? await t.load(.naturalSize), s.height > 0 { aspect = s.width / s.height }
        }
    }

    private func tag(_ s: String) -> some View {
        Text(s).font(Theme.font(11, .semibold)).foregroundStyle(Theme.text)
            .padding(.horizontal, 8).padding(.vertical, 4).background(Color.black.opacity(0.6), in: Capsule())
            .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct LoopingVideo: NSViewRepresentable {
    let url: URL

    final class Screen: NSView {
        private var player: AVQueuePlayer?
        private var looper: AVPlayerLooper?
        func play(_ url: URL) {
            let p = AVQueuePlayer()
            p.isMuted = true
            p.preventsDisplaySleepDuringVideoPlayback = false
            looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(url: url))
            let l = AVPlayerLayer(player: p)
            l.videoGravity = .resize
            layer = l
            wantsLayer = true
            player = p
            p.play()
        }
        func stop() { looper?.disableLooping(); player?.pause(); player = nil; looper = nil }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Screen { let s = Screen(); s.play(url); return s }
    func updateNSView(_ v: Screen, context: Context) {}
    static func dismantleNSView(_ v: Screen, coordinator: ()) { v.stop() }
}
