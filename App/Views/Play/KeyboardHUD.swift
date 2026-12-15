import SwiftUI
import WTCore

/// Keys in their real keyboard positions, but only the ones used so far, laid out tightly around them.
struct KeyboardHUD: View {
    let seen: [String]
    let pressed: Set<String>
    let unit: CGFloat
    let fill: Color
    let ink: Color
    let anchor: UnitPoint
    let emptyText: String

    private struct Cap: Identifiable {
        let id: String
        let label: String
        let frame: CGRect
        let on: Bool
        let push: CGSize
        let half: Bool
    }

    static let halfHeight: Set<String> = ["left", "right", "up", "down"]
    private static let shortLabels = ["control": "ctrl", "rcontrol": "ctrl", "option": "opt", "roption": "opt",
                                      "command": "cmd", "rcommand": "cmd", "space": "", "capslock": "caps"]

    var body: some View {
        let layout = Self.layout(seen: seen, pressed: pressed, unit: unit)
        Group {
            if layout.caps.isEmpty {
                Text(emptyText).font(Theme.font(unit * 0.55)).foregroundStyle(Theme.muted)
                    .frame(height: unit)
            } else {
                ZStack(alignment: .topLeading) {
                    ForEach(layout.caps) { c in
                        key(c)
                            .offset(x: c.frame.minX + c.push.width, y: c.frame.minY + c.push.height)
                            .zIndex(c.on ? 2 : 1)
                            .transition(.asymmetric(insertion: .scale(scale: 0.35).combined(with: .opacity), removal: .identity))
                    }
                }
                .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
                // While anything is held the whole keyboard swells a touch.
                .scaleEffect(pressed.isDisjoint(with: seen) ? 1 : 1.04, anchor: anchor)
                // Room for the swell and for keys pushed outward, so nothing pokes past the panel.
                .padding(.horizontal, unit * 0.35).padding(.top, unit * 0.3).padding(.bottom, unit * 0.1)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.58), value: pressed)
    }

    private func key(_ c: Cap) -> some View {
        let r = c.half ? unit * 0.18 : unit * 0.3
        let shape = RoundedRectangle(cornerRadius: r, style: .continuous)
        let size: CGFloat = c.label.count > 1 ? 0.4 : (c.half ? 0.36 : 0.52)
        return Text(c.label)
            .font(Theme.font(unit * size, .semibold))
            .foregroundStyle(c.on ? ink : Theme.text2)
            .frame(width: c.frame.width, height: c.frame.height)
            .background(shape.fill(c.on ? fill : Theme.raised))
            .overlay(shape.strokeBorder(c.on ? Color.clear : Theme.hairline))
            .shadow(color: .black.opacity(c.on ? 0.55 : 0), radius: unit * 0.3, y: unit * 0.22)
            .scaleEffect(c.on ? 1.18 : 1)
    }

    private static func layout(seen: [String], pressed: Set<String>, unit u: CGFloat) -> (caps: [Cap], size: CGSize) {
        let infos = seen.compactMap { id in KeyCatalog.info(id).map { (id, $0) } }
        guard !infos.isEmpty else { return ([], .zero) }
        func height(_ id: String) -> Double { halfHeight.contains(id) ? 0.5 : 1 }
        let minX = infos.map(\.1.x).min()!, maxX = infos.map { $0.1.x + $0.1.width }.max()!
        let minY = infos.map(\.1.y).min()!, maxY = infos.map { $0.1.y + height($0.0) }.max()!
        let held = infos.filter { pressed.contains($0.0) }
        let caps = infos.map { id, k -> Cap in
            let h = height(id)
            let cx = k.x + k.width / 2, cy = k.y + h / 2
            // Held keys nudge the keys around them outward, more the closer they are.
            var px = 0.0, py = 0.0
            for (pid, p) in held where pid != id {
                let dx = cx - (p.x + p.width / 2), dy = cy - (p.y + height(pid) / 2)
                let d = (dx * dx + dy * dy).squareRoot()
                guard d > 0, d < 2.3 else { continue }
                let f = (2.3 - d) / 2.3 * 0.42
                px += f * dx / d
                py += f * dy / d * 0.8
            }
            let frame = CGRect(x: (k.x - minX) * u + 2, y: (k.y - minY) * u + 2, width: k.width * u - 4, height: h * u - 4)
            return Cap(id: id, label: shortLabels[id] ?? k.label, frame: frame, on: pressed.contains(id),
                       push: CGSize(width: px * u, height: py * u), half: h < 1)
        }
        return (caps, CGSize(width: (maxX - minX) * u, height: (maxY - minY) * u))
    }
}

/// A mouse that tilts and drifts the way it is moving, then springs back upright.
struct MouseHUD: View {
    let velocity: CGVector
    let buttons: Set<Int>
    let scroll: CGVector
    let fill: Color
    let scale: CGFloat

    var body: some View {
        let s = scale
        // Velocity is in points per second; quantised so tiny jitter doesn't restart the spring.
        let tilt = (min(11, max(-11, velocity.dx / 40)) * 2).rounded() / 2
        let lean = CGSize(width: (min(5, max(-5, velocity.dx / 120)) * 2).rounded() / 2 * s,
                          height: (min(5, max(-5, velocity.dy / 120)) * 2).rounded() / 2 * s)
        let body = RoundedRectangle(cornerRadius: 23 * s, style: .continuous)
        let scrolling = scroll.dy != 0 || scroll.dx != 0
        ZStack(alignment: .top) {
            body.fill(Theme.raised)
            HStack(spacing: 0) {
                Rectangle().fill(buttons.contains(0) ? fill : .clear)
                Rectangle().fill(buttons.contains(1) ? fill : .clear)
            }
            .frame(height: 30 * s)
            Rectangle().fill(Theme.hairlineStrong).frame(width: 1, height: 30 * s)
            Rectangle().fill(Theme.hairlineStrong).frame(height: 1).padding(.top, 30 * s)
            Capsule().fill(scrolling || buttons.contains(2) ? fill : Theme.muted)
                .frame(width: 6 * s, height: 13 * s)
                .padding(.top, 8 * s)
                .offset(y: scroll.dy > 0 ? -2 * s : scroll.dy < 0 ? 2 * s : 0)
        }
        .frame(width: 46 * s, height: 70 * s)
        .clipShape(body)
        .overlay(body.strokeBorder(Theme.hairlineStrong))
        .rotationEffect(.degrees(tilt))
        .offset(lean)
        .animation(.spring(response: 0.5, dampingFraction: 0.5), value: tilt)
        .animation(.spring(response: 0.5, dampingFraction: 0.5), value: lean)
        .animation(.easeOut(duration: 0.12), value: buttons)
        .animation(.spring(response: 0.2, dampingFraction: 0.6), value: scrolling)
    }
}

/// The controls a world knows, as the on-screen keyboard draws them.
struct WorldControls {
    /// AgentTrainer key ids, the most used first.
    var keys: [String] = []
    /// Mouse buttons (0 left, 1 right, 2 middle…).
    var buttons: Set<Int> = []
    var mouse = false

    init(_ f: WorldFacts?) {
        guard let f else { return }
        for c in f.controls.sorted(by: { $0.share > $1.share }) {
            if let k = ControlMap.keyID[c.index] { keys.append(k) }
            else if let b = ControlMap.mouseButton.first(where: { $0.value == c.index })?.key { buttons.insert(Int(b)) }
        }
        mouse = f.usesMouse
    }

    static func keys(of held: Set<Int>) -> Set<String> { Set(held.compactMap { ControlMap.keyID[$0] }) }
    static func buttons(of held: Set<Int>) -> Set<Int> { Set(ControlMap.mouseButton.filter { held.contains($0.value) }.map { Int($0.key) }) }

    /// The widest key size that fits `width`.
    func unit(fitting width: CGFloat, upTo most: CGFloat) -> CGFloat {
        let k = keys.compactMap(KeyCatalog.info)
        guard let a = k.map(\.x).min(), let z = k.map({ $0.x + $0.width }).max(), z > a else { return most }
        return min(most, width / (z - a + 0.7))
    }
}
