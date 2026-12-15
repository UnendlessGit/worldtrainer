import SwiftUI
import WTCore
import WTMedia
import WTRuntime

/// The frame shown in Worlds › Picture, with the title bar found in its recording.
@MainActor @Observable
final class PictureFrameLoader {
    private(set) var recording: URL?
    private(set) var image: CGImage?
    /// What `TitleBarFinder` found for this recording (nil while it looks).
    private(set) var titleBar: PictureCrop?
    private(set) var loading = false
    private(set) var failed = false
    /// Moment shown, as a share of the recording.
    var position = 0.4
    @ObservationIgnored private var bars: [URL: PictureCrop] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?

    func show(_ r: LibraryRecording, at p: Double? = nil) {
        if let p { position = p }
        let changed = recording != r.url
        if changed { recording = r.url; titleBar = bars[r.url] }
        loading = true; failed = false
        task?.cancel()
        let t = max(0.1, r.meta.duration * position), url = r.url
        task = Task {
            // While the slider moves, only the last position is decoded.
            if !changed { try? await Task.sleep(for: .milliseconds(60)) }
            guard !Task.isCancelled else { return }
            let img = await StartPictures.image(recording: url, seconds: t, maxWidth: 1440)
            guard !Task.isCancelled, recording == url else { return }
            image = img; loading = false; failed = img == nil
            if bars[url] == nil {
                let c = await Task.detached(priority: .userInitiated) { TitleBarFinder.crop(for: url) }.value
                bars[url] = c
                if recording == url { titleBar = c }
            }
        }
    }

    func clear() { task?.cancel(); recording = nil; image = nil; titleBar = nil; loading = false; failed = false }
}

extension PictureSettings {
    /// The part of a captured frame the world learns from, as shares of the frame (top-left origin).
    /// The extra crop is counted on what is left after the title bar.
    func area(titleBar t: PictureCrop?) -> CGRect {
        let b = findsTitleBar ? (t ?? .none) : .none
        let x0 = b.left, y0 = b.top, w = 1 - b.left - b.right, h = 1 - b.top - b.bottom
        return CGRect(x: x0 + cropLeft * w, y: y0 + cropTop * h, width: max(0.05, 1 - cropLeft - cropRight) * w, height: max(0.05, 1 - cropTop - cropBottom) * h)
    }
}

/// Worlds › Picture: which part of the recordings the world learns, and how many frames a second.
struct PictureSection: View {
    let app: AppModel
    @Binding var def: WorldDefinition
    let locked: Bool

    private var loader: PictureFrameLoader { app.picture }
    private var recordings: [LibraryRecording] { app.library.recordings(for: def) }

    var body: some View {
        let recs = recordings
        VStack(alignment: .leading, spacing: 18) {
            if locked { LockBanner() } else {
                NoteBanner(text: "Get this right before you train. The recordings are prepared once with these settings, and the world only ever knows this picture, so they are fixed as soon as training starts.", symbol: "crop", color: Theme.text2)
            }
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 12) {
                    canvas(recs)
                    if !recs.isEmpty { frameBar(recs) }
                }
                .frame(maxWidth: .infinity)
                VStack(alignment: .leading, spacing: 18) {
                    result
                    cropRows
                    coverRows
                    fpsRows
                }
                .frame(width: 320)
            }
        }
        .onAppear { pick(recs) }
        .onChange(of: def.folders) { _, _ in pick(recordings) }
        .onChange(of: app.library.loaded) { _, _ in pick(recordings) }
    }

    private func pick(_ recs: [LibraryRecording]) {
        if let u = loader.recording, recs.contains(where: { $0.url == u }) { return }
        if let r = recs.first(where: { $0.meta.duration > 5 }) ?? recs.first { loader.show(r, at: 0.4) } else { loader.clear() }
    }

    // MARK: The frame

    @ViewBuilder private func canvas(_ recs: [LibraryRecording]) -> some View {
        if recs.isEmpty {
            Panel {
                VStack(alignment: .leading, spacing: 8) {
                    Text("No recording to show").font(Theme.font(14, .semibold))
                    Text("Choose the folders to learn from first. A frame from them shows up here, so you can see what the world will see.").font(Theme.font(13)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    Button("Choose folders…") { app.worldSection = .data }.buttonStyle(.atSmall).padding(.top, 2)
                }
            }
        } else if let img = loader.image {
            CropCanvas(image: img, area: def.picture.area(titleBar: loader.titleBar), masks: $def.picture.masks, locked: locked)
                .aspectRatio(CGFloat(img.width) / CGFloat(max(1, img.height)), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairlineStrong))
        } else {
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.surface)
                .aspectRatio(16 / 10, contentMode: .fit)
                .overlay {
                    if loader.failed { Text("This recording's video can't be read. Try another one.").font(Theme.font(13)).foregroundStyle(Theme.muted) }
                    else { ProgressView().controlSize(.small).tint(Theme.muted) }
                }
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline))
        }
    }

    private func frameBar(_ recs: [LibraryRecording]) -> some View {
        let i = recs.firstIndex { $0.url == loader.recording }
        let r = i.map { recs[$0] }
        return HStack(spacing: 12) {
            Button { step(recs, -1) } label: { Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold)) }.buttonStyle(.atSmall).disabled(recs.count < 2).help("Previous recording").accessibilityLabel("Previous recording")
            Button { step(recs, 1) } label: { Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)) }.buttonStyle(.atSmall).disabled(recs.count < 2).help("Next recording").accessibilityLabel("Next recording")
            VStack(alignment: .leading, spacing: 1) {
                Text(r?.meta.name ?? "").font(Theme.font(12.5, .medium)).lineLimit(1).truncationMode(.middle)
                Text("\(((i ?? 0) + 1).formatted()) of \(recs.count.formatted()) · \(((r?.meta.duration ?? 0) * loader.position).durationText)").font(Theme.font(11.5)).monospacedDigit().foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Slider(value: Binding(get: { loader.position }, set: { p in if let r { loader.show(r, at: p) } }), in: 0.01 ... 0.98).tint(Theme.text).frame(minWidth: 80, maxWidth: 260)
                .accessibilityLabel("Moment in the recording")
        }
    }

    private func step(_ recs: [LibraryRecording], _ d: Int) {
        guard !recs.isEmpty else { return }
        let i = recs.firstIndex { $0.url == loader.recording } ?? 0
        loader.show(recs[(i + d + recs.count) % recs.count])
    }

    // MARK: Settings

    private var result: some View {
        Panel(padding: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text("What the world sees").font(Theme.font(14, .semibold))
                if let img = loader.image {
                    let a = def.picture.area(titleBar: loader.titleBar)
                    WorldEye(image: img, area: a, masks: def.picture.masks)
                        .aspectRatio(CGFloat(img.width) * a.width / max(1, CGFloat(img.height) * a.height), contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Placeholder().aspectRatio(16 / 10, contentMode: .fit)
                }
                Text("At the size worlds work at. Small text will be hard to read.").font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var cropRows: some View {
        Rows(title: "Crop") {
            Toggle(isOn: $def.picture.findsTitleBar) { Row(title: "Cut off the title bar", detail: titleBarNote) }.toggleStyle(.oled)
            crop("Top", $def.picture.cropTop)
            crop("Bottom", $def.picture.cropBottom)
            crop("Left", $def.picture.cropLeft)
            crop("Right", $def.picture.cropRight)
        }
        .disabled(locked)
        .opacity(locked ? 0.55 : 1)
    }

    private var titleBarNote: String {
        guard def.picture.findsTitleBar else { return "Off: the window's title bar stays in the picture." }
        guard loader.image != nil else { return "Found by itself in every recording." }
        guard let t = loader.titleBar else { return "Looking for it…" }
        return t.top > 0 ? "Found here: the top \(String(format: "%.1f", t.top * 100))%. Checked for every recording." : "None found in this recording, so nothing is cut."
    }

    private func crop(_ t: String, _ v: Binding<Double>) -> some View {
        HStack(spacing: 12) {
            Text(t).font(Theme.font(14)).frame(width: 52, alignment: .leading)
            Slider(value: v, in: 0 ... 0.4).tint(Theme.text).accessibilityLabel("Crop \(t.lowercased())")
            Text(v.wrappedValue < 0.0005 ? "0%" : String(format: "%.1f%%", v.wrappedValue * 100)).font(Theme.font(13, .medium)).monospacedDigit().foregroundStyle(Theme.text2).frame(width: 48, alignment: .trailing)
        }
    }

    private var coverRows: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Cover up").font(Theme.font(14, .semibold))
                    Spacer()
                    if !def.picture.masks.isEmpty, !locked {
                        Button("Remove all") { withAnimation(Theme.snappy) { def.picture.masks = [] } }.buttonStyle(.atQuiet)
                    }
                }
                Text(def.picture.masks.isEmpty ? "Drag on the picture to paint over things the world shouldn't learn, like chat or player names."
                     : "\(def.picture.masks.count) covered part\(def.picture.masks.count == 1 ? "" : "s"), painted black in every recording. Drag to add another; click the × to remove one.")
                    .font(Theme.font(12.5)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
        }
        .opacity(locked ? 0.55 : 1)
    }

    private var fpsRows: some View {
        Rows(title: "Frames per second", footer: def.engine == .waypoint
             ? "16 is about what an M3 Max can draw in real time with a pretrained world. With more, play runs in slow motion unless your Mac is faster."
             : "More frames feel smoother and answer keys sooner, but training sees less of the game per step.") {
            Segmented(options: [10.0, 12, 16, 20, 24, 30].map { ($0, "\(Int($0))") }, selection: $def.picture.fps, compact: true)
                .fixedSize()
        }
        .disabled(locked)
        .opacity(locked ? 0.55 : 1)
    }
}

/// The whole captured frame: what is cut off is dimmed, covered parts are black, and dragging inside
/// the kept part covers another one.
private struct CropCanvas: View {
    let image: CGImage
    let area: CGRect
    @Binding var masks: [CodableRect]
    let locked: Bool
    @State private var drawing: CGRect?
    @State private var hover: Int?

    var body: some View {
        GeometryReader { g in
            let size = g.size
            let keep = CGRect(x: area.minX * size.width, y: area.minY * size.height, width: area.width * size.width, height: area.height * size.height)
            ZStack(alignment: .topLeading) {
                Image(decorative: image, scale: 1).resizable().interpolation(.high)
                // Cut off
                Path { p in p.addRect(CGRect(origin: .zero, size: size)); p.addRect(keep) }
                    .fill(Color.black.opacity(0.72), style: FillStyle(eoFill: true))
                Rectangle().strokeBorder(Color.white.opacity(0.85), lineWidth: 1.5).frame(width: keep.width, height: keep.height).offset(x: keep.minX, y: keep.minY)
                ForEach(Array(masks.enumerated()), id: \.offset) { i, m in
                    let r = place(m, keep)
                    Rectangle().fill(.black)
                        .overlay(Rectangle().strokeBorder(Color.white.opacity(hover == i ? 0.6 : 0.25)))
                        .overlay(alignment: .topTrailing) {
                            if !locked {
                                Button { withAnimation(Theme.snappy) { if masks.indices.contains(i) { masks.remove(at: i) } } } label: {
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.black).frame(width: 18, height: 18).background(Theme.text, in: Circle())
                                }
                                .buttonStyle(.plain).padding(4).help("Remove").accessibilityLabel("Remove this cover")
                            }
                        }
                        .onHover { hover = $0 ? i : nil }
                        .frame(width: r.width, height: r.height).offset(x: r.minX, y: r.minY)
                }
                if let d = drawing {
                    Rectangle().fill(Color.black.opacity(0.7)).overlay(Rectangle().strokeBorder(Theme.text, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])))
                        .frame(width: d.width, height: d.height).offset(x: d.minX, y: d.minY)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 4).onChanged { v in
                guard !locked else { return }
                drawing = CGRect(x: min(v.startLocation.x, v.location.x), y: min(v.startLocation.y, v.location.y), width: abs(v.translation.width), height: abs(v.translation.height)).intersection(keep)
            }.onEnded { _ in
                defer { drawing = nil }
                guard !locked, let d = drawing, !d.isNull, d.width > 6, d.height > 6, keep.width > 0, keep.height > 0 else { return }
                masks.append(CodableRect(x: (d.minX - keep.minX) / keep.width, y: (d.minY - keep.minY) / keep.height, width: d.width / keep.width, height: d.height / keep.height))
            })
        }
    }

    private func place(_ m: CodableRect, _ keep: CGRect) -> CGRect {
        CGRect(x: keep.minX + m.x * keep.width, y: keep.minY + m.y * keep.height, width: m.width * keep.width, height: m.height * keep.height)
    }
}

/// The kept part at the size the world works at (512 × 256), shown in its real shape.
private struct WorldEye: View {
    let image: CGImage
    let area: CGRect
    let masks: [CodableRect]
    var body: some View {
        if let small = render() { Image(decorative: small, scale: 1).resizable().interpolation(.medium) } else { Color.black }
    }

    private func render() -> CGImage? {
        let w = 512, h = 256
        let px = CGRect(x: area.minX * CGFloat(image.width), y: area.minY * CGFloat(image.height), width: area.width * CGFloat(image.width), height: area.height * CGFloat(image.height)).integral
        guard let part = image.cropping(to: px), let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        for m in masks { ctx.fill(CGRect(x: m.x * Double(w), y: (1 - m.y - m.height) * Double(h), width: m.width * Double(w), height: m.height * Double(h))) }
        return ctx.makeImage()
    }
}
