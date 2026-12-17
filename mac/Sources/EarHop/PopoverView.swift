import SwiftUI

enum PopoverSection: String, CaseIterable, Identifiable {
    case buds = "Buds", clipboard = "Clipboard", transfers = "Transfers", devices = "Devices"

    var id: Self { self }
    var symbol: String {
        switch self {
        case .buds: return "earbuds"
        case .clipboard: return "clipboard"
        case .transfers: return "arrow.up.arrow.down"
        case .devices: return "laptopcomputer.and.iphone"
        }
    }
}

struct PopoverView: View {
    @ObservedObject var state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var diagBox = Box(false)

    private var accent: Color { state.cfg.accentColor }
    private var whereText: String {
        if state.budsModel.playing {
            if state.owner { return "Playing on Mac" }
            if let peer = state.remoteOwner { return "Playing on " + DeviceName.pretty(peer.name) }
        }
        if state.owner { return "Connected to this Mac" }
        if let peer = state.remoteOwner { return "Connected to " + DeviceName.pretty(peer.name) }
        return "No active connection"
    }

    private var stateWord: String {
        if state.switching { return "Switching" }
        if state.safeMode { return "Safe mode" }
        if state.inCall { return "Call" }
        if state.playing && state.mediaOutput == .speaker { return "On speakers" }
        if state.owner && state.earbudsPinned { return "Pinned here" }
        if !state.owner && state.remoteOwner?.call == true { return "Call" }
        if state.owner && state.phase == .ownerPausedByEarRemoval { return "Paused" }
        if !state.owner && state.remoteOwner == nil { return "Offline" }
        let wear = state.owner ? (state.pictureBeacon?.ear ?? (state.earReading.trusted ? state.ear : .unknown)) : (state.remoteOwner?.ear ?? .unknown)
        switch wear {
        case .both: return "Both in ear"
        case .one: return "One in ear"
        case .none: return "Out of ears"
        case .unknown: return "Wear unknown"
        }
    }

    @State private var section: PopoverSection
    @State private var contentHeight: CGFloat = 520
    @State private var copiedLog = false

    init(state: AppState, section: PopoverSection = .buds) {
        self.state = state
        _section = State(initialValue: section)
    }

    private var maxContentHeight: CGFloat { max(200, (NSScreen.main?.visibleFrame.height ?? 800) - 124) }

    var body: some View {
        VStack(spacing: 0) {
            navigation.padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 9)
            ScrollView(.vertical, showsIndicators: contentHeight > maxContentHeight) {
                VStack(spacing: 10) { sectionContent }
                .padding(.horizontal, 12).padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .background(GeometryReader { g in
                    Color.clear.preference(key: ContentHeightKey.self, value: g.size.height)
                })
            }
            .id(section)
            .onPreferenceChange(ContentHeightKey.self) { if $0 > 0 { contentHeight = $0 } }
            .frame(height: min(contentHeight, maxContentHeight))
            Divider().padding(.top, 8)
            footer.padding(.horizontal, 12).padding(.vertical, 9)
        }
        .frame(width: 380)
        .tint(accent)
        .accentColor(accent)
    }

    private var navigation: some View {
        GlassSegments(title: "EarHop sections", options: PopoverSection.allCases, selection: $section, height: 44) { item in
            VStack(spacing: 3) {
                Image(systemName: item.symbol).font(.subheadline.weight(.semibold))
                Text(item.rawValue).font(.caption2.weight(section == item ? .bold : .medium))
            }
            .accessibilityLabel(item.rawValue)
        }
    }

    @ViewBuilder private var sectionContent: some View {
        switch section {
        case .buds:
            topBar
            earbudsPicker
            switchingBanners
            hero
            earbudsCard
            switchingTile
            playbackControls
        case .clipboard:
            clipTile
            settingsLink("Clipboard Settings", page: .clipboard)
        case .transfers:
            transferActions
            FileTransfersView(queue: state.fileQueue, compact: true)
            settingsLink("Transfer Settings", page: .transfers)
        case .devices:
            deviceBanners
            devicesGrid
            if !deviceNames.isEmpty { settingsLink("Pair a Device", page: .pairing) }
            settingsLink("Device Settings", page: .devices)
        }
    }

    private func settingsLink(_ title: String, page: SettingsPage) -> some View {
        Button { openSettings(page) } label: { Label(title, systemImage: "arrow.up.right") }
            .buttonStyle(.link)
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
    }

    // MARK: top bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Image(systemName: state.cfg.isBuds ? "earbuds" : "airpodspro")
                .font(.title3).foregroundStyle(accent).frame(width: 30, height: 30)
                .background(Circle().fill(accent.opacity(0.15)))
            VStack(alignment: .leading, spacing: 1) {
                Text(whereText).font(.title3.weight(.semibold))
                Text(state.cfg.isBuds ? "Galaxy Buds2 Pro" : "AirPods Pro 2").font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Text(stateWord)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 9).padding(.vertical, 4)
                .glassCapsule()
                .contentTransition(.opacity)
        }
        .padding(.horizontal, 4)
    }

    private var earbudsPicker: some View {
        EarbudsPicker(state: state).padding(.horizontal, 4)
    }

    @ViewBuilder private var switchingBanners: some View {
        if let move = state.audioMoveBanner {
            banner("arrow.left.arrow.right", accent, "Moved to \(move.device)", nil) {}
        }
        if state.safeMode {
            banner("exclamationmark.triangle.fill", .orange, "Automatic switching paused after repeated failures. Take still works.", "Resume") { state.onClearSafe?() }
        }
        if !state.keysAllowed && state.cfg.mediaControl == "key" {
            banner("hand.raised.fill", .orange, "Allow EarHop under Accessibility so it can pause and resume.", "Open") {
                AudioMonitor.requestKeyPermission(); AudioMonitor.openKeyPermissionSettings()
            }
        }
        if state.cfg.activeAddress.isEmpty {
            banner("sparkles", accent, "Connect your \(state.cfg.earbudsName) to this Mac, then let EarHop find them.", "Detect") { state.onDetect?() }
        }
        if !state.cfg.liveMode {
            banner("eye", .secondary, "Dry run: EarHop only logs what it would do.", "Go live") { state.cfg.liveMode = true }
        }
    }

    @ViewBuilder private var deviceBanners: some View {
        ForEach(state.duplicates.filter { Date().timeIntervalSince($0.value) < 180 }.map { $0.key }.sorted(), id: \.self) { dev in
            banner("person.2.slash", .orange, "Two devices are both named \(dev). Give each device its own name.", nil) {}
        }
        ForEach(state.rejected.filter { Date().timeIntervalSince($0.value.at) < 180 }.map { $0.key }.sorted(), id: \.self) { dev in
            banner("lock.trianglebadge.exclamationmark.fill", .orange,
                   "\(DeviceName.pretty(dev)) sent a status EarHop couldn’t verify. Check its version and pairing.", "Pair") { openSettings(.pairing) }
        }
    }

    // MARK: hero card

    private var hero: some View {
        VStack(spacing: 8) {
            BudsPicture(model: state.budsModel, tint: accent, height: state.budsModel.stowed ? 106 : 154, active: state.popoverShown)
            if !state.cfg.isBuds && !state.switching && (state.owner || state.remoteOwner != nil) {
                Text(state.budsModel.playing && state.airPodsRouteText.hasSuffix("Audio route unverified")
                    ? "Stereo unverified" : state.airPodsRouteText).font(.callout.weight(.medium))
            }
            if state.cfg.isBuds, let note = state.budsBatteryNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            } else if let batteryNote = state.airPodsBatteryNote {
                Text(batteryNote).font(.caption).foregroundStyle(.secondary)
            }
            if let mode = state.remoteAirPodsModeNote {
                Text(mode).font(.caption).foregroundStyle(.secondary)
            }
            if !state.peers.isEmpty { deviceStrip }
            if state.switching { stages }
            if let f = state.lastFailure, !state.switching {
                note("exclamationmark.circle.fill", .orange, "Last switch failed: \(f).")
            } else if let h = state.holdReason, !state.owner, !state.switching {
                note("pause.circle", .secondary, "Not switching: \(h).")
            }
            actions
            lastSwitch
        }
        .padding(12)
        .glassCard(cornerRadius: 22)
        .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.7), value: state.switching)
    }

    private var deviceStrip: some View {
        let mac = state.cfg.deviceName
        let owner = state.owner ? mac : state.remoteOwner?.name
        let peers = state.peers.map(\.name).filter { $0 != mac }.sorted()
        let names = [mac] + peers.filter { $0 == owner } + peers.filter { $0 != owner }
        return Button { section = .devices } label: {
            HStack(spacing: 4) {
                ForEach(names.prefix(4), id: \.self) { name in
                    let selected = name == owner
                    Label(DeviceName.pretty(name), systemImage: name == mac ? "laptopcomputer" : DeviceName.symbol(name))
                        .font(.caption.weight(selected ? .bold : .medium))
                        .lineLimit(1)
                        .padding(.vertical, 5).padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                        .background(Capsule().fill(selected ? accent.opacity(0.2) : .clear))
                }
                if names.count > 4 { Text("+\(names.count - 4)").font(.caption) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show devices")
        .accessibilityLabel("Show devices. " + whereText)
    }

    /// The four handoff stages, lit up to the current one. Success is only shown once ownership is verified.
    private var stages: some View {
        let progress = state.stage?.step.progress ?? (state.phase == .releasePending ? 2 : 1)
        let text = state.stage?.text ?? (state.phase == .releasePending ? "Releasing" : "Switching")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                ForEach(1 ... 4, id: \.self) { i in
                    Capsule().fill(i <= progress ? accent : Color.secondary.opacity(0.25)).frame(height: 4)
                }
            }
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Switching, step \(progress) of 4, \(text)")
    }


    // MARK: earbuds

    /// Galaxy Buds controls plus shared routing and call options.
    private var earbudsCard: some View {
        let link = state.budsLink
        let budsHere = state.cfg.isBuds && state.budsConnected
        return VStack(alignment: .leading, spacing: 10) {
            if budsHere {
                if state.buds.noise != "unknown" {
                    NoiseButtons(mode: state.buds.noise, accent: accent) { link?.setNoise($0) }.disabled(state.budsSettingsPending)
                }
                if state.buds.eq != "unknown" {
                    Text("Equalizer").font(.caption).foregroundStyle(.secondary).padding(.top, 2)
                    EqButtons(preset: state.buds.eq, accent: accent) { link?.setEq($0) }.disabled(state.budsSettingsPending)
                }
                if state.buds.noise == "ambient", let level = state.buds.ambientLevel {
                    Picker("Ambient Sound level", selection: Binding(get: { level }, set: { link?.setAmbientLevel($0) })) {
                        ForEach(0 ..< (state.buds.extraHighAmbient ? 4 : 3), id: \.self) { Text(BudsProtocol.ambientLevels[$0]).tag($0) }
                    }
                    .disabled(state.budsSettingsPending)
                }
                if let enabled = state.buds.oneEarNoise {
                    optionRow("Noise controls with one earbud", Binding(get: { enabled }, set: { link?.setOneEarNoise($0) }))
                        .help("Allows noise cancellation and Ambient Sound with one Bud in.")
                        .disabled(state.budsSettingsPending)
                }
                if let enabled = state.buds.voiceDetect {
                    optionRow("Voice Detect", Binding(get: { enabled }, set: { link?.setVoiceDetect($0) }))
                        .help("Turns on Ambient sound and lowers media volume when you speak.")
                        .disabled(state.budsSettingsPending)
                    if enabled, let seconds = state.buds.voiceSeconds {
                        Picker("Return after silence", selection: Binding(get: { seconds }, set: { link?.setVoiceDuration($0) })) {
                            ForEach(BudsProtocol.voiceSeconds, id: \.self) { Text("\($0) seconds").tag($0) }
                        }
                        .disabled(state.budsSettingsPending)
                    }
                }
                if let enabled = state.buds.touchOn {
                    optionRow("Touch controls", Binding(get: { enabled }, set: { link?.setTouch($0) }))
                        .disabled(state.budsSettingsPending)
                }
                if let message = state.budsSettingsNote { Text(message).font(.caption).foregroundStyle(.secondary) }
                Divider()
            }
            if state.cfg.isBuds {
                optionRow("Pause when an earbud comes out", $state.cfg.pauseWhenOneOut)
            }
            optionRow("Play on the speakers when they are out", $state.cfg.speakerFallback)
            optionRow("Prioritize calls and meetings", $state.cfg.detectCalls)
            if state.owner && state.cfg.liveMode && state.cfg.autoSwitch && !state.switchPaused {
                optionRow("Pin earbuds here", Binding(get: { state.earbudsPinned }, set: { state.onPin?($0) }))
                    .disabled(state.switching || state.inCall)
                    .help("Keeps earbuds here during calls and playback switches. Use Release to let them go.")
            }
            if !state.cfg.isBuds && OutputRoute.builtInMic != nil {
                optionRow("Keep stereo during voice typing", $state.cfg.keepStereoDuringVoiceTyping)
                    .help("Uses the built-in microphone while AirPods are the stereo output.")
                if state.voiceTypingStereoReady {
                    Label("Mac mic · AirPods stereo verified", systemImage: "mic").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch).controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .glassCard(cornerRadius: 22)
    }

    /// A label on the left and its switch lined up on the right.
    private func optionRow(_ title: String, _ value: Binding<Bool>) -> some View {
        HStack {
            Text(title).font(.callout)
            Spacer(minLength: 8)
            Toggle(title, isOn: Binding(get: { value.wrappedValue }, set: { enabled in
                value.wrappedValue = enabled
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            })).labelsHidden()
        }
    }

    // MARK: actions

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                state.onTake?()
            } label: {
                Label(state.owner ? "Here" : "Take", systemImage: state.owner ? "checkmark.circle.fill" : "arrow.down.circle.fill").frame(maxWidth: .infinity)
            }
            .glassButton(prominent: true)
            .keyboardShortcut(.defaultAction)
            .disabled(state.owner || state.switching)
            .accessibilityLabel("Take the \(state.cfg.earbudsShort)")

            Button {
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                state.onRelease?()
            } label: {
                Label("Release", systemImage: "arrow.up.circle").frame(maxWidth: .infinity)
            }
            .glassButton()
            .disabled(!state.owner || state.switching)
            .accessibilityLabel("Release the \(state.cfg.earbudsShort)")

            // Sleep timer: pause and let go of the earbuds after a while.
            Menu {
                if state.sleepUntil > Date() {
                    Text("Pauses and releases at \(state.sleepUntil.formatted(date: .omitted, time: .shortened))")
                    Button("Cancel the sleep timer") { state.onSleep?(0) }
                    Divider()
                }
                ForEach([15, 30, 45, 60, 90], id: \.self) { m in Button("In \(m) minutes") { state.onSleep?(m) } }
            } label: { Image(systemName: state.sleepUntil > Date() ? "moon.zzz.fill" : "moon.zzz") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(state.sleepUntil > Date() ? "Sleep timer: \(state.sleepUntil.formatted(date: .omitted, time: .shortened))" : "Sleep timer")
                .accessibilityLabel("Sleep timer")
        }
        .controlSize(.regular)
    }

    // MARK: tiles

    private var playbackControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Playback", systemImage: "waveform").font(.callout.weight(.semibold))
            if #available(macOS 14.2, *) {
                Toggle("One player at a time", isOn: $state.cfg.onePlayerAtATime)
                    .toggleStyle(.switch).controlSize(.small)
                    .help("Pause Chrome, Helium or Kaset when another player starts.")
            } else {
                Text("One player at a time requires macOS 14.2 or later.").font(.caption)
            }
            Text(state.cfg.onePlayerAtATime
                 ? state.playbackFocusNote ?? "Pauses Chrome, Helium or Kaset when another player starts."
                 : "Pause the previous player when you start another.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18).strokeBorder(Color.secondary.opacity(0.35)))
    }

    private var switchingTile: some View {
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Automatic switching").font(.callout.weight(.semibold))
                Spacer(minLength: 2)
                Toggle("Automatic switching", isOn: $state.cfg.autoSwitch).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            Text(state.switchPaused ? "Paused until \(state.switchPausedUntil.formatted(date: .omitted, time: .shortened))"
                 : (state.cfg.autoSwitch ? state.transport : "Off, Take and Release only"))
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            MethodPicker(title: "Switching link", value: $state.cfg.transport)
            HStack {
                Spacer()
                PauseMenu(paused: state.switchPaused, what: "automatic switching") { until in
                    state.switchPausedUntil = until
                    state.onSwitchPause?(until)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 18)
    }

    private var clipTile: some View {
        let on = state.cfg.clipSync && !state.clipPaused
        let recent = Date().timeIntervalSince(state.clipAt) < 120 && !state.clipStatus.isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Clipboard").font(.callout.weight(.semibold))
                Spacer(minLength: 2)
                Toggle("Clipboard sync", isOn: $state.cfg.clipSync).toggleStyle(.switch).controlSize(.mini).labelsHidden()
            }
            Text(state.clipPaused ? "Paused until \(state.clipPausedUntil.formatted(date: .omitted, time: .shortened))"
                 : (!state.cfg.clipSync ? "Off" : (recent ? state.clipStatus :
                    (state.cfg.clipAuto ? "Copies sync automatically" : "Automatic sending is off"))))
                .font(.caption2).foregroundStyle(recent && on ? .primary : .secondary)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            MethodPicker(title: "Clipboard link", value: $state.cfg.clipTransport)
            HStack(spacing: 6) {
                Button("Send Clipboard") { state.onClipSend?() }
                    .help("Send this Mac's clipboard now").disabled(!state.cfg.clipSync)
                Menu("Open Link on…") {
                    ForEach(otherDevices, id: \.self) { d in
                        Button("Open copied link on \(DeviceName.pretty(d))") {
                            if let s = NSPasteboard.general.string(forType: .string) { state.onSendLink?(s.trimmingCharacters(in: .whitespacesAndNewlines), d) }
                        }
                    }
                }
                .fixedSize()
                .disabled(otherDevices.isEmpty)
                .help("Open the copied link on another device")
                Spacer()
                PauseMenu(paused: state.clipPaused, what: "clipboard sync") { until in
                    state.clipPausedUntil = until
                    state.onClipPause?(until)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(cornerRadius: 18)
    }

    private var otherDevices: [String] { state.peers.map(\.name).filter { $0 != state.cfg.deviceName }.sorted() }

    private var transferActions: some View {
        let destinations = state.fileDestinations
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("File Transfers").font(.headline)
                Spacer()
                if destinations.count <= 1 {
                    Button("Send Files…") { if let device = destinations.first { pickFiles(to: device) } }
                        .glassButton(prominent: true)
                        .disabled(destinations.isEmpty)
                } else {
                    Menu("Send Files…") {
                        ForEach(destinations, id: \.self) { device in
                            Button(DeviceName.pretty(device)) { pickFiles(to: device) }
                        }
                        if destinations.filter({ !state.cfg.clipExclude.contains($0) }).count > 1 {
                            Divider()
                            Button("All sharing devices") { pickFiles(to: nil) }
                        }
                    }
                    .fixedSize()
                }
            }
            Label(destinations.isEmpty ? "No linked devices on Wi-Fi" : "Wi-Fi · \(destinations.count) available",
                  systemImage: destinations.isEmpty ? "wifi.slash" : "wifi")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
    }

    private func pickFiles(to dev: String?) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.prompt = "Send"
        p.message = dev.map { "Send to \(DeviceName.pretty($0)) over Wi-Fi" } ?? "Send to your other devices over Wi-Fi"
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, !p.urls.isEmpty { state.onSendFiles?(p.urls, dev) }
    }

    // MARK: devices

    /// Every device, as many as there are: a grid that wraps, devices heard now first. The green outline marks the one
    /// with the earbuds; a dimmed chip is a known device not heard for a while.
    private var deviceNames: [String] {
        let me = state.cfg.deviceName
        let live = state.peers.map(\.name)
        var all = live
        for n in state.cfg.priority + state.cfg.knownDevices where n != me && !all.contains(n) && state.status.devices.contains(where: { $0.name == n }) {
            all.append(n)
        }
        return all
    }

    private var devicesGrid: some View {
        let names = deviceNames
        return VStack(alignment: .leading, spacing: 6) {
            if names.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "laptopcomputer.and.iphone").foregroundStyle(.secondary)
                    Text("No other device yet.").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Add a Device") { openSettings(.pairing) }.buttonStyle(.link).font(.caption)
                }
                .padding(.horizontal, 4)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(names, id: \.self) { n in deviceChip(n) }
                }
            }
        }
    }

    private func deviceChip(_ n: String) -> some View {
        let p = state.peers.first { $0.name == n }
        let live = p != nil
        return Button { openSettings(.devices) } label: {
            HStack(spacing: 5) {
                Image(systemName: DeviceName.symbol(n)).font(.caption)
                Text(DeviceName.pretty(n)).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.tail)
                if p?.call == true { Image(systemName: "phone.fill").font(.caption2).foregroundStyle(.green) }
                else if p?.playing == true { Image(systemName: "waveform").font(.caption2).foregroundStyle(.secondary) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9).padding(.vertical, 5)
            .frame(maxWidth: .infinity)
            .opacity(live ? 1 : 0.5)
            .overlay(Capsule().strokeBorder(p?.owner == true ? Color.green.opacity(0.8) : Color.clear, lineWidth: 1.2))
            .glassCapsule()
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .springy()
        .help(live ? "\(DeviceName.pretty(n)), \(DeviceName.kind(n).title): \(p!.owner ? "has the earbuds, " : "")\(p!.playing ? "playing" : "idle"), over \(p!.via == "ble" ? "Bluetooth LE" : "Wi-Fi")"
                   : "\(DeviceName.pretty(n)), \(DeviceName.kind(n).title): not heard right now")
        .accessibilityLabel("\(DeviceName.pretty(n)), \(live ? (p!.owner ? "has the earbuds" : p!.playing ? "playing" : "idle") : "away")")
    }

    // MARK: last switch and footer

    /// The last switch in a line while it is recent (10 minutes).
    @ViewBuilder private var lastSwitch: some View {
        if let last = state.history.first(where: { $0.kind == .claim || $0.kind == .release }), !last.dry,
           Date().timeIntervalSince(last.date) < 600, !state.switching {
            HStack(spacing: 6) {
                Image(systemName: last.kind == .claim ? "arrow.down.circle" : "arrow.up.circle").foregroundStyle(.secondary)
                Text(last.text).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
            }
        }
    }

    /// Settings, Copy log and Quit, as a quiet row at the bottom like other menu bar apps.
    private var footer: some View {
        HStack(spacing: 14) {
            Button { state.onOpenSettings?() } label: { Label("Settings", systemImage: "gearshape") }
                .keyboardShortcut(",", modifiers: .command)
            Button { Log.copyToPasteboard(); copiedLog = true } label: {
                Label(copiedLog ? "Log Copied" : "Copy Log", systemImage: copiedLog ? "checkmark" : "doc.on.doc")
            }
            Spacer()
            Button { NSApp.terminate(nil) } label: { Label("Quit", systemImage: "power") }
                .keyboardShortcut("q")
        }
        .buttonStyle(.plain)
        .font(.caption)
        .foregroundStyle(.secondary)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 6).padding(.top, 2)
    }

    private func openSettings(_ page: SettingsPage) {
        state.settingsPageRequest = page
        state.onOpenSettings?()
    }

    // MARK: pieces

    private func banner(_ symbol: String, _ color: Color, _ text: String, _ button: String?, _ action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).foregroundStyle(color)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if let b = button { Button(b, action: action).glassButton() }
        }
        .padding(12)
        .glassCard(cornerRadius: 14)
    }

    private func note(_ symbol: String, _ color: Color, _ text: String) -> some View {
        Label { Text(text).font(.caption).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: symbol).foregroundStyle(color) }
    }

    private func chip(_ symbol: String, _ text: String, tint: Color?) -> some View {
        Label(text, systemImage: symbol)
            .font(.caption.weight(.medium))
            .foregroundStyle(tint ?? .primary)
            .padding(.horizontal, 9).padding(.vertical, 4)
            .glassCapsule()
    }

    private func diag(_ k: String, _ v: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(k).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(v).font(.caption.monospaced()).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }

    private func symbol(_ k: HandoffEvent.Kind) -> String {
        switch k {
        case .claim: return "arrow.down.circle.fill"
        case .release: return "arrow.up.circle"
        case .pause: return "pause.circle"
        case .resume: return "play.circle"
        case .safe: return "exclamationmark.triangle.fill"
        case .peer: return "person.2"
        case .info: return "info.circle"
        }
    }

    private func color(_ k: HandoffEvent.Kind) -> Color {
        switch k {
        case .claim: return accent
        case .safe: return .orange
        case .pause, .resume: return .secondary
        default: return .secondary
        }
    }
}

private struct ContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// Noise control as three round buttons on a line: Noise cancelling, Off, Ambient. The white highlight springs to the
/// chosen one; each button sinks under the pointer and bounces back.
struct NoiseButtons: View {
    let mode: String
    let accent: Color
    let pick: (String) -> Void
    @Namespace private var ns
    private let items: [(String, String)] = [("anc", "Noise cancelling"), ("off", "Off"), ("ambient", "Ambient")]

    var body: some View {
        ZStack(alignment: .top) {
            Capsule().fill(Color.secondary.opacity(0.35)).frame(height: 2).padding(.horizontal, 48).offset(y: 21)
            HStack(spacing: 0) {
                ForEach(items, id: \.0) { m, label in
                    Button {
                        if mode != m { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                        pick(m)
                    } label: {
                        VStack(spacing: 6) {
                            ZStack {
                                // Solid, so the line behind does not show through.
                                Circle().fill(Color(nsColor: .windowBackgroundColor))
                                Circle().fill(Color.secondary.opacity(0.22))
                                if mode == m {
                                    Circle().fill(Color(nsColor: .labelColor).opacity(1))
                                        .shadow(color: accent.opacity(0.6), radius: 8)
                                        .matchedGeometryEffect(id: "pick", in: ns)
                                }
                                NoiseIcon(kind: m).foregroundStyle(mode == m ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                            }
                            .frame(width: 44, height: 44)
                            Text(label).font(.caption2).foregroundStyle(mode == m ? .primary : .secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SpringButtonStyle())
                    .accessibilityLabel("\(label)\(mode == m ? ", selected" : "")")
                }
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.62), value: mode)
    }
}

/// The six equalizer presets side by side, the same round buttons as the noise control. A custom preset made in
/// Galaxy Wearable selects none and says so.
struct EqButtons: View {
    let preset: String
    let accent: Color
    let pick: (String) -> Void
    @Namespace private var ns
    static let items: [(String, String)] = [("off", "Off"), ("bass", "Bass"), ("soft", "Soft"),
                                            ("dynamic", "Dynamic"), ("clear", "Clear"), ("treble", "Treble")]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                ForEach(EqButtons.items, id: \.0) { p, label in
                    Button {
                        if preset != p { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
                        pick(p)
                    } label: {
                        VStack(spacing: 5) {
                            ZStack {
                                Circle().fill(Color.secondary.opacity(0.22))
                                if preset == p {
                                    Circle().fill(Color(nsColor: .labelColor))
                                        .shadow(color: accent.opacity(0.6), radius: 7)
                                        .matchedGeometryEffect(id: "eq", in: ns)
                                }
                                EqIcon(preset: p).foregroundStyle(preset == p ? Color(nsColor: .windowBackgroundColor) : Color.primary)
                            }
                            .frame(width: 36, height: 36)
                            Text(label).font(.caption2).foregroundStyle(preset == p ? .primary : .secondary).lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(SpringButtonStyle())
                    .accessibilityLabel("Equalizer \(label)\(preset == p ? ", selected" : "")")
                }
            }
            if preset == "custom" {
                Text("A custom equalizer from Galaxy Wearable is on.").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .animation(.spring(response: 0.38, dampingFraction: 0.62), value: preset)
    }
}

/// Five small bars drawing the shape of each preset (low notes on the left).
struct EqIcon: View {
    let preset: String
    private var heights: [CGFloat] {
        switch preset {
        case "bass": return [15, 12, 8, 6, 5]
        case "soft": return [7, 10, 12, 10, 7]
        case "dynamic": return [14, 8, 5, 8, 14]
        case "clear": return [5, 8, 13, 11, 8]
        case "treble": return [5, 6, 8, 12, 15]
        default: return [7, 7, 7, 7, 7]
        }
    }
    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(heights.enumerated()), id: \.offset) { _, h in
                Capsule().frame(width: 2.5, height: h)
            }
        }
    }
}

/// The three noise icons: rings and a dot (cancelling), a small ring (off), a ring of dots (ambient).
struct NoiseIcon: View {
    let kind: String
    var body: some View {
        ZStack {
            switch kind {
            case "anc":
                Circle().stroke(lineWidth: 2).frame(width: 22, height: 22)
                Circle().frame(width: 8, height: 8)
            case "off":
                Circle().stroke(lineWidth: 2).frame(width: 16, height: 16)
                Circle().frame(width: 6, height: 6)
            default:
                ForEach(0 ..< 8, id: \.self) { i in
                    Circle().frame(width: 3, height: 3)
                        .offset(x: 11 * cos(Double(i) * .pi / 4), y: 11 * sin(Double(i) * .pi / 4))
                }
                Circle().frame(width: 6, height: 6)
            }
        }
    }
}

/// A button that sinks under the pointer and bounces back past its size.
struct SpringButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.spring(response: 0.3, dampingFraction: 0.45), value: configuration.isPressed)
    }
}

/// Cards and chips answer a press: they sink a little and spring back, without taking clicks from their controls.
struct Springy: ViewModifier {
    @GestureState private var pressed = false
    func body(content: Content) -> some View {
        content
            .scaleEffect(pressed ? 0.975 : 1)
            .animation(.spring(response: 0.32, dampingFraction: 0.5), value: pressed)
            .simultaneousGesture(DragGesture(minimumDistance: 0).updating($pressed) { _, s, _ in s = true })
    }
}

extension View {
    func springy() -> some View { modifier(Springy()) }
}


/// How a feature travels: Bluetooth LE, both, or Wi-Fi.
struct EarbudsPicker: View {
    @ObservedObject var state: AppState

    var body: some View {
        GlassSegments(title: "Earbuds", options: ["auto", "airpods", "buds"],
                      selection: Binding(get: { state.cfg.earbudsChoice }, set: state.chooseEarbuds)) { choice in
            Text(choice == "auto" ? "Automatic" : choice == "airpods" ? "AirPods" : "Galaxy Buds")
        }
        .help("Your choice syncs across linked devices. Automatic follows the pair in use.")
    }
}


extension AppState {
    var switching: Bool { self.stage != nil || self.phase == .claimPending || self.phase == .releasePending }

    /// Where the earbuds are right now, in words.
    var remoteOwner: Controller.PeerInfo? {
        self.peers.first {
            $0.name == self.holder && $0.owner && $0.age < 5 && ($0.profile.isEmpty || $0.profile == self.cfg.earbuds)
        }
    }

    /// What the picture shows. Galaxy Buds report each bud and the case over their channel; AirPods give the wear state
    /// and the levels the Mac reads.
    var budsModel: BudsPicture.Model {
        let remote = remoteOwner
        let picture: BudsPresentation
        let beacon = self.owner && !cfg.isBuds ? pictureBeacon : nil
        if self.owner {
            let buds = self.cfg.isBuds && self.budsConnected && self.earReading.trusted ? self.buds : nil
            picture = .local(ear: beacon?.ear ?? self.ear, playing: self.earbudPicturePlaying && self.playing && self.mediaOutput == .earbuds && !self.inCall, left: buds?.placeL, right: buds?.placeR,
                             worn: beacon == nil ? self.wornAirPod : beacon?.wornSide, inCase: beacon?.inCase ?? self.airPodsInCase)
        } else if let remote {
            let playing = remote.playing && !remote.call && remote.profile == self.cfg.earbuds
            if let detail = self.peerBudsPresentation, detail.device == remote.name, detail.profile == self.cfg.earbuds,
               ClockGuard.shared.fresh(dev: detail.device, senderMs: detail.stamp, nowMs: Proto.nowMs(),
                                       maxAgeMs: BudsPresentation.maxAgeMs) {
                picture = detail.picture.forPeer(ear: remote.ear, playing: playing)
            } else {
                picture = .fallback(remote.ear, playing: false)
            }
        } else {
            picture = .fallback(.unknown, playing: false)
        }
        var m = BudsPicture.Model(playing: picture.playing && !switching, here: self.owner, stem: !self.cfg.isBuds,
                                  stowed: !self.owner && remote == nil && !switching)
        if self.cfg.isBuds {
            let b = self.buds, live = self.budsConnected && self.owner
            m.lidOpen = live && self.earReading.trusted && b.lidOpen == true
            m.left = .init(battery: live && self.budsBatteryLive ? b.battL : -1, place: picture.left, charging: live && self.budsBatteryLive && b.chargeL)
            m.right = .init(battery: live && self.budsBatteryLive ? b.battR : -1, place: picture.right, charging: live && self.budsBatteryLive && b.chargeR)
            m.caseLevel = live ? self.budsCaseLevel : -1
            m.caseCharging = live && self.budsBatteryLive && b.caseLive && b.chargeCase
            // Connected to another device: the levels it shares, and the wear state from its status.
            if !live, let r = self.displayedRemoteBattery {
                m.left = .init(battery: r.l, place: picture.left, charging: r.cl)
                m.right = .init(battery: r.r, place: picture.right, charging: r.cr)
                m.caseLevel = r.c
                m.caseCharging = r.cc
            }
        } else {
            let left = self.airPodsBatteryPart(left: true), right = self.airPodsBatteryPart(left: false)
            m.lidOpen = beacon?.lidOpen == true
            m.left = .init(battery: left?.level ?? -1, place: picture.left, charging: left?.charging == true)
            m.right = .init(battery: right?.level ?? -1, place: picture.right, charging: right?.charging == true)
            m.caseLevel = self.caseBattery ?? -1
            m.caseCharging = self.airPodsCaseCharging
        }
        return m
    }
}
