import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers

func transferPreview(_ file: URL) -> NSImage {
    if UTType(filenameExtension: file.pathExtension)?.conforms(to: .image) == true,
       let source = CGImageSourceCreateWithURL(file as CFURL, nil),
       let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
           kCGImageSourceCreateThumbnailFromImageAlways: true,
           kCGImageSourceCreateThumbnailWithTransform: true,
           kCGImageSourceThumbnailMaxPixelSize: 288
       ] as CFDictionary) {
        return NSImage(cgImage: thumb, size: .zero)
    }
    return NSWorkspace.shared.icon(forFile: file.path)
}

private final class ArrivalHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct ArrivalTimer: View {
    static let duration = 3.0
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var elapsed = false

    var body: some View {
        if !reduced {
            Capsule().fill(Color.accentColor)
                .frame(height: 2)
                .scaleEffect(x: elapsed ? 0 : 1, anchor: .leading)
                .padding(.horizontal,24).padding(.bottom,8)
                .accessibilityHidden(true)
                .onAppear { withAnimation(.linear(duration: Self.duration)) { elapsed = true } }
        }
    }
}


struct EdgeRoute {
    private(set) var entersFromLeft: Bool
    let height: Double
    init?(_ value: String) {
        let parts = value.split(separator:":",omittingEmptySubsequences:false)
        guard parts.count == 3, parts[0] == "edge", ["L","R"].contains(parts[1]),
              let y = Double(parts[2]), (0...1).contains(y) else { return nil }
        entersFromLeft = parts[1] == "R"
        height = y
    }
    func sendingSide() -> EdgeRoute {
        var result = self
        result.entersFromLeft.toggle()
        return result
    }
    func arrivalY(in area: CGRect, height: CGFloat) -> CGFloat {
        min(area.maxY-height-12,max(area.minY+12,area.maxY-self.height*area.height-height/2))
    }
}

private struct PortalProgress: View {
    @ObservedObject var queue: FileQueue
    let id: String
    let peer: String
    let cancel: () -> Void

    var body: some View {
        if let file = queue.rows.first(where: { $0.id == id }), let fraction = file.fraction {
            let direction = file.incoming ? "Receiving from" : "Sending to"
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("\(direction) \(peer)").lineLimit(1)
                        Spacer(minLength: 4)
                        Text("\(Int(fraction * 100))%").monospacedDigit().fixedSize()
                    }.font(.subheadline.weight(.semibold))
                    Text(file.name).lineLimit(1).truncationMode(.middle)
                    ProgressView(value: fraction).accessibilityLabel("\(direction) \(peer), \(file.name)")
                    Text(queue.rates[id]?.label(size: file.size) ?? "Finishing…")
                        .font(.callout.monospacedDigit()).foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                Button("Cancel", action: cancel)
                    .glassButton(prominent: true).controlSize(.large).fixedSize()
                    .accessibilityLabel("Cancel transfer of \(file.name)")
            }
            .padding(.horizontal, 20).frame(width: 330, height: 100)
            .glassCard(cornerRadius: 26).environment(\.controlActiveState, .key)
        }
    }
}

final class EdgeArrival {
    var style = "orbit"
    private var progressID: String?

    func progress(_ route: EdgeRoute, peer: String, id: String, queue: FileQueue) {
        guard progressID == nil, panel?.isVisible != true else { return }
        show(route, peer: peer, id: id, queue: queue)
    }

    func endProgress(_ id: String) {
        if progressID == id { hide() }
    }

    private var panel: NSPanel?
    private var dismiss: DispatchWorkItem?
    private var reveal: DispatchWorkItem?
    var cancel: ((String) -> Void)?
    var copy: ((String) -> Void)?

    func hide() {
        progressID = nil
        reveal?.cancel()
        dismiss?.cancel()
        panel?.orderOut(nil)
    }

    private func useItem(_ url: URL?, _ value: String?) {
        if let url { Notifier.openFile(url) }
        else if let value { copy?(value) }
        hide()
    }

    func show(_ header: EdgeRoute, peer: String, url: URL? = nil, value: String? = nil, id: String? = nil, queue: FileQueue? = nil) {
        guard let area = NSScreen.main?.visibleFrame else { return }
        let finishing = id != nil && progressID == id && queue == nil
        hide()
        if queue != nil { progressID = id }
        let height: CGFloat = 100
        let target = NSRect(x: header.entersFromLeft ? area.minX : area.maxX - 480,
                            y: header.arrivalY(in: area, height: height) - (300-height)/2, width: 480, height: 300)
        let window = panel ?? NSPanel(contentRect: target, styleMask: [.borderless,.nonactivatingPanel],
                                     backing: .buffered, defer: false)
        panel = window
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.hidesOnDeactivate = false
        window.canHide = false
        window.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
        window.hasShadow = false
        let thumbnail = url.map(transferPreview)
        @ViewBuilder func card(actions: Bool) -> some View {
            if let queue, let id {
                PortalProgress(queue: queue, id: id, peer: peer) { [weak self] in self?.cancel?(id) }
            } else {
                readyCard(actions: actions)
            }
        }
        func readyCard(actions: Bool) -> some View {
            HStack(spacing: 12) {
                if let thumbnail {
                    Image(nsImage: thumbnail).resizable().scaledToFit().frame(width: 56, height: 56)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                } else {
                    Image(systemName: "text.quote").font(.title2).foregroundStyle(Color.accentColor)
                        .frame(width: 40,height: 40).background(Color.accentColor.opacity(0.12),in: Circle())
                }
                VStack(alignment: .leading,spacing: 4) {
                    Text((url != nil ? "File from " : "Text from ") + peer).lineLimit(1)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary.opacity(0.82))
                    Text(value ?? url?.lastPathComponent ?? "")
                        .lineLimit(2).truncationMode(value == nil ? .middle : .tail)
                }.frame(maxWidth:.infinity,alignment:.leading)
                    Button(url == nil ? "Copy" : "Open") { [weak self] in self?.useItem(url, value) }
                        .glassButton(prominent:true).controlSize(.large).fixedSize()
                        .disabled(!actions).accessibilityHidden(!actions)

            }.padding(.horizontal,16).frame(width:330,height:height)
                .glassCard(cornerRadius:26).environment(\.controlActiveState, .key)
                .overlay(alignment:.bottom) { if actions { ArrivalTimer() } }
        }
        if !finishing {
            window.setFrame(target,display:false)
            window.contentView = NSHostingView(rootView: PortalArrival(style: style, fromLeft: header.entersFromLeft, content: card(actions: false)))
            window.orderFrontRegardless()
        }
        // Limit pointer interception to the settled card, leaving the portal area click-through.
        let settled = NSRect(x: target.minX + (header.entersFromLeft ? 120 : 30),
                             y: target.midY-height/2, width: 330, height: height)
        let interactive = card(actions: true)
        let task = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window else { return }
            window.setFrame(settled, display: false)
            window.contentView = ArrivalHost(rootView: interactive)
            window.hasShadow = true
            if finishing { window.orderFrontRegardless() }
            window.ignoresMouseEvents = false
            guard queue == nil else { return }
            let hide = DispatchWorkItem { window.orderOut(nil) }
            self.dismiss = hide
            DispatchQueue.main.asyncAfter(deadline: .now()+ArrivalTimer.duration, execute: hide)
        }
        reveal = task
        let edgeDelay = finishing || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : PortalArrivalTiming.duration
        DispatchQueue.main.asyncAfter(deadline:.now()+edgeDelay,execute:task)
    }
}
