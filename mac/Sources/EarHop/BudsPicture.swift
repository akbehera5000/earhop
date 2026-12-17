import SwiftUI
import ImageIO

struct BudsPicture: View {
    struct Bud: Equatable { var battery = -1; var place = "unknown"; var charging = false }
    struct Model: Equatable {
        var left = Bud(), right = Bud(), caseLevel = -1, caseCharging = false
        var playing = false, here = false, stem = false, stowed = false

        var lidOpen = false
        var showOpenCase: Bool { !stowed && lidOpen && (place(of: left) == "case" || place(of: right) == "case") }

        func place(of bud: Bud) -> String {
            if stowed || (bud.charging && bud.place != "wearing") { return "case" }
            return bud.place
        }

        func showsSound(_ bud: Bud) -> Bool { playing && place(of: bud) == "wearing" }

        var bothDocked: Bool { place(of: left) == "case" && place(of: right) == "case" }
    }

    let model: Model
    var tint: Color = .accentColor
    var height: CGFloat = 154
    var active = true, showLevels = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // Rows are AirPods and Buds2 Pro. Keep decoded crops out of the animation loop.
    private static let pictures: [Image] = {
        let bundle = Bundle.main
        let url = bundle.bundleURL.pathExtension == "app"
            ? bundle.url(forResource: "EarHopPairs", withExtension: "png")
            : URL(fileURLWithPath: "Resources/EarHopPairs.png")
        guard let url, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let sheet = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return [] }
        let side = sheet.width / 4
        return (0..<8).compactMap { index in
            let rect = CGRect(x: index % 4 * side, y: index < 4 ? 0 : sheet.height - side, width: side, height: side)
            return sheet.cropping(to: rect).map { Image(decorative: $0, scale: 1) }
        }
    }()

    private func art(_ slot: Int) -> Image {
        guard Self.pictures.count == 8 else { return Image(systemName: slot < 2 ? "earbuds" : "case.fill") }
        return Self.pictures[(model.stem ? 0 : 4) + slot]
    }

    var body: some View {
        let docked = model.bothDocked
        let motion: Animation? = reduceMotion || !active ? nil : .spring(response: 0.25, dampingFraction: 1)
        let moving = active && !reduceMotion && (model.showsSound(model.left) || model.showsSound(model.right))
        VStack(spacing: 4) {
            TimelineView(.animation(minimumInterval: ProcessInfo.processInfo.isLowPowerModeEnabled ? 1.0 / 30 : nil, paused: !moving)) { frame in
                let time = moving ? frame.date.timeIntervalSinceReferenceDate : 0
                GeometryReader { geo in
                    let w = geo.size.width, h = geo.size.height
                    ZStack {
                        ribbon(time).opacity(docked ? 0.22 : model.playing ? 1 : 0.45)
                        ZStack {
                            art(3).resizable().scaledToFit().opacity(model.showOpenCase ? 0 : 1)
                            art(2).resizable().scaledToFit().opacity(model.showOpenCase ? 1 : 0)
                        }
                        .frame(width: h, height: h)
                        .scaleEffect(docked ? 1 : 0.78)
                        .position(x: w / 2, y: h * (docked ? 0.5 : 0.65))
                        pod(model.left, side: 0, size: geo.size, time: time)
                        pod(model.right, side: 1, size: geo.size, time: time)
                    }
                    .animation(motion, value: model.place(of: model.left))
                    .animation(motion, value: model.place(of: model.right))
                    .animation(motion, value: model.showOpenCase)
                }
            }
            if showLevels && !model.stowed {
                HStack(spacing: 22) {
                    level("L", model.left.battery, model.left.charging)
                    level("Case", model.caseLevel, model.caseCharging)
                    level("R", model.right.battery, model.right.charging)
                }.padding(.horizontal, 10)
            }
        }
        .frame(height: height)
        .accessibilityElement()
        .accessibilityLabel(describe())
    }

    private func pod(_ bud: Bud, side: Int, size: CGSize, time: Double) -> some View {
        let place = model.place(of: bud)
        let worn = place == "wearing", docked = place == "case"
        let caseSize: CGFloat = model.bothDocked ? 1 : 0.78
        let slotY: CGFloat = (model.bothDocked ? 0.5 : 0.65) + caseSize * (model.stem ? -0.05 : 0.1)
        let spread: CGFloat = docked ? size.height / max(1, size.width) * caseSize * 0.18 : worn ? 0.25 : 0.33
        let bob = time == 0 || !worn ? 0 : CGFloat(sin(time * 2 + Double(side))) * 2.5
        return art(side).resizable().scaledToFit()
            .frame(width: size.height, height: size.height)
            .scaleEffect(docked ? caseSize * (model.stem ? 0.32 : 0.34) : worn ? 0.61 : 0.48)
            .opacity(docked ? (model.showOpenCase ? 1 : 0) : place == "unknown" ? 0.45 : place == "idle" ? 0.72 : 1)
            .overlay {
                if showLevels && model.showsSound(bud) {
                    soundWaves(side: side, time: time)
                }
            }
            .position(x: size.width * (0.5 + (side == 0 ? -spread : spread)),
                      y: size.height * (docked ? slotY : worn ? 0.31 : 0.54))
            .offset(y: bob)
    }

    private func soundWaves(side: Int, time: Double) -> some View {
        Canvas { ctx, size in
            let center = CGPoint(x: size.width / 2, y: size.height * (model.stem ? 0.43 : 0.5))
            let direction = side == 0 ? 180.0 : 0.0
            for i in 0..<3 {
                let phase = time == 0 ? 0.5 : (time / 1.15 + Double(i) / 3).truncatingRemainder(dividingBy: 1)
                let distance = time == 0 ? CGFloat(i) / 3 : CGFloat(phase)
                var arc = Path()
                arc.addArc(center: center, radius: size.width * (0.31 + 0.18 * distance),
                           startAngle: .degrees(direction - 20), endAngle: .degrees(direction + 20), clockwise: false)
                ctx.opacity = time == 0 ? 1 - Double(i) * 0.25 : sin(phase * .pi)
                ctx.stroke(arc, with: .color(tint), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            }
        }
        .allowsHitTesting(false)
    }

    private func ribbon(_ time: Double) -> some View {
        Canvas { ctx, size in
            ctx.scaleBy(x: size.width, y: size.height)
            let ink = GraphicsContext.Shading.linearGradient(Gradient(colors: [.blue, tint, .purple, .blue]),
                                                             startPoint: .zero, endPoint: CGPoint(x: 1, y: 0))
            let shift = CGFloat(sin(time * 1.6)) * 0.16
            ctx.opacity = 0.42
            for i in 0...28 {
                let u = CGFloat(i) / 28
                var line = Path()
                line.move(to: CGPoint(x: 0, y: 0.2 + 0.56 * u))
                line.addCurve(to: CGPoint(x: 0.5, y: 0.48), control1: CGPoint(x: 0.2, y: 1.1 - u * 0.76 + shift),
                              control2: CGPoint(x: 0.33, y: 0.25 + u * 0.52))
                line.addCurve(to: CGPoint(x: 1, y: 0.08 + u * 0.5), control1: CGPoint(x: 0.66, y: 0.74 - u - shift),
                              control2: CGPoint(x: 0.78, y: 0.26 + u * 0.64))
                ctx.stroke(line, with: ink, lineWidth: 0.004)
            }
        }
    }

    private func level(_ name: String, _ value: Int, _ charging: Bool) -> some View {
        VStack(spacing: 5) {
            HStack(spacing: 4) {
                Text(name).foregroundStyle(.secondary)
                Text(value < 0 ? "–" : "\(value)%").monospacedDigit()
                if charging { Image(systemName: "bolt.fill").foregroundStyle(.green) }
            }.font(.callout.weight(.medium))
            Capsule().fill(.primary.opacity(0.12)).frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { geo in
                        Capsule().fill(value <= 20 ? Color.red : tint)
                            .frame(width: geo.size.width * CGFloat(max(0, min(value, 100))) / 100)
                    }
                }
        }
    }

    private func describe() -> String {
        func one(_ n: String, _ b: Bud) -> String {
            let where_ = ["wearing": " in ear", "case": " in case", "idle": " out"][model.place(of: b)] ?? ""
            return n + where_ + (b.battery >= 0 ? " \(b.battery)%" : "") + (b.charging ? " charging" : "")
        }
        let label = model.showOpenCase ? "Open case" : "Case"
        return [one("Left", model.left), one("Right", model.right), label + (model.caseLevel >= 0 ? " \(model.caseLevel)%" : "") + (model.caseCharging ? " charging" : "")].joined(separator: ", ")
    }
}
