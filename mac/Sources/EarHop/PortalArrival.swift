import SwiftUI

enum PortalArrivalTiming { static let duration = 0.86 }

struct PortalArrival<Content: View>: View {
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
                Wormhole(spin: spin)
                .scaleEffect(opened && !collapsed ? 1 : 0.04)
                .opacity(collapsed ? 0 : 1)
                .offset(x: -sign * 184)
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
