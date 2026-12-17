import SwiftUI

enum OutgoingItem { case file(URL), text(String) }

private final class EdgeGlow: ObservableObject {
    @Published var intensity = 0.0
    @Published var absorbing = false
}

private struct DropPortal: View {
    @ObservedObject var glow: EdgeGlow
    let style: String
    let right: Bool
    let peer: String
    @Environment(\.accessibilityReduceMotion) private var reduced
    @State private var spin = 0.0
    var body: some View {
        ZStack {
            PortalArt(style: style, spin: spin)
                .scaleEffect(x: right ? -1 : 1, y: 1)
                .scaleEffect(glow.absorbing ? 1.2 : 1)
                .opacity(glow.absorbing ? 0 : style == "aurora" && !reduced ? 0.48 + 0.52*glow.intensity : 1)
                .animation(.easeOut(duration: 0.09), value: glow.intensity)
                .animation(.easeOut(duration: 0.18), value: glow.absorbing)
                .offset(x: right ? 52 : -52)
                .accessibilityHidden(true)
            Label(DeviceName.pretty(peer), systemImage: DeviceName.kind(peer).symbol).font(.headline).lineLimit(1).minimumScaleFactor(0.7).frame(maxWidth:84)
                .padding(10).background(.regularMaterial,in: Capsule())
                .offset(x: right ? -14 : 14)
        }.frame(width: 120,height: 300)
        .onAppear {
            if !reduced {
                withAnimation(.linear(duration: 1.8).repeatForever(autoreverses: false)) { spin = 360 }
            }
        }
    }
}

private final class DropView: NSView {
    let glow = EdgeGlow()
    var right = false
    var dropped: (([OutgoingItem]) -> Bool)?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        DropEdges.operation(sender.draggingSourceOperationMask)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let board = sender.draggingPasteboard
        let items: [OutgoingItem]
        if board.types?.contains(.fileURL) == true {
            guard let files = board.readObjects(forClasses:[NSURL.self],
                    options:[.urlReadingFileURLsOnly:true]) as? [URL], !files.isEmpty else { return false }
            items = files.map(OutgoingItem.file)
        } else if let text = board.string(forType:.string), !text.isEmpty {
            items = [.text(text)]
        } else { return false }
        guard dropped?(items) == true else { return false }
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            if glow.intensity > 0 { glow.absorbing = true }
            sender.animatesToDestination = true
            let target = NSRect(x:right ? bounds.width-14 : 2,y:bounds.midY-6,width:12,height:12)
            sender.enumerateDraggingItems(options:[],for:self,classes:[NSURL.self,NSString.self],searchOptions:[:]) { item,_,_ in
                item.draggingFrame = target
            }
        }
        return true
    }
}

final class DropEdges {
    // Finder and TextEdit can advertise only .generic for normal external drags.
    static func operation(_ mask: NSDragOperation) -> NSDragOperation {
        if mask.contains(.copy) { return .copy }
        return mask.contains(.generic) ? .generic : []
    }

    var peers: [String] = [] {
        didSet {
            if peers.isEmpty { panels.forEach { $0.orderOut(nil) } }
        }
    }
    var style = "orbit"
    private var displayedStyle = ""
    private var displayed: [String] = []
    private let send: ([OutgoingItem], String, Bool, Double) -> Bool
    private let types: [NSPasteboard.PasteboardType] = [.fileURL,.string]
    private var panels: [NSPanel] = []
    private let board = NSPasteboard(name:.drag)
    private var lastDrag = 0
    private var released = 0

    init(send: @escaping ([OutgoingItem], String, Bool, Double) -> Bool) {
        self.send = send
        lastDrag = board.changeCount
        RunLoop.main.add(Timer(timeInterval:0.05,repeats:true) { [weak self] _ in self?.track() },forMode:.common)
    }

    private func prepare() {
        guard displayed != peers || displayedStyle != style else { return }
        displayedStyle = style
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        displayed = peers
        for peer in displayed {
            for right in [false,true] {
                let frame = NSRect(x:0,y:0,width:120,height:300)
                let panel = NSPanel(contentRect:frame,styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
                panel.level = .floating
                panel.isOpaque = false
                panel.backgroundColor = .clear
                panel.hidesOnDeactivate = false
                panel.canHide = false // Login items can launch hidden before the first drag.
                panel.hasShadow = false
                panel.collectionBehavior = [.canJoinAllSpaces,.fullScreenAuxiliary]
                let view = DropView(frame:frame)
                view.right = right
                let portal = NSHostingView(rootView:DropPortal(glow:view.glow,style:style,right:right,peer:peer))
                portal.frame = frame
                view.addSubview(portal)
                view.registerForDraggedTypes(types)
                view.dropped = { [weak self, weak panel] items in
                    guard let self, let area = panel?.screen?.frame else { return false }
                    return self.send(items,peer,right,min(1,max(0,(area.maxY-NSEvent.mouseLocation.y)/area.height)))
                }
                panel.contentView = view
                panels.append(panel)
            }
        }
    }

    private func track() {
        guard !peers.isEmpty else { lastDrag = board.changeCount; return }
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            lastDrag = board.changeCount
            guard panels.first?.isVisible == true else { return }
            released += 1
            if released >= 4 { panels.forEach { $0.orderOut(nil) } }
            return
        }
        released = 0
        if board.changeCount != lastDrag {
            lastDrag = board.changeCount
            guard board.availableType(from:types) != nil else {
                panels.forEach { $0.orderOut(nil) }
                return
            }
            prepare()
        } else if panels.first?.isVisible != true { return }
        let point = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where:{ $0.frame.contains(point) }) else { return }
        for (index,panel) in panels.enumerated() {
            let x = index % 2 == 0 ? screen.frame.minX : screen.frame.maxX - 120
            let area = screen.visibleFrame
            let slot = area.height / CGFloat(displayed.count)
            let height = min(300, slot)
            let y = displayed.count == 1 ? max(area.minY+50,min(point.y,area.maxY-50))
                : area.maxY - (CGFloat(index / 2) + 0.5) * slot
            if panel.frame.height != height {
                panel.setContentSize(NSSize(width:120, height:height))
                panel.contentView?.subviews.first?.setFrameOrigin(NSPoint(x:0,y:(height-300)/2))
            }
            if displayedStyle == "aurora", let view = panel.contentView as? DropView {
                if !panel.isVisible { view.glow.absorbing = false }
                let distance = abs(point.x - (view.right ? screen.frame.maxX : screen.frame.minX))
                let level = abs(point.y-y) <= height/2 ? max(0, 1-distance/240) : 0
                if view.glow.intensity != level { view.glow.intensity = level }
            }
            panel.setFrameOrigin(NSPoint(x:x,y:y-height/2))
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }
}
