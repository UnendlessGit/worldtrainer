import SwiftUI

/// − value + stepper.
struct NumberStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    var step = 1
    var format: (Int) -> String = { "\($0)" }
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack(spacing: 10) {
            Button { withAnimation(Theme.snappy) { value = max(range.lowerBound, value - step) } } label: { Image(systemName: "minus").font(.system(size: 11, weight: .bold)).frame(width: 28, height: 28) }
                .buttonStyle(ATButtonStyle(kind: .secondary, height: 28)).disabled(value <= range.lowerBound).accessibilityLabel("Less")
            Text(format(value)).font(Theme.font(14, .semibold)).monospacedDigit().lineLimit(1).fixedSize().frame(minWidth: 30).contentTransition(.numericText())
            Button { withAnimation(Theme.snappy) { value = min(range.upperBound, value + step) } } label: { Image(systemName: "plus").font(.system(size: 11, weight: .bold)).frame(width: 28, height: 28) }
                .buttonStyle(ATButtonStyle(kind: .secondary, height: 28)).disabled(value >= range.upperBound).accessibilityLabel("More")
        }
        .fixedSize()
        .opacity(enabled ? 1 : 0.5)
    }
}

/// A checkbox: 0 off, 1 some (a folder with some subfolders chosen), 2 on.
struct TriCheck: View {
    let state: Int
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5, style: .continuous).fill(state > 0 ? Theme.text : Color.clear)
            RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(state > 0 ? Theme.text : Theme.faint, lineWidth: 1.5)
            if state == 2 { Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)).foregroundStyle(.black) }
            if state == 1 { Capsule().fill(.black).frame(width: 8, height: 2) }
        }
        .frame(width: 16, height: 16)
        .accessibilityElement()
        .accessibilityLabel(state == 2 ? "On" : state == 1 ? "Some" : "Off")
    }
}

/// One choice of several: a ring, a title and what it means.
struct RadioRow: View {
    let title: String
    let detail: String
    let on: Bool
    let action: () -> Void
    var body: some View {
        Button { withAnimation(Theme.snappy) { action() } } label: {
            HStack(alignment: .top, spacing: 12) {
                Circle().strokeBorder(on ? Theme.text : Theme.faint, lineWidth: on ? 5 : 1.5).frame(width: 16, height: 16).padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.font(14, .semibold))
                    Text(detail).font(Theme.font(12)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true).multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
        }
        .buttonStyle(RowButtonStyle(selected: on, radius: 12))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A preset card with a big label (AgentTrainer's size cards).
struct PresetCard: View {
    let big: String
    let title: String
    let detail: String
    let on: Bool
    var locked = false
    let action: () -> Void
    var body: some View {
        Button { withAnimation(Theme.snappy) { action() } } label: {
            VStack(alignment: .leading, spacing: 8) {
                Text(big).displayStyle(28).lineLimit(1).minimumScaleFactor(0.6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(Theme.font(13, .semibold)).lineLimit(1)
                    Text(detail).font(Theme.font(12)).foregroundStyle(Theme.muted).lineLimit(2, reservesSpace: true).multilineTextAlignment(.leading)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(on ? Theme.raised : Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(on ? Theme.text : Theme.hairline, lineWidth: on ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .allowsHitTesting(!locked)
        .opacity(locked && !on ? 0.4 : 1)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A tinted line of advice. Orange for things to know before training, grey for plain notes.
struct NoteBanner: View {
    let text: String
    var symbol = "lightbulb.fill"
    var color: Color = Theme.warning
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: symbol).padding(.top, 1)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
        .font(Theme.font(13)).foregroundStyle(color)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// The centred icon, title and line shown where there is nothing yet.
struct EmptyState<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder var actions: Actions
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 36, weight: .light)).foregroundStyle(Theme.faint)
            Text(title).font(Theme.font(17, .semibold))
            Text(detail).font(Theme.font(13)).foregroundStyle(Theme.muted).multilineTextAlignment(.center).frame(maxWidth: 440).fixedSize(horizontal: false, vertical: true)
            actions.padding(.top, 6)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

extension EmptyState where Actions == EmptyView {
    init(symbol: String, title: String, detail: String) { self.init(symbol: symbol, title: title, detail: detail) { EmptyView() } }
}

/// Folder names as small chips that wrap.
struct FolderChips: View {
    let items: [String]
    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(items, id: \.self) { name in
                Label(name, systemImage: name == "Unsorted" ? "tray" : "folder")
                    .font(Theme.font(12, .medium)).foregroundStyle(Theme.text2).lineLimit(1)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(Theme.raised, in: Capsule())
            }
        }
    }
}

struct WrapLayout: Layout {
    var spacing: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews)
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: rows.last.map { $0.y + $0.height } ?? 0)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for row in arrange(width: bounds.width, subviews) {
            var x = bounds.minX
            for i in row.items {
                let s = subviews[i].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
                subviews[i].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(s))
                x += s.width + spacing
            }
        }
    }
    private func arrange(width: CGFloat, _ subviews: Subviews) -> [(items: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] {
        var rows: [(items: [Int], y: CGFloat, width: CGFloat, height: CGFloat)] = []
        var cur: [Int] = [], x: CGFloat = 0, h: CGFloat = 0, y: CGFloat = 0
        for i in subviews.indices {
            let s = subviews[i].sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if !cur.isEmpty, x + s.width > width {
                rows.append((cur, y, x - spacing, h)); y += h + spacing; cur = []; x = 0; h = 0
            }
            cur.append(i); x += s.width + spacing; h = max(h, s.height)
        }
        if !cur.isEmpty { rows.append((cur, y, x - spacing, h)) }
        return rows
    }
}

/// The big name that opens a menu (Training and Play). Long names shorten instead of pushing the
/// controls next to them out of the window.
struct NameMenu<Items: View>: View {
    let name: String
    var size: CGFloat = 42
    @ViewBuilder var items: Items
    var body: some View {
        Menu { items } label: {
            HStack(alignment: .firstTextBaseline, spacing: size * 0.24) {
                Text(name).displayStyle(size).lineLimit(1).truncationMode(.tail)
                Image(systemName: "chevron.down").font(.system(size: max(12, size / 3), weight: .semibold)).foregroundStyle(Theme.muted)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
    }
}

extension Double {
    /// "3 h 12 min", "12 min", "40 s": for amounts of footage and time left.
    var roughDuration: String {
        guard isFinite else { return "–" }
        let s = Int(max(0, self).rounded())
        if s >= 3600 { let m = s / 60 % 60; return m == 0 ? "\(s / 3600) h" : "\(s / 3600) h \(m) min" }
        if s >= 60 { return "\(s / 60) min" }
        return "\(s) s"
    }
}

extension URL {
    /// The path with the home folder as `~`.
    var tildePath: String {
        let home = NSHomeDirectory()
        return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
    func sameFile(as other: URL) -> Bool { standardizedFileURL.path == other.standardizedFileURL.path }
}
