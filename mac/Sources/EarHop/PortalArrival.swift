import SwiftUI

enum PortalArrivalTiming { static let duration = 0.86 }

struct PortalArrival<Content: View>: View {
    let style: String
    let fromLeft: Bool
    let content: Content
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var opened = false
    @State private var landed = false
    @State private var collapsed = false
    @State private var spin = 0.0

    var body: some View {
        let sign: CGFloat = fromLeft ? 1 : -1
        ZStack {
            if !reduced {
                PortalArt(style: style, spin: spin).scaleEffect(x: sign, y: 1)
                .scaleEffect(opened && !collapsed ? 1 : 0.04)
                .opacity(collapsed ? 0 : 1)
                .offset(x: -sign * (style == "aurora" ? 234 : 184))
                .accessibilityHidden(true)
            }
            content
                .scaleEffect(landed || reduced ? 1 : 0.12)
                .rotationEffect(.degrees(landed || reduced ? 0 : -10 * Double(sign)))
                .opacity(landed || reduced ? 1 : 0)
                .offset(x: sign * (landed || reduced ? 45 : -184))
        }
        .frame(width: 480, height: 300)
        .onAppear {
            guard !reduced else { return }
            withAnimation(.easeOut(duration: 0.19)) { opened = true }
            withAnimation(.linear(duration: 0.9)) { spin = 190 }
            withAnimation(.spring(response: 0.45, dampingFraction: 0.88).delay(0.10)) { landed = true }
            withAnimation(.easeIn(duration: 0.28).delay(0.56)) { collapsed = true }
        }
    }

}

struct Wormhole: View {
    let spin: Double
    var body: some View {
        ZStack {
            Circle().fill(RadialGradient(stops: [
                .init(color: Color(red: 0.02, green: 0.02, blue: 0.11), location: 0.24),
                .init(color: .purple, location: 0.37),
                .init(color: .cyan, location: 0.46),
                .init(color: .blue.opacity(0.58), location: 0.56),
                .init(color: .clear, location: 1)
            ], center: .center, startRadius: 0, endRadius: 150))
            Circle().stroke(.white, lineWidth: 2).frame(width: 137, height: 137)
                .shadow(color: .cyan, radius: 6)
            trails.rotationEffect(.degrees(spin))
            trails.scaleEffect(0.78).rotationEffect(.degrees(-spin))
        }
        .frame(width: 300, height: 300)
        .scaleEffect(x: 0.49, y: 1)
    }

    private var trails: some View {
        Canvas { ctx, _ in
            for i in 0..<30 {
                let a = Double(i) * 137.5
                let radius = CGFloat(32 + i * 3)
                var arc = Path()
                arc.addArc(center: CGPoint(x: 150,y: 150), radius: radius, startAngle: .degrees(a),
                           endAngle: .degrees(a + Double(12 + i % 6 * 7)), clockwise: false)
                ctx.stroke(arc, with: .color(i.isMultiple(of: 3) ? .white : .cyan.opacity(0.75)), lineWidth: 1.25)
                if let point = arc.currentPoint {
                    ctx.fill(Path(ellipseIn: CGRect(x: point.x-2, y: point.y-2, width: 4, height: 4)), with: .color(.white))
                }
            }
        }
    }
}

struct PortalArt: View, Animatable {
    let style: String
    var spin: Double
    var animatableData: Double {
        get { spin }
        set { spin = newValue }
    }

    var body: some View {
        if style == "vortex" {
            Wormhole(spin: spin)
        } else {
            Canvas { ctx, _ in
                ctx.translateBy(x: 150, y: 150)
                let phase = spin / 360
                if style == "aurora" {
                    let angle = phase * 2 * .pi
                    ctx.scaleBy(x: 0.72, y: 1)
                    let colors: [Color] = [.cyan, .blue, .pink, .purple]
                    for (i, color) in colors.enumerated() {
                        let a = angle + Double(i) * .pi / 2
                        let center = CGPoint(x: 12 + 16*cos(a), y: 44*sin(a))
                        let light = Gradient(colors: [color.opacity(0.86), color.opacity(0.45), color.opacity(0)])
                        ctx.fill(Path(CGRect(x:-150,y:-150,width:300,height:300)),
                                 with: .radialGradient(light, center: center, startRadius: 0, endRadius: 105))
                    }
                    let core = Gradient(colors: [.white.opacity(0.96), .cyan.opacity(0.5), .clear])
                    ctx.fill(Path(CGRect(x:-120,y:-120,width:240,height:240)),
                             with: .radialGradient(core, center: .zero, startRadius: 0, endRadius: 90 + 8*sin(angle)))
                    return
                }
                if style == "ripple" {
                    for i in 0..<4 {
                        let t = (phase + Double(i)/4).truncatingRemainder(dividingBy: 1)
                        let r = 36 + 108*t
                        let oval = CGRect(x: -r*0.56, y: -r, width: r*1.12, height: r*2)
                        ctx.stroke(Path(ellipseIn: oval), with: .color(.mint.opacity(sin(.pi*t))), lineWidth: 4-3*t)
                    }
                    return
                }
                let colors: [Color] = [.yellow, .orange, .pink, .purple, .indigo]
                var rim = ctx
                rim.scaleBy(x: 0.48, y: 1)
                rim.fill(Path(ellipseIn: CGRect(x: -150, y: -150, width: 300, height: 300)),
                         with: .radialGradient(Gradient(colors: [.black, .indigo, .purple.opacity(0)]),
                                               center: .zero, startRadius: 50, endRadius: 150))
                for (i, color) in colors.enumerated() {
                    let r = 74 + Double(i)*10 + sin(phase*2 * .pi)*3
                    rim.stroke(Path(ellipseIn: CGRect(x: -r, y: -r, width: r*2, height: r*2)),
                               with: .color(color), lineWidth: 11)
                }
                for i in 0..<14 {
                    let t = (phase + Double(i)*0.618).truncatingRemainder(dividingBy: 1)
                    let x = 42 + 65*t, y = Double(i*73 % 240)-120
                    var star = Path()
                    star.move(to: CGPoint(x: x-2,y: y)); star.addLine(to: CGPoint(x: x+2,y: y))
                    star.move(to: CGPoint(x: x,y: y-3)); star.addLine(to: CGPoint(x: x,y: y+3))
                    ctx.stroke(star, with: .color(.white.opacity(sin(.pi*t))), lineWidth: 1.4)
                }
                ctx.translateBy(x: 79 + 9*sin(phase*2 * .pi), y: -66 + 9*cos(phase*2 * .pi))
                ctx.rotate(by: .degrees(-18))
                ctx.fill(Path(ellipseIn: CGRect(x:-10,y:-10,width:20,height:20)),
                         with: .linearGradient(Gradient(colors:[.orange,.pink,.purple]),
                                               startPoint: CGPoint(x:0,y:-10), endPoint: CGPoint(x:0,y:10)))
                ctx.stroke(Path(ellipseIn: CGRect(x:-17,y:-4,width:34,height:8)), with: .color(.yellow), lineWidth: 2)
            }.frame(width: 300, height: 300)
        }
    }
}
