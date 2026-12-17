import SwiftUI
import Combine

// The Settings window's design kit: one card style, one row style, one radius scale (cards 14, tiles 12, row icons 7,
// chips full), state colours only on outlines (green working, orange attention, grey off), decorative colour only in
// backgrounds.

/// What the Settings window draws from. Setting changes redraw at once; live facts (peers, links, log) redraw at most
/// once a second, and never while a scroll is running (the throttle runs in the default run loop mode, which pauses
/// during scroll tracking). Every page used to observe AppState itself and redrew on every log line, several times a
/// second, which made scrolling stutter (2026-12-01).
final class SettingsFeed: ObservableObject {
    let state: AppState
    private var bag = Set<AnyCancellable>()

    init(_ state: AppState) {
        self.state = state
        state.objectWillChange
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &bag)
        // What the user changes here shows at once.
        let now: [AnyPublisher<Void, Never>] = [
            state.$cfg.map { _ in () }.eraseToAnyPublisher(),
            state.$clipSearch.map { _ in () }.eraseToAnyPublisher(),
            state.$clipPinned.map { _ in () }.eraseToAnyPublisher(),
            state.$clipRecent.map { _ in () }.eraseToAnyPublisher(),
            state.$switchPausedUntil.map { _ in () }.eraseToAnyPublisher(),
            state.$clipPausedUntil.map { _ in () }.eraseToAnyPublisher(),
            state.$detectMessage.map { _ in () }.eraseToAnyPublisher(),
            state.$diagMessage.map { _ in () }.eraseToAnyPublisher(),
            state.$launchAtLogin.map { _ in () }.eraseToAnyPublisher(),
            state.$paired.map { _ in () }.eraseToAnyPublisher(),
        ]
        Publishers.MergeMany(now).sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
    }
}

extension AppState {
    /// A binding to one setting, for views that do not observe AppState directly.
    func setting<T>(_ kp: WritableKeyPath<Config, T>) -> Binding<T> {
        Binding(get: { self.cfg[keyPath: kp] }, set: { self.cfg[keyPath: kp] = $0 })
    }
    func value<T>(_ kp: ReferenceWritableKeyPath<AppState, T>) -> Binding<T> {
        Binding(get: { self[keyPath: kp] }, set: { self[keyPath: kp] = $0 })
    }
}

// MARK: sidebar

/// The sidebar icon: a flat squircle in one solid colour with a white symbol, centred on its own box. No gradient,
/// highlight or shadow (owner's choice, 2026-12-01).
struct SidebarIcon: View {
    let symbol: String
    let color: Color
    var size: CGFloat = 24
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
            .fill(color)
            .frame(width: size, height: size)
            .overlay(
                // One point size for every symbol: SF Symbols are drawn to look the same size at the same point size,
                // which stretching to a box broke (wide glyphs came out small). Centred in the full tile.
                Image(systemName: symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size, alignment: .center)
            )
            .accessibilityHidden(true)
    }
}

extension Color {
    /// This colour blended with another, 0 to 1.
    func mix(_ other: Color, _ amount: Double) -> Color {
        let a = NSColor(self).usingColorSpace(.sRGB) ?? .gray, b = NSColor(other).usingColorSpace(.sRGB) ?? .gray
        func m(_ x: CGFloat, _ y: CGFloat) -> Double { Double(x + (y - x) * CGFloat(amount)) }
        return Color(.sRGB, red: m(a.redComponent, b.redComponent), green: m(a.greenComponent, b.greenComponent),
                     blue: m(a.blueComponent, b.blueComponent), opacity: m(a.alphaComponent, b.alphaComponent))
    }
}

// MARK: page, hero, group, row

/// A Settings page: a centred column that scrolls, with even margins.
struct SettingsPageView<Content: View>: View {
    let content: Content
    init(@ViewBuilder _ content: () -> Content) { self.content = content() }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) { content }
                .padding(.horizontal, 30)
                .padding(.top, 18)
                .padding(.bottom, 34)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
        }
    }
}

/// The card at the top of a page: what the page is about, drawn. Its colour is decoration only.
struct HeroCard<Art: View, Below: View>: View {
    let tint: Color
    let title: String
    let subtitle: String
    let art: Art
    let below: Below
    init(tint: Color, title: String, subtitle: String, @ViewBuilder art: () -> Art, @ViewBuilder below: () -> Below) {
        self.tint = tint; self.title = title; self.subtitle = subtitle; self.art = art(); self.below = below()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 18) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(.system(size: 21, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                art
            }
            below
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(LinearGradient(colors: [tint.opacity(0.06), tint.opacity(0.13), Color.purple.opacity(0.16)], startPoint: .topLeading, endPoint: .bottomTrailing))
        )
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

extension HeroCard where Below == EmptyView {
    init(tint: Color, title: String, subtitle: String, @ViewBuilder art: () -> Art) {
        self.init(tint: tint, title: title, subtitle: subtitle, art: art, below: { EmptyView() })
    }
}

/// A titled group of rows on one card, a hairline between rows, an optional note under it.
struct SGroup<Content: View>: View {
    let title: String?
    let note: String?
    let content: Content
    let headerButton: Button<Text>?
    init(_ title: String? = nil, note: String? = nil, headerButton: Button<Text>? = nil, @ViewBuilder _ content: () -> Content) {
        self.headerButton = headerButton
        self.title = title; self.note = note; self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title {
                HStack {
                    Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).padding(.leading, 4)
                    if let headerButton {
                        Spacer()
                        headerButton.controlSize(.small)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 0) {
                _VariadicView.Tree(RowLayout()) { content }
            }
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
            if let note {
                Text(note).font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Lays the rows of a group out with even padding and a hairline between them.
struct RowLayout: _VariadicView_MultiViewRoot {
    func body(children: _VariadicView.Children) -> some View {
        let last = children.last?.id
        ForEach(children) { child in
            child
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            if child.id != last {
                Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1).padding(.leading, 14)
            }
        }
    }
}

/// A small symbol on a soft colour square, for rows.
struct RowIcon: View {
    let symbol: String
    let color: Color
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(color)
            .frame(width: 28, height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(color.opacity(0.14)))
            .accessibilityHidden(true)
    }
}

/// One row: optional icon, a title with an optional line under it, and a control on the trailing side.
struct SRow<Trailing: View>: View {
    var icon: (String, Color)? = nil
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(spacing: 12) {
            if let icon { RowIcon(symbol: icon.0, color: icon.1) }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            trailing()
        }
    }
}

/// A row with a switch.
struct SToggle: View {
    var icon: (String, Color)? = nil
    let title: String
    var subtitle: String? = nil
    let isOn: Binding<Bool>
    var body: some View {
        SRow(icon: icon, title: title, subtitle: subtitle) {
            Toggle(title, isOn: isOn).toggleStyle(.switch).labelsHidden().controlSize(.small)
        }
    }
}

/// A row with a slider and its value.
struct SSlider: View {
    var icon: (String, Color)? = nil
    let title: String
    let value: Binding<Double>
    let range: ClosedRange<Double>
    let step: Double
    var body: some View {
        SRow(icon: icon, title: title) {
            HStack(spacing: 10) {
                Slider(value: value, in: range, step: step).frame(width: 170).labelsHidden().controlSize(.small)
                    .accessibilityLabel(title)
                Text(SSlider.time(value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary).frame(width: 62, alignment: .trailing)
            }
        }
    }
    static func time(_ v: Double) -> String {
        if v < 60 { return v.truncatingRemainder(dividingBy: 1) == 0 ? "\(Int(v)) s" : String(format: "%.1f s", v) }
        return Int(v) % 60 == 0 ? "\(Int(v) / 60) min" : "\(Int(v) / 60) min \(Int(v) % 60) s"
    }
}

/// A capsule with a state outline: green when working, orange when it needs attention, grey when off.
struct StateChip: View {
    enum Kind { case good, warn, off, neutral }
    let text: String
    var symbol: String? = nil
    let kind: Kind
    var body: some View {
        let c: Color = kind == .good ? .green : kind == .warn ? .orange : kind == .off ? .secondary.opacity(0.5) : .primary.opacity(0.15)
        HStack(spacing: 5) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
            Text(text).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
        }
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.05)))
        .overlay(Capsule().strokeBorder(c, lineWidth: 1.2))
        .accessibilityElement(children: .combine)
    }
}

/// A big selectable tile (pairs, appearance): the chosen one has an accent outline and a light accent background.
struct ChoiceTile<Art: View>: View {
    let title: String
    var subtitle: String? = nil
    let selected: Bool
    var tint: Color = .accentColor
    let action: () -> Void
    @ViewBuilder var art: () -> Art
    @StateObject private var hover = Box(false)
    var body: some View {
        Button(action: action) {
            VStack(spacing: 7) {
                art().frame(height: 44)
                Text(title).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                if let subtitle { Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
            }
            .padding(.vertical, 14).padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(selected ? tint.opacity(0.12) : Color.primary.opacity(hover.value ? 0.07 : 0.035)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(selected ? tint : Color.primary.opacity(0.08), lineWidth: selected ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { h in withAnimation(.easeOut(duration: 0.12)) { hover.value = h } }
        .accessibilityLabel("\(title)\(selected ? ", selected" : "")")
    }
}

// MARK: infographics

/// A battery ring with its level in the middle and a name under it. At 20 % or less the ring turns red.
struct BatteryRing: View {
    let label: String
    let level: Int
    var charging = false
    var tint: Color = .accentColor
    var size: CGFloat = 58
    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.1), lineWidth: 5)
                if level >= 0 {
                    Circle().trim(from: 0, to: CGFloat(level) / 100)
                        .stroke(level <= 20 ? Color.red : tint, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 0) {
                    if charging { Image(systemName: "bolt.fill").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary) }
                    Text(level >= 0 ? "\(level)" : "–").font(.system(size: size * 0.28, weight: .semibold, design: .rounded)).monospacedDigit()
                }
            }
            .frame(width: size, height: size)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) battery \(level >= 0 ? "\(level) percent" : "unknown")\(charging ? ", charging" : "")")
    }
}

/// This Mac in the middle and every other device around it, joined by a line (dashed for Bluetooth LE). A device
/// heard in the last 15 s has a green outline; the one holding the earbuds carries a small earbuds badge.
struct DeviceMap: View {
    struct Node: Identifiable { let id: String; let title: String; let symbol: String; let live: Bool; let holds: Bool; let via: String }
    let center: Node
    let nodes: [Node]
    var tint: Color = .accentColor
    var height: CGFloat = 200

    /// Devices sit in two columns, left and right of this Mac, evenly spaced, so labels never overlap.
    private var rows: Int { max(1, (min(nodes.count, 8) + 1) / 2) }
    private var mapHeight: CGFloat { max(height, CGFloat(rows) * 74 + 20) }

    var body: some View {
        GeometryReader { g in
            let shown = Array(nodes.prefix(8))
            let c = CGPoint(x: g.size.width / 2, y: g.size.height / 2 - 6)
            let colX = min(g.size.width / 2 - 70, 230)
            let pts: [CGPoint] = shown.indices.map { i in
                let left = i % 2 == 1
                let inCol = left ? shown.count / 2 : (shown.count + 1) / 2
                let k = i / 2
                let step = (g.size.height - 40) / CGFloat(max(inCol, 1))
                let y = 20 + step * (CGFloat(k) + 0.5) - 6
                return CGPoint(x: c.x + (left ? -colX : colX), y: y)
            }
            ZStack {
                ForEach(shown.indices, id: \.self) { i in
                    Path { p in p.move(to: c); p.addLine(to: pts[i]) }
                        .stroke(shown[i].live ? tint.opacity(0.5) : Color.primary.opacity(0.12),
                                style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: shown[i].via == "ble" ? [3, 4] : []))
                }
                node(center, big: true).position(c)
                ForEach(shown.indices, id: \.self) { i in node(shown[i], big: false).position(pts[i]) }
            }
        }
        .frame(height: mapHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(center.title) with \(nodes.count) other devices, \(nodes.filter(\.live).count) heard just now")
    }

    private func node(_ n: Node, big: Bool) -> some View {
        let d: CGFloat = big ? 58 : 44
        return VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: n.symbol)
                    .font(.system(size: big ? 22 : 16, weight: .medium))
                    .foregroundStyle(n.live || big ? tint : Color.secondary)
                    .frame(width: d, height: d)
                    .background(Circle().fill(Color(nsColor: .controlBackgroundColor)))
                    .background(Circle().fill(tint.opacity(big ? 0.16 : 0.07)).padding(-6))
                    .overlay(Circle().strokeBorder(n.live ? Color.green : Color.primary.opacity(0.12), lineWidth: n.live ? 2 : 1))
                if n.holds {
                    Image(systemName: "earbuds").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 18, height: 18).background(Circle().fill(tint))
                        .overlay(Circle().strokeBorder(Color(nsColor: .controlBackgroundColor), lineWidth: 2))
                        .offset(x: 4, y: -4)
                }
            }
            Text(n.title).font(.system(size: big ? 12 : 11, weight: big ? .semibold : .regular)).lineLimit(1).fixedSize()
        }
    }
}

/// How a switch is timed, drawn to scale: audio plays here this long, the other device is quiet this long, then the
/// earbuds move; after that comes the wait before another switch.
struct SwitchTimeline: View {
    let play: Double
    let quiet: Double
    let cooldown: Double
    var tint: Color = .accentColor
    var body: some View {
        let mark = 1.6
        let total = max(play + quiet + cooldown + mark, 1)
        GeometryReader { g in
            let w = g.size.width - 9
            HStack(alignment: .top, spacing: 3) {
                seg("Plays here", play, w * play / total, tint)
                seg("Other quiet", quiet, w * quiet / total, tint.opacity(0.5))
                VStack(spacing: 4) {
                    Image(systemName: "earbuds").font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 24, height: 24).background(Circle().fill(tint))
                    Text("Switch").font(.caption2.weight(.semibold))
                }
                .frame(width: w * mark / total).offset(y: -8)
                seg("Wait", cooldown, w * cooldown / total, Color.primary.opacity(0.18))
            }
        }
        .frame(height: 40)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Plays \(SSlider.time(play)), the other device quiet \(SSlider.time(quiet)), then the switch, then \(SSlider.time(cooldown)) before the next")
    }
    private func seg(_ name: String, _ v: Double, _ width: CGFloat, _ c: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Capsule().fill(c).frame(height: 8)
            Text("\(name) \(SSlider.time(v))").font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(width: max(width, 40))
    }
}

/// A 24 hour clock face with the quiet hours drawn as an arc.
struct QuietClock: View {
    let start: Int
    let end: Int
    let on: Bool
    var tint: Color = .indigo
    var body: some View {
        let a = Double(start) / 1440, b = Double(end) / 1440
        let style = StrokeStyle(lineWidth: 7, lineCap: .round)
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: 7)
            if on {
                if b >= a {
                    Circle().trim(from: a, to: b).stroke(tint, style: style).rotationEffect(.degrees(-90))
                } else {
                    Circle().trim(from: a, to: 1).stroke(tint, style: style).rotationEffect(.degrees(-90))
                    Circle().trim(from: 0, to: b).stroke(tint, style: style).rotationEffect(.degrees(-90))
                }
            }
            ForEach([0, 6, 12, 18], id: \.self) { h in
                Text("\(h)").font(.system(size: 8, weight: .medium)).foregroundStyle(.secondary)
                    .offset(y: -24).rotationEffect(.degrees(Double(h) * 15))
            }
            Image(systemName: on ? "moon.zzz.fill" : "moon.zzz").font(.system(size: 14)).foregroundStyle(on ? tint : .secondary)
        }
        .frame(width: 72, height: 72)
        .accessibilityHidden(true)
    }
}

/// Lanes for the links (Bluetooth LE, Wi-Fi), each with its state outline and a short word.
struct LinkLanes: View {
    struct Lane { let name: String; let symbol: String; let on: Bool; let live: Bool; let detail: String }
    let lanes: [Lane]
    var body: some View {
        HStack(spacing: 10) {
            ForEach(lanes.indices, id: \.self) { i in
                let l = lanes[i]
                HStack(spacing: 10) {
                    Image(systemName: l.symbol).font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(l.on ? Color.primary : Color.secondary)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.primary.opacity(0.05)))
                        .overlay(Circle().strokeBorder(!l.on ? Color.secondary.opacity(0.4) : l.live ? Color.green : Color.orange, lineWidth: 1.6))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(l.name).font(.system(size: 12.5, weight: .semibold))
                        Text(l.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(10)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.primary.opacity(0.035)))
                .accessibilityElement(children: .combine)
            }
        }
    }
}
