import SwiftUI

/// Liquid Glass on macOS 26 and later, regular material before that.
extension View {
    @ViewBuilder
    func glassCard(cornerRadius: CGFloat = 18) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self.background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    @ViewBuilder
    func glassCapsule(tint: Color? = nil) -> some View {
        if #available(macOS 26.0, *) {
            self.glassEffect(tint.map { .regular.tint($0.opacity(0.35)) } ?? .regular, in: .capsule)
        } else {
            self.background(tint?.opacity(0.25) ?? Color.clear, in: Capsule())
                .background(.regularMaterial, in: Capsule())
        }
    }
}

struct GlassButtonStyle: ViewModifier {
    var prominent = false
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        }
    }
}

extension View {
    func glassButton(prominent: Bool = false) -> some View { modifier(GlassButtonStyle(prominent: prominent)) }
}

/// Wraps glass children so they blend, on macOS 26 and later.
struct GlassGroup<Content: View>: View {
    let content: Content
    init(@ViewBuilder _ content: () -> Content) { self.content = content() }
    var body: some View {
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 12) { content }
        } else {
            content
        }
    }
}

/// A single glass lens over a material track. Keep the labels above the optical layer for sharp text.
struct GlassSegments<Value: Hashable, Segment: View>: View {
    let title: String
    let options: [Value]
    @Binding var selection: Value
    var height: CGFloat = 30
    @ViewBuilder var segment: (Value) -> Segment

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @GestureState private var translation: CGFloat? = nil

    var body: some View {
        GeometryReader { geometry in
            let inset: CGFloat = 4
            let width = max(0, geometry.size.width - inset * 2) / CGFloat(options.count)
            let travel = width * CGFloat(options.count - 1)
            let selected = options.firstIndex(of: selection)

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.quaternary.opacity(0.8))
                    .background {
                        if reduceTransparency {
                            Capsule().fill(Color(nsColor: .controlBackgroundColor))
                        } else {
                            Capsule().fill(.regularMaterial)
                        }
                    }
                    .overlay(Capsule().strokeBorder(.primary.opacity(0.15)))
                if let selected {
                    GlassGroup { lens }
                        .frame(width: width, height: height - inset * 2)
                        .offset(x: inset + min(travel, max(0, width * CGFloat(selected) + (translation ?? 0))))
                        .animation(reduceMotion || translation != nil ? nil : .spring(response: 0.28, dampingFraction: 0.83),
                                   value: selected)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay {
                HStack(spacing: 0) {
                    ForEach(options, id: \.self) { option in
                        Button { if selection != option { selection = option } } label: {
                            segment(option)
                                .font(.caption.weight(option == selection ? .bold : .medium))
                                .foregroundStyle(option == selection ? .primary : .secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .frame(width: width, height: height)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(option == selection ? .isSelected : [])
                        .onMoveCommand { direction in
                            let index = options.firstIndex(of: selection) ?? options.firstIndex(of: option) ?? 0
                            switch direction {
                            case .left where index > 0: selection = options[index - 1]
                            case .right where index < options.count - 1: selection = options[index + 1]
                            default: break
                            }
                        }
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .updating($translation) { value, delta, _ in
                            guard let selected, startRange(selected, width: width).contains(value.startLocation.x) else { return }
                            delta = value.translation.width
                        }
                        .onEnded { value in
                            guard let selected, width > 0, startRange(selected, width: width).contains(value.startLocation.x) else { return }
                            let destination = min(travel, max(0, width * CGFloat(selected) + value.translation.width))
                            let option = options[Int((destination / width).rounded())]
                            if selection != option { selection = option }
                        }
                )
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private func startRange(_ selected: Int, width: CGFloat) -> Range<CGFloat> {
        let start = CGFloat(selected) * width
        return start ..< start + width
    }

    private var lens: some View {
        Color.clear
            .background {
                if reduceTransparency || contrast == .increased {
                    Capsule().fill(Color(nsColor: .selectedControlColor))
                } else {
                    Capsule().fill(.primary.opacity(0.12)).glassCapsule(tint: .accentColor)
                }
            }
            .overlay(Capsule().strokeBorder(.primary.opacity(contrast == .increased ? 0.85 : 0.34)))
    }
}
