import SwiftUI

/// The main card's picture, the same as on the phone: both earbuds and the case, drawn live. A bud in an ear floats
/// above the case, bobbing gently with sound waves while audio plays here; a bud in the case sits in its slot; a bud
/// that is out but not worn rests beside the case, dimmed. Each bud has a battery ring with its level under it, the case
/// shows its own level, and charging shows a bolt. Buds glide between places. With Reduce Motion they still move to the
/// right place, but without bobbing or waves.
struct BudsPicture: View {
    struct Bud: Equatable { var battery = -1; var place = "unknown"; var charging = false }
    struct Model: Equatable {
        var left = Bud(), right = Bud(), caseLevel = -1, caseCharging = false
        var playing = false, here = false, stem = false, stowed = false

        func place(of bud: Bud) -> String { stowed ? "case" : bud.place }
    }

    let model: Model
    var tint: Color = .accentColor
    /// 156 in Settings; the popover uses a lower one.
    var height: CGFloat = 156
    /// False while nobody can see the picture: the animation stops. The popover stays loaded when closed, and a
    /// 30 fps animation there cost about 30 % CPU all day with the earbuds in (2026-11-30).
    var active = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var motion = Motion()

    /// Eased positions (x, y, scale, opacity) of the left and right bud, carried from frame to frame.
    final class Motion: ObservableObject {
        var pos: [[CGFloat]] = [[.nan, 0, 1, 1], [.nan, 0, 1, 1]]
        @Published var moving = true
        let start = Date()
        /// Time of the last frame, so the easing depends on time, not on how many frames the display shows.
        var lastT: Double = .nan
        /// The lid opens while a bud goes into or comes out of the case, then closes: the app cannot see the real lid.
        var lidAngle: CGFloat = 0
        var lidUntil: Double = -1
        var places: [String] = []
    }

    private var alive: Bool {
        // A worn, quiet pair is still, even when its owner is another device.
        motion.moving || (!reduceMotion && !model.stowed && model.playing &&
            [model.left, model.right].contains { model.place(of: $0) == "wearing" })
    }

    var body: some View {
        // Follows the display: up to 120 Hz on ProMotion, lower when the system adapts. 30 Hz in Low Power Mode.
        TimelineView(.animation(minimumInterval: ProcessInfo.processInfo.isLowPowerModeEnabled ? 1.0 / 30 : nil,
                                paused: !alive || !active)) { tl in
            Canvas { ctx, size in draw(&ctx, size, t: tl.date.timeIntervalSince(motion.start)) }
        }
        .frame(height: height)
        .onChange(of: model) { _ in if !motion.moving { motion.moving = true } }
        .accessibilityElement()
        .accessibilityLabel(describe())
    }

    private func draw(_ c: inout GraphicsContext, _ size: CGSize, t: Double) {
        let m = model
        let w = size.width, h = size.height, cx = w / 2, r: CGFloat = 21
        let fg = Color.primary
        let low = Color.red

        // Match Android's easing regardless of the display refresh rate.
        let elapsed = t - motion.lastT
        let dt = elapsed.isNaN || elapsed > 0.1 ? 1.0 / 30 : max(elapsed, 0)
        motion.lastT = t
        let k = reduceMotion ? 1 : CGFloat(1 - exp(-16 * dt))
        var moving = false

        // Briefly tip the lid while buds move between positions.
        // The case stays narrow and the buds sit well outside it, so they never overlap the open lid.
        let caseW = min(w * 0.30, 110), caseH: CGFloat = 56
        let caseTop = h - caseH - 24
        let places = [m.place(of: m.left), m.place(of: m.right)]
        if m.stowed {
            motion.lidUntil = -1
        } else if !motion.places.isEmpty, zip(motion.places, places).contains(where: { $0 != $1 && ($0 == "case" || $1 == "case") }) {
            motion.lidUntil = t + 0.45
        }
        motion.places = places
        let lidTarget: CGFloat = !reduceMotion && t < motion.lidUntil ? -14 : 0
        motion.lidAngle += (lidTarget - motion.lidAngle) * k
        if abs(lidTarget - motion.lidAngle) > 0.05 || (!reduceMotion && t < motion.lidUntil) { moving = true } else { motion.lidAngle = lidTarget }
        let caseX = cx - caseW / 2
        let lidY = caseTop + 3
        let closed = m.stowed && motion.lidAngle == 0
        let bodyTop = closed ? lidY - 14 : caseTop
        let body = Path(roundedRect: CGRect(x: caseX, y: bodyTop, width: caseW, height: caseTop + caseH - bodyTop), cornerRadius: 22)
        c.fill(body, with: .color(fg.opacity(0.08)))
        c.stroke(body, with: .color(fg.opacity(0.35)), lineWidth: 1.3)
        if closed {
            let seamY = bodyTop + 23
            var seam = Path()
            seam.move(to: CGPoint(x: caseX, y: seamY))
            seam.addLine(to: CGPoint(x: caseX + caseW, y: seamY))
            c.stroke(seam, with: .color(fg.opacity(0.28)), lineWidth: 1.3)
        } else {
            var lidCtx = c
            if motion.lidAngle != 0 {
                lidCtx.translateBy(x: caseX + 9, y: lidY)
                lidCtx.rotate(by: .degrees(Double(motion.lidAngle)))
                lidCtx.translateBy(x: -(caseX + 9), y: -lidY)
            }
            let lid = Path(roundedRect: CGRect(x: caseX, y: lidY - 14, width: caseW, height: 19), cornerRadius: 12)
            lidCtx.fill(lid, with: .color(fg.opacity(0.06)))
            lidCtx.stroke(lid, with: .color(fg.opacity(0.28)), lineWidth: 1.3)
        }
        let caseText = "Case " + (m.caseLevel >= 0 ? "\(m.caseLevel)%" : "\u{2013}")
        c.draw(Text(caseText).font(.system(size: 11.5, weight: .medium)).foregroundColor(.secondary), at: CGPoint(x: cx, y: h - 9))
        if m.caseCharging { bolt(&c, CGPoint(x: cx + 36, y: h - 9), fg) }

        for side in 0 ... 1 {
            let bud = side == 0 ? m.left : m.right
            let sign: CGFloat = side == 0 ? -1 : 1
            let bob = reduceMotion || !m.playing ? 0 : CGFloat(sin(t * 2 + Double(side) * 1.4)) * 3.5
            let target: [CGFloat]
            switch places[side] {
            case "wearing": target = [cx + sign * w * 0.34, 44 + bob, 1, 1]
            case "case": target = [cx + sign * caseW * 0.22, caseTop + caseH * 0.42, 0.62, m.stowed ? 0 : 1]
            case "idle": target = [cx + sign * w * 0.37, caseTop + caseH * 0.2, 0.85, 0.55]
            default: target = [cx + sign * w * 0.34, 48, 0.95, m.here ? 0.75 : 0.45]
            }
            var p = motion.pos[side]
            if p[0].isNaN { p = target }
            for i in 0 ..< 4 { p[i] += (target[i] - p[i]) * k }
            if abs(target[0] - p[0]) > 0.4 || abs(target[1] - p[1]) > 0.4 || abs(target[3] - p[3]) > 0.01 { moving = true }
            motion.pos[side] = p
            let x = p[0], y = p[1], s = p[2], a = p[3]
            if m.stowed && a <= 0.01 { continue }

            // Sound waves follow playback reported by the owner.
            if places[side] == "wearing", m.playing, !reduceMotion {
                for i in 0 ..< 3 {
                    let ph = (t * 0.9 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                    let rr = r + 12 + CGFloat(ph) * 22
                    var arc = Path()
                    let mid: Double = side == 0 ? 180 : 0
                    arc.addArc(center: CGPoint(x: x, y: y), radius: rr, startAngle: .degrees(mid - 30), endAngle: .degrees(mid + 30), clockwise: false)
                    c.stroke(arc, with: .color(tint.opacity(0.75 * (1 - ph))), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
                }
            }

            // Battery ring.
            let rr = (r + 7) * s
            let ring = Path(ellipseIn: CGRect(x: x - rr, y: y - rr, width: rr * 2, height: rr * 2))
            c.stroke(ring, with: .color(fg.opacity(0.14 * a)), lineWidth: 2.6 * s)
            if bud.battery >= 0 {
                var arc = Path()
                arc.addArc(center: CGPoint(x: x, y: y), radius: rr, startAngle: .degrees(-90),
                           endAngle: .degrees(-90 + Double(bud.battery) * 3.6), clockwise: false)
                c.stroke(arc, with: .color((bud.battery <= 20 ? low : tint).opacity(a)), style: StrokeStyle(lineWidth: 2.6 * s, lineCap: .round))
            }

            // The bud itself, mirrored for the right side: a bean with a nub (Galaxy Buds) or a head and stem (AirPods).
            var b = c
            b.translateBy(x: x, y: y)
            b.scaleBy(x: s * -sign, y: s)
            b.opacity = a
            var shape = Path()
            if m.stem {
                shape.addRoundedRect(in: CGRect(x: -r * 0.30, y: r * 0.10, width: r * 0.42, height: r * 1.15), cornerSize: CGSize(width: r * 0.2, height: r * 0.2))
                shape.addEllipse(in: CGRect(x: -r * 0.62, y: -r * 0.77, width: r * 1.24, height: r * 1.24))
            } else {
                shape.addEllipse(in: CGRect(x: -r * 0.78, y: -r * 0.70, width: r * 1.48, height: r * 1.42))
                shape.addEllipse(in: CGRect(x: r * 0.25, y: -r * 0.40, width: r * 0.70, height: r * 0.70))
            }
            // Drawn as one layer so a dimmed bud fades as a whole. Outline first, then the fill on top, so only the
            // outer edge shows (no seam where the parts overlap).
            let grille = m.stem ? CGPoint(x: r * 0.18, y: -r * 0.2) : CGPoint(x: r * 0.45, y: -r * 0.05)
            b.drawLayer { l in
                l.stroke(shape, with: .color(.black.opacity(0.3)), lineWidth: 1.6)
                l.fill(shape, with: .color(.white))
                l.fill(Path(ellipseIn: CGRect(x: grille.x - r * 0.2, y: grille.y - r * 0.2, width: r * 0.4, height: r * 0.4)), with: .color(.black.opacity(0.28)))
                l.fill(Path(ellipseIn: CGRect(x: -r * 0.54, y: -r * 0.31, width: r * 0.72, height: r * 0.72)), with: .color(.black.opacity(0.07)))
            }

            // Level under the ring (buds in the case show theirs beside it, below).
            if places[side] != "case" {
                let label = (side == 0 ? "L " : "R ") + (bud.battery >= 0 ? "\(bud.battery)%" : "\u{2013}")
                c.draw(Text(label).font(.system(size: 11.5, weight: .medium)).foregroundColor(fg.opacity(max(a, 0.7))),
                       at: CGPoint(x: x, y: y + rr + 11))
                if bud.charging { bolt(&c, CGPoint(x: x + 26, y: y + rr + 11), fg) }
            }
        }
        // Levels of buds in the case go beside it, level with the bud, clear of the lid.
        for (side, bud) in [(0, m.left), (1, m.right)] where places[side] == "case" && (!m.stowed || bud.battery >= 0) {
            let sign: CGFloat = side == 0 ? -1 : 1
            let label = (side == 0 ? "L " : "R ") + (bud.battery >= 0 ? "\(bud.battery)%" : "\u{2013}")
            let x = cx + sign * (caseW / 2 + 30), y = caseTop + caseH * 0.42
            c.draw(Text(label).font(.system(size: 11.5, weight: .medium)).foregroundColor(fg), at: CGPoint(x: x, y: y))
            if bud.charging { bolt(&c, CGPoint(x: x + sign * 26, y: y), fg) }
        }
        if moving != motion.moving { DispatchQueue.main.async { motion.moving = moving } }
    }

    private func bolt(_ c: inout GraphicsContext, _ at: CGPoint, _ color: Color) {
        var p = Path()
        let x = at.x, y = at.y
        p.move(to: CGPoint(x: x + 1, y: y - 5.5)); p.addLine(to: CGPoint(x: x - 3, y: y + 1)); p.addLine(to: CGPoint(x: x, y: y + 1))
        p.addLine(to: CGPoint(x: x - 1, y: y + 5.5)); p.addLine(to: CGPoint(x: x + 3, y: y - 1)); p.addLine(to: CGPoint(x: x, y: y - 1))
        p.closeSubpath()
        c.fill(p, with: .color(color))
    }

    private func describe() -> String {
        func one(_ n: String, _ b: Bud) -> String {
            let where_ = ["wearing": " in ear", "case": " in case", "idle": " out"][model.place(of: b)] ?? ""
            return n + where_ + (b.battery >= 0 ? " \(b.battery)%" : "") + (b.charging ? " charging" : "")
        }
        let label = model.stowed ? "Closed case" : "Case"
        return [one("Left", model.left), one("Right", model.right), label + (model.caseLevel >= 0 ? " \(model.caseLevel)%" : "")].joined(separator: ", ")
    }
}
