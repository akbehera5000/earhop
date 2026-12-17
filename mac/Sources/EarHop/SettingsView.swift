import SwiftUI
import CoreBluetooth
import UniformTypeIdentifiers

/// The Settings pages, in groups. Every setting lives on exactly one page.
enum SettingsPage: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case earbuds = "Earbuds", switching = "Switching", devices = "Devices"
    case playback = "Playback", clipboard = "Clipboard", transfers = "Transfers"
    case notifications = "Notifications"
    case pairing = "Pairing", connection = "Connection"
    case general = "General", activity = "Activity"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2.fill"
        case .earbuds: return "earbuds"
        case .switching: return "arrow.triangle.swap"
        case .devices: return "laptopcomputer.and.iphone"
        case .playback: return "playpause.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .transfers: return "arrow.up.arrow.down"
        case .notifications: return "bell.badge.fill"
        case .pairing: return "qrcode"
        case .connection: return "antenna.radiowaves.left.and.right"
        case .general: return "gearshape.fill"
        case .activity: return "waveform.path.ecg"
        }
    }
    /// The sidebar tile colour, one calm palette. Decoration only.
    var tile: Color {
        switch self {
        case .overview: return Color(red: 0.16, green: 0.47, blue: 0.96)
        case .earbuds: return Color(red: 0.90, green: 0.30, blue: 0.56)
        case .switching: return Color(red: 0.97, green: 0.55, blue: 0.13)
        case .devices: return Color(red: 0.08, green: 0.60, blue: 0.90)
        case .playback: return .indigo
        case .transfers: return .blue
        case .clipboard: return Color(red: 0.09, green: 0.66, blue: 0.58)
        case .notifications: return Color(red: 0.94, green: 0.27, blue: 0.29)
        case .pairing: return Color(red: 0.20, green: 0.68, blue: 0.38)
        case .connection: return Color(red: 0.31, green: 0.40, blue: 0.90)
        case .general: return Color(red: 0.50, green: 0.52, blue: 0.56)
        case .activity: return Color(red: 0.93, green: 0.64, blue: 0.10)
        }
    }
    static let groups: [(title: String, pages: [SettingsPage])] = [
        ("", [.overview]),
        ("Earbuds and audio", [.earbuds, .switching, .playback]),
        ("Sharing", [.clipboard, .transfers]),
        ("Linked devices", [.devices, .pairing, .connection]),
        ("App", [.general, .notifications, .activity])
    ]
}

/// Tiny observable box, used instead of @State (the SwiftUI macro plugin needs full Xcode).
final class Box<T>: ObservableObject {
    @Published var value: T
    init(_ v: T) { value = v }
}

struct SettingsView: View {
    let state: AppState
    @StateObject private var feed: SettingsFeed
    @StateObject private var pageBox = Box<SettingsPage?>(.overview)

    init(state: AppState) {
        self.state = state
        _feed = StateObject(wrappedValue: SettingsFeed(state))
    }

    private var page: Binding<SettingsPage?> {
        Binding(get: { pageBox.value }, set: { pageBox.value = $0; state.onSettingsPage?($0 ?? .overview) })
    }

    var body: some View {
        NavigationSplitView {
            List(selection: page) {
                ForEach(SettingsPage.groups, id: \.title) { group in
                    Section {
                        ForEach(group.pages) { p in
                            // A plain row, not a Label: the sidebar's icon slot clipped the tile and resized its symbol.
                            HStack(spacing: 9) {
                                SidebarIcon(symbol: p.symbol, color: p.tile)
                                Text(p.rawValue)
                            }
                            .padding(.vertical, 3)
                            .tag(p)
                        }
                    } header: {
                        if !group.title.isEmpty { Text(group.title) }
                    }
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 200, ideal: 214, max: 260)
        } detail: {
            VStack(spacing: 0) {
                if state.needsRestart { RestartBanner(state: state) }
                pageView(page.wrappedValue ?? .overview)
            }
            .navigationTitle((page.wrappedValue ?? .overview).rawValue)
        }
        .frame(minWidth: 820, minHeight: 560)
        .tint(state.cfg.accentColor)
        .accentColor(state.cfg.accentColor)
        .onAppear { if let p = state.settingsPageRequest { page.wrappedValue = p; state.settingsPageRequest = nil } }
        .onReceive(state.$settingsPageRequest) { p in if let p { page.wrappedValue = p; state.settingsPageRequest = nil } }
    }

    @ViewBuilder private func pageView(_ p: SettingsPage) -> some View {
        switch p {
        case .overview: OverviewPage(feed: feed)
        case .earbuds: EarbudsPage(feed: feed)
        case .switching: SwitchingPage(feed: feed)
        case .playback: PlaybackPage(feed: feed)
        case .devices: DevicesPage(feed: feed)
        case .clipboard: ClipboardPage(feed: feed)
        case .transfers: TransfersPage(feed: feed)
        case .notifications: NotificationsPage(feed: feed)
        case .pairing: PairingPage(feed: feed)
        case .connection: ConnectionPage(feed: feed)
        case .general: GeneralPage(feed: feed)
        case .activity: ActivityPage(feed: feed)
        }
    }
}

private struct RestartBanner: View {
    let state: AppState
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "arrow.clockwise.circle.fill").foregroundStyle(.orange)
            Text("Some changes apply after a restart.")
            Spacer()
            Button("Restart EarHop") { state.onRestart?() }.buttonStyle(.borderedProminent).controlSize(.small)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.orange.opacity(0.6)))
        .padding(.horizontal, 30).padding(.top, 14)
    }
}

/// Facts several pages draw.
private enum Facts {
    /// Battery of the active pair: from this Mac when connected here, else what the holding device shares.
    static func battery(_ s: AppState) -> (l: Int, r: Int, c: Int, cl: Bool, cr: Bool, cc: Bool) {
        if s.cfg.isBuds, s.budsConnected, s.owner {
            let b = s.buds
            return (s.budsBatteryLive ? b.battL : -1, s.budsBatteryLive ? b.battR : -1, s.budsCaseLevel,
                    s.budsBatteryLive && b.chargeL, s.budsBatteryLive && b.chargeR, s.budsBatteryLive && b.caseLive && b.chargeCase)
        }
        if s.cfg.isBuds {
            if let r = s.displayedRemoteBattery { return (r.l, r.r, r.c, r.cl, r.cr, r.cc) }
            return (-1, -1, -1, false, false, false)
        }
        let l = s.airPodsBatteryPart(left: true), r = s.airPodsBatteryPart(left: false)
        return (l?.level ?? -1, r?.level ?? -1, s.caseBattery ?? -1, l?.charging == true, r?.charging == true, s.airPodsCaseCharging)
    }

    static func whereNow(_ s: AppState) -> String {
        if s.owner { return "Connected to this Mac" }
        if let h = s.holder { return "Connected to \(DeviceName.pretty(h))" }
        return "Not connected right now"
    }

    /// Every other device: the priority list first (in its order), then the others by name.
    static func names(_ s: AppState) -> [String] {
        let me = s.cfg.deviceName
        var all: [String] = []
        for n in s.cfg.priority + NameBook.shared.all + s.peers.map(\.name) + s.cfg.knownDevices where n != me && !all.contains(n) {
            all.append(n)
        }
        let ranked = s.cfg.priority.filter { all.contains($0) }
        return ranked + all.filter { !ranked.contains($0) }.sorted()
    }

    static func map(_ s: AppState) -> (DeviceMap.Node, [DeviceMap.Node]) {
        let me = DeviceMap.Node(id: s.cfg.deviceName, title: DeviceName.pretty(s.cfg.deviceName), symbol: DeviceKind.mac.symbol,
                                live: false, holds: s.owner, via: "")
        let others = names(s).map { n -> DeviceMap.Node in
            let p = s.peers.first { $0.name == n }
            return DeviceMap.Node(id: n, title: DeviceName.pretty(n), symbol: DeviceName.symbol(n), live: (p?.age ?? 99) < 15,
                                  holds: p?.owner ?? false, via: p?.via ?? "")
        }
        return (me, others)
    }

    static func ago(_ d: Date) -> String {
        let s = Int(Date().timeIntervalSince(d))
        return s < 60 ? "\(s) s ago" : s < 3600 ? "\(s / 60) min ago" : d.formatted(date: .abbreviated, time: .shortened)
    }
}

extension String { var nonEmpty: String? { isEmpty ? nil : self } }

// MARK: Overview

private struct OverviewPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    var body: some View {
        let b = Facts.battery(state)
        let tint = state.cfg.accentColor
        let m = Facts.map(state)
        SettingsPageView {
            HeroCard(tint: tint, title: state.cfg.earbudsName, subtitle: Facts.whereNow(state)) {
                HStack(spacing: 16) {
                    BatteryRing(label: "Left", level: b.l, charging: b.cl, tint: tint)
                    BatteryRing(label: "Right", level: b.r, charging: b.cr, tint: tint)
                    BatteryRing(label: "Case", level: b.c, charging: b.cc, tint: tint)
                }
            } below: {
                HStack(spacing: 8) {
                    StateChip(text: state.phase.label, symbol: "waveform", kind: state.owner ? .good : .neutral)
                    StateChip(text: state.cfg.autoSwitch ? (state.switchPaused ? "Switching paused" : "Switching on") : "Switching off",
                              symbol: "arrow.triangle.swap", kind: !state.cfg.autoSwitch ? .off : state.switchPaused ? .warn : .good)
                    StateChip(text: state.cfg.clipSync ? "Clipboard on" : "Clipboard off", symbol: "doc.on.clipboard",
                              kind: state.cfg.clipSync ? (state.clipPaused ? .warn : .good) : .off)
                    if state.safeMode { StateChip(text: "Safe mode", symbol: "exclamationmark.triangle", kind: .warn) }
                }
            }
            SGroup("Your devices", note: m.1.isEmpty ? "Pair a phone or tablet on the Pairing page." : "Green rings were heard in the last 15 s. Dashed lines are Bluetooth LE, solid ones Wi-Fi.") {
                DeviceMap(center: m.0, nodes: m.1, tint: tint).padding(.vertical, 6)
            }
            SGroup("Quick controls") {
                SToggle(icon: ("arrow.triangle.swap", SettingsPage.switching.tile), title: "Switch the earbuds automatically",
                        subtitle: state.holdReason.map { "Not switching now: \($0)" }, isOn: state.setting(\.autoSwitch))
                SRow(icon: ("pause.circle", SettingsPage.switching.tile), title: "Pause switching",
                     subtitle: state.switchPaused ? "Until \(state.switchPausedUntil.formatted(date: .omitted, time: .shortened))" : nil) {
                    SwitchPauseButtons(state: state)
                }
                SToggle(icon: ("doc.on.clipboard", SettingsPage.clipboard.tile), title: "Sync the clipboard", isOn: state.setting(\.clipSync))
            }
            if let f = state.lastFailure {
                SGroup("Needs attention") {
                    SRow(icon: ("exclamationmark.triangle.fill", .orange), title: "Last switch failed", subtitle: f) {
                        if state.safeMode { Button("Resume Switching") { state.onClearSafe?() } }
                    }
                }
            }
        }
    }
}

private struct SwitchPauseButtons: View {
    let state: AppState
    var body: some View {
        HStack(spacing: 6) {
            if state.switchPaused {
                Button("Resume") { state.switchPausedUntil = .distantPast; state.onSwitchPause?(.distantPast) }
            } else {
                Button("15 min") { pause(15) }
                Button("1 hour") { pause(60) }
            }
        }
        .controlSize(.small)
        .disabled(!state.cfg.autoSwitch)
    }
    private func pause(_ minutes: Int) {
        let until = Date().addingTimeInterval(Double(minutes) * 60)
        state.switchPausedUntil = until
        state.onSwitchPause?(until)
    }
}

// MARK: Earbuds

private struct EarbudsPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    private var modelsText: Binding<String> {
        Binding(get: { state.cfg.models.map { String($0, radix: 16) }.joined(separator: ", ") }, set: { text in
            let parsed = text.split(whereSeparator: { ", ".contains($0) }).compactMap { Int($0, radix: 16) }
            if !parsed.isEmpty { state.cfg.models = parsed }
        })
    }
    private func word(_ p: String, _ charging: Bool) -> String {
        switch p { case "wearing": return "In your ear"; case "idle": return "Out"; case "case": return charging ? "Charging in the case" : "In the case"; case "disconnected": return "Off"; default: return "Unknown" }
    }

    var body: some View {
        let c = state.cfg
        let tint = c.accentColor
        let b = Facts.battery(state)
        SettingsPageView {
            HeroCard(tint: tint, title: c.earbudsName, subtitle: Facts.whereNow(state)) {
                BudsPicture(model: state.budsModel, tint: tint, height: 90, active: false, showLevels: false)
                    .frame(width: 148).accessibilityHidden(true)
            } below: {
                EarbudsPicker(state: state)
                let missing = [c.airpodsAddress.isEmpty ? "AirPods" : nil, c.budsAddress.isEmpty ? "Galaxy Buds" : nil]
                    .compactMap { $0 }
                if !missing.isEmpty {
                    Text("Set up: \(missing.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
                }
                Text("Your choice syncs across linked devices. Automatic follows the pair in use.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            SGroup(c.isBuds ? "Battery" : "AirPods status", note: c.isBuds ? state.budsBatteryNote
                   : state.airPodsBatteryNote) {
                if !c.isBuds {
                    SRow(icon: ("speaker.wave.2", tint), title: "Audio route", subtitle: state.airPodsRouteText) { EmptyView() }
                    if let mode = state.remoteAirPodsModeNote {
                        SRow(icon: ("waveform", tint), title: "Listening mode", subtitle: mode) { EmptyView() }
                    }
                }
                HStack(spacing: 0) {
                    Spacer(); BatteryRing(label: "Left", level: b.l, charging: b.cl, tint: tint, size: 64)
                    Spacer(); BatteryRing(label: "Right", level: b.r, charging: b.cr, tint: tint, size: 64)
                    Spacer(); BatteryRing(label: "Case", level: b.c, charging: b.cc, tint: tint, size: 64)
                    Spacer()
                }
                .padding(.vertical, 8)
                if !c.isBuds, b.l >= 0 || b.r >= 0 || b.c >= 0 {
                    ForEach(["Left", "Right"], id: \.self) { part in
                        if let reading = state.airPodsBatteryPart(left: part == "Left") {
                            SRow(icon: ("clock", .gray), title: "\(part) battery", subtitle: reading.source) {
                                if let at = reading.at { Text(at.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary) }
                            }
                        }
                    }
                    if let at = state.airPodsCaseReadAt {
                        SRow(icon: ("clock", .gray), title: "Case battery last seen") {
                            Text(at.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            SGroup("This pair", note: "Connect the earbuds to this Mac once and press Detect. EarHop then connects and lets go of them itself.") {
                SRow(icon: ("number", .gray), title: "Bluetooth address") {
                    HStack(spacing: 6) {
                        TextField("Address", text: c.isBuds ? state.setting(\.budsAddress) : state.setting(\.airpodsAddress), prompt: Text("aa-bb-cc-dd-ee-ff"))
                            .labelsHidden().font(.system(.body, design: .monospaced)).multilineTextAlignment(.trailing).frame(width: 190)
                        Menu("Choose") {
                            if state.paired.isEmpty { Text("No paired devices. Pair the earbuds in System Settings, Bluetooth first.") }
                            ForEach(state.paired) { d in
                                Button(d.name) { if state.cfg.isBuds { state.cfg.budsAddress = d.address } else { state.cfg.airpodsAddress = d.address } }
                            }
                        }
                        .fixedSize()
                        .onAppear { state.refreshPaired() }
                    }
                }
                SRow(icon: ("dot.radiowaves.left.and.right", tint), title: "Detect connected \(c.earbudsShort)", subtitle: state.detectMessage.nonEmpty) {
                    Button("Detect") { state.onDetect?() }
                }
            }
            if c.isBuds { budsGroups(tint) } else { airpodsGroups(tint) }
            SGroup("Advanced", note: "blueutil is optional. When installed (brew install blueutil) it is a second try if a connect does not work.") {
                SRow(icon: ("terminal", .gray), title: "blueutil",
                     subtitle: FileManager.default.isExecutableFile(atPath: c.blueutilPath) ? "Found" : "Not installed") {
                    TextField("blueutil", text: state.setting(\.blueutilPath)).labelsHidden()
                        .font(.system(.body, design: .monospaced)).multilineTextAlignment(.trailing).frame(width: 230)
                }
            }
        }
    }

    @ViewBuilder private func budsGroups(_ tint: Color) -> some View {
        if !state.budsConnected || state.budsLink == nil {
            SGroup("Controls") {
                SRow(icon: ("slider.horizontal.3", .gray), title: "Connect the Buds to this Mac to change them",
                     subtitle: "Noise control, equalizer, touch and Find work while the Buds are connected here and Galaxy Wearable is not holding their control channel. Channel: \(state.budsStatus).") { EmptyView() }
            }
        } else {
            let bs = state.buds
            let link = state.budsLink!
            SGroup("Where they are") {
                SRow(icon: ("l.circle", tint), title: "Left", subtitle: word(bs.placeL, bs.chargeL)) {
                    StateChip(text: bs.placeL == "wearing" ? "In ear" : "Out", kind: bs.placeL == "wearing" ? .good : .neutral)
                }
                SRow(icon: ("r.circle", tint), title: "Right", subtitle: word(bs.placeR, bs.chargeR)) {
                    StateChip(text: bs.placeR == "wearing" ? "In ear" : "Out", kind: bs.placeR == "wearing" ? .good : .neutral)
                }
            }
            SGroup("Sound", note: "With Keep this Mac's own on, what you choose here is applied whenever the Buds connect to this Mac; each device keeps its own.") {
                SRow(icon: ("ear", tint), title: "Noise control",
                     subtitle: bs.noise == "unknown" ? "Waiting for the Buds to report their listening mode." : nil) {
                    if bs.noise != "unknown" {
                        GlassSegments(title: "Noise control", options: ["off", "anc", "ambient"],
                                      selection: Binding(get: { state.buds.noise }, set: link.setNoise)) { mode in
                            Text(mode == "off" ? "Off" : mode == "anc" ? "Cancelling" : "Ambient")
                        }
                        .frame(width: 260).disabled(state.budsSettingsPending)
                    }
                }
                if bs.eq != "unknown" {
                    SRow(icon: ("slider.vertical.3", tint), title: "Equalizer") {
                        Picker("Equalizer", selection: Binding(get: { state.buds.eq }, set: { link.setEq($0) })) {
                            ForEach(EqButtons.items, id: \.0) { Text($0.1).tag($0.0) }
                            if bs.eq == "custom" { Text("Custom (Galaxy Wearable)").tag("custom") }
                        }
                        .labelsHidden().frame(width: 180).disabled(state.budsSettingsPending)
                    }
                }
                if bs.noise == "ambient", let level = bs.ambientLevel {
                    SRow(icon: ("waveform", tint), title: "Ambient Sound level") {
                        Picker("Ambient Sound level", selection: Binding(get: { level }, set: link.setAmbientLevel)) {
                            ForEach(0 ..< (bs.extraHighAmbient ? 4 : 3), id: \.self) { Text(BudsProtocol.ambientLevels[$0]).tag($0) }
                        }
                        .labelsHidden().disabled(state.budsSettingsPending)
                    }
                }
                if let enabled = bs.oneEarNoise {
                    SToggle(icon: ("ear", tint), title: "Noise controls with one earbud",
                            subtitle: "Allows noise cancellation and Ambient Sound with one Bud in.",
                            isOn: Binding(get: { enabled }, set: link.setOneEarNoise))
                        .disabled(state.budsSettingsPending)
                }
                if let enabled = bs.voiceDetect {
                    SToggle(icon: ("waveform", tint), title: "Voice Detect",
                            subtitle: "Turns on Ambient sound and lowers media volume when you speak.",
                            isOn: Binding(get: { enabled }, set: link.setVoiceDetect))
                        .disabled(state.budsSettingsPending)
                    if enabled, let seconds = bs.voiceSeconds {
                        SRow(icon: ("timer", tint), title: "Return after silence") {
                            Picker("Return after silence", selection: Binding(get: { seconds }, set: link.setVoiceDuration)) {
                                ForEach(BudsProtocol.voiceSeconds, id: \.self) { Text("\($0) seconds").tag($0) }
                            }
                            .labelsHidden().disabled(state.budsSettingsPending)
                        }
                    }
                }
                if let message = state.budsSettingsNote { Text(message).font(.caption).foregroundStyle(.secondary) }
                SToggle(icon: ("laptopcomputer", .gray), title: "Keep this Mac’s own equalizer", isOn: state.setting(\.ownBudsSettings))
            }
            if bs.touchOn != nil || bs.seamless != nil {
                SGroup("Galaxy Buds controls", note: "Quick connect is Samsung’s automatic switching.") {
                    if let v = bs.touchOn {
                        SToggle(icon: ("hand.tap", tint), title: "Touch controls", isOn: Binding(get: { v }, set: { link.setTouch($0) })).disabled(state.budsSettingsPending)
                    }
                    if let v = bs.seamless {
                        SToggle(icon: ("bolt.horizontal", tint), title: "Quick connect (Samsung auto switch)", isOn: Binding(get: { v }, set: { link.setSeamless($0) })).disabled(state.budsSettingsPending)
                    }
                }
            }
            if let pair = bs.holdActions {
                SGroup("Touch gestures", note: "Volume assigns both Buds. Voice assistant and Spotify depend on the connected device.") {
                    if bs.touchOn == true {
                        SToggle(icon: ("hand.tap", tint), title: "Touch and hold",
                                isOn: Binding(get: { bs.hold }, set: link.setHoldEnabled))
                            .disabled(state.budsSettingsPending || state.budsFitActive)
                        if bs.hold {
                            ForEach([true, false], id: \.self) { left in
                                let title = left ? "Left touch and hold" : "Right touch and hold"
                                let action = left ? pair >> 4 : pair & 15
                                SRow(title: title) {
                                    Picker(title, selection: Binding(get: { action }, set: { link.setHoldAction($0, left: left) })) {
                                        ForEach(BudsProtocol.holdActions.keys.sorted(), id: \.self) {
                                            Text(BudsProtocol.holdActions[$0] ?? "").tag($0)
                                        }
                                        if BudsProtocol.holdActions[action] == nil { Text("Other action").tag(action) }
                                    }
                                    .labelsHidden()
                                }
                                .disabled(state.budsSettingsPending || state.budsFitActive)
                            }
                        }
                    } else {
                        Text("Turn on Touch controls to configure touch and hold.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let edge = bs.edgeVolume {
                        SToggle(icon: ("speaker.wave.2", tint), title: "Edge double-tap volume",
                                subtitle: "Left lowers the volume. Right raises it.",
                                isOn: Binding(get: { edge }, set: link.setEdgeVolume))
                            .disabled(state.budsSettingsPending || state.budsFitActive)
                    }
                    if let message = state.budsSettingsNote { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                SGroup("Ear-tip Fit Test") {
                    SRow(icon: ("ear", tint), title: "Check both earbuds",
                         subtitle: state.budsFitMessage.nonEmpty ?? "Wear both Buds and pause media to check the seal in each ear.") {
                        if state.budsFitActive {
                            Button("Cancel test", action: link.cancelFit)
                        } else {
                            Button("Start test", action: link.startFit)
                                .disabled(state.budsSettingsPending || state.budsFindActive || state.inCall)
                        }
                    }
                }
            }
            SGroup("Find my Buds", note: "Take both Buds out of your ears and leave at least one outside the case. The sound can get loud and stops after a minute.") {
                SRow(icon: ("speaker.wave.3", .orange), title: "Ring the Buds", subtitle: state.budsFindMessage.nonEmpty) {
                    if state.budsFindActive { Button("Stop") { link.findStop() }.buttonStyle(.borderedProminent) }
                    else { Button("Ring") { link.findStart() }.disabled(state.budsFitActive) }
                }
            }
        }
    }

    @ViewBuilder private func airpodsGroups(_ tint: Color) -> some View {
        let r = state.earReading
        if OutputRoute.builtInMic != nil {
            SGroup("Voice typing", note: "Apps that use the Mac’s default input follow this setting. Apps with their own microphone selection can still use another input.") {
                SToggle(icon: ("mic", tint), title: "Keep stereo during voice typing",
                         subtitle: state.voiceTypingStereoReady ? "Mac microphone selected · AirPods stereo verified"
                            : "Uses the built-in microphone when AirPods are the stereo output.",
                         isOn: state.setting(\.keepStereoDuringVoiceTyping))
            }
        }
        SGroup("Listening mode", note: "When your AirPods are connected to this Mac, choose their listening mode in Control Center → Sound.") {
            EmptyView()
        }
        SGroup("AirPods information", note: state.airPodsInfo == nil ? "Connect the AirPods to this Mac to read their details." : nil) {
            if let info = state.airPodsInfo {
                SRow(icon: ("info.circle", tint), title: "Model", subtitle: info.airPodsModel ?? "Unavailable") { EmptyView() }
                SRow(icon: ("cpu", tint), title: "Firmware", subtitle: info.firmware ?? "Unavailable") { EmptyView() }
            }
        }
        SGroup("Find AirPods") {
            SRow(icon: ("location.circle", tint), title: "Find your AirPods",
                 subtitle: "Take both AirPods out before using Play Sound in Apple Find My.") {
                Button("Open Find My") {
                    let workspace = NSWorkspace.shared
                    let url = workspace.urlForApplication(withBundleIdentifier: "com.apple.findmy")
                    if let url { workspace.open(url) } else if let web = URL(string: "https://www.icloud.com/find") { workspace.open(web) }
                }
            }
        }
        SGroup("In-ear detection", note: "Read from the AirPods' Bluetooth signal. The signal limit ignores other people's AirPods nearby. 2024 is AirPods Pro 2 (USB-C), 2014 the Lightning version. Changes here need a restart.") {
            SRow(icon: ("ear", tint), title: "Now", subtitle: "\(r.confidence.rawValue.capitalized) confidence, \(r.source)") {
                StateChip(text: r.ear.label, kind: r.ear == .both ? .good : r.ear == .unknown ? .off : .neutral)
            }
            SRow(icon: ("wave.3.right", .gray), title: "Ignore AirPods weaker than") {
                Stepper("\(state.cfg.minRSSI) dBm", value: state.setting(\.minRSSI), in: -100 ... -30, step: 5).monospacedDigit()
            }
            SToggle(icon: ("music.note", .gray), title: "Scan gently while audio plays", subtitle: "Less crackling, slower readings.", isOn: state.setting(\.gentleScan))
            SToggle(icon: ("questionmark.circle", .gray), title: "Accept any AirPods model", isOn: state.setting(\.allowAnyModel))
            if !state.cfg.allowAnyModel {
                SRow(icon: ("number", .gray), title: "Model ids (hex)") {
                    TextField("Model ids", text: modelsText).labelsHidden().multilineTextAlignment(.trailing).frame(width: 190)
                }
            }
        }
    }
}

// MARK: Switching

private struct SwitchingPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    private func minutes(_ kp: WritableKeyPath<Config, Int>) -> Binding<Date> {
        Binding(get: {
            let m = state.cfg[keyPath: kp]
            return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
        }, set: {
            let c = Calendar.current
            state.cfg[keyPath: kp] = c.component(.hour, from: $0) * 60 + c.component(.minute, from: $0)
        })
    }
    private var subtitle: String {
        if !state.cfg.autoSwitch { return "Off. The earbuds stay where they are until you press Take or Release." }
        if state.switchPaused { return "Paused until \(state.switchPausedUntil.formatted(date: .omitted, time: .shortened))." }
        return "The earbuds follow the device where audio starts."
    }

    var body: some View {
        let c = state.cfg
        let tint = SettingsPage.switching.tile
        SettingsPageView {
            HeroCard(tint: tint, title: "Automatic switching", subtitle: subtitle) {
                Toggle("Switch automatically", isOn: state.setting(\.autoSwitch)).toggleStyle(.switch).labelsHidden()
            } below: {
                VStack(alignment: .leading, spacing: 16) {
                    SwitchTimeline(play: c.minPlaySeconds, quiet: c.quietSeconds, cooldown: c.cooldownSeconds, tint: tint)
                    HStack(spacing: 8) {
                        StateChip(text: state.phase.label, symbol: "waveform", kind: state.owner ? .good : .neutral)
                        if let h = state.holdReason { StateChip(text: h, symbol: "hand.raised", kind: .neutral) }
                        Spacer()
                        SwitchPauseButtons(state: state)
                    }
                }
            }
            SGroup("Who gets the earbuds") {
                SToggle(icon: ("phone.fill", .green), title: "Prioritize calls and meetings",
                        subtitle: "Detected calls take priority over playback when the earbuds are unpinned. On this Mac, recognized calling apps need active input and output.",
                        isOn: state.setting(\.detectCalls))
                SToggle(icon: ("eye.fill", .blue), title: "Follow my attention",
                        subtitle: "When you used this Mac in the last 30 s and audio starts here, the earbuds come here even if another device still plays.",
                        isOn: state.setting(\.followAttention))
                SSlider(icon: ("hand.wave.fill", tint), title: "Let go after out of ears for", value: state.setting(\.releaseAfterOutSeconds), range: 15 ... 600, step: 15)
            }
            SGroup("When they arrive here") {
                SToggle(icon: ("speaker.wave.2.fill", .teal), title: "Keep the volume of the device they come from", isOn: state.setting(\.volumeHandover))
                SToggle(icon: ("speaker.badge.exclamationmark.fill", .teal), title: "Set a fixed volume instead", isOn: state.setting(\.volumeEnabled))
                if c.volumeEnabled {
                    SRow(icon: ("slider.horizontal.below.rectangle", .teal), title: "Volume") {
                        HStack(spacing: 10) {
                            Slider(value: Binding(get: { Double(state.cfg.volumePercent) }, set: { state.cfg.volumePercent = Int($0) }), in: 0 ... 100, step: 5)
                                .frame(width: 170).controlSize(.small).accessibilityLabel("Volume")
                            Text("\(c.volumePercent) %").monospacedDigit().foregroundStyle(.secondary).frame(width: 48, alignment: .trailing)
                        }
                    }
                }
            }
            SGroup("Schedule", note: "These hold automatic switching only. Take and Release always work.") {
                HStack(spacing: 18) {
                    QuietClock(start: c.quietStartMinutes, end: c.quietEndMinutes, on: c.quietEnabled)
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Quiet hours", isOn: state.setting(\.quietEnabled)).toggleStyle(.switch).controlSize(.small)
                        HStack(spacing: 12) {
                            DatePicker("From", selection: minutes(\.quietStartMinutes), displayedComponents: .hourAndMinute)
                            DatePicker("Until", selection: minutes(\.quietEndMinutes), displayedComponents: .hourAndMinute)
                        }
                        .disabled(!c.quietEnabled).fixedSize()
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)
                SToggle(icon: ("wifi", .blue), title: "Only on these Wi-Fi networks", isOn: state.setting(\.wifiOnly))
                if c.wifiOnly {
                    ForEach(c.wifiNames, id: \.self) { n in
                        SRow(icon: ("wifi", .gray), title: n) { Button("Remove") { state.cfg.wifiNames.removeAll { $0 == n } }.buttonStyle(.borderless) }
                    }
                    if let now = WifiInfo.ssid() {
                        SRow(icon: ("plus.circle", .blue), title: "Add \(now)") {
                            Button("Add") { if !state.cfg.wifiNames.contains(now) { state.cfg.wifiNames.append(now) } }
                        }
                    } else {
                        SRow(icon: ("location.slash", .gray), title: "Wi-Fi name hidden",
                             subtitle: "macOS shows EarHop the Wi-Fi name only once Location is allowed for it. Until then every network counts.") { EmptyView() }
                    }
                }
            }
            SGroup("Apps that never switch", note: "Sound from these apps never brings the earbuds to this Mac or keeps them here. An app counts with its helper processes (browsers play from a helper). Take and Release still work.") {
                ForEach(c.ignoredApps, id: \.self) { id in
                    SRow(title: AppInfo.name(id), subtitle: id) {
                        Button("Remove") { state.cfg.ignoredApps.removeAll { $0 == id } }.buttonStyle(.borderless)
                    }
                    .modifier(AppIconLead(id: id))
                }
                ForEach(state.playingApps.filter { !SoundFilter.ignored($0, c.ignoredApps) }, id: \.self) { app in
                    SRow(title: AppInfo.name(app), subtitle: "Playing now") {
                        Button("Ignore") { state.cfg.ignoredApps.append(AppInfo.owner(app)) }
                    }
                    .modifier(AppIconLead(id: app))
                }
                SRow(icon: ("plus.circle.fill", tint), title: "Add an app") {
                    HStack(spacing: 6) {
                        Menu("Running") {
                            ForEach(ClipboardPage.runningApps().filter { !c.ignoredApps.contains($0.id) }, id: \.id) { app in
                                Button(app.name) { state.cfg.ignoredApps.append(app.id) }
                            }
                        }
                        .fixedSize()
                        Button("Choose…") { AppInfo.choose { id in if !state.cfg.ignoredApps.contains(id) { state.cfg.ignoredApps.append(id) } } }
                    }
                }
            }
            SGroup("Timing", note: "Shorter times switch faster but can be fooled by short sounds. The defaults favour reliability.") {
                SSlider(icon: ("play.circle", tint), title: "Play this long before switching", value: state.setting(\.minPlaySeconds), range: 0 ... 10, step: 0.5)
                SSlider(icon: ("hourglass", tint), title: "Wait between switches", value: state.setting(\.cooldownSeconds), range: 1 ... 30, step: 1)
                SSlider(icon: ("speaker.slash", tint), title: "The other device must be quiet for", value: state.setting(\.quietSeconds), range: 1 ... 15, step: 1)
                SRow(icon: ("shield.lefthalf.filled", tint), title: "Safe mode after failed switches") {
                    Stepper("\(c.safeModeAfterFailures)", value: state.setting(\.safeModeAfterFailures), in: 1 ... 10).monospacedDigit()
                }
                SRow(icon: ("arrow.uturn.backward", .gray), title: "Restore the timing defaults") {
                    Button("Restore") {
                        let d = Config(secret: state.cfg.secret)
                        var n = state.cfg
                        n.minPlaySeconds = d.minPlaySeconds; n.cooldownSeconds = d.cooldownSeconds; n.quietSeconds = d.quietSeconds
                        n.releaseAfterOutSeconds = d.releaseAfterOutSeconds; n.resumeWithinSeconds = d.resumeWithinSeconds
                        n.safeModeAfterFailures = d.safeModeAfterFailures
                        state.cfg = n
                    }
                }
            }
            SGroup("Testing", note: "Off is a dry run: EarHop only writes in the log what it would do. Leave it on for normal use.") {
                SToggle(icon: ("testtube.2", .gray), title: "Act on switching decisions", isOn: state.setting(\.liveMode))
            }
        }
    }
}

// MARK: Devices

private struct DevicesPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }
    @StateObject private var detail = Box<String?>(nil)

    private func move(_ name: String, _ d: Int) {
        var order = Facts.names(state)
        // The priority list holds every device, this Mac in its old place, so the order survives restarts.
        guard let i = order.firstIndex(of: name), order.indices.contains(i + d) else { return }
        order.swapAt(i, i + d)
        let mePos = state.cfg.priority.firstIndex(of: state.cfg.deviceName) ?? 0
        order.insert(state.cfg.deviceName, at: min(mePos, order.count))
        state.cfg.priority = order
    }

    var body: some View {
        let names = Facts.names(state)
        let m = Facts.map(state)
        let tint = state.cfg.accentColor
        SettingsPageView {
            HeroCard(tint: SettingsPage.devices.tile, title: "\(names.count + 1) devices",
                     subtitle: "\(m.1.filter(\.live).count) heard just now. Devices appear by themselves once they are paired.") {
                EmptyView()
            } below: {
                DeviceMap(center: m.0, nodes: m.1, tint: tint, height: 210)
            }
            SGroup("This Mac") {
                SRow(icon: (DeviceKind.mac.symbol, tint), title: DeviceName.pretty(state.cfg.deviceName),
                     subtitle: state.owner ? "Has the \(state.cfg.earbudsShort)" : "This Mac") {
                    Button("Rename") { state.settingsPageRequest = .pairing }
                }
            }
            SGroup("Priority", note: "When two devices start playing within 2.5 s of each other, the one higher in this list gets the earbuds. Details changes a device's type or stops sending it clips.") {
                ForEach(Array(names.enumerated()), id: \.element) { i, name in row(name, rank: i + 1, count: names.count, tint: tint) }
            }
        }
        .sheet(isPresented: Binding(get: { detail.value != nil }, set: { if !$0 { detail.value = nil } })) {
            if let n = detail.value { DeviceDetail(state: state, name: n) { detail.value = nil } }
        }
    }

    private func row(_ name: String, rank: Int, count: Int, tint: Color) -> some View {
        let peer = state.peers.first { $0.name == name }
        let live = (peer?.age ?? 99) < 15
        let heard = state.status.devices.first { $0.name == name }?.lastHeard
        var parts = [DeviceName.kind(name).title]
        if let p = peer, live {
            parts.append(p.call ? "in a call" : p.playing ? "playing" : "idle")
            if p.owner { parts.append("has the \(state.cfg.earbudsShort)") }
            parts.append(p.via == "ble" ? "Bluetooth LE" : "Wi-Fi")
        } else {
            parts.append(heard.map { "last heard \(Facts.ago($0))" } ?? "not heard yet")
        }
        if state.cfg.clipExclude.contains(name) { parts.append("no clips") }
        return HStack(spacing: 12) {
            Text("\(rank)").font(.system(size: 11, weight: .bold, design: .rounded)).monospacedDigit()
                .frame(width: 20, height: 20).background(Circle().fill(Color.primary.opacity(0.07)))
            Image(systemName: DeviceName.symbol(name)).font(.system(size: 14, weight: .medium))
                .foregroundStyle(live ? tint : .secondary)
                .frame(width: 32, height: 32)
                .background(Circle().fill(tint.opacity(live ? 0.12 : 0.05)))
                .overlay(Circle().strokeBorder(live ? Color.green : Color.clear, lineWidth: 2))
            VStack(alignment: .leading, spacing: 2) {
                Text(DeviceName.pretty(name)).fontWeight(.medium)
                Text(parts.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            HStack(spacing: 2) {
                Button { move(name, -1) } label: { Image(systemName: "chevron.up") }.disabled(rank == 1).help("Higher priority")
                Button { move(name, 1) } label: { Image(systemName: "chevron.down") }.disabled(rank == count).help("Lower priority")
            }
            .buttonStyle(.borderless)
            Button("Details") { detail.value = name }.controlSize(.small)
        }
    }
}

/// One device in detail: its type, clipboard choice, links and clock, and Forget.
private struct DeviceDetail: View {
    @ObservedObject var state: AppState
    let name: String
    let done: () -> Void

    private var kindChoice: Binding<String> {
        Binding(get: { state.cfg.deviceKindOverrides[name] ?? "auto" }, set: { v in
            if v == "auto" { state.cfg.deviceKindOverrides[name] = nil } else { state.cfg.deviceKindOverrides[name] = v }
        })
    }

    var body: some View {
        let st = state.status.devices.first { $0.name == name }
        let announced = DeviceName.announcedKind(name)
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                Image(systemName: DeviceName.symbol(name)).font(.system(size: 36, weight: .light)).foregroundStyle(Color.accentColor)
                    .frame(width: 76, height: 76).background(Circle().fill(Color.accentColor.opacity(0.12)))
                Text(DeviceName.pretty(name)).font(.title2.weight(.semibold))
                Text(DeviceName.kind(name).title).foregroundStyle(.secondary)
            }
            .padding(.top, 24).padding(.bottom, 8)
            ScrollView {
                VStack(spacing: 18) {
                    SGroup(note: announced == nil ? "This device has not said what it is (older EarHop), so the type is a guess from its name." : "The device said it is a \(announced!.title).") {
                        SRow(title: "Type") {
                            Picker("Type", selection: kindChoice) {
                                Text("Automatic (\((announced ?? DeviceKind.guess(name)).title))").tag("auto")
                                Divider()
                                ForEach(DeviceKind.allCases) { k in Label(k.title, systemImage: k.symbol).tag(k.rawValue) }
                            }
                            .labelsHidden().frame(width: 220)
                        }
                        SToggle(title: "Send clipboard and files to it", isOn: Binding(
                            get: { !state.cfg.clipExclude.contains(name) },
                            set: { on in state.cfg.clipExclude.removeAll { $0 == name }; if !on { state.cfg.clipExclude.append(name) } }))
                    }
                    SGroup("Connection") {
                        SRow(title: "Last heard") { Text(st?.lastHeard.map { Facts.ago($0) } ?? "never").foregroundStyle(.secondary) }
                        SRow(title: "Bluetooth LE") { Text(st?.bleAt.map { Facts.ago($0) } ?? "never").foregroundStyle(.secondary) }
                        SRow(title: "Wi-Fi address") { Text(st?.wifiHosts.joined(separator: ", ").nonEmpty ?? "none").foregroundStyle(.secondary) }
                        if let o = st?.clockOffsetMs {
                            SRow(title: "Clock") { Text(abs(o) < 2000 ? "in step" : "\(o > 0 ? "ahead" : "behind") by \(abs(o) / 1000) s").foregroundStyle(.secondary) }
                        }
                    }
                }
                .padding(20)
            }
            HStack {
                if !["mac", "phone", "tab"].contains(name) {
                    Button("Forget This Device", role: .destructive) {
                        NameBook.shared.remove(name)
                        state.cfg.knownDevices.removeAll { $0 == name }
                        state.cfg.priority.removeAll { $0 == name }
                        state.cfg.deviceKinds[name] = nil
                        state.cfg.deviceKindOverrides[name] = nil
                        done()
                    }
                }
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 460, height: 560)
    }
}

// MARK: Clipboard

struct ClipboardPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    static func appName(_ bundleId: String) -> String {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleId
    }

    static func runningApps() -> [(id: String, name: String)] {
        NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { a in a.bundleIdentifier.map { ($0, a.localizedName ?? $0) } }
            .sorted { $0.1.lowercased() < $1.1.lowercased() }
    }

    private func matches(_ r: ClipRecent) -> Bool {
        let q = state.clipSearch.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || (r.text ?? "").localizedCaseInsensitiveContains(q) || r.dev.localizedCaseInsensitiveContains(q)
    }

    private func pauseFor(_ minutes: Int) {
        let until = Date().addingTimeInterval(Double(minutes) * 60)
        state.clipPausedUntil = until
        state.onClipPause?(until)
    }

    private var subtitle: String {
        if !state.cfg.clipSync { return "Off. Copies stay on this Mac." }
        if state.clipPaused { return "Paused until \(state.clipPausedUntil.formatted(date: .omitted, time: .shortened))." }
        return "Copy here, paste on your other devices. Always encrypted with your shared secret."
    }

    var body: some View {
        let c = state.cfg
        let tint = SettingsPage.clipboard.tile
        let mode = ClipMode(rawValue: c.clipTransport) ?? .both
        let pinned = state.clipPinned.filter(matches)
        let recent = Array(state.clipRecent.filter(matches).prefix(50))
        SettingsPageView {
            HeroCard(tint: tint, title: "Clipboard sync", subtitle: subtitle) {
                Toggle("Sync clipboard", isOn: state.setting(\.clipSync)).toggleStyle(.switch).labelsHidden()
            } below: {
                VStack(alignment: .leading, spacing: 12) {
                    ClipModePicker(state: state)
                    LinkLanes(lanes: [
                        .init(name: "Bluetooth LE", symbol: "dot.radiowaves.left.and.right", on: mode != .wifi, live: state.clipBlePeers > 0,
                              detail: mode == .wifi ? "Off" : state.clipBlePeers > 0 ? "\(state.clipBlePeers) in reach" : "Nobody in reach"),
                        .init(name: "Wi-Fi", symbol: "wifi", on: true, live: state.clipWifiPeers > 0,
                              detail: state.clipWifiPeers > 0 ? "\(state.clipWifiPeers) in reach" : "Nobody in reach"),
                    ])
                    Text(mode.explanation).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(!c.clipSync)
            }
            Group {
                SGroup("Sending and receiving", note: "Skip password-like text keeps copies that look like a password (one word, 8 to 64 characters, mixed kinds, never links or email addresses) on this Mac.") {
                    SToggle(icon: ("paperplane.fill", tint), title: "Send copies automatically", subtitle: "Use Send Clipboard in the menu bar popover when this is off.", isOn: state.setting(\.clipAuto))
                    SToggle(icon: ("tray.and.arrow.down.fill", tint), title: "Receive clips from other devices", isOn: state.setting(\.clipReceive))
                    SToggle(icon: ("photo.fill", tint), title: "Include images", subtitle: "Copied images are ready to paste on your other devices.", isOn: state.setting(\.clipImages))
                    SToggle(icon: ("doc.on.doc.fill", tint), title: "Sync copied files", subtitle: "Copied files are ready to paste on your other devices over Wi-Fi.", isOn: state.setting(\.clipSyncFiles))
                    SToggle(icon: ("lock.open.fill", .orange), title: "Sync sensitive copies", subtitle: c.clipSyncSensitive ? "Selected devices can receive private copies, passwords and verification codes." : "Copies marked private stay on this Mac.", isOn: state.setting(\.clipSyncSensitive))
                    SToggle(icon: ("key.fill", .orange), title: "Skip password-like text", subtitle: c.clipSyncSensitive ? "Inactive while sensitive copies sync." : "Filters automatic copies.", isOn: state.setting(\.clipSkipPasswords))
                        .disabled(c.clipSyncSensitive)
                }
                SGroup("Apps that stay private", note: "Copies made while one of these apps is in front stay on this Mac. Which devices get clips is set per device on the Devices page.") {
                    ForEach(c.clipExcludeApps, id: \.self) { id in
                        SRow(icon: ("lock.fill", .gray), title: Self.appName(id)) {
                            Button("Remove") { state.cfg.clipExcludeApps.removeAll { $0 == id } }.buttonStyle(.borderless)
                        }
                    }
                    SRow(icon: ("plus.circle.fill", tint), title: "Add an app", subtitle: "From the apps running now") {
                        Menu("Choose") {
                            ForEach(Self.runningApps().filter { !state.cfg.clipExcludeApps.contains($0.id) }, id: \.id) { app in
                                Button(app.name) { state.cfg.clipExcludeApps.append(app.id) }
                            }
                        }
                        .fixedSize()
                    }
                }
                SGroup("History", note: "History is kept in memory only and is gone when EarHop quits. Pinned clips are kept, encrypted with your shared secret. Click a clip to copy it again.") {
                    SRow(icon: ("clock.arrow.circlepath", tint), title: "Keep in history") {
                        Picker("Keep in history", selection: state.setting(\.clipHistory)) {
                            Text("Off").tag(0); Text("5 clips").tag(5); Text("10 clips").tag(10); Text("20 clips").tag(20); Text("50 clips").tag(50)
                        }
                        .labelsHidden().frame(width: 120)
                    }
                    TextField("Search clips", text: state.value(\.clipSearch)).textFieldStyle(.roundedBorder)
                    ForEach(pinned) { r in ClipRecentRow(state: state, r: r) }
                    ForEach(recent) { r in ClipRecentRow(state: state, r: r) }
                    if recent.isEmpty && pinned.isEmpty {
                        Text("Nothing yet.").foregroundStyle(.secondary)
                    }
                    if !state.clipRecent.isEmpty {
                        SRow(title: "Clear recent clips") { Button("Clear") { state.clipRecent = [] } }
                    }
                }
                SGroup("Now", note: "Android can send automatically when the focused app or default EarHop Keyboard can read the copy. Use Share clipboard on Android when automatic capture is unavailable.") {
                    SRow(icon: ("arrow.left.arrow.right", tint), title: "Clipboard connection", subtitle: state.clipProbeStatus) {
                        Button("Test Sync") { state.onClipProbe?() }
                    }
                    SRow(icon: ("info.circle", .gray), title: "Last",
                         subtitle: state.clipStatus.isEmpty ? "Nothing yet" : "\(state.clipStatus), \(state.clipAt.formatted(date: .omitted, time: .shortened))") {
                        Button("Send Clipboard Now") { state.onClipSend?() }.buttonStyle(.borderedProminent)
                    }
                    SRow(icon: ("pause.circle", .gray), title: "Pause sync",
                         subtitle: state.clipPaused ? "Until \(state.clipPausedUntil.formatted(date: .omitted, time: .shortened))" : nil) {
                        HStack(spacing: 6) {
                            if state.clipPaused {
                                Button("Resume") { state.clipPausedUntil = .distantPast; state.onClipPause?(.distantPast) }
                            } else {
                                Button("15 min") { pauseFor(15) }
                                Button("1 hour") { pauseFor(60) }
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }
            .disabled(!c.clipSync)
        }
    }
}

// MARK: Transfers

private struct TransfersPage: View {
    @AppStorage("edgeSharing") private var edgeSharing = false
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    var body: some View {
        SettingsPageView {
            SGroup("Edge sharing", note: "Enable on each device. Drag files or selected text to a device name on either edge. Only available Wi-Fi devices appear.") {
                Toggle("Show portals while dragging", isOn:$edgeSharing)
                Picker("Portal animation", selection: state.setting(\.portalAnimation)) {
                    ForEach(SettingsSync.portalStyles, id: \.self) { Text($0.capitalized).tag($0) }
                }.help("The animation syncs with your phone. Portal access stays local.")
            }
            SGroup("Receiving files", note: "Files sent to this Mac are saved in Downloads.") {
                SRow(icon: ("folder.fill", .blue), title: "Downloads") {
                    Button("Open in Finder") {
                        if let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first {
                            NSWorkspace.shared.open(folder)
                        }
                    }
                }
                SRow(icon: ("bell.badge.fill", .red), title: "File arrival alerts") {
                    Button("Notifications Settings") { state.settingsPageRequest = .notifications }
                }
            }
            FileTransfersView(queue: state.fileQueue, compact: false)
        }
    }
}

// MARK: Playback

private struct PlaybackPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    var body: some View {
        let c = state.cfg
        let tint = SettingsPage.playback.tile
        SettingsPageView {
            SGroup("Media apps") {
                if #available(macOS 14.2, *) {
                    SToggle(icon: ("waveform", tint), title: "One player at a time",
                            subtitle: state.playbackFocusNote ?? "Pause Chrome, Helium or Kaset when another player starts.",
                            isOn: state.setting(\.onePlayerAtATime))
                } else {
                    Text("One player at a time requires macOS 14.2 or later.").foregroundStyle(.secondary)
                }
            }
            SGroup("When you take the earbuds out") {
                if c.isBuds {
                    SToggle(icon: ("pause.fill", tint), title: "Pause when an earbud comes out", isOn: state.setting(\.pauseWhenOneOut))
                    SSlider(icon: ("play.fill", tint), title: "Resume if back within", value: state.setting(\.resumeWithinSeconds), range: 5 ... 120, step: 5)
                }
                SToggle(icon: ("hifispeaker.fill", tint), title: "Use the speakers while they are out",
                        subtitle: "Audio you start with the earbuds out plays on this Mac's speakers and moves back when you put one in.", isOn: state.setting(\.speakerFallback))
            }
            SGroup("Sleep timer") {
                SRow(icon: ("moon.fill", .indigo), title: "Sleep timer", subtitle: "The moon in the popover pauses and lets go of the earbuds after this long.") {
                    Picker("Sleep timer", selection: state.setting(\.sleepMinutes)) {
                        ForEach([15, 30, 45, 60, 90], id: \.self) { Text("\($0) minutes").tag($0) }
                    }
                    .labelsHidden().frame(width: 130)
                }
            }
            SGroup("Pause and play", note: "Pause and Play commands never restart audio that is already paused. Now using: \(MediaControl.mode).") {
                SRow(icon: ("playpause.fill", tint), title: "Pause and play with") {
                    Picker("Pause and play with", selection: state.setting(\.mediaControl)) {
                        Text("Pause and Play commands").tag("auto")
                        Text("Play/Pause key only").tag("key")
                    }
                    .labelsHidden().frame(width: 220)
                }
            }
        }
    }
}

// MARK: Notifications

private struct NotificationsPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    var body: some View {
        let tint = SettingsPage.notifications.tile
        SettingsPageView {
            HeroCard(tint: tint, title: "Notifications",
                     subtitle: Notifier.allowed ? "Choose what EarHop tells you about. Switch notices replace each other, so they never pile up."
                        : "Notifications for EarHop are off in System Settings. Turn them on there to see these.") {
                Image(systemName: "bell.badge.fill").font(.system(size: 32)).foregroundStyle(tint)
                    .frame(width: 76, height: 76).background(Circle().fill(tint.opacity(0.12)))
                    .overlay(Circle().strokeBorder(Notifier.allowed ? Color.green : Color.orange, lineWidth: 2))
            } below: {
                HStack {
                    StateChip(text: Notifier.allowed ? "Allowed in System Settings" : "Off in System Settings", symbol: "checkmark.shield",
                              kind: Notifier.allowed ? .good : .warn)
                    Spacer()
                    Button("Open Notification Settings") {
                        if let u = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") { NSWorkspace.shared.open(u) }
                    }
                    .controlSize(.small)
                }
            }
            SGroup("Earbuds") {
                SToggle(icon: ("arrow.triangle.swap", SettingsPage.switching.tile), title: "When the earbuds switch", isOn: state.setting(\.notifications))
                SToggle(icon: ("battery.25percent", .red), title: "Low battery", subtitle: "At 20 % and 10 %, for each earbud and the case.", isOn: state.setting(\.lowBatteryAlerts))
            }
            SGroup("Clipboard and files") {
                SToggle(icon: ("doc.on.clipboard.fill", SettingsPage.clipboard.tile), title: "When a clip arrives", isOn: state.setting(\.clipNotify))
                SToggle(icon: ("arrow.down.doc.fill", SettingsPage.clipboard.tile), title: "When a file arrives", subtitle: "Files are saved in Downloads either way.", isOn: state.setting(\.fileNotify))
            }
            SGroup("Sound") {
                SToggle(icon: ("speaker.wave.2.fill", .gray), title: "Play a sound with notifications", isOn: state.setting(\.notifySound))
            }
        }
    }
}

// MARK: Pairing

private struct PairingPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }
    @StateObject private var reveal = Box(false)
    @StateObject private var scanning = Box(false)
    @StateObject private var confirmNew = Box(false)
    @StateObject private var message = Box("")

    var body: some View {
        let tint = SettingsPage.pairing.tile
        SettingsPageView {
            HeroCard(tint: tint, title: "Add a phone or tablet",
                     subtitle: "Scan this code with the phone's camera, or with Scan QR code in the EarHop app. It fills in the shared secret.") {
                if let img = QR.image(pairLink, size: 150) {
                    Image(nsImage: img).interpolation(.none).resizable().frame(width: 132, height: 132)
                        .padding(9).background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityLabel("Pairing QR code")
                }
            }
            SGroup("This Mac", note: "Every device needs its own name, for example mac or work-mac. A new name applies after a restart.") {
                SRow(icon: (DeviceKind.mac.symbol, tint), title: "Name",
                     subtitle: DeviceNames.valid(state.cfg.deviceName) ? nil : "Use 1 to 20 lower case letters, digits or -, starting with a letter or digit.") {
                    TextField("Name", text: state.setting(\.deviceName)).labelsHidden().multilineTextAlignment(.trailing).frame(width: 180)
                }
            }
            SGroup("Shared secret", note: "Every device uses the same secret; it signs and encrypts everything they send each other. Treat it like a password.") {
                SRow(icon: ("key.fill", tint), title: "Secret") {
                    HStack(spacing: 8) {
                        Text(reveal.value ? state.cfg.secret : String(repeating: "\u{2022}", count: 16))
                            .font(.system(.body, design: .monospaced)).textSelection(.enabled).lineLimit(1)
                        Button(reveal.value ? "Hide" : "Show") { reveal.value.toggle() }.controlSize(.small)
                    }
                }
                SRow(icon: ("doc.on.doc", .gray), title: "Copy", subtitle: message.value.nonEmpty) {
                    HStack(spacing: 6) {
                        Button("Secret") { copy(state.cfg.secret, "Copied.") }
                        Button("Pairing Link") { copy(pairLink, "Copied. Paste it into Settings on the other device.") }
                    }
                    .controlSize(.small)
                }
                SRow(icon: ("arrow.triangle.2.circlepath", .orange), title: "Make a new secret", subtitle: "Every other device must be paired again.") {
                    Button("New Secret…") { confirmNew.value = true }.controlSize(.small)
                }
            }
            SGroup("Join another device's pairing", note: "Takes the secret from another device's pairing QR code or copied pairing link. This Mac then joins that group, and the devices paired with this Mac's old secret must be paired again.") {
                SRow(icon: ("camera.viewfinder", tint), title: "Scan its QR code") { Button("Scan…") { scanning.value = true } }
                SRow(icon: ("doc.on.clipboard", tint), title: "Use a copied pairing link") { Button("Paste") { usePasted() } }
            }
        }
        .sheet(isPresented: Binding(get: { scanning.value }, set: { scanning.value = $0 })) {
            QRScanSheet { text in
                scanning.value = false
                if let text { use(text) }
            }
        }
        .alert("Make a new secret?", isPresented: Binding(get: { confirmNew.value }, set: { confirmNew.value = $0 })) {
            Button("New Secret", role: .destructive) {
                state.cfg.secret = (0 ..< 16).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255)) }.joined()
                message.value = "New secret made. Restart EarHop, then pair every other device again."
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every other device stops working with this Mac until you pair it again with the new QR code.")
        }
    }

    private var pairLink: String { "earhop://pair?secret=\(state.cfg.secret)&port=\(state.cfg.port)" }

    private func copy(_ s: String, _ note: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        message.value = note
    }

    private func usePasted() {
        guard let s = NSPasteboard.general.string(forType: .string) else { message.value = "The clipboard has no text."; return }
        use(s)
    }

    /// Takes a secret from a pairing link (earhop://pair?secret=...) or from plain text.
    private func use(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var secret = t
        if let u = URLComponents(string: t), u.scheme == "earhop", u.host == "pair" {
            guard let s = u.queryItems?.first(where: { $0.name == "secret" })?.value, !s.isEmpty else { message.value = "That pairing link has no secret."; return }
            secret = s
        } else if t.contains("://") || t.contains(where: { $0.isWhitespace }) || t.count < 8 || t.count > 128 {
            message.value = "That is not an EarHop pairing code."
            return
        }
        if secret == state.cfg.secret { message.value = "This Mac already uses that secret."; return }
        state.cfg.secret = secret
        message.value = "Secret taken. Restart EarHop to join."
        Log.write("pairing: took a new secret from a pairing code")
    }
}

// MARK: Connection

private struct ConnectionPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    private func check(_ title: String, _ ok: Bool, _ detail: String, _ symbol: String) -> some View {
        SRow(icon: (symbol, ok ? .green : .gray), title: title, subtitle: detail) {
            StateChip(text: ok ? "Working" : "Not working", kind: ok ? .good : .off)
        }
    }

    var body: some View {
        let s = state.status
        let now = Date()
        let mode = LinkMode(rawValue: state.cfg.transport) ?? .both
        let tint = SettingsPage.connection.tile
        SettingsPageView {
            HeroCard(tint: tint, title: "Switching link",
                     subtitle: "How this Mac tells your other devices what it plays. Use the same choice on every device. The clipboard has its own choice.") {
                EmptyView()
            } below: {
                VStack(alignment: .leading, spacing: 12) {
                    MethodPicker(title: "Switching link", value: state.setting(\.transport))
                    LinkLanes(lanes: [
                        .init(name: "Bluetooth LE", symbol: "dot.radiowaves.left.and.right", on: mode != .wifi, live: state.bleLive,
                              detail: mode == .wifi ? "Off" : LinkRow.ago("Heard", s.bleHeardAt, now)),
                        .init(name: "Wi-Fi", symbol: "wifi", on: mode != .ble, live: state.wifiLive,
                              detail: mode == .ble ? "Off" : LinkRow.ago("Heard", s.wifiHeardAt, now)),
                    ])
                    Text(mode.explanation).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            SGroup("This Mac", note: "Now working over: \(s.transport).") {
                check("Bluetooth", s.bluetoothOn, s.bluetoothOn ? "On" : "Off or not allowed", "dot.radiowaves.left.and.right")
                check("Bluetooth LE advertising", s.advertising, s.advertising ? "Other devices can hear this Mac" : "Not advertising", "megaphone")
                check("Bluetooth LE scan", LinkRow.recent(s.scanResultAt, 30, now), LinkRow.ago("Last result", s.scanResultAt, now), "magnifyingglass")
                check("Bluetooth clipboard service", s.clipService, s.clipService ? "Ready" : "Not registered", "doc.on.clipboard")
                check("Wi-Fi clipboard port", s.clipPort, s.clipPort ? "Listening" : "Not listening", "network")
            }
            SGroup("Network", note: "Every device must use the same port. A new port applies after a restart.") {
                SRow(icon: ("bonjour", .gray), title: "Found with Bonjour",
                     subtitle: state.discovered.isEmpty ? "None yet" : state.discovered.map(DeviceName.pretty).joined(separator: ", ")) { EmptyView() }
                SRow(icon: ("number", .gray), title: "Status port (UDP)") {
                    TextField("", value: state.setting(\.port), format: .number.grouping(.never)).labelsHidden().frame(width: 80).multilineTextAlignment(.trailing)
                }
            }
            SGroup("Good to know") {
                SRow(icon: ("info.circle", .gray), title: "Bluetooth LE reaches about one room; Wi-Fi works across the network.") { EmptyView() }
                SRow(icon: ("info.circle", .gray), title: "The first Bluetooth clipboard send between two devices asks once to pair them. Accept it on both.") { EmptyView() }
            }
        }
    }
}

// MARK: General

private struct GeneralPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }

    private func step(_ done: Bool, _ title: String, _ body: String) -> some View {
        SRow(icon: (done ? "checkmark.circle.fill" : "circle", done ? .green : .gray), title: title, subtitle: body) { EmptyView() }
    }

    var body: some View {
        let c = state.cfg
        let tint = c.accentColor
        SettingsPageView {
            if !c.onboarded {
                SGroup("Set up EarHop") {
                    step(!c.activeAddress.isEmpty, "Find your \(c.earbudsName)", "Connect them to this Mac, then detect them.")
                    step(state.peers.count > 0, "Pair your other devices", "On the Pairing page, scan the QR code with each phone or tablet.")
                    step(state.owner, "Test a handoff", state.owner ? "The \(c.earbudsShort) are connected to this Mac." : "Press Take, then play something.")
                    HStack {
                        Spacer()
                        if c.activeAddress.isEmpty { Button("Detect \(c.earbudsShort)") { state.onDetect?() } }
                        if !state.owner { Button("Take \(c.earbudsShort)") { state.onTake?() } }
                        Button(state.owner && !c.activeAddress.isEmpty ? "Finish Setup" : "Skip for Now") { state.cfg.onboarded = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            if !state.keysAllowed {
                SGroup("Permission needed", note: "Allow EarHop under Privacy & Security, Accessibility. If it is already on and this still shows, remove it with the minus button, then press Ask Again.") {
                    SRow(icon: ("exclamationmark.triangle.fill", .orange), title: "EarHop cannot pause or resume yet") {
                        HStack {
                            Button("Ask Again") { AudioMonitor.requestKeyPermission() }
                            Button("Open Settings") { AudioMonitor.openKeyPermissionSettings() }
                            Button("Check") { state.keysAllowed = AudioMonitor.canPostKeys }
                        }
                        .controlSize(.small)
                    }
                }
            }
            SGroup("Appearance") {
                HStack(spacing: 10) {
                    ForEach([("system", "System"), ("light", "Light"), ("dark", "Dark")], id: \.0) { id, name in
                        ChoiceTile(title: name, selected: c.appearance == id, tint: tint, action: { state.cfg.appearance = id }) {
                            AppearanceArt(kind: id)
                        }
                    }
                }
                .padding(.vertical, 4)
                SRow(icon: ("paintpalette.fill", tint), title: "Accent colour") {
                    HStack(spacing: 9) {
                        swatch(id: "auto", fill: AnyShapeStyle(LinearGradient(colors: [Config.airpodsAccent, Config.budsAccent], startPoint: .leading, endPoint: .trailing)), name: "Follow the earbuds")
                        ForEach(Config.accents, id: \.id) { a in swatch(id: a.id, fill: AnyShapeStyle(a.color), name: a.name) }
                    }
                }
            }
            SGroup("Startup and menu bar") {
                SToggle(icon: ("power", .gray), title: "Open EarHop at login", isOn: state.value(\.launchAtLogin))
                SToggle(icon: ("battery.75percent", .green), title: "Show earbud battery in the menu bar", isOn: state.setting(\.menuBarBattery))
                SToggle(icon: ("command", .gray), title: "Control Option Command E takes or releases the earbuds", isOn: state.setting(\.hotkeyEnabled))
            }
            SGroup("Permissions") {
                perm("Accessibility", "hand.raised.fill", state.keysAllowed, nil)
                perm("Bluetooth", "dot.radiowaves.left.and.right", CBManager.authorization == .allowedAlways, nil)
                perm("Local network", "network", !state.peers.isEmpty, state.peers.isEmpty ? "Confirmed when a device is heard" : nil)
            }
            SGroup("Support files") {
                SRow(icon: ("doc.badge.gearshape", .gray), title: "Settings file") { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Config.file]) } }
                SRow(icon: ("doc.text", .gray), title: "Log") { Button("Open") { NSWorkspace.shared.open(Log.file) } }
            }
        }
    }

    private func perm(_ name: String, _ symbol: String, _ ok: Bool, _ note: String?) -> some View {
        SRow(icon: (symbol, ok ? .green : .orange), title: name, subtitle: note) {
            StateChip(text: ok ? "Allowed" : note == nil ? "Not allowed" : "Waiting", kind: ok ? .good : note == nil ? .warn : .neutral)
        }
    }

    private func swatch(id: String, fill: AnyShapeStyle, name: String) -> some View {
        Button { state.cfg.accent = id } label: {
            Circle().fill(fill).frame(width: 18, height: 18)
                .overlay(Circle().stroke(Color.primary, lineWidth: state.cfg.accent == id ? 2 : 0).padding(-3))
        }
        .buttonStyle(.plain)
        .help(name)
        .accessibilityLabel("\(name)\(state.cfg.accent == id ? ", selected" : "")")
    }
}

/// A tiny window drawing for the appearance choice.
private struct AppearanceArt: View {
    let kind: String
    var body: some View {
        let light = Color(white: 0.96), dark = Color(white: 0.16)
        ZStack {
            if kind == "system" {
                HStack(spacing: 0) { light; dark }
            } else {
                kind == "dark" ? dark : light
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 3) { ForEach(0 ..< 3, id: \.self) { _ in Circle().fill(Color.gray.opacity(0.6)).frame(width: 4, height: 4) } }
                RoundedRectangle(cornerRadius: 2).fill(Color.accentColor.opacity(0.8)).frame(width: 34, height: 5)
                RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.45)).frame(width: 46, height: 4)
                RoundedRectangle(cornerRadius: 2).fill(Color.gray.opacity(0.45)).frame(width: 28, height: 4)
            }
            .padding(7).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: 72, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.15)))
        .accessibilityHidden(true)
    }
}

// MARK: Activity

private struct ActivityPage: View {
    @ObservedObject var feed: SettingsFeed
    private var state: AppState { feed.state }
    @StateObject private var tab = Box("history")
    private let fmt: DateFormatter = { let f = DateFormatter(); f.timeStyle = .medium; return f }()

    private func color(_ k: HandoffEvent.Kind) -> Color {
        switch k { case .claim: return .green; case .release: return .blue; case .pause, .resume: return .orange; case .safe: return .red; default: return .gray }
    }

    var body: some View {
        VStack(spacing: 0) {
            GlassSegments(title: "Activity view", options: ["history", "log"],
                          selection: Binding(get: { tab.value }, set: { tab.value = $0 })) { view in
                Text(view == "history" ? "Why it switched" : "Log")
            }
            .frame(width: 280)
            .padding(.top, 16).padding(.bottom, 4)
            if tab.value == "history" { history } else { log }
        }
    }

    private var history: some View {
        SettingsPageView {
            SGroup(nil) {
                if state.history.isEmpty { Text("No switches yet.").foregroundStyle(.secondary) }
                ForEach(state.history.prefix(60)) { e in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Circle().strokeBorder(color(e.kind), lineWidth: 2).frame(width: 9, height: 9)
                        Text(fmt.string(from: e.date)).foregroundStyle(.secondary).monospacedDigit().frame(width: 86, alignment: .leading)
                        Text(e.dry ? "dry run" : e.kind.rawValue).font(.caption).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                        Text(e.text).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
    }

    private var log: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button { Log.copyToPasteboard() } label: { Label("Copy Log", systemImage: "doc.on.doc") }
                Button("Open Log File") { NSWorkspace.shared.open(Log.file) }
                Spacer()
                Button { state.onDiagnostics?() } label: { Label("Copy Diagnostics", systemImage: "stethoscope") }
                    .help("Asks every device for its status and the end of its log, and saves everything in one file in Downloads. Logs never contain clipboard contents.")
            }
            if !state.diagMessage.isEmpty { Text(state.diagMessage).font(.caption).foregroundStyle(.secondary).textSelection(.enabled) }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(state.logLines.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).id(i)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                .onAppear { proxy.scrollTo(state.logLines.count - 1, anchor: .bottom) }
            }
        }
        .padding(.horizontal, 30).padding(.vertical, 12)
    }
}

/// Names and icons of apps from their bundle ids, for the app rules.
enum AppInfo {
    /// The app that owns a process id: "net.imput.helium.helper" belongs to "net.imput.helium" when that app exists.
    static func owner(_ id: String) -> String {
        var parts = id.split(separator: ".").map(String.init)
        while parts.count > 2 {
            let candidate = parts.joined(separator: ".")
            if NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate) != nil { return candidate }
            parts.removeLast()
        }
        return id
    }
    static func url(_ id: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: owner(id)) }
    static func name(_ id: String) -> String {
        url(id).map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? id
    }
    static func icon(_ id: String) -> NSImage? { url(id).map { NSWorkspace.shared.icon(forFile: $0.path) } }
    /// Lets you pick an app in Applications and returns its bundle id.
    static func choose(_ done: @escaping (String) -> Void) {
        let p = NSOpenPanel()
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        p.allowedContentTypes = [.application]
        p.allowsMultipleSelection = false
        p.prompt = "Never Switch"
        p.message = "Sound from this app will never bring the earbuds to this Mac."
        if p.runModal() == .OK, let u = p.url, let id = Bundle(url: u)?.bundleIdentifier { done(id) }
    }
}

/// Puts the app's own icon in front of a row.
private struct AppIconLead: ViewModifier {
    let id: String
    func body(content: Content) -> some View {
        HStack(spacing: 12) {
            if let img = AppInfo.icon(id) {
                Image(nsImage: img).resizable().frame(width: 28, height: 28).accessibilityHidden(true)
            } else {
                RowIcon(symbol: "app.dashed", color: .gray)
            }
            content
        }
    }
}
