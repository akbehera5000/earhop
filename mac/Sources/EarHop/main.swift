import AppKit
import IOBluetooth
import Network
import SwiftUI
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    let state = AppState(cfg: Config.load())
    var item: NSStatusItem!
    var popover = NSPopover()
    var settingsWindow: NSWindow?
    var link: Link!
    var ears: EarMonitor?
    var controller: Controller!
    var seq = 0
    var cachedOwner = false
    private var ownerFilter = OwnerFilter()
    var lastSendAt = Date.distantPast
    var lastSentKey = ""
    var earbudsCheckedAt = Date.distantPast
    var appsAt = Date.distantPast
    var cachedApps: [String]?
    private var fixedPairMedia = FixedPairMediaGate()
    private var playbackFocus = PlaybackFocus()
    private var microphonePause = MicrophonePause()
    var discovery: Discovery!
    var ble: BleLink!
    let startedAt = Date()
    var probing = false
    let budsWear = BudsWear()
    var speaker = SpeakerPolicy()
    var clip: ClipSync!
    var clipPolledAt = Date.distantPast
    let pathMonitor = NWPathMonitor()
    var callDetector = CallDetector()
    var networkKind = ""

    func applicationDidFinishLaunching(_ n: Notification) {
        if !state.cfg.onboarded && !state.cfg.airpodsAddress.isEmpty { state.cfg.onboarded = true }
        let cfg = state.cfg
        Log.write("EarHop start dev=\(cfg.deviceName) live=\(cfg.liveMode)")
        if !Config.readOnly { OutputRestore.run() }
        // If EarHop was moved (for example from ~/Applications to /Applications), point the login item at this copy.
        if SMAppService.mainApp.status == .enabled {
            do { try SMAppService.mainApp.register() } catch { Log.write("login item: \(error.localizedDescription)") }
        }
        Log.onLine = { [weak self] in self?.state.appendLog($0) }

        controller = Controller(cfg: cfg, blue: BlueUtil(path: cfg.blueutilPath, address: cfg.activeAddress))
        controller.otherPair = { [weak self] in
            guard let c = self?.state.cfg, c.earbudsMode == "auto" else { return nil }
            let profile = c.isBuds ? "airpods" : "buds"
            let address = c.isBuds ? c.airpodsAddress : c.budsAddress
            return address.isEmpty ? nil : (profile, BlueUtil(path: c.blueutilPath, address: address))
        }
        controller.onPairSwitch = { [weak self] p in
            guard let self, self.state.cfg.earbuds != p else { return }
            Log.write("earbuds: switching to \(p == "buds" ? "Galaxy Buds2 Pro" : "AirPods") (auto: they connected when the other pair did not)")
            self.resetPairTracking()
            self.state.cfg.earbuds = p
        }
        link = Link(port: cfg.port, secret: cfg.secret, selfName: cfg.deviceName)
        link.onStatus = { [weak self] s in DispatchQueue.main.async {
            self?.state.rejected[s.dev] = nil
            NameBook.shared.add(s.dev)
            // "Bluetooth" only: Wi-Fi packets (sent for the clipboard) only tell addresses, they do not count for the handoff.
            if self?.state.cfg.transport == "ble" { return }
            self?.controller.receive(s)
        } }
        link.onDuplicate = { [weak self] dev in DispatchQueue.main.async { self?.state.duplicates[dev] = Date() } }
        link.onRejected = { [weak self] dev, reason in DispatchQueue.main.async { self?.state.rejected[dev] = (reason, Date()) } }
        discovery = Discovery(name: cfg.deviceName, port: cfg.port)
        discovery.onChange = { [weak self] n in self?.state.discovered = n }
        link.extraTargets = { [weak self] in self?.discovery.targets ?? [] }
        link.start()
        discovery.start()
        NameBook.shared.setup(secret: cfg.secret, known: cfg.knownDevices)
        DeviceName.update(cfg)
        NameBook.shared.onChange = { [weak self] all in
            DispatchQueue.main.async {
                guard let self else { return }
                let extra = all.filter { !["mac", "phone", "tab"].contains($0) }
                if extra != self.state.cfg.knownDevices { self.state.cfg.knownDevices = extra }
            }
        }
        ble = BleLink(secret: cfg.secret, selfName: cfg.deviceName)
        clip = ClipSync(cfg: cfg, files: state.fileQueue)
        clip.wifiPeers = { [weak self] in
            guard let self else { return [] }
            return (self.link.peerHostsByDev() + self.discovery.hostsByDev).reduce(into: [(dev: String, host: String)]()) { acc, p in
                // Only addresses on a network this Mac is on now (see LocalNets).
                if LocalNets.reachable(p.host), !acc.contains(where: { $0.host == p.host }) { acc.append(p) }
            }
        }
        clip.tcp.allowed = { [weak self] host in
            guard let self else { return false }
            return (self.link.peerHostsByDev() + self.discovery.hostsByDev).contains { $0.host == host }
        }
        clip.blePeers = { [weak self] in
            (self?.ble.peerIds.filter { Date().timeIntervalSince($0.value.at) < 60 }.map { (dev: $0.key, id: $0.value.id) }) ?? []
        }
        clip.ble.freshId = { [weak self] dev in self?.ble.peerIds[dev]?.id }
        clip.ble.secret = cfg.secret
        clip.ble.selfName = cfg.deviceName
        ble.onUnknownId = { [weak self] id, p in self?.clip.ble.lookupName(id: id, peripheral: p) }
        clip.onEvent = { [weak self] text in DispatchQueue.main.async { self?.state.clipStatus = text; self?.state.clipAt = Date() } }
        clip.onProbeStatus = { [weak self] in self?.state.clipProbeStatus = $0 }
        state.onClipProbe = { [weak self] in self?.clip.probe() }
        state.onClipSend = { [weak self] in self?.clip.sendNow() }
        state.onClipRecopy = { [weak self] r in self?.clip.recopy(r) }
        state.onSwitchPause = { [weak self] until in self?.controller.pausedUntil = until }
        state.onClipPause = { [weak self] until in
            self?.clip.pausedUntil = until
            Log.write(until > Date() ? "clip: paused until \(until.formatted(date: .omitted, time: .shortened))" : "clip: resumed")
        }
        clip.onRecord = { [weak self] r in
            DispatchQueue.main.async {
                guard let self, self.state.cfg.clipHistory > 0 else { return }
                var list = [r] + self.state.clipRecent
                // Keep big images out of memory: only the newest three keep their pixels.
                var images = 0
                for i in list.indices where list[i].image != nil { images += 1; if images > 3 { list[i].image = nil } }
                self.state.clipRecent = Array(list.prefix(self.state.cfg.clipHistory))
            }
        }
        clip.onReceipt = { [weak self] id, words in
            DispatchQueue.main.async {
                guard let self, let i = self.state.clipRecent.firstIndex(where: { $0.clipId == id }) else { return }
                self.state.clipRecent[i].receipt = words
            }
        }
        clip.diagnostics = { [weak self] in self?.diagnosticsPart() ?? "" }
        clip.onDiagnostics = { [weak self] dev, text in
            guard let self, self.diagCollecting else { return }
            self.diagParts[dev] = text
            self.state.diagMessage = "Collecting… received from \(self.diagParts.keys.sorted().map(DeviceName.pretty).joined(separator: ", "))"
        }
        state.onDiagnostics = { [weak self] in self?.collectDiagnostics() }
        clip.onControl = { [weak self] item in self?.control(item) }
        budsWear.onEqualizerChoice = { [weak self] value in
            guard let self, self.state.cfg.ownBudsSettings else { return }
            self.state.cfg.budsEq = value
        }
        budsWear.ownEqualizer = { [weak self] in
            guard let c = self?.state.cfg, c.ownBudsSettings else { return nil }
            return c.budsEq.isEmpty ? nil : c.budsEq
        }
        state.onSendFiles = { [weak self] urls, dev in self?.clip.sendFiles(urls, to: dev.map { [$0] }) }
        state.onSendLink = { [weak self] url, dev in self?.clip.sendLink(url, to: dev) }
        state.clipPinned = PinStore.load(secret: cfg.secret)
        state.onPinsChanged = { [weak self] in
            guard let self else { return }
            PinStore.save(self.state.clipPinned, secret: self.state.cfg.secret)
        }
        clip.start()
        ble.onStatus = { [weak self] s in self?.controller.receive(s, via: "ble") }
        if ProcessInfo.processInfo.environment["EARHOP_NO_BT"] == nil {
            ears = EarMonitor(minRSSI: cfg.minRSSI, allowAnyModel: cfg.allowAnyModel, models: cfg.models)
            ears?.onServiceUUIDs = { [weak self] u, id in self?.ble.handle(u, from: id) }
        }

        controller.onEvent = { [weak self] e in
            guard let self = self else { return }
            self.state.addEvent(e)
            if self.state.cfg.notifications, !e.dry, [.claim, .release, .safe].contains(e.kind) {
                Notifier.post("EarHop", e.text, id: "earhop.switch")
            }
        }
        controller.onAirPodsHandoffRelease = { [weak self] released in
            guard let self else { return }
            if released { self.airPodsReleasePending = true }
            else { self.airPodsHandoffUntil = Date().addingTimeInterval(15) }
        }
        budsWear.onState = { [weak self] st in
            guard let self = self else { return }
            self.state.buds = st
            self.state.budsFindActive = self.budsWear.findActive
            self.state.budsFindMessage = self.budsWear.findMessage
        }
        state.budsLink = budsWear
        controller.autoGate = { [weak self] in
            guard let self = self else { return nil }
            return AutoGate.reason(self.controller.cfg)
        }
        controller.onSafeMode = { [weak self] on in self?.state.safeMode = on }
        controller.onStage = { [weak self] s in self?.state.stage = s }
        MediaControl.isPlaying = { [weak self] in self?.state.playing ?? false }
        MediaControl.useKeyOnly = cfg.mediaControl == "key"; Notifier.sound = cfg.notifySound
        controller.beforeRelease = { [weak self] in
            guard let self else { return }
            self.microphonePause.cancelResume()
            if self.state.cfg.isBuds { self.budsWear.suspend(5) }
        }
        Notifier.requestAuth()

        HotKey.fire = { [weak self] in
            guard let self = self else { return }
            if self.cachedOwner { self.controller.releaseNow() } else { self.controller.claimNow() }
        }
        if cfg.hotkeyEnabled { HotKey.register() }

        state.onUndo = { [weak self] in self?.controller.undoLast() }
        state.onClearSafe = { [weak self] in self?.controller.clearSafeMode() }
        state.onDetect = { [weak self] in self?.detectAirPods() }
        if cfg.activeAddress.isEmpty { detectAirPods() }

        state.onConfigChange = { [weak self] c in
            guard let self = self else { return }
            self.controller.cfg = c
            self.clip.cfg = c
            DeviceName.update(c)
            MediaControl.useKeyOnly = c.mediaControl == "key"
            Notifier.sound = c.notifySound
            self.updateIcon()
            self.applyAppearance(c)
            self.controller.blue = BlueUtil(path: c.blueutilPath, address: c.activeAddress)
            if c.hotkeyEnabled { HotKey.register() } else { HotKey.unregister() }
            Log.write("settings changed live=\(c.liveMode)")
        }
        state.onTake = { [weak self] in self?.controller.claimNow() }
        state.onRelease = { [weak self] in self?.controller.releaseNow() }
        state.onSleep = { [weak self] m in self?.setSleep(minutes: m) }
        state.onOpenSettings = { [weak self] in self?.showSettings() }
        state.onRestart = { [weak self] in self?.restart() }

        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: PopoverView(state: state))
        NotificationCenter.default.addObserver(forName: NSPopover.willShowNotification, object: popover, queue: .main) { [weak self] _ in
            self?.state.popoverShown = true
        }
        NotificationCenter.default.addObserver(forName: NSPopover.didCloseNotification, object: popover, queue: .main) { [weak self] _ in
            self?.state.popoverShown = false
        }

        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        updateIcon()

        applyAppearance(cfg)
        if !AudioMonitor.canPostKeys { AudioMonitor.requestKeyPermission() }
        if !cfg.onboarded { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.showSettings() } }
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        watchSystem()
    }

    /// Sleep, wake and network changes explain most "peer went quiet" moments, so log them and announce at once.
    func watchSystem() {
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in Log.write("system: going to sleep") }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Log.write("system: woke up")
            self?.lastSentKey = ""
            self?.clip.poll()
            self?.clip.probe(quiet: true)
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let kind = path.status != .satisfied ? "offline" : (path.usesInterfaceType(.wifi) ? "Wi-Fi" : (path.usesInterfaceType(.wiredEthernet) ? "Ethernet" : "other"))
            DispatchQueue.main.async {
                guard let self else { return }
                if kind != self.networkKind { Log.write("network: \(kind)"); self.networkKind = kind; self.lastSentKey = "" }
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "earhop.net"))
    }

    func applyAppearance(_ c: Config) {
        switch c.appearance {
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }

    func detectAirPods() {
        state.detectMessage = "Looking for connected \(state.cfg.earbudsName)..."
        DispatchQueue.global().async {
            let buds = self.state.cfg.isBuds
            let found = Setup.detectConnectedAirPods(nameContains: buds ? "buds" : "airpods")
            DispatchQueue.main.async {
                guard let f = found else {
                    self.state.detectMessage = "No connected \(self.state.cfg.earbudsName) found. Connect them to this Mac first."
                    return
                }
                if buds { self.state.cfg.budsAddress = f.address } else { self.state.cfg.airpodsAddress = f.address }
                if !buds, let m = f.model, !self.state.cfg.models.contains(m) { self.state.cfg.models.append(m) }
                self.state.detectMessage = "Found \(f.name) (\(f.address))"
                Log.write("setup: detected \(f.name) \(f.address) model=\(f.model.map { String($0, radix: 16) } ?? "?")")
                if self.state.cfg.models.count > 0 { self.state.refreshPaired() }
            }
        }
    }

    /// Bluetooth LE is the main link and Wi-Fi runs alongside it ("both", the default): every status goes out over both
    /// at once and receivers keep the newest copy (PeerOrder), so a failing link costs nothing and there is no failover
    /// gap. "ble" uses Bluetooth LE only (for testing it), "wifi" uses Wi-Fi only.
    func sendStatus(_ status: Status) {
        let mode = state.cfg.transport
        let wantBle = mode != "wifi"
        if wantBle != ble.active {
            ble.setActive(wantBle)
            Log.write("transport: Bluetooth LE \(wantBle ? "on" : "off") (mode \(mode))")
            if wantBle && !ble.supported { Log.write("transport: the device name is not valid (lower case letters, digits and -, up to 20)") }
        }
        // Wi-Fi also runs when the handoff uses Bluetooth only but clipboard sync is on (images and long text always go
        // over Wi-Fi): its packets tell the other devices this Mac's current address, as clips go to it directly. Their
        // handoff ignores them in that mode.
        let clipWifi = state.cfg.clipSync
        if mode != "ble" || clipWifi { link.send(status) }
        if ble.active { ble.advertise(status, announceOwnership: state.cfg.earbudsChoice == "auto") }
        // Which links actually bring news from other devices right now.
        let now = Date()
        let viaBle = ble.active && now.timeIntervalSince(ble.lastPeerAt) < 10
        let viaWifi = mode != "ble" && now.timeIntervalSince(link.lastHeard) < 10
        let label = viaBle && viaWifi ? "Bluetooth LE + Wi-Fi" : viaBle ? "Bluetooth LE" : viaWifi ? "Wi-Fi"
            : (mode == "wifi" ? "Wi-Fi (nobody heard)" : mode == "ble" ? "Bluetooth LE (nobody heard)" : "Bluetooth LE + Wi-Fi (nobody heard)")
        if state.bleLive != viaBle { state.bleLive = viaBle }
        if state.wifiLive != viaWifi { state.wifiLive = viaWifi }
        if label != state.transport {
            Log.write("transport: \(label)")
            state.transport = label
        }
    }

    /// Automatic earbuds: the pair connected to this Mac, else the pair the device holding the earbuds reports, else no
    /// change. Switching goes through the normal settings path, the same as picking it in the popover.
    /// Speaker fallback (see SpeakerPolicy): runs whether or not automatic switching is on.
    func speakerTick(playing: Bool, reading: EarReading, owner: Bool, inCall: Bool) {
        let act = speaker.update(now: Date(), enabled: state.cfg.speakerFallback, owner: owner, ear: reading, playing: playing, call: inCall,
                                 earPaused: controller.phase == .ownerPausedByEarRemoval)
        if let act = act {
            Log.write(act == .toSpeaker ? "speaker: earbuds out (\(reading.summary)), sound output to the speakers"
                                        : "speaker: earbuds back in (\(reading.summary)), moving the sound back to them")
            let ok = act == .toSpeaker ? OutputRoute.toSpeakers() : OutputRoute.toEarbuds(state.cfg.activeAddress)
            speaker.routed(act, ok: ok)
        }
        if state.onSpeaker != speaker.onSpeaker { state.onSpeaker = speaker.onSpeaker }
    }

    // MARK: battery, volume and other messages between devices

    /// Battery levels reported by another device (left, right, case and charging), and when.
    private var batteryAlerts = BatteryAlerts()
    private var lastBatteryKey = ""
    private var lastBatterySentAt = Date.distantPast
    private var batteryCheckedAt = Date.distantPast
    private var podsReadAt = Date.distantPast
    /// The levels shown came from another device, so this Mac does not share them as its own.
    private var batteryFromPeer = false
    private var airPodsCase: CaseBattery?
    private var airPodsHandoffUntil = Date.distantPast
    private var airPodsReleasePending = false
    private var lastCaseSentAt = Date.distantPast
    private var lastCaseKey: String?
    private var lastMacCaseLevel: Int?
    private var pendingPair: (pair: String, since: Date)?
    private var pairSwitchedAt = Date.distantPast
    /// The volume another device last used while it had the earbuds, for the volume handover.
    private var remoteVolume: (dev: String, v: Float, at: Date)?
    private var lastVolumeSent: Float = -1
    private var lastVolumeSentAt = Date.distantPast
    private var wasOwner = false
    private var ownerAt = Date.distantPast

    func control(_ item: ClipItem) {
        let text = String(data: item.data, encoding: .utf8) ?? ""
        switch item.kind {
        case "airpods-release":
            let now = Proto.nowMs()
            guard let status = Proto.decode(item.data, secret: state.cfg.secret, nowMs: now),
                  status.dev == item.dev, status.v == 4, !status.owner, status.prof == "airpods",
                  ClockGuard.shared.fresh(dev: item.dev, senderMs: status.ts, nowMs: now, maxAgeMs: 5000),
                  controller.receivedAirPodsRelease(status) else { return }
            if !state.owner && controller.ownerPeer(profile: "airpods", allowUnknownProfile: false, maxAge: 10) == nil {
                airPodsHandoffUntil = Date().addingTimeInterval(15)
            }
        case EarbudSelection.kind:
            guard let selection = EarbudSelection.decode(text, now: Proto.nowMs()),
                  selection.newer(than: state.cfg.sharedEarbuds) else { return }
            state.cfg.sharedEarbuds = selection
            Log.write("earbuds: shared selection \(selection.choice) received from \(item.dev)")
        case "airpods-case":
            if let reading = CaseBattery.decode(text, now: Proto.nowMs()), reading.newer(than: airPodsCase) {
                airPodsCase = reading
            }
        case "batt":
            let p = text.split(separator: ",").map(String.init)
            guard p.count >= 6 else { return }
            let profile = p.count > 6 ? p[6] : controller.profile(of: item.dev)
            guard profile == state.cfg.earbuds else { return }
            if state.remoteBattery?.dev != item.dev || state.remoteBattery?.fresh != true {
                Log.write("battery: levels from \(item.dev): L\(p[0]) R\(p[1]) case \(p[2])")
            }
            state.remoteBattery = RemoteBattery(l: Int(p[0]) ?? -1, r: Int(p[1]) ?? -1, c: Int(p[2]) ?? -1,
                                                cl: p[3] == "1", cr: p[4] == "1", cc: p[5] == "1", dev: item.dev, at: Date(), profile: profile)
            updateIcon()
        case "vol":
            if let v = Float(text) { remoteVolume = (item.dev, v, Date()) }
        case "settings":
            applySharedSettings(text, from: item.dev)
        case "hello":
            // Another device says what it is (phone, tablet, Windows PC, ...), for its icon and name everywhere.
            guard let h = Hello.decode(item.data), DeviceNames.valid(item.dev) else { return }
            NameBook.shared.add(item.dev)
            if state.cfg.deviceKinds[item.dev] != h.kind.rawValue {
                state.cfg.deviceKinds[item.dev] = h.kind.rawValue
                Log.write("devices: \(item.dev) is a \(h.kind.title) (EarHop \(h.app) \(h.version))")
            }
        default: break
        }
    }

    /// The best battery levels known: this Mac's own (earbuds connected here), else another device's from the last 10 min.
    func batteryLevels() -> (l: Int, r: Int, c: Int, cl: Bool, cr: Bool, cc: Bool, local: Bool)? {
        guard state.cfg.isBuds || state.airPodsConnected else { return nil }
        if state.cfg.isBuds, state.budsConnected {
            let b = state.buds
            if b.battL >= 0 || b.battR >= 0 { return (b.battL, b.battR, b.battCase, b.chargeL, b.chargeR, b.chargeCase, true) }
        } else if !state.cfg.isBuds, let b = state.visibleAirPodsBattery {
            return (b.0, b.1, state.caseBattery ?? -1, false, false, false, !batteryFromPeer)
        }
        if let r = state.visibleRemoteBattery, !state.owner {
            return (r.l, r.r, state.cfg.isBuds ? r.c : (state.caseBattery ?? -1), r.cl, r.cr, state.cfg.isBuds && r.cc, false)
        }
        return nil
    }

    private func updateAirPodsCase(owner: Bool) {
        let connected = !state.cfg.isBuds && (owner || controller.ownerPeer(profile: "airpods", allowUnknownProfile: false, maxAge: 10) != nil)
        if connected && !state.airPodsConnected { airPodsHandoffUntil = .distantPast }
        if state.airPodsConnected != connected { state.airPodsConnected = connected }
        if connected {
            let exact = owner ? state.pods?.caseLevel : nil
            if let exact, exact >= 0, exact != lastMacCaseLevel {
                let reading = CaseBattery(level: exact, measuredAt: Proto.nowMs(), exact: true)
                if reading.newer(than: airPodsCase) { airPodsCase = reading }
            } else if (exact ?? -1) < 0, let reading = ears?.caseBattery, reading.newer(than: airPodsCase) {
                airPodsCase = reading
            }
            lastMacCaseLevel = exact
            if let reading = airPodsCase {
                let key = "\(reading.level),\(reading.exact)"
                if key != lastCaseKey || Date().timeIntervalSince(lastCaseSentAt) >= 60 {
                    lastCaseKey = key
                    lastCaseSentAt = Date()
                    clip.sendControl(kind: "airpods-case", data: Data(reading.encoded.utf8), to: nil)
                }
            }
        } else {
            lastCaseKey = nil
            lastMacCaseLevel = nil
        }
        let visible = !state.cfg.isBuds && (connected || Date() < airPodsHandoffUntil) ? airPodsCase?.level : nil
        if visible != state.caseBattery {
            state.caseBattery = visible
            Log.write(visible.map { "battery: AirPods case \($0)%" } ?? "battery: AirPods case display hidden")
            updateIcon()
        }
    }

    /// Every 2 s: share this Mac's battery levels when they are its own, and alert at 20 % and 10 %.
    func batteryTick() {
        guard Date().timeIntervalSince(batteryCheckedAt) >= 2 else { return }
        batteryCheckedAt = Date()
        guard let b = batteryLevels() else { return }
        if b.local {
            let key = "\(b.l),\(b.r),\(b.c),\(b.cl ? 1 : 0),\(b.cr ? 1 : 0),\(b.cc ? 1 : 0),\(state.cfg.earbuds)"
            if key != lastBatteryKey || Date().timeIntervalSince(lastBatterySentAt) > 60 {
                lastBatteryKey = key; lastBatterySentAt = Date()
                clip.sendControl(kind: "batt", data: Data(key.utf8), to: nil)
            }
        }
        guard state.cfg.lowBatteryAlerts else { return }
        let earbuds = state.cfg.isBuds ? "Galaxy Buds" : "AirPods"
        for (part, level, charging, words) in [("left", b.l, b.cl, "Left earbud"), ("right", b.r, b.cr, "Right earbud"), ("case", b.c, b.cc, "\(earbuds) case")] {
            if let t = batteryAlerts.update(part, level: level, charging: charging) {
                Notifier.post("\(words) battery low", "\(level) % left\(t == 10 ? ", charge soon" : "")")
                Log.write("battery: \(part) at \(level) % (alert at \(t) %)")
            }
        }
    }

    /// While this Mac has the earbuds it tells the others its volume; when they arrive here it takes the last one.
    /// This Mac's own volume profile wins over the handover. It reports only after holding the earbuds 5 s, so a stray
    /// connection of a second or two (the earbuds reconnecting by themselves during a handoff) sets nobody's volume.
    func volumeTick(owner: Bool) {
        defer { wasOwner = owner }
        if owner, !wasOwner { ownerAt = Date() }
        if owner, !wasOwner, state.cfg.volumeHandover, !state.cfg.volumeEnabled, let r = remoteVolume, r.dev != state.cfg.deviceName,
           Date().timeIntervalSince(r.at) < 600 {
            // A moment later, once the sound runs through the earbuds.
            let session = ownerAt
            let address = controller.blue.address
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard self.state.owner, self.ownerAt == session, self.controller.blue.address == address,
                      OutputRoute.earbuds(address) == OutputRoute.defaultOutput else { return }
                OutputRoute.volume = r.v
                Log.write("volume: set to \(Int(r.v * 100)) %, as on \(r.dev)")
            }
        }
        guard owner, Date().timeIntervalSince(ownerAt) >= 5, let v = OutputRoute.volume else { return }
        if abs(v - lastVolumeSent) > 0.02 || Date().timeIntervalSince(lastVolumeSentAt) > 60 {
            lastVolumeSent = v; lastVolumeSentAt = Date()
            clip.sendControl(kind: "vol", data: Data(String(format: "%.3f", v).utf8), to: nil)
        }
    }

    // MARK: sleep timer and automation

    func setSleep(minutes: Int) {
        if minutes <= 0 { state.sleepUntil = .distantPast; Log.write("sleep: timer cancelled"); return }
        state.sleepUntil = Date().addingTimeInterval(Double(minutes) * 60)
        if (5 ... 240).contains(minutes) { state.cfg.sleepMinutes = minutes }
        Log.write("sleep: pause and release in \(minutes) min")
    }

    func sleepTick(owner: Bool) {
        guard state.sleepUntil > .distantPast, Date() >= state.sleepUntil else { return }
        state.sleepUntil = .distantPast
        Log.write("sleep: timer ended, pausing and releasing the earbuds")
        MediaControl.pausePlayback()
        if owner { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.controller.releaseNow() } }
        Notifier.post("Sleep timer", "Paused and released the earbuds")
    }

    /// earhop:// links, for Shortcuts ("Open URL"), scripts and other apps: take, release, send-clipboard,
    /// sleep?minutes=30, sleep-cancel, diagnostics.
    func application(_ app: NSApplication, open urls: [URL]) {
        for u in urls where u.scheme == "earhop" {
            let q = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if u.host == "send-files" {
                shareFiles(q.filter { $0.name == "path" }.compactMap(\.value))
                continue
            }
            run(command: u.host ?? "", minutes: q.first { $0.name == "minutes" }?.value.flatMap(Int.init))
        }
    }

    /// Files from the Share menu extension: asks with a small menu at the pointer which device gets them, then sends them
    /// like the "Send file" button (Wi-Fi). Folders are skipped.
    private func shareFiles(_ paths: [String]) {
        var isDir: ObjCBool = false
        let files = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path, isDirectory: &isDir) && !isDir.boolValue }
        Log.write("share: \(files.count) file(s) from the Share menu" + (files.count < paths.count ? ", \(paths.count - files.count) folder(s) or missing item(s) skipped" : ""))
        guard !files.isEmpty else { Notifier.post("EarHop", "Folders cannot be sent, only files."); return }
        let devs = Set(clip.wifiPeers().map(\.dev)).subtracting([state.cfg.deviceName]).sorted()
        guard !devs.isEmpty else { Notifier.post("Not sent", "No other device is on Wi-Fi right now."); return }
        let title = files.count == 1 ? files[0].lastPathComponent : "\(files.count) files"
        // A panel of its own, not a pop-up menu: EarHop has no window, and a menu opened without one did not appear.
        SharePicker.show(title: title, devices: devs) { [weak self] dev in
            Log.write("share: sending to \(dev ?? "all devices")")
            self?.clip.sendFiles(files, to: dev.map { [$0] })
        }
    }

    /// One automation command (earhop:// links and AppleScript).
    @discardableResult
    func run(command: String, minutes: Int? = nil) -> Bool {
        Log.write("automation: \(command)")
        switch command {
        case "take": controller.claimNow()
        case "release": controller.releaseNow()
        case "send-clipboard": clip.sendNow()
        case "sleep": setSleep(minutes: minutes ?? state.cfg.sleepMinutes)
        case "sleep-cancel": setSleep(minutes: 0)
        case "diagnostics": collectDiagnostics()
        default: return false
        }
        return true
    }

    // MARK: shared settings

    private var lastShared: [String: String] = [:]
    private var settingsCheckedAt = Date.distantPast
    private var settingsSentAt = Date.distantPast
    private var helloSentAt = Date.distantPast
    private var lastActiveKey = ""
    private var settingsPeers = Set<String>()
    private var lastSentEarbuds: EarbudSelection?
    private var earbudsSentAt = Date.distantPast

    /// Once a second: a shared setting changed here is stamped and sent; every 5 minutes, and when a new device appears,
    /// the whole set goes out so devices that were away catch up.
    func settingsTick() {
        let now = Proto.nowMs()
        let vals = SettingsSync.values(state.cfg).mapValues { "\($0)" }
        if lastShared.isEmpty { lastShared = vals }
        var changed = false
        for (k, v) in vals where lastShared[k] != v {
            state.cfg.settingsStamps[k] = now
            changed = true
        }
        lastShared = vals
        let peersNow = Set(state.peers.map(\.name))
        let newPeer = !peersNow.subtracting(settingsPeers).isEmpty
        settingsPeers = peersNow
        if let selection = state.cfg.sharedEarbuds, !peersNow.isEmpty,
           newPeer || selection != lastSentEarbuds || Date().timeIntervalSince(earbudsSentAt) >= 30 {
            lastSentEarbuds = selection
            earbudsSentAt = Date()
            clip.sendControl(kind: EarbudSelection.kind, data: Data(selection.encoded.utf8), to: nil)
        }
        // Tell the others what this device is: at start, when a device joins, and every 10 minutes.
        if newPeer || Date().timeIntervalSince(helloSentAt) > 600 {
            helloSentAt = Date()
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.4.0"
            clip.sendControl(kind: "hello", data: Hello.encode(kind: .mac, app: "mac", version: version), to: nil)
        }
        if changed || newPeer || Date().timeIntervalSince(settingsSentAt) > 300 {
            settingsSentAt = Date()
            clip.sendControl(kind: "settings", data: SettingsSync.encode(state.cfg, stamps: state.cfg.settingsStamps), to: nil)
        }
    }

    func applySharedSettings(_ text: String, from dev: String) {
        let remote = SettingsSync.decode(Data(text.utf8))
        let apply = SettingsSync.merge(local: state.cfg.settingsStamps, remote: remote, offsetMs: ClockGuard.shared.offset(dev) ?? 0,
                                       localValues: SettingsSync.values(state.cfg), nowMs: Proto.nowMs())
        guard !apply.isEmpty else { return }
        var c = state.cfg
        for (k, r) in apply { SettingsSync.apply(k, r.value, to: &c); c.settingsStamps[k] = r.stamp }
        state.cfg = c
        lastShared = SettingsSync.values(c).mapValues { "\($0)" }
        Log.write("settings: \(apply.keys.sorted().joined(separator: ", ")) changed on \(dev), applied here")
    }

    // MARK: follow my attention

    private var unlockedAt = Date.distantPast
    private var attentionObserver: NSObjectProtocol?

    /// The user unlocked this Mac or pressed a key in the last 30 s. Keys are only counted, never read.
    func attentionNow() -> Bool {
        if attentionObserver == nil {
            attentionObserver = DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
                self?.unlockedAt = Date()
            }
        }
        let sinceKey = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown)
        return Date().timeIntervalSince(unlockedAt) < 30 || sinceKey < 30
    }

    // MARK: status page and diagnostics

    private var diagCollecting = false
    private var diagParts: [String: String] = [:]
    private var statusAt = Date.distantPast

    /// The Status page's facts, refreshed once a second from the tick.
    func refreshStatus() {
        guard Date().timeIntervalSince(statusAt) >= 1 else { return }
        statusAt = Date()
        var st = LinkStatus()
        st.bluetoothOn = ears?.poweredOn ?? false
        st.advertising = ble.advertising
        st.scanResultAt = ears.map { $0.lastResultAt > .distantPast ? $0.lastResultAt : nil } ?? nil
        st.bleHeardAt = ble.lastPeerAt > .distantPast ? ble.lastPeerAt : nil
        st.clipService = clip.ble.serviceUp
        st.wifiHeardAt = link.lastHeard > .distantPast ? link.lastHeard : nil
        st.clipPort = clip.tcp.listening
        st.transport = state.transport
        let hosts = clip.wifiPeers()
        let refused = controller.clockRefused
        st.devices = controller.lastHeard().map { p in
            LinkStatus.Device(name: p.name, lastHeard: p.at, via: p.via, bleAt: ble.peerIds[p.name]?.at,
                              wifiHosts: hosts.filter { $0.dev == p.name }.map(\.host),
                              clockOffsetMs: ClockGuard.shared.offset(p.name), clockRefusedAt: refused[p.name])
        }
        if st != state.status { state.status = st }
    }

    /// This Mac's part of a diagnostics file: version, links, devices and the end of the log (no clipboard contents).
    func diagnosticsPart() -> String {
        refreshStatus()
        let s = state.status
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        var out = "EarHop \(v) on macOS \(ProcessInfo.processInfo.operatingSystemVersionString), name \(state.cfg.deviceName)\n"
        out += "bluetooth \(s.bluetoothOn) advertising \(s.advertising) scan result \(s.scanResultAt.map { "\(Int(-$0.timeIntervalSinceNow)) s ago" } ?? "never")"
        out += " clip service \(s.clipService) clip port \(s.clipPort) link \(s.transport)\n"
        out += "transport \(state.cfg.transport) clip method \(state.cfg.clipTransport) clip sync \(state.cfg.clipSync)\n"
        for d in s.devices {
            out += "device \(d.name): heard \(d.lastHeard.map { "\(Int(-$0.timeIntervalSinceNow)) s ago" } ?? "never") over \(d.via)"
            out += ", ble \(d.bleAt.map { "\(Int(-$0.timeIntervalSinceNow)) s ago" } ?? "never"), wifi \(d.wifiHosts.count) address(es)"
            out += ", clock offset \(d.clockOffsetMs.map { "\($0) ms" } ?? "unknown")\n"
        }
        // The end of the log, at most 50 KB, so the reply also fits over Bluetooth LE.
        let log = Log.tail(1500)
        out += "--- log ---\n" + String(log.suffix(50_000))
        return out
    }

    /// Copy diagnostics: asks every device, waits 15 s, saves one file in Downloads and shows it in Finder.
    func collectDiagnostics() {
        guard !diagCollecting else { return }
        diagCollecting = true
        diagParts = [:]
        state.diagMessage = "Collecting from your devices…"
        clip.requestDiagnostics()
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in
            guard let self else { return }
            self.diagCollecting = false
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            var text = "EarHop diagnostics, \(Date())\n\n===== \(self.state.cfg.deviceName) (this Mac) =====\n" + self.diagnosticsPart() + "\n"
            for (dev, part) in self.diagParts.sorted(by: { $0.key < $1.key }) { text += "\n===== \(dev) =====\n" + part + "\n" }
            let missing = self.state.status.devices.map(\.name).filter { self.diagParts[$0] == nil }
            if !missing.isEmpty { text += "\nNo reply from: \(missing.joined(separator: ", "))\n" }
            let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? Config.dir
            let url = dir.appendingPathComponent("EarHop diagnostics \(stamp).txt")
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
                NSWorkspace.shared.activateFileViewerSelecting([url])
                let got = (["this Mac"] + self.diagParts.keys.sorted().map(DeviceName.pretty)).joined(separator: ", ")
                self.state.diagMessage = "Saved \(url.lastPathComponent) in Downloads (\(got))" + (missing.isEmpty ? "." : ". No reply from \(missing.map(DeviceName.pretty).joined(separator: ", ")).")
                Log.write("diag: saved diagnostics from \(got)")
            } catch {
                self.state.diagMessage = "Could not save the file: \(error.localizedDescription)"
            }
        }
    }

    /// Never leave the sound on the speakers with the earbuds connected when EarHop quits.
    func applicationWillTerminate(_ n: Notification) {
        if speaker.onSpeaker { _ = OutputRoute.toEarbuds(state.cfg.activeAddress) }
    }

    func detectEarbuds() {
        let c = state.cfg
        if c.fixedPair, state.owner, !speaker.onSpeaker, !c.budsAddress.isEmpty, !c.airpodsAddress.isEmpty {
            _ = OutputRoute.follow(active: c.activeAddress, other: c.isBuds ? c.airpodsAddress : c.budsAddress)
        }
        guard c.earbudsChoice == "auto", !controller.preservingPairForCall, controller.core.pending == nil else {
            pendingPair = nil
            return
        }
        func connected(_ address: String) -> Bool {
            BlueUtil(path: "", address: address).fastConnected() ?? false
        }
        // The AirPods in your ears nearby (their own beacon, high confidence) while no device holds any earbuds: you
        // switched pairs. Before this the Mac kept trying the Buds, failed three times and paused (2026-11-30).
        let r = ears?.reading
        let worn = r.map { $0.source == "airpods-beacon" && $0.confidence == .high && ($0.ear == .both || $0.ear == .one) } ?? false
        let budsHere = connected(c.budsAddress), podsHere = connected(c.airpodsAddress)
        let holder = controller.autoPairHolder()
        let nobodyHolds = controller.ownerPeer() == nil
        let trustedBuds = c.isBuds && budsHere && budsWear.reading.confidence == .high
        let budsWorn = trustedBuds && state.buds.wearing > 0
        let podsWorn = worn && !c.airpodsAddress.isEmpty
        let podsOut = r.map { $0.source == "airpods-beacon" && $0.confidence == .high && $0.ear == .none } ?? false
        let budsOut = trustedBuds && [state.buds.placeL, state.buds.placeR].allSatisfy { $0 == "idle" || $0 == "case" }
        let want = AutoPair.pick(current: c.earbuds, budsHere: budsHere, airpodsHere: podsHere, holderProfile: holder?.profile,
                                 budsWorn: budsWorn, airpodsWorn: podsWorn, holderWorn: holder?.worn ?? false,
                                 nobodyHolds: nobodyHolds, budsOut: budsOut, airpodsOut: podsOut,
                                 budsConfigured: !c.budsAddress.isEmpty, airpodsConfigured: !c.airpodsAddress.isEmpty) ?? c.earbuds
        // Switch only when the new pick holds for 3.5 s, and not within 10 s of the last switch: one odd reading must
        // never change the pair (each change used to pause and resume the audio).
        let now = Date()
        guard want != c.earbuds else { pendingPair = nil; return }
        if !c.activeAddress.isEmpty {
            guard let p = pendingPair, p.pair == want else { pendingPair = (want, now); return }
            guard now.timeIntervalSince(p.since) >= 3.5, now.timeIntervalSince(pairSwitchedAt) >= 10 else { return }
        }
        Log.write("earbuds: switching to \(want == "buds" ? "Galaxy Buds2 Pro" : "AirPods") (auto: confirmed pair)")
        resetPairTracking()
        state.cfg.earbuds = want
    }

    private func resetPairTracking() {
        pendingPair = nil
        pairSwitchedAt = Date()
        controller.earbudsChanged()
        airPodsReleasePending = false
        airPodsHandoffUntil = .distantPast
        ownerFilter = OwnerFilter()
        cachedOwner = false
    }

    func tick() {
        if let selection = state.cfg.sharedEarbuds,
           controller.core.pending == nil {
            let choice = selection.choice
            var c = state.cfg
            c.earbudsMode = choice == "auto" ? "auto" : "manual"
            if choice != "auto" { c.earbuds = choice }
            if c != state.cfg {
                pendingPair = nil
                if c.earbuds != state.cfg.earbuds { resetPairTracking() }
                state.cfg = c
            }
        }
        if Date().timeIntervalSince(earbudsCheckedAt) >= 2 { earbudsCheckedAt = Date(); detectEarbuds() }
        refreshStatus()
        if Date().timeIntervalSince(clipPolledAt) >= 0.5 {
            clipPolledAt = Date(); clip.poll()
            let b = clip.blePeers().count
            let wifiPeers = clip.wifiPeers()
            let w = wifiPeers.count
            let destinations = Set(wifiPeers.map(\.dev)).subtracting([state.cfg.deviceName]).sorted()
            if state.fileDestinations != destinations { state.fileDestinations = destinations }
            if state.clipBlePeers != b { state.clipBlePeers = b }
            if state.clipWifiPeers != w { state.clipWifiPeers = w }
            if state.clipRecent.count > state.cfg.clipHistory { state.clipRecent = Array(state.clipRecent.prefix(state.cfg.clipHistory)) }
        }
        let deviceRunning = AudioMonitor.isPlaying()
        let watchMicrophone = state.cfg.liveMode && !state.cfg.isBuds && !state.cfg.airpodsAddress.isEmpty
        var inputApps: [String]?
        if watchMicrophone || state.cfg.autoSwitch || state.cfg.onePlayerAtATime || Date().timeIntervalSince(appsAt) > (state.cfg.fixedPair ? 0.25 : 1) {
            let activity = AudioMonitor.processActivity(includeInput: watchMicrophone || state.cfg.autoSwitch)
            cachedApps = activity.apps
            inputApps = activity.inputApps
            appsAt = Date()
        }
        let microphone = inputApps.map { !$0.isEmpty } ?? AudioMonitor.isMicInUse()
        let airPodsMicrophoneActive = microphone ||
            (watchMicrophone && AudioMonitor.inputIsRunning(on: nil, separateFromOutput: true))
        let meetingApps = state.cfg.meetingApps + ["com.apple.FaceTime"]
        let apps = cachedApps
        let ignored = state.cfg.ignoredApps
        // Apps EarHop paused stay paused, even with their output open, until you act on this Mac (PausedApps).
        MediaControl.checkUserAction()
        let candidates = SoundFilter.fixedPairPlayback(apps ?? [])
        let active = PausedApps.playing(candidates.filter { !SoundFilter.ignored($0, ignored) }, paused: MediaControl.pausedApps)
        // Name the apps whenever this Mac starts counting as playing, so a false start can be traced to its app.
        let activeKey = active.sorted().joined(separator: ",")
        if activeKey != lastActiveKey {
            if !active.isEmpty { Log.write("audio: playing apps \(activeKey)") }
            lastActiveKey = activeKey
        }
        // When macOS lists which apps are producing sound, trust it: an empty list means nothing is playing,
        // even if the output device stays busy for a few seconds after a pause.
        var playing = fixedPairMedia.update(output: deviceRunning, apps: apps == nil ? nil : active,
                                            now: ProcessInfo.processInfo.systemUptime)
        let mediaOnAirPods = watchMicrophone && deviceRunning &&
            (apps == nil ? playing : active.contains { !SoundFilter.ignored($0, meetingApps) }) &&
            OutputRoute.matches(OutputRoute.defaultOutput, address: state.cfg.airpodsAddress)
        let wasRecording = microphonePause.microphone
        let pauseForMic = microphonePause.update(mic: watchMicrophone ? airPodsMicrophoneActive : nil,
                                                 airPodsMedia: mediaOnAirPods, now: ProcessInfo.processInfo.systemUptime,
                                                 outputApps: candidates, inputApps: inputApps ?? [])
        if watchMicrophone, wasRecording == false, airPodsMicrophoneActive {
            Log.write("media: microphone capture started (AirPods playback eligible: \(pauseForMic))")
        }
        if pauseForMic, let ticket = MediaControl.pauseForAudioRouteChange() {
            microphonePause.armResume(ticket)
            playing = false
            Log.write("media: paused AirPods playback for microphone input")
        }
        // Galaxy Buds report wear status over Samsung's serial channel. Until that is open they count as in the ears.
        let reading: EarReading = state.cfg.isBuds ? budsWear.reading : (ears?.reading ?? .unknown)
        let ear = reading.ear
        let wornAirPod = !state.cfg.isBuds && ear == .one ? ears?.wornSide : nil
        let detected = callDetector.update(now: Date(), input: inputApps ?? [], output: apps ?? [], meetingApps: meetingApps)
        let inCall = state.cfg.detectCalls && detected

        if state.cfg.onePlayerAtATime, let apps, !inCall {
            let sources = SoundFilter.fixedPairPlayback(apps)
                .filter { $0 != "unknown" && !SoundFilter.ignored($0, meetingApps + ignored) }
            let players = playbackFocus.players(from: sources, foreground: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
            let now = ProcessInfo.processInfo.systemUptime
            for (app, ticket) in playbackFocus.resumeChecks(players, now: now) {
                PlaybackFocus.isPlaying(app) { [weak self] playing in
                    self?.playbackFocus.resumeChecked(app, ticket: ticket, playing: playing, now: ProcessInfo.processInfo.systemUptime)
                }
            }
            for previous in playbackFocus.update(players, now: now) {
                PlaybackFocus.pause(previous, stillNeeded: { [weak self] in
                    self?.state.cfg.onePlayerAtATime == true && self?.playbackFocus.overlaps(previous) == true
                }) { [weak self] note in
                    guard let self, self.state.cfg.onePlayerAtATime else { return }
                    if note == nil { self.playbackFocus.didPause(previous) }
                    self.state.playbackFocusNote = note
                }
            }
        } else {
            playbackFocus = PlaybackFocus()
            if state.playbackFocusNote != nil { state.playbackFocusNote = nil }
        }

        // Ownership: instant IOBluetooth check, with an async blueutil probe only as a fallback.
        if let fast = controller.blue.fastConnected() {
            cachedOwner = fast
        } else if controller.blue.available, !probing {
            probing = true
            let blue = controller.blue
            DispatchQueue.global().async {
                let o = blue.isConnected()
            DispatchQueue.main.async {
                if self.state.cfg.activeAddress == blue.address { self.cachedOwner = o }
                self.probing = false
            }
            }
        } else if !controller.blue.available {
            cachedOwner = false
        }
        let ownerNow = Date()
        let recentAirPodsHandoff = !state.cfg.isBuds && playing && (ear == .both || ear == .one) &&
            ownerNow.timeIntervalSince(controller.lastAirPodsMediaClaim) < 12 &&
            controller.lastAirPodsMediaClaim > controller.letGoAt
        let owner = ownerFilter.update(cachedOwner, now: ownerNow,
                                       releasedAt: recentAirPodsHandoff ? .distantPast : controller.letGoAt,
                                       peerOwns: controller.ownerPeer(profile: state.cfg.earbuds) != nil, lossGrace: recentAirPodsHandoff ? 4 : 2)
        if airPodsMicrophoneActive && !owner && !inCall { playing = false }
        budsWear.update(address: state.cfg.budsAddress, owner: owner, wanted: state.cfg.isBuds,
                        pollForWear: state.cfg.fixedBuds && state.cfg.pauseWhenOneOut && (playing || controller.core.ears.waiting))
        if state.budsStatus != budsWear.status { state.budsStatus = budsWear.status }

        ears?.setGentle(state.cfg.gentleScan && owner && playing)
        // Speaker fallback first, so when a bud goes back in the sound is on the earbuds before the resume key is sent.
        speakerTick(playing: playing, reading: reading, owner: owner, inCall: inCall)
        batteryTick()
        volumeTick(owner: owner)
        sleepTick(owner: owner)
        if Date().timeIntervalSince(settingsCheckedAt) >= 1 { settingsCheckedAt = Date(); settingsTick() }
        controller.onSpeaker = speaker.onSpeaker
        controller.attention = attentionNow()
        controller.tick(playing: playing, ear: reading, owner: owner, inCall: inCall)
        if !watchMicrophone || !owner {
            microphonePause.cancelResume()
        } else if microphonePause.resumeTicket != nil {
            let stereoReady = !airPodsMicrophoneActive && !inCall &&
                BlueUtil.audioConnected(state.cfg.airpodsAddress, stereoOutput: true, selectedOutput: true)
            if let ticket = microphonePause.resumeIfReady(stereoReady: stereoReady, now: ProcessInfo.processInfo.systemUptime),
               MediaControl.resumeAfterAudioRouteChange(ticket) {
                Log.write("media: resumed AirPods playback after microphone input")
            }
        }
        if state.phase != controller.phase { state.phase = controller.phase }
        if state.holdReason != controller.holdReason { state.holdReason = controller.holdReason }
        if state.lastFailure != controller.lastFailure { state.lastFailure = controller.lastFailure }
        if state.earReading != reading { state.earReading = reading }
        let holder = controller.ownerPeer()
        if state.holder != holder { state.holder = holder }
        // Send immediately when something changed, otherwise once a second as a heartbeat.
        let shown = controller.advertisedPlaying(playing)
        let key = "\(shown)|\(ear.rawValue)|\(owner)|\(inCall)|\(state.cfg.earbuds)|\(attentionNow())"
        let released = airPodsReleasePending && !owner && !state.cfg.isBuds
        if released || key != lastSentKey || Date().timeIntervalSince(lastSendAt) >= 1 {
            lastSentKey = key
            lastSendAt = Date()
            seq += 1
            let status = Status(dev: state.cfg.deviceName, ts: Proto.nowMs(), seq: seq, playing: shown, ear: ear, owner: owner,
                                call: inCall, prof: state.cfg.isBuds ? "buds" : "airpods", att: attentionNow())
            sendStatus(status)
            if released {
                airPodsReleasePending = false
                if let data = Proto.encode(status, secret: state.cfg.secret) {
                    clip.sendControl(kind: "airpods-release", data: data, to: nil)
                }
            }
        }
        let keys = AudioMonitor.canPostKeys
        if state.keysAllowed != keys { state.keysAllowed = keys }
        if state.playing != playing { state.playing = playing }
        if state.ear != ear { state.ear = ear }
        if state.wornAirPod != wornAirPod { state.wornAirPod = wornAirPod }
        let inCase = owner && !state.cfg.isBuds && ear != .both ? (ears?.inCase ?? []) : []
        if state.airPodsInCase != inCase { state.airPodsInCase = inCase }
        if state.owner != owner { state.owner = owner }
        if state.inCall != inCall { state.inCall = inCall }
        if state.playingApps != (apps ?? []) { state.playingApps = apps ?? [] }
        // AirPods connected here: macOS knows the exact battery (read every 2 s).
        if !owner || state.cfg.isBuds {
            if state.pods != nil { state.pods = nil }
            podsReadAt = .distantPast
        } else if Date().timeIntervalSince(podsReadAt) >= 2 {
            podsReadAt = Date()
            let p = AirPodsControl.read(address: state.cfg.airpodsAddress)
            if p != state.pods {
                state.pods = p
            }
        }
        let exact = state.pods.flatMap { $0.left >= 0 || $0.right >= 0 ? ($0.left, $0.right) : nil }
        // A device using the same earbuds that shared its levels in the last 2 min (it sends on change and every 60 s)
        // beats this Mac's beacon, which has 10 % steps: the phone reads exact levels over the AirPods' own channel
        // (case 84 on the phone, 80 here, 2026-11-30).
        let peer = state.visibleRemoteBattery.flatMap { r in Date().timeIntervalSince(r.at) < 120 ? r : nil }
        let bat = exact ?? peer.flatMap { $0.l >= 0 || $0.r >= 0 ? ($0.l, $0.r) : nil } ?? ears?.battery
        if bat?.0 != state.battery?.0 || bat?.1 != state.battery?.1 { state.battery = bat; updateIcon() }
        batteryFromPeer = exact == nil && peer != nil
        updateAirPodsCase(owner: owner)
        // Published only on a change: assigning every tick redrew the popover and Settings four times a second.
        let peers = controller.peerInfos()
        if peers != state.peers { state.peers = peers }
        let holders = state.peers.filter { $0.owner && $0.age < 5 }.map(\.name)
        BlueUtil.setPeerOwners(holders.isEmpty ? nil : holders.joined(separator: ", "))
        updateIcon()
    }

    /// What the menu bar button shows now; the button is only touched when this changes.
    private var iconKey = ""

    func updateIcon() {
        let switching = state.stage != nil
        let name = switching ? "arrow.triangle.2.circlepath" : (state.cfg.isBuds ? "earbuds" : "airpodspro")
        var desc = switching ? "EarHop, switching" : (state.owner ? "EarHop, connected here" : "EarHop")
        if !state.cfg.liveMode { desc += ", dry run" }
        var title = state.safeMode ? " !" : (state.owner ? " \u{25CF}" : "")
        // Only while the earbuds are in use: in the case they keep broadcasting their battery, and it stayed in the
        // menu bar after they were put away (2026-11-30).
        let inUse = state.owner || state.ear == .both || state.ear == .one || state.peers.contains { $0.owner && $0.age < 5 }
        if state.cfg.menuBarBattery, inUse, let b = batteryLevels(), let m = [b.l, b.r].filter({ $0 >= 0 }).min() {
            // The lower bud, from this Mac or from the device that has the earbuds.
            title += " \(m)%"
        }
        // This runs four times a second. Setting the button (and above all its tooltip) again and again while macOS
        // showed that tooltip left the "EarHop (live)" tooltip stuck to the pointer after the popover opened
        // (2026-11-13). So: no tooltip at all, and the button is only changed when what it shows changes.
        let key = "\(name)|\(title)|\(desc)"
        guard key != iconKey, let button = item.button else { return }
        iconKey = key
        let img = NSImage(systemSymbolName: name, accessibilityDescription: desc)
        img?.isTemplate = true
        button.image = img
        button.title = title
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.toolTip = nil
        button.setAccessibilityLabel(desc)
    }

    @objc func togglePopover() {
        guard let b = item.button else { return }
        if popover.isShown { popover.performClose(nil) } else {
            popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func showSettings() {
        popover.performClose(nil)
        if settingsWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 620),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Overview"
            w.titlebarAppearsTransparent = true
            w.titlebarSeparatorStyle = .none
            w.toolbar = NSToolbar(identifier: "earhop.settings")
            w.toolbarStyle = .unified
            w.contentViewController = NSHostingController(rootView: SettingsView(state: state))
            w.setContentSize(NSSize(width: 860, height: 620))
            w.setFrameAutosaveName("EarHopSettings")
            state.onSettingsPage = { [weak w] p in w?.title = p.rawValue }
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
        NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: settingsWindow, queue: .main) { _ in
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func restart() {
        let path = Bundle.main.bundlePath
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open -n '\(path)'"]
        try? p.run()
        NSApp.terminate(nil)
    }
}

if CommandLine.arguments.contains("--selftest") {
    Log.toFile = false
    Config.readOnly = true
    var failed: [String] = []
    func check(_ name: String, _ ok: Bool) { if !ok { failed.append(name) } }

    let s = Status(dev: "mac", ts: 1700000000000, seq: 7, playing: true, ear: .both, owner: false)
    check("canonical v1", Proto.canonical(s, v: 1) == "1|mac|1700000000000|7|1|both|0")
    check("hmac vector", Proto.sign("test-secret", Proto.canonical(s, v: 1)) == "389cb0b6b95b236ec9f8ee2a76263d87cf0f876d590b14c976960cbe424b4c00")

    let now = Proto.nowMs()
    let fresh = Status(dev: "tab", ts: now, seq: 1, playing: false, ear: .none, owner: true)
    let wire = Proto.encode(fresh, secret: "k")!
    check("roundtrip", Proto.decode(wire, secret: "k", nowMs: now)?.dev == "tab")
    check("wrong secret rejected", Proto.decode(wire, secret: "x", nowMs: now) == nil)
    // v4: the sender's clock is not compared with this one when decoding; ClockGuard checks learned offsets.
    check("v4 decodes with distant clocks", Proto.decode(wire, secret: "k", nowMs: now + 600_000)?.dev == "tab")
    let cg = ClockGuard()
    check("clock 10 min ahead learned", cg.check(dev: "p", senderMs: 601_000, nowMs: 1000, toleranceMs: ClockGuard.wifiTolerance, seq: 1)
          && cg.check(dev: "p", senderMs: 602_000, nowMs: 2000, toleranceMs: ClockGuard.wifiTolerance, seq: 2))
    check("2 minute old recording refused", !cg.check(dev: "p", senderMs: 482_000, nowMs: 2000, toleranceMs: ClockGuard.bleTolerance, seq: 1))
    check("changed clock relearned after 3 rising copies",
          !cg.check(dev: "p", senderMs: 900_000, nowMs: 3000, toleranceMs: ClockGuard.wifiTolerance, seq: 3)
          && !cg.check(dev: "p", senderMs: 901_000, nowMs: 4000, toleranceMs: ClockGuard.wifiTolerance, seq: 4)
          && cg.check(dev: "p", senderMs: 902_000, nowMs: 5000, toleranceMs: ClockGuard.wifiTolerance, seq: 5))
    check("same copy replayed does not relearn",
          !cg.check(dev: "p", senderMs: 100_000, nowMs: 6000, toleranceMs: ClockGuard.wifiTolerance, seq: 9)
          && !cg.check(dev: "p", senderMs: 100_000, nowMs: 7000, toleranceMs: ClockGuard.wifiTolerance, seq: 9)
          && !cg.check(dev: "p", senderMs: 100_000, nowMs: 8000, toleranceMs: ClockGuard.wifiTolerance, seq: 9))
    check("clip fresh by sender clock", cg.fresh(dev: "p", senderMs: 905_000, nowMs: 6000, maxAgeMs: 300_000)
          && !cg.fresh(dev: "p", senderMs: 500_000, nowMs: 6000, maxAgeMs: 300_000))
    check("replay is not a restart", !PeerOrder.accept(lastSeq: 1000, seq: 5, ble: false, ts: 50_000, lastTs: 60_000).take
          && PeerOrder.accept(lastSeq: 1000, seq: 5, ble: false, ts: 70_000, lastTs: 60_000).take)
    check("v4 vectors", Proto.sign("test-secret", Proto.canonical(Status(dev: "mac", ts: 1700000000000, seq: 7, playing: true, ear: .both,
          owner: false, call: true, prof: "buds", att: true), v: 4)) == "7ad20a1aac679b7fcd58e5e67214a1531812fdb6e574eeca406f31ef8af8cf0f"
          && ["mac", "phone", "tab"].map { DeviceNames.id($0, secret: "test-secret") } == [33190, 36699, 48167])
    let b4 = BlePayload.encode4(Status(dev: "mac", ts: 0, seq: 7, playing: true, ear: .both, owner: false, call: true, prof: "buds", att: true),
                                secret: "test-secret", sec: 1_700_000_000)
    check("v4 ble vector", b4.map { String(format: "%02x", $0) }.joined() == "eb81a60007f728611b1ffa426553f100")
    let d4 = BlePayload.decode4(b4, secret: "test-secret")
    check("v4 ble decode", d4.map { BlePayload.status($0, name: "mac") }.map { $0.att && $0.prof == "buds" && $0.ts == 1_700_000_000_000 } == true
          && BlePayload.decode4(b4, secret: "x") == nil && BlePayload.decode4(Array(b4[0 ..< 15]) + [b4[15] ^ 1], secret: "test-secret") == nil)
    // Out of the ears for 2 minutes lets go, except while speaker fallback plays the sound on the speakers.
    func speakerRelease(_ onSpeaker: Bool, playFor: Double, limit: Double = 600) -> Double? {
        var core = HandoffCore(settings: HandoffSettings(deviceName: "mac"))
        var t = Date(timeIntervalSince1970: 1_000_000)
        for _ in 0 ..< 20 {
            _ = core.tick(HandoffInput(now: t, playing: false, ear: EarReading(ear: .both, source: "buds-rfcomm", confidence: .high), owner: true, inCall: false, peers: [], gate: nil))
            t = t.addingTimeInterval(0.25)
        }
        let t0 = t
        while t.timeIntervalSince(t0) < limit {
            let el = t.timeIntervalSince(t0)
            let acts = core.tick(HandoffInput(now: t, playing: el < playFor, ear: EarReading(ear: .none, source: "buds-rfcomm", confidence: .high),
                                              owner: true, inCall: false, peers: [], gate: nil, onSpeaker: onSpeaker && el >= 2))
            if acts.contains(where: { if case .release = $0 { return true }; return false }) { return el }
            t = t.addingTimeInterval(0.25)
        }
        return nil
    }
    check("out 2 min lets go", speakerRelease(false, playFor: 0).map { (120 ... 122).contains($0) } == true)
    check("playing on speakers keeps the earbuds", speakerRelease(true, playFor: 600, limit: 590) == nil)
    let quietRel = speakerRelease(true, playFor: 300)
    check("speakers quiet 2 min lets go \(quietRel.map { String($0) } ?? "never")", quietRel.map { (419 ... 422).contains($0) } == true)
    let a0 = Date(timeIntervalSince1970: 0)
    check("old addresses not used", Link.current(["old", "new"], ["old": a0, "new": a0.addingTimeInterval(3600)], now: a0.addingTimeInterval(3601)) == ["new"])
    check("only the newest when none fresh", Link.current(["a", "b"], ["a": a0, "b": a0.addingTimeInterval(1)], now: a0.addingTimeInterval(9999)) == ["b"])
    check("password-like text", PasswordLike.looks("Hunter2!xyz") && PasswordLike.looks("aB3dEf9hJ") && !PasswordLike.looks("hello world 123")
          && !PasswordLike.looks("short1A") && !PasswordLike.looks("https://example.com/A1b2") && !PasswordLike.looks("Some.One42@example.com")
          && !PasswordLike.looks("onlylowercaseletters"))
    let rc0 = Date(timeIntervalSince1970: 0)
    let rr = Receipts()
    rr.track("c1", targets: ["phone", "tab"], now: rc0)
    check("receipt counted once", rr.ack("c1", from: "phone") && !rr.ack("c1", from: "phone") && !rr.ack("c1", from: "mac"))
    check("no retry before 5 s", rr.due(now: rc0.addingTimeInterval(4)).isEmpty)
    check("retry the silent device at 5 s", rr.due(now: rc0.addingTimeInterval(5)).map(\.devs) == [["tab"]])
    check("second retry at 15 s, then none", rr.due(now: rc0.addingTimeInterval(15)).count == 1 && rr.due(now: rc0.addingTimeInterval(40)).isEmpty)
    check("receipt words", rr.words("c1", now: rc0.addingTimeInterval(10)) == "Delivered to Phone ✓; sending to Tablet"
          && rr.words("c1", now: rc0.addingTimeInterval(61)) == "Delivered to Phone ✓; not delivered to Tablet")
    _ = rr.ack("c1", from: "tab")
    check("all delivered", rr.words("c1", now: rc0.addingTimeInterval(62)) == "Delivered to Phone ✓, Tablet ✓" && rr.due(now: rc0.addingTimeInterval(70)).isEmpty)
    let f = ClipCodec.encode(ClipItem(id: "x", dev: "mac", kind: "ack", mime: "m", ts: 1, data: Data("c1".utf8), to: "phone"), secret: "k")!
    check("recipient field round trip", ClipCodec.decode(f, secret: "k")?.to == "phone")
    // Follow my attention.
    func attClaims(_ follow: Bool, here: Bool, ownerAtt: Bool) -> Bool {
        var st = HandoffSettings(deviceName: "phone"); st.followAttention = follow
        var core = HandoffCore(settings: st)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var t = t0
        let both = EarReading(ear: .both, source: "buds-rfcomm", confidence: .high)
        while t.timeIntervalSince(t0) < 4 {
            let p = HandoffPeer(name: "mac", playing: true, ear: .both, owner: true, call: false, seenAt: t,
                                playingSince: t0.addingTimeInterval(0.5), lastPlayingAt: t, att: ownerAtt)
            let acts = core.tick(HandoffInput(now: t, playing: true, ear: both, owner: false, inCall: false, peers: [p], gate: nil, attention: here))
            if acts.contains(where: { if case .claim = $0 { return true }; return false }) { return true }
            t = t.addingTimeInterval(0.25)
        }
        return false
    }
    func attYields(_ follow: Bool, here: Bool, theirAtt: Bool) -> Bool {
        var st = HandoffSettings(deviceName: "phone"); st.followAttention = follow
        var core = HandoffCore(settings: st)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var t = t0
        let both = EarReading(ear: .both, source: "buds-rfcomm", confidence: .high)
        while t.timeIntervalSince(t0) < 4 {
            let p = HandoffPeer(name: "tab", playing: true, ear: .both, owner: false, call: false, seenAt: t,
                                playingSince: t0.addingTimeInterval(-5), lastPlayingAt: t, att: theirAtt)
            let acts = core.tick(HandoffInput(now: t, playing: true, ear: both, owner: true, inCall: false, peers: [p], gate: nil, attention: here))
            if acts.contains(where: { if case .release = $0 { return true }; return false }) { return true }
            t = t.addingTimeInterval(0.25)
        }
        return false
    }
    check("attention: user here wins over a busy owner", attClaims(true, here: true, ownerAtt: false) && !attClaims(true, here: false, ownerAtt: false)
          && !attClaims(false, here: true, ownerAtt: false) && !attClaims(true, here: true, ownerAtt: true))
    check("attention: owner yields when the user moved away", attYields(true, here: false, theirAtt: true) && !attYields(true, here: true, theirAtt: true)
          && !attYields(false, here: false, theirAtt: true) && !attYields(true, here: false, theirAtt: false))
    var ba = BatteryAlerts()
    check("battery alert at 20 then 10, once each", ba.update("left", level: 30, charging: false) == nil && ba.update("left", level: 20, charging: false) == 20
          && ba.update("left", level: 19, charging: false) == nil && ba.update("left", level: 10, charging: false) == 10
          && ba.update("left", level: 9, charging: false) == nil)
    check("battery alert again after charging", ba.update("left", level: 12, charging: true) == nil && ba.update("left", level: 18, charging: false) == 20)
    var bAlerts2 = BatteryAlerts()
    check("battery straight to 10", bAlerts2.update("case", level: 8, charging: false) == 10 && bAlerts2.update("case", level: 7, charging: false) == nil
          && bAlerts2.update("case", level: -1, charging: false) == nil)
    let rem: [String: (value: Any, stamp: Int64)] = ["clipSync": (false, 5000), "autoSwitch": (true, 1000), "secret": ("x", 9000)]
    let mg = SettingsSync.merge(local: ["clipSync": 2000, "autoSwitch": 3000], remote: rem, offsetMs: 1000)
    check("settings: newer change wins, older and local-only keys ignored", mg.keys.sorted() == ["clipSync"] && mg["clipSync"]?.stamp == 4000)
    let echo = SettingsSync.merge(local: ["clipSync": 2000, "sleepMinutes": 2000],
                                  remote: ["clipSync": (NSNumber(value: true), 9000), "sleepMinutes": (NSNumber(value: 45), 9000)],
                                  offsetMs: 0, localValues: ["clipSync": true, "sleepMinutes": 30])
    check("settings: an equal value is not taken again (no echo)", echo.keys.sorted() == ["sleepMinutes"])
    let future = SettingsSync.merge(local: ["clipSync": 2000], remote: ["clipSync": (NSNumber(value: false), 500_000)], offsetMs: 0,
                                    localValues: ["clipSync": true], nowMs: 100_000)
    check("settings: a stamp far in the future is refused", future.isEmpty)
    // Clipboard routing: text over Bluetooth, Wi-Fi only for devices Bluetooth cannot reach; images over Wi-Fi.
    let all: Set<String> = ["phone", "tab"]
    let r1 = ClipRoute.plan(kind: "text", size: 100, mode: "both", wanted: all, ble: ["phone", "tab"], wifi: ["phone", "tab"], maxBle: 65536)
    check("route: text over Bluetooth only when Bluetooth reaches", r1.ble == all && r1.wifi.isEmpty)
    let r2 = ClipRoute.plan(kind: "text", size: 100, mode: "both", wanted: all, ble: ["phone"], wifi: ["phone", "tab"], maxBle: 65536)
    check("route: text over Wi-Fi to a device Bluetooth cannot reach", r2.ble == ["phone"] && r2.wifi == ["tab"])
    let r3 = ClipRoute.plan(kind: "image", size: 20000, mode: "both", wanted: all, ble: ["phone", "tab"], wifi: ["phone"], maxBle: 65536)
    check("route: image over Wi-Fi, Bluetooth only without a Wi-Fi route", r3.wifi == ["phone"] && r3.ble == ["tab"])
    let r4 = ClipRoute.plan(kind: "image", size: 900000, mode: "both", wanted: all, ble: ["phone", "tab"], wifi: [], maxBle: 65536)
    check("route: a large image never goes over Bluetooth", r4.ble.isEmpty && r4.wifi.isEmpty)
    let r5 = ClipRoute.plan(kind: "text", size: 100, mode: "wifi", wanted: all, ble: all, wifi: all, maxBle: 65536)
    check("route: Wi-Fi mode never uses Bluetooth", r5.ble.isEmpty && r5.wifi == all)
    let offlineLong = ClipRoute.plan(kind: "text", size: 90_000, mode: "both", wanted: all, ble: ["phone"], wifi: [], maxBle: 65_536)
    check("long clipboard text works without Wi-Fi", offlineLong.ble == ["phone"] && offlineLong.wifi.isEmpty)
    var pending = TextDelivery(id: "copy", frame: Data([1]), created: 0)
    check("copy waits for peer discovery", pending.due([], now: 0).isEmpty && pending.due(["phone"], now: 1000) == ["phone"])
    check("unconfirmed text is retried only after backoff", pending.due(["phone"], now: 5500).isEmpty && pending.due(["phone"], now: 6000) == ["phone"])
    pending.ack("phone")
    check("confirmed text is skipped while a newly reachable peer can catch up", pending.due(all, now: 12_000) == ["tab"])
    var textOrder = ClipboardTextOrder()
    textOrder.didApply(peer: "phone", id: "first", stamp: 20, mapped: 20, now: 25)
    textOrder.localCopy(at: 100, id: "new-local")
    check("clipboard acknowledges exact repeats", textOrder.decision(peer: "phone", id: "first", stamp: 20, mapped: 20, after: "", now: 110) == .alreadyApplied)
    check("old clipboard text does not replace a newer local copy", textOrder.decision(peer: "phone", id: "old", stamp: 99, mapped: 99, after: "", now: 110) == .stale)
    check("a reply following this copy survives clock estimation error", textOrder.decision(peer: "phone", id: "reply", stamp: 80, mapped: 80, after: "new-local", now: 110) == .apply)
    var clipboardProbe = ClipboardProbe(started: Date(), visible: true)
    check("clipboard test expects a reply from a contacted peer", !clipboardProbe.receive("\(clipboardProbe.token)|Bluetooth", from: "phone", via: "Bluetooth"))
    _ = clipboardProbe.due(["phone"], now: Date())
    check("clipboard test reports both directions", clipboardProbe.receive("\(clipboardProbe.token)|Bluetooth", from: "phone", via: "Wi-Fi") && clipboardProbe.result.contains("Bluetooth out, Wi-Fi back"))
    let bh = BleHealth(), bt0 = Date()
    _ = bh.report("tab", ok: false, pairing: false, now: bt0)
    check("ble health: one failure does not rest the device", bh.usable("tab", now: bt0))
    _ = bh.report("tab", ok: false, pairing: false, now: bt0)
    check("ble health: two failures rest it 2 min", !bh.usable("tab", now: bt0.addingTimeInterval(60)) && bh.usable("tab", now: bt0.addingTimeInterval(121)))
    check("offline text retries a transient Bluetooth failure promptly", !bh.usable("tab", now: bt0, offlineText: true) && bh.usable("tab", now: bt0.addingTimeInterval(4), offlineText: true))
    _ = bh.report("phone", ok: false, pairing: true, now: bt0)
    check("ble health: a pairing refusal stops tries for 6 hours", !bh.usable("phone", now: bt0.addingTimeInterval(5 * 3600)) && bh.needsPairing("phone"))
    check("ble health: works again after success", bh.report("tab", ok: true, pairing: false, now: bt0) != nil && bh.usable("tab", now: bt0))
    check("ble health: a device that worked counts as paired", bh.knownGood("tab") && !bh.knownGood("phone"))
    bh.paired("phone")
    check("ble health: Bluetooth from a device clears its pairing note", bh.knownGood("phone") && !bh.needsPairing("phone") && bh.usable("phone", now: bt0))
    let lr = LogRepeat(), lt = Date()
    check("log: a failure line is written once, then dropped for 5 min",
          lr.gate("clip: Bluetooth send to tab failed (x 12)", now: lt) != nil && lr.gate("clip: Bluetooth send to tab failed (x 13)", now: lt.addingTimeInterval(5)) == nil
          && lr.gate("sm: idle -> ownerIdle", now: lt) != nil)
    check("log: the next one after 5 min carries the count",
          lr.gate("clip: Bluetooth send to tab failed (x 14)", now: lt.addingTimeInterval(301))?.contains("and 1 more") == true)
    var sc = Config(secret: "k")
    SettingsSync.apply("clipTransport", "wifi", to: &sc); SettingsSync.apply("clipTransport", "bad", to: &sc)
    check("settings: values checked", sc.clipTransport == "wifi")
    check("settings round trip", SettingsSync.decode(SettingsSync.encode(sc, stamps: ["clipTransport": 7])).keys.sorted() == ["clipTransport"])
    check("clipboard sensitive items and automatic files require opt-in", !sc.clipSyncSensitive && !sc.clipSyncFiles)
    SettingsSync.apply("clipSyncSensitive", true, to: &sc)
    SettingsSync.apply("clipSyncFiles", true, to: &sc)
    let copySettings = SettingsSync.decode(SettingsSync.encode(sc, stamps: ["clipSyncSensitive": 8, "clipSyncFiles": 9]))
    check("clipboard opt-ins sync", copySettings["clipSyncSensitive"]?.value as? Bool == true &&
          copySettings["clipSyncFiles"]?.value as? Bool == true)
    let recHex = "000102030405060708090a0b1e589965a78e7f55c48da2ac5359585d3fe780ec850d3fcbd019"
    let rec = Data((0 ..< recHex.count / 2).map { i -> UInt8 in
        let h = recHex
        let idx = h.index(h.startIndex, offsetBy: i * 2)
        return UInt8(h[idx ..< h.index(idx, offsetBy: 2)], radix: 16)!
    })
    check("file record vector", FileStream.open(rec, secret: "test-secret", id: "f1", index: 0) == Data("hello file".utf8)
          && FileStream.open(rec, secret: "test-secret", id: "f1", index: 1) == nil && FileStream.open(rec, secret: "test-secret", id: "f2", index: 0) == nil)
    let fileInbox = FileInbox()
    check("incoming file is reserved while saving", fileInbox.begin("mac:id") == .new && fileInbox.begin("mac:id") == .busy)
    fileInbox.finish("mac:id", saved: false)
    check("interrupted file can be retried", fileInbox.begin("mac:id") == .new)
    fileInbox.finish("mac:id", saved: true)
    check("received file is saved once per sender", fileInbox.begin("mac:id") == .completed && fileInbox.begin("tab:id") == .new)
    var scheduledFileRetries: [(Double, () -> Void)] = []
    let transferQueue = FileQueue { scheduledFileRetries.append(($0, $1)) }
    var fileStarts: [String] = []
    var fileCallbacks: [String: (Bool) -> Void] = [:]
    for i in 1...10 {
        let id = "file-\(i)"
        transferQueue.add(FileDelivery(id: id, name: id, peer: "phone", size: 10)) { _, _, done in
            fileStarts.append(id)
            fileCallbacks[id] = done
            return nil
        }
    }
    transferQueue.add(FileDelivery(id: "other", name: "other", peer: "tab", size: 1)) { _, _, done in
        fileStarts.append("other")
        done(true)
        return nil
    }
    check("file queue isolates peers and starts in FIFO order", fileStarts == ["file-1", "other"])
    let fileReceipt = FileReceipt(peer: "phone")
    var confirmations = 0
    fileReceipt.onConfirmation = { confirmations += 1 }
    fileReceipt.confirm(from: "tab")
    check("file receipt ignores a different peer", !fileReceipt.confirmed)
    fileReceipt.confirm(from: "phone")
    fileReceipt.confirm(from: "phone")
    check("file receipt is consumed once", confirmations == 1)
    for delay in [5.0, 15.0] {
        fileCallbacks["file-1"]?(false)
        check("file retry waits \(delay) seconds", transferQueue.rows.first?.state == .retrying && scheduledFileRetries.first?.0 == delay)
        if !scheduledFileRetries.isEmpty { scheduledFileRetries.removeFirst().1() }
    }
    fileCallbacks["file-1"]?(false)
    check("file exhausts automatic retries and next file starts", transferQueue.rows.first?.state == .failed && fileStarts.last == "file-2")
    transferQueue.retry("file-1")
    check("manual Retry waits for current delivery", transferQueue.rows.first?.state == .waiting && fileStarts.last == "file-2")
    fileCallbacks["file-2"]?(true)
    fileCallbacks["file-1"]?(true)
    for i in 3...10 {
        check("file queue order \(i)", fileStarts.last == "file-\(i)")
        fileCallbacks["file-\(i)"]?(true)
    }
    check("all 10 files confirmed", transferQueue.rows.filter { $0.peer == "phone" && $0.state == .sent }.count == 10)
    var resumeBackoff: (() -> Void)?
    let cancelQueue = FileQueue { _, run in resumeBackoff = run }
    var stopped = false
    var nextStarted = false
    var pendingDone: ((Bool) -> Void)?
    cancelQueue.add(.init(id: "active", name: "active", peer: "phone", size: 8)) { progress, written, done in
        progress(3)
        written()
        pendingDone = done
        return { stopped = true }
    }
    cancelQueue.add(.init(id: "waiting", name: "waiting", peer: "phone", size: 1)) { _, _, _ in
        check("cancelled waiting transfer is skipped", false)
        return nil
    }
    cancelQueue.add(.init(id: "next", name: "next", peer: "phone", size: 1)) { _, _, done in
        nextStarted = true
        done(false)
        return nil
    }
    check("writes wait for confirmation at 100 percent", cancelQueue.rows[0].state == .confirming && cancelQueue.rows[0].fraction == 1)
    cancelQueue.cancel("waiting")
    cancelQueue.cancel("active")
    check("cancel signals the transport and waits for it to stop", stopped && !nextStarted && cancelQueue.rows[0].state == .cancelled)
    pendingDone?(false)
    check("cancelled transfer releases the next file", nextStarted && cancelQueue.rows.last?.state == .retrying)
    cancelQueue.cancel("next")
    resumeBackoff?()
    pendingDone?(false)
    check("cancelled backoff and stale callbacks cannot restart a file", cancelQueue.rows.allSatisfy { $0.state == .cancelled })
    check("safe file names", FileStream.safeName("../../etc/passwd") == "passwd" && FileStream.safeName("...") == "file")
    check("device names", DeviceNames.valid("phone2") && DeviceNames.valid("work-mac") && !DeviceNames.valid("Phone")
          && !DeviceNames.valid("a b") && !DeviceNames.valid("-x") && !DeviceNames.valid(String(repeating: "a", count: 21)))
    check("tamper rejected", Proto.decode(String(data: wire, encoding: .utf8)!.replacingOccurrences(of: "\"playing\":0", with: "\"playing\":1").data(using: .utf8)!, secret: "k", nowMs: now) == nil)

    func beacon(_ status: UInt8) -> Data {
        Data([0x4C, 0x00, 0x07, 0x19, 0x01, 0x24, 0x20, status, 0x9A, 0x8F, 0x10, 0x00, 0x04])
    }
    let v2 = Status(dev: "mac", ts: 1700000000000, seq: 7, playing: true, ear: .both, owner: false, call: true)
    check("canonical v2", Proto.canonical(v2) == "2|mac|1700000000000|7|1|both|0|1")
    check("hmac v2 vector", Proto.sign("test-secret", Proto.canonical(v2)) == "8c0b895c231d9329540318f0d015d6cc3d2e1007950972ce05ef20bf82ba2b8f")
    let v2wire = Proto.encode(Status(dev: "phone", ts: now, seq: 3, playing: false, ear: .both, owner: false, call: true), secret: "k")!
    check("call flag roundtrip", Proto.decode(v2wire, secret: "k", nowMs: now)?.call == true)
    check("v1 packet still accepted", Proto.decode(Data("{\"v\":1}".utf8), secret: "k", nowMs: now) == nil)
    let bleMin = BlePayload.minute(1700000000000)
    let bleBytes = BlePayload.encode(v2, secret: "test-secret", minute: bleMin)!
    check("ble vector", bleBytes.map { String(format: "%02x", $0) }.joined() == "ea0000071707e997e90831cf5fb05515")
    check("ble roundtrip", BlePayload.decode(bleBytes, secret: "test-secret", nowMinute: bleMin)?.call == true)
    check("ble wrong secret", BlePayload.decode(bleBytes, secret: "x", nowMinute: bleMin) == nil)
    check("ble recent accepted", BlePayload.decode(bleBytes, secret: "test-secret", nowMinute: bleMin + 2) != nil)
    check("ble replay refused", BlePayload.decode(bleBytes, secret: "test-secret", nowMinute: bleMin + 3) == nil)
    var tampered = bleBytes; tampered[15] ^= 1
    check("ble stamp is signed", BlePayload.decode(tampered, secret: "test-secret", nowMinute: bleMin) == nil)
    var v3 = v2; v3.prof = "buds"
    check("canonical v3", Proto.canonical(v3, v: 3) == "3|mac|1700000000000|7|1|both|0|1|buds")
    check("hmac v3 vector", Proto.sign("test-secret", Proto.canonical(v3, v: 3)) == "e0b6ceded3c4002c40a606404586e70634245c77a4f5aff28eedb1352866659d")
    let v3wire = Proto.encode(Status(dev: "phone", ts: now, seq: 4, playing: false, ear: .both, owner: true, prof: "buds"), secret: "k")!
    check("profile roundtrip", Proto.decode(v3wire, secret: "k", nowMs: now)?.prof == "buds")
    let ble3 = BlePayload.encode(v3, secret: "test-secret", minute: bleMin)!
    check("ble v3 vector", ble3.map { String(format: "%02x", $0) }.joined() == "ea0000077752983dac7ce48782b05515")
    check("ble profile roundtrip", BlePayload.decode(ble3, secret: "test-secret", nowMinute: bleMin)?.prof == "buds")
    check("ble old payload has no profile", BlePayload.decode(bleBytes, secret: "test-secret", nowMinute: bleMin)?.prof == "")
    check("order newer wifi copy taken", PeerOrder.accept(lastSeq: 10, seq: 11, ble: false) == (true, 11))
    check("order duplicate not taken", !PeerOrder.accept(lastSeq: 10, seq: 10, ble: false).take)
    check("order late copy not taken", !PeerOrder.accept(lastSeq: 10, seq: 8, ble: false).take)
    check("order bluetooth widened", PeerOrder.accept(lastSeq: 0x10003, seq: 5, ble: true) == (true, 0x10005))
    check("order older bluetooth not taken", !PeerOrder.accept(lastSeq: 0x10003, seq: 2, ble: true).take)
    check("order bluetooth across wrap", PeerOrder.accept(lastSeq: 0x1FFFF, seq: 1, ble: true) == (true, 0x20001))
    check("order restarted device taken", PeerOrder.accept(lastSeq: 5000, seq: 3, ble: false) == (true, 3))
    check("quick restart uses sender clock", PeerOrder.accept(lastSeq: 120, seq: 3, ble: true, ts: 61_000, lastTs: 60_000) == (true, 3)
          && !PeerOrder.accept(lastSeq: 3, seq: 121, ble: true, ts: 60_000, lastTs: 61_000).take
          && PeerOrder.accept(lastSeq: 3, seq: 4, ble: true, ts: 61_000, lastTs: 61_950).take)
    check("order first copy taken", PeerOrder.accept(lastSeq: nil, seq: 42, ble: true) == (true, 42))
    // A stale Bluetooth copy arriving after a newer Wi-Fi one must not undo it.
    let mc = Controller(cfg: Config(secret: "k"), blue: BlueUtil(path: "/none", address: ""))
    mc.receive(Status(dev: "phone", ts: now, seq: 70000, playing: true, ear: .both, owner: false), via: "wifi")
    mc.receive(Status(dev: "phone", ts: now, seq: 70000 & 0xFFFF - 3, playing: false, ear: .both, owner: false), via: "ble")
    check("stale bluetooth copy ignored", mc.peerInfos().first?.playing == true)
    mc.receive(Status(dev: "phone", ts: now, seq: (70000 + 2) & 0xFFFF, playing: false, ear: .both, owner: false), via: "ble")
    check("newer bluetooth copy taken", mc.peerInfos().first?.playing == false)
    check("ble seq wrap", BlePayload.isNewer(1, than: 0xFFFF) && !BlePayload.isNewer(0xFFFF, than: 1))
    var qc = Config(secret: "k"); qc.quietEnabled = true; qc.quietStartMinutes = 22 * 60; qc.quietEndMinutes = 7 * 60
    func at(_ h: Int, _ m: Int) -> Date { Calendar.current.date(bySettingHour: h, minute: m, second: 0, of: Date())! }
    check("quiet wraps midnight", AutoGate.reason(qc, now: at(23, 30)) != nil && AutoGate.reason(qc, now: at(3, 0)) != nil)
    check("quiet ends", AutoGate.reason(qc, now: at(12, 0)) == nil && AutoGate.reason(qc, now: at(7, 0)) == nil)
    qc.quietEnabled = false
    check("quiet off", AutoGate.reason(qc, now: at(23, 30)) == nil)
    func bframe(_ id: UInt8, _ p: [UInt8]) -> [UInt8] {
        let size = 1 + p.count + 2
        return [0xFD, UInt8(size & 0xFF), UInt8(size >> 8), id] + p + [0, 0, 0xDD]
    }
    func bext(_ pl: UInt8) -> [UInt8] { var p = [UInt8](repeating: 0, count: 40); p[6] = pl; return p }
    func bstate(_ id: UInt8, _ p: [UInt8]) -> BudsProtocol.State {
        var f = bframe(id, p); var st = BudsProtocol.State()
        for m in BudsProtocol.extract(&f) { BudsProtocol.apply(m, &st) }
        return st
    }
    var bb: [UInt8] = bframe(0x61, bext(0x11)); let bm = BudsProtocol.extract(&bb)
    check("buds frame", bm.count == 1 && bb.isEmpty)
    check("buds both", bstate(0x61, bext(0x11)).ear == .both)
    check("buds one", bstate(0x61, bext(0x12)).ear == .one && bstate(0x61, bext(0x21)).ear == .one)
    check("buds none", bstate(0x61, bext(0x22)).ear == Ear.none)
    check("buds case is none", bstate(0x61, bext(0x34)).ear == Ear.none)
    var part = Array(bframe(0x61, bext(0x11)).prefix(6)); check("buds partial", BudsProtocol.extract(&part).isEmpty)
    check("buds crc check value", BudsProtocol.crc16(Array("123456789".utf8)) == 0x31C3)
    var enc = BudsProtocol.noiseCommand("anc")
    let encMsgs = BudsProtocol.extract(&enc)
    check("buds encode roundtrip", encMsgs.count == 1 && encMsgs[0].id == BudsProtocol.idNoise && encMsgs[0].payload == [1])
    var wearRequest = BudsProtocol.requestStatus
    let request = BudsProtocol.extract(&wearRequest).first
    check("buds request current wear status", request?.id == 136 && request?.payload == [1, 1, 34])
    do {
        var policy = EarPolicy()
        var status = BudsProtocol.State()
        let t = Date(timeIntervalSince1970: 1_000_000)
        func reported(_ placement: UInt8) -> EarReading {
            var payload = Array(repeating: UInt8(0), count: 13)
            payload[6] = placement
            BudsProtocol.apply(.init(id: BudsProtocol.idExtended, payload: payload), &status)
            return EarReading(ear: status.ear, source: "buds-rfcomm", confidence: .high)
        }
        _ = policy.update(now: t, reading: reported(0x11), playing: true, owner: true, pauseOnOne: true, resumeWithin: 120)
        check("buds polled one-bud removal pauses on Mac",
              policy.update(now: t + 1, reading: reported(0x21), playing: true, owner: true, pauseOnOne: true, resumeWithin: 120) == .pause)
        check("buds polled reinsertion resumes on Mac",
              policy.update(now: t + 2, reading: reported(0x11), playing: false, owner: true, pauseOnOne: true, resumeWithin: 120) == .resume)
    }
    var full = [UInt8](repeating: 0, count: 40)
    full[0] = 5; full[2] = 80; full[3] = 70; full[6] = 0x12; full[7] = 55; full[9] = 3; full[10] = 0x8F; full[12] = 2; full[19] = 0; full[35] = 1
    let fs = bstate(0x61, full)
    check("buds full status", fs.noise == "ambient" && fs.eq == "dynamic" && fs.battL == 80 && fs.battR == 70 && fs.battCase == 55
          && fs.touchOn == true && fs.seamless == true && fs.spatial == true && fs.ear == .one && fs.placeR == "idle")
    var keep = full; keep[7] = 0; var ks = fs; BudsProtocol.apply(BudsProtocol.Msg(id: 0x61, payload: keep), &ks)
    check("buds case level kept when the case stops reporting", ks.battCase == 55)
    var as1 = BudsProtocol.State()
    BudsProtocol.apply(BudsProtocol.Msg(id: BudsProtocol.idAck, payload: [UInt8(BudsProtocol.idEqualizer), 4]), &as1)
    BudsProtocol.apply(BudsProtocol.Msg(id: BudsProtocol.idNoiseUpdate, payload: [1]), &as1)
    check("buds ack and noise update", as1.eq == "clear" && as1.noise == "anc")
    for left in ["wearing", "unknown", "disconnected", "case", "idle"] {
        for right in ["wearing", "unknown", "disconnected", "case", "idle"] {
            var placement = BudsProtocol.State()
            placement.placeL = left; placement.placeR = right
            let allowed = (left == "idle" && ["case", "idle"].contains(right)) ||
                (right == "idle" && left == "case")
            check("find safety L=\(left) R=\(right)", (BudsProtocol.findRefusal(placement) == nil) == allowed)
        }
    }
    var statusFrame = BudsProtocol.encode(BudsProtocol.idExtended, Array(repeating: 0, count: 13))
    let statusReport = BudsProtocol.extract(&statusFrame).first
    check("find recognizes verified placement", statusReport?.verified == true && statusReport?.reportsPlacement == true)
    var truncatedFrame = BudsProtocol.encode(BudsProtocol.idExtended, Array(repeating: 0, count: 7))
    check("find rejects short placement reports", BudsProtocol.extract(&truncatedFrame).first?.reportsPlacement == false)
    var stopState = BudsProtocol.State()
    BudsProtocol.apply(BudsProtocol.Msg(id: BudsProtocol.idAck, payload: [UInt8(BudsProtocol.idFindStop), 0]), &stopState)
    check("locator Stop acknowledgment alone does not confirm the search ended", !stopState.findEnded)
    BudsProtocol.apply(BudsProtocol.Msg(id: BudsProtocol.idFindStop, payload: []), &stopState)
    check("locator Stop event confirms the search ended", stopState.findEnded)
    var tcb = BudsProtocol.touchCommand(true, BudsProtocol.State())
    let tc = BudsProtocol.extract(&tcb)
    check("buds touch command", tc.count == 1 && tc[0].payload == [1, 1, 1, 1, 1, 0, 0])
    check("beacon both", Beacon.parse(beacon(0x0B))?.ear == .both)
    check("beacon one", Beacon.parse(beacon(0x03))?.ear == .one)
    check("beacon physical left across broadcasting buds",
          Beacon.parse(beacon(0x23))?.wornSide == .left && Beacon.parse(beacon(0x09))?.wornSide == .left)
    check("beacon physical right across broadcasting buds",
          Beacon.parse(beacon(0x03))?.wornSide == .right && Beacon.parse(beacon(0x29))?.wornSide == .right)
    check("beacon side ignores weaker sources and waits on conflicts",
          Beacon.pickWornSide([(.right, -45), (.left, -70)]) == .right &&
          Beacon.pickWornSide([(.right, -45), (.left, -50)]) == nil)
    check("beacon none", Beacon.parse(beacon(0x01))?.ear == .some(.none))
    check("beacon model", Beacon.parse(beacon(0x0B))?.model == 0x2024)
    check("beacon case level", Beacon.parse(Data([0x4C, 0x00, 0x07, 0x19, 0x01, 0x24, 0x20, 0x0B, 0x9A, 0x85, 0x10, 0x00, 0x04]))?.caseLevel == 5)
    check("beacon case unknown", Beacon.parse(beacon(0x0B))?.caseLevel == nil)
    check("beacon battery physical sides", Beacon.parse(beacon(0x0B))?.leftBattery == 9 &&
          Beacon.parse(beacon(0x0B))?.rightBattery == 10 && Beacon.parse(beacon(0x2B))?.leftBattery == 10 &&
          Beacon.parse(beacon(0x2B))?.rightBattery == 9)
    check("beacon case placement", Beacon.parse(beacon(0x33))?.inCase == [.right] &&
          Beacon.parse(beacon(0x73))?.inCase == [.left] && Beacon.parse(beacon(0x73))?.wornSide == .right && Beacon.parse(beacon(0x35))?.inCase == [.left, .right] &&
          Beacon.parse(beacon(0x0B))?.inCase.isEmpty == true)
    check("beacon rejects short", Beacon.parse(Data([0x4C, 0x00, 0x07])) == nil)
    // Seen 2026-12-01 with both AirPods in: status 0x22 with one bud's battery 0xF. Not "one out", unknown.
    let silent = Data([0x4C, 0x00, 0x07, 0x19, 0x01, 0x24, 0x20, 0x22, 0xF9, 0x8F, 0x10, 0x00, 0x05])
    check("beacon: a bud not reporting is unknown, not one out", Beacon.parse(silent)?.ear == .unknown && Beacon.parse(silent)?.wornSide == nil)
    check("beacon: both in with a silent bud is still both", Beacon.parse(Data([0x4C, 0x00, 0x07, 0x19, 0x01, 0x24, 0x20, 0x2B, 0xF9, 0x8F]))?.ear == .both)
    do {
        var sm = BeaconSmoother(); let t0 = Date()
        _ = sm.update(.both, now: t0)
        check("beacon smoother: a short out does not show", sm.update(.one, now: t0 + 0.5) == .both)
        check("beacon smoother: an out that holds 1 s shows", sm.update(.one, now: t0 + 1.6) == .one)
        check("beacon smoother: back in shows at once", sm.update(.both, now: t0 + 1.7) == .both)
        check("beacon smoother: no beacon keeps the last reading", sm.update(nil, now: t0 + 20) == .both)
        check("beacon smoother: no beacon for 30 s is unknown", sm.update(nil, now: t0 + 32) == .unknown)
    }
    do {
        var of = OwnerFilter(); let t0 = Date(), never = Date.distantPast
        _ = of.update(true, now: t0, releasedAt: never, peerOwns: false)
        check("owner filter: a short drop is not a loss", of.update(false, now: t0 + 1, releasedAt: never, peerOwns: false))
        check("owner filter: back before 2 s", of.update(true, now: t0 + 1.5, releasedAt: never, peerOwns: false))
        _ = of.update(false, now: t0 + 2, releasedAt: never, peerOwns: false)
        check("owner filter: a loss that lasts 2 s counts", !of.update(false, now: t0 + 4.1, releasedAt: never, peerOwns: false))
        _ = of.update(true, now: t0 + 5, releasedAt: never, peerOwns: false)
        check("owner filter: another device has them, at once", !of.update(false, now: t0 + 5.2, releasedAt: never, peerOwns: true))
        _ = of.update(true, now: t0 + 6, releasedAt: never, peerOwns: false)
        check("owner filter: EarHop let go, at once", !of.update(false, now: t0 + 6.5, releasedAt: t0 + 6.2, peerOwns: false))
    }
    check("weaker pair nearby is ignored", Beacon.pick([(2, -45), (0, -70)]) == 2)
    check("own second address still counts", Beacon.pick([(2, -45), (1, -50)]) == 1)
    check("no sources gives no reading", Beacon.pick([]) == nil)

    do {
        var filter = OwnerFilter()
        let t0 = Date()
        _ = filter.update(true, now: t0, releasedAt: .distantPast, peerOwns: false, lossGrace: 4)
        _ = filter.update(false, now: t0 + 1, releasedAt: .distantPast, peerOwns: false, lossGrace: 4)
        check("recent AirPods handoff tolerates a short local route dropout",
              filter.update(false, now: t0 + 3.5, releasedAt: .distantPast, peerOwns: false, lossGrace: 4))
        check("peer taking ownership skips the dropout grace",
              !filter.update(false, now: t0 + 3.6, releasedAt: .distantPast, peerOwns: true, lossGrace: 4))
    }
    let c = Controller(cfg: Config(secret: "k"), blue: BlueUtil(path: "/none", address: ""))
    c.receive(fresh)
    c.receive(Status(dev: "tab", ts: now, seq: 1, playing: true, ear: .both, owner: false)) // replay
    check("replay ignored", c.peerInfos().first?.playing == false)
    c.receive(Status(dev: "tab", ts: now + 1000, seq: 2, playing: true, ear: .both, owner: false))
    check("newer accepted", c.peerInfos().first?.playing == true)

    // Call priority: a peer in a call makes this Mac (the owner) yield.
    var cfgCall = Config(secret: "k"); cfgCall.deviceName = "mac"
    let cc = Controller(cfg: cfgCall, blue: BlueUtil(path: "/none", address: ""))
    var yielded = false
    cc.onEvent = { if $0.kind == .release { yielded = true } }
    cc.receive(Status(dev: "phone", ts: now, seq: 1, playing: false, ear: .both, owner: false, call: true))
    cc.tick(playing: false, ear: EarReading(ear: .both, source: "test", confidence: .high), owner: true, inCall: false)
    RunLoop.current.run(until: Date().addingTimeInterval(0.2))
    check("call peer makes owner release", yielded)

    // Device kinds: the hello message round trip, guesses from names, and Apple's spelling of iPhone.
    let hello = Hello.decode(Hello.encode(kind: .windows, app: "windows", version: "1.4.0"))
    check("hello round trip", hello?.kind == .windows && hello?.app == "windows")
    check("hello refuses junk", Hello.decode(Data("{\"type\":\"toaster\"}".utf8)) == nil && Hello.decode(Data("x".utf8)) == nil)
    check("kind guesses", DeviceKind.guess("phone2") == .phone && DeviceKind.guess("tab") == .tablet && DeviceKind.guess("work-pc") == .windows
          && DeviceKind.guess("iphone") == .iphone && DeviceKind.guess("mac-mini") == .mac && DeviceKind.guess("kitchen") == .other)
    check("pretty names", DeviceName.pretty("iphone-2") == "iPhone-2" && DeviceName.pretty("tab") == "Tablet" && DeviceName.pretty("work-pc") == "Work-pc")
    // Automatic earbuds: connected here first, then the holder's pair, then AirPods worn nearby, else keep.
    check("ignored apps: an app's helper process counts as the app", SoundFilter.ignored("net.imput.helium.helper", ["net.imput.helium"]))
    check("ignored apps: exact id", SoundFilter.ignored("com.spotify.client", ["com.spotify.client"]))
    check("ignored apps: a similar id is not the app", !SoundFilter.ignored("com.spotify.clientx", ["com.spotify.client"]))
    var playback = PlaybackFocus()
    let helium = "net.imput.helium", chrome = "com.google.Chrome"
    check("browser helpers count as the browser", PlaybackFocus.appID(chrome + ".helper") == chrome)
    check("enabling playback focus leaves existing streams alone", playback.update([helium], now: 0).isEmpty)
    check("playback focus waits for a sustained second player", playback.update([helium, chrome], now: 1).isEmpty)
    check("playback focus pauses only the previous browser", playback.update([helium, chrome], now: 1.7) == [helium])
    check("playback focus sends only one pause", playback.update([helium, chrome], now: 2.5).isEmpty)
    playback.didPause(helium)
    let probe = playback.resumeChecks([helium, chrome], now: 3).first
    check("paused audio source can linger without taking over", playback.update([helium, chrome], now: 3).isEmpty)
    if let (app, ticket) = probe {
        playback.resumeChecked(app, ticket: ticket, playing: false, now: 3.1)
    }
    check("still-paused source leaves Chrome alone", playback.update([helium, chrome], now: 3.9).isEmpty)
    if let (app, ticket) = playback.resumeChecks([helium, chrome], now: 4).first {
        playback.resumeChecked(app, ticket: ticket, playing: true, now: 4.1)
    }
    check("resuming a paused source takes over without a Core Audio dropout",
          playback.update([helium, chrome], now: 4.2).isEmpty &&
          playback.update([helium, chrome], now: 5) == [chrome])
    var transientPlayback = PlaybackFocus()
    _ = transientPlayback.update([chrome], now: 0)
    _ = transientPlayback.update([chrome, helium], now: 1)
    check("playback focus leaves the old browser playing after a transient sound",
          transientPlayback.update([chrome], now: 1.2).isEmpty &&
          transientPlayback.update([chrome], now: 2).isEmpty)
    var kasetFocus = PlaybackFocus()
    let kaset = MediaControl.kasetBundleIdentifier
    let webKit = "com.apple.WebKit.GPU"
    let kasetStarted = kasetFocus.players(from: [webKit], foreground: kaset)
    check("Kaset owns WebKit output when it starts in front", kasetStarted == [kaset])
    _ = kasetFocus.update(kasetStarted, now: 0)
    let chromeStarted = kasetFocus.players(from: [webKit, chrome], foreground: chrome)
    _ = kasetFocus.update(chromeStarted, now: 1)
    check("Chrome pauses Kaset after switching away from it", kasetFocus.update(chromeStarted, now: 1.7) == [kaset])
    let onlyChrome = kasetFocus.players(from: [chrome], foreground: chrome)
    _ = kasetFocus.update(onlyChrome, now: 2)
    let kasetReturned = kasetFocus.players(from: [chrome, webKit], foreground: kaset)
    _ = kasetFocus.update(kasetReturned, now: 3)
    check("starting Kaset pauses Chrome", kasetFocus.update(kasetReturned, now: 3.7) == [chrome])
    var otherWebKit = PlaybackFocus()
    check("other WebKit output is not attributed to Kaset after changing focus",
          otherWebKit.players(from: [webKit], foreground: "com.apple.Safari") == [webKit] &&
          otherWebKit.players(from: [webKit], foreground: kaset) == [webKit])
    let batteryState = AppState(cfg: Config(secret: "test"))
    batteryState.cfg.earbuds = "buds"
    batteryState.holder = "phone"
    batteryState.remoteBattery = RemoteBattery(l: 50, r: 51, c: 52, cl: false, cr: false, cc: false,
                                               dev: "phone", at: Date(), profile: "airpods")
    check("Buds battery hides readings from another profile", batteryState.visibleRemoteBattery == nil)
    batteryState.remoteBattery?.profile = "buds"
    check("Buds battery shows the matching owner’s reading", batteryState.visibleRemoteBattery?.c == 52)
    batteryState.holder = nil
    check("Buds battery hides after the peer disconnects", batteryState.visibleRemoteBattery == nil)
    let callEndTime = Date(timeIntervalSince1970: 100)
    var callPhone = HandoffPeer(name: "phone", playing: false, ear: .both, owner: true, call: true,
                                seenAt: callEndTime, playingSince: nil, lastPlayingAt: nil)
    check("call return waits for the phone to confirm the call ended",
          !Controller.peerCallEnded("phone", peers: [callPhone], now: callEndTime))
    callPhone.call = false
    check("fresh idle phone permits playback recovery", Controller.peerCallEnded("phone", peers: [callPhone], now: callEndTime))
    check("a quiet phone is not a confirmed call end",
          !Controller.peerCallEnded("phone", peers: [callPhone], now: callEndTime.addingTimeInterval(5)))
    var stereoHold = MediaRouteHold()
    check("AirPods stereo must stay ready throughout the route confirmation window",
          !stereoHold.update(ready: true, now: 0, interval: 0.95) &&
          !stereoHold.update(ready: false, now: 0.8, interval: 0.95) &&
          !stereoHold.update(ready: true, now: 1, interval: 0.95) &&
          !stereoHold.update(ready: true, now: 1.9, interval: 0.95) &&
          stereoHold.update(ready: true, now: 2, interval: 0.95))
    var airPodsPlaybackHold = MediaRouteHold()
    let airPodsPlaybackWait = Controller.airPodsStereoConfirmation + Controller.handoffPlaybackDelay
    check("AirPods handoff waits 50 ms after stereo confirmation and resets on dropout",
          Controller.handoffPlaybackDelay == 0.05 &&
          !airPodsPlaybackHold.update(ready: true, now: 0, interval: airPodsPlaybackWait) &&
          !airPodsPlaybackHold.update(ready: true, now: 0.99, interval: airPodsPlaybackWait) &&
          !airPodsPlaybackHold.update(ready: false, now: 1, interval: airPodsPlaybackWait) &&
          !airPodsPlaybackHold.update(ready: true, now: 2, interval: airPodsPlaybackWait) &&
          airPodsPlaybackHold.update(ready: true, now: 3, interval: airPodsPlaybackWait))
    var budsHold = MediaRouteHold()
    let budsDelay = Controller.handoffPlaybackDelay
    check("Galaxy Buds playback hold waits 50 ms and resets on stereo dropout",
          !budsHold.update(ready: true, now: 0, interval: budsDelay) &&
          !budsHold.update(ready: true, now: 0.049, interval: budsDelay) &&
          !budsHold.update(ready: false, now: 0.05, interval: budsDelay) &&
          !budsHold.update(ready: true, now: 0.1, interval: budsDelay) &&
          budsHold.update(ready: true, now: 0.151, interval: budsDelay))
    let caseRoute = ClipRoute.plan(kind: "airpods-case", size: 180, mode: "both", wanted: ["phone"], ble: ["phone"], wifi: ["phone"], maxBle: 65536)
    let sharedBuds = EarbudSelection(choice: "buds", stamp: 1000)
    let sharedAuto = EarbudSelection(choice: "auto", stamp: 2000)
    check("shared earbuds converge on the newest valid explicit choice",
          EarbudSelection.decode(sharedBuds.encoded, now: 2000) == sharedBuds &&
          EarbudSelection.decode("other,2000", now: 2000) == nil &&
          EarbudSelection.decode("buds,90000", now: 2000) == nil &&
          sharedAuto.newer(than: sharedBuds) && !sharedBuds.newer(than: sharedAuto) &&
          !sharedAuto.newer(than: sharedAuto) &&
          sharedBuds.newer(than: EarbudSelection(choice: "airpods", stamp: 1000)))
    var autoConfig = Config(secret: "test")
    autoConfig.sharedEarbuds = sharedAuto
    autoConfig.earbuds = "buds"
    let autosaved = try? JSONDecoder().decode(Config.self, from: JSONEncoder().encode(autoConfig))
    check("shared Automatic stays selected across local detection and restart", autosaved?.sharedEarbuds == sharedAuto && autosaved?.earbudsChoice == "auto")
    let selectionRoute = ClipRoute.plan(kind: EarbudSelection.kind, size: 180, mode: "both", wanted: ["phone"], ble: ["phone"], wifi: ["phone"], maxBle: 65536)
    check("earbud selection uses both available links", selectionRoute.ble == ["phone"] && selectionRoute.wifi == ["phone"])
    let releaseRoute = ClipRoute.plan(kind: "airpods-release", size: 320, mode: "both", wanted: ["phone"], ble: ["phone"], wifi: ["phone"], maxBle: 65536)
    check("AirPods release uses both links and stale ownership cannot overwrite it",
          releaseRoute.ble == ["phone"] && releaseRoute.wifi == ["phone"] &&
          !PeerOrder.accept(lastSeq: 41, seq: 40, ble: true, ts: 2000, lastTs: 2400).take &&
          PeerOrder.accept(lastSeq: 41, seq: 42, ble: true, ts: 2000, lastTs: 2400).take)
    let cancelledCore = HandoffCore(settings: HandoffSettings(deviceName: "mac"))
    let initialClaim = cancelledCore.manualClaim(now: Date())
    cancelledCore.claimCancelled()
    check("a superseded claim leaves no failure and can restart", !initialClaim.isEmpty && cancelledCore.pending == nil &&
          cancelledCore.failures == 0 && !cancelledCore.manualClaim(now: Date()).isEmpty)
    check("case battery delivery uses both available links", caseRoute.ble == ["phone"] && caseRoute.wifi == ["phone"])
    let display = AppState(cfg: Config(secret: "test-secret"))
    display.battery = (89, 95)
    display.airPodsConnected = true
    check("AirPods battery visible while connected", display.visibleAirPodsBattery?.1 == 95)
    display.airPodsConnected = false
    check("cached AirPods battery hidden after disconnect", display.visibleAirPodsBattery == nil)
    let caseReading = CaseBattery(level: 84, measuredAt: 1000, exact: true)
    check("case battery survives handoff without accepting blank or older levels",
          CaseBattery.decode(caseReading.encoded, now: 2000)?.level == 84 &&
          CaseBattery.decode("-1,2000,1", now: 2000) == nil &&
          !CaseBattery(level: 90, measuredAt: 900, exact: true).newer(than: caseReading) &&
          !CaseBattery(level: 70, measuredAt: 2000, exact: false).newer(than: caseReading) &&
          caseReading.newer(than: CaseBattery(level: 70, measuredAt: 2000, exact: false)) &&
          CaseBattery(level: 70, measuredAt: 122_000, exact: false).newer(than: caseReading) &&
          CaseBattery(level: 0, measuredAt: 2000, exact: true).newer(than: caseReading))
    let budsChime = SoundFilter.fixedPairPlayback(["com.apple.PowerChime", "systemsoundserverd"])
    var mediaGate = FixedPairMediaGate()
    check("fixed pair: charger chime and notifications never announce playback", budsChime.isEmpty
          && !mediaGate.update(output: true, apps: budsChime, now: 0)
          && !mediaGate.update(output: true, apps: budsChime, now: 6))
    check("fixed pair: brief app sound does not announce playback",
          !mediaGate.update(output: true, apps: ["com.apple.Safari"], now: 8)
          && !mediaGate.update(output: true, apps: ["com.apple.Safari"], now: 8.5)
          && !mediaGate.update(output: false, apps: ["com.apple.Safari"], now: 8.75))
    check("fixed pair: sustained browser media with an overlapping chime counts",
          !mediaGate.update(output: true, apps: ["com.apple.Safari"], now: 10)
          && mediaGate.update(output: true, apps: SoundFilter.fixedPairPlayback(["com.apple.Safari", "com.apple.PowerChime"]), now: 10.75))
    check("fixed pair: unattributed output needs more time",
          !mediaGate.update(output: true, apps: nil, now: 12)
          && !mediaGate.update(output: true, apps: ["unknown"], now: 13.5)
          && mediaGate.update(output: true, apps: nil, now: 13.75))
    check("sound filter: notification sounds and the equalizer alone are not playback",
          SoundFilter.playback(["systemsoundserverd", "com.andreypudov.coreeq"]).isEmpty
          && SoundFilter.playback(["com.andreypudov.coreeq", "net.x.browser.helper"]) == ["net.x.browser.helper"])
    do {
        let both = EarReading(ear: .both, source: "buds-rfcomm", confidence: .high), none = EarReading(ear: .none, source: "buds-rfcomm", confidence: .high)
        var p = EarPolicy(); let t = Date()
        _ = p.update(now: t, reading: both, playing: true, owner: true, pauseOnOne: false, resumeWithin: 120)
        var q = p
        p.newPair()
        check("ear: a change of pair is not a removal", p.update(now: t + 1, reading: none, playing: true, owner: true, pauseOnOne: false, resumeWithin: 120) != .pause)
        check("ear: the same readings without a pair change pause", q.update(now: t + 1, reading: none, playing: true, owner: true, pauseOnOne: false, resumeWithin: 120) == .pause)
    }
    do {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var config = Config(secret: "")
        func step(_ core: HandoffCore, _ offset: TimeInterval, _ ear: Ear, playing: Bool = true) -> [HandoffAction] {
            core.tick(HandoffInput(now: start + offset, playing: playing,
                                   ear: EarReading(ear: ear, source: "test", confidence: .high),
                                   owner: true, inCall: false, peers: [], gate: nil))
        }
        for selection in ["manual", "auto"] {
            config.earbuds = "airpods"
            config.earbudsMode = selection
            let core = HandoffCore(settings: Controller.settings(config))
            _ = step(core, 0, .both)
            check("Mac AirPods leave one-bud removal to macOS (\(selection))", step(core, 1, .one).isEmpty)
            check("Mac AirPods leave reinsertion to macOS (\(selection))", step(core, 2, .both, playing: false).isEmpty)
            check("Mac AirPods leave both-bud removal to macOS (\(selection))", step(core, 3, .none).isEmpty && !core.ears.waiting)
            let later = step(core, 124, .none, playing: false)
            check("Mac AirPods still support timed release (\(selection))", later.contains {
                if case .release = $0 { return true }; return false
            })
        }
        config.earbuds = "buds"
        let core = HandoffCore(settings: Controller.settings(config))
        _ = step(core, 0, .both)
        check("Mac Galaxy Buds still pause for one-bud removal", step(core, 1, .one).contains {
            if case .pause = $0 { return true }; return false
        })
        check("Mac Galaxy Buds still resume on reinsertion", step(core, 2, .both, playing: false).contains {
            if case .resume = $0 { return true }; return false
        })
    }
    check("auto pair: a paired but unworn AirPods link does not hide the remote Buds",
          AutoPair.pick(current: "airpods", budsHere: false, airpodsHere: true, holderProfile: "buds",
                        nobodyHolds: false, airpodsOut: true) == "buds")
    check("auto pair: ignore a peer's unconfigured or unknown profile",
          AutoPair.pick(current: "airpods", budsHere: false, airpodsHere: false, holderProfile: "buds",
                        budsConfigured: false) == nil &&
          AutoPair.pick(current: "airpods", budsHere: false, airpodsHere: false, holderProfile: "unknown") == nil)
    check("auto pair: move away from an unconfigured active pair",
          AutoPair.pick(current: "airpods", budsHere: false, airpodsHere: false, holderProfile: nil,
                        airpodsConfigured: false) == "buds")
    do {
        let core = HandoffCore(settings: HandoffSettings(deviceName: "mac"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ear = EarReading(ear: .both, source: "sim", confidence: .high)
        _ = core.tick(HandoffInput(now: now, playing: true, ear: ear, owner: true, inCall: false, peers: []))
        core.earbudsChanged()
        let actions = core.tick(HandoffInput(now: now + 0.25, playing: true, ear: ear, owner: false, inCall: false, peers: []))
        check("auto pair: changing profiles is not a loss that pauses or blocks playback",
              !core.claimBlocked && !actions.contains { if case .pause = $0 { return true }; return false })
    }
    check("auto pair: AirPods connected here but out are not picked while the Buds move", AutoPair.pick(current: "buds", budsHere: false, airpodsHere: true, holderProfile: nil, airpodsOut: true) == nil)
    check("auto pair: AirPods connected here, no reading", AutoPair.pick(current: "buds", budsHere: false, airpodsHere: true, holderProfile: nil) == "airpods")
    check("auto pair: holder's pair before a pair connected here", AutoPair.pick(current: "buds", budsHere: false, airpodsHere: true, holderProfile: "buds", nobodyHolds: false) == "buds")
    check("auto pair: connected Buds stay", AutoPair.pick(current: "buds", budsHere: true, airpodsHere: false, holderProfile: "airpods") == "buds")
    check("auto pair: holder's pair", AutoPair.pick(current: "airpods", budsHere: false, airpodsHere: false, holderProfile: "buds") == "buds")
    check("auto pair: AirPods worn and nobody holds earbuds", AutoPair.pick(current: "buds", budsHere: false, airpodsHere: false, holderProfile: nil, airpodsWorn: true) == "airpods")
    check("auto pair: nothing known keeps the pair", AutoPair.pick(current: "buds", budsHere: false, airpodsHere: false, holderProfile: nil) == nil)
    check("auto pair: worn AirPods stay with both connected", AutoPair.pick(current: "airpods", budsHere: true, airpodsHere: true, holderProfile: nil, airpodsWorn: true) == "airpods")
    check("auto pair: no AirPods reading is not a reason to change (flip-flop 2026-12-01)", AutoPair.pick(current: "airpods", budsHere: true, airpodsHere: true, holderProfile: nil) == "airpods")
    check("auto pair: Buds out, AirPods in", AutoPair.pick(current: "buds", budsHere: true, airpodsHere: true, holderProfile: nil, airpodsWorn: true) == "airpods")
    check("auto pair: worn Buds stay even with AirPods seen", AutoPair.pick(current: "buds", budsHere: true, airpodsHere: true, holderProfile: nil, budsWorn: true, airpodsWorn: true) == "buds")
    check("auto pair: AirPods here but out, the holder wears the Buds", AutoPair.pick(current: "airpods", budsHere: false, airpodsHere: true, holderProfile: "buds", holderWorn: true, nobodyHolds: false) == "buds")
    check("auto pair: someone else's AirPods do not take you off held Buds", AutoPair.pick(current: "buds", budsHere: false, airpodsHere: false, holderProfile: "buds", airpodsWorn: true, nobodyHolds: false) == "buds")
    // Clipboard addresses: only on a network this Mac is on now. 192.168.1.0/24 and 10.0.0.0/8 here.
    let nets: [(addr: UInt32, mask: UInt32)] = [(0xC0A8_0105, 0xFFFF_FF00), (0x0A00_0001, 0xFF00_0000)]
    check("local nets: same Wi-Fi reachable", LocalNets.matches(0xC0A8_0142, nets) && LocalNets.matches(0x0A63_1201, nets))
    check("local nets: old network not reachable", !LocalNets.matches(0xC0A8_1F31, nets) && !LocalNets.matches(0xAC10_0001, nets))
    check("local nets: none when offline", !LocalNets.matches(0xC0A8_0142, []))
    // A browser EarHop paused keeps its output open: it does not count until the user acts on the Mac.
    let pt = Date()
    _ = pt
    check("paused app does not count", PausedApps.playing(["net.x.browser.helper", "music"], paused: ["net.x.browser.helper"]) == ["music"])
    check("using the paused app's own window releases it", PausedApps.belongs("net.x.browser", to: ["net.x.browser.helper"])
          && PausedApps.belongs("net.x.browser.helper", to: ["net.x.browser.helper"]))
    check("typing in another app does not", !PausedApps.belongs("com.chat.app", to: ["net.x.browser.helper"])
          && !PausedApps.belongs("net.x", to: ["net.xy.browser.helper"]) && !PausedApps.belongs(nil, to: ["a"]))
    runHandoffSimTests(check)
    // Fix 6: the same timelines with the real connect and disconnect times seen on the Buds (7 s and 1.5 s).
    HandoffSim.defaultConnect = 7; HandoffSim.defaultDisconnect = 1.5
    runHandoffSimTests { name, ok in check("real timing: " + name, ok) }
    HandoffSim.defaultConnect = 1.5; HandoffSim.defaultDisconnect = 0.5

    // Clipboard: encrypted frame, wrong secret, tampering, chunks out of order.
    let clipItem = ClipItem(id: "0011223344556677", dev: "mac", kind: "text", mime: "text/plain", ts: 1700000000000, data: Data("hello EarHop".utf8))
    let clipFrame = ClipCodec.encode(clipItem, secret: "test-secret", nonce: Data(0 ..< 12))!
    check("clip roundtrip", ClipCodec.decode(clipFrame, secret: "test-secret").map { String(data: $0.data, encoding: .utf8) == "hello EarHop" && $0.id == "0011223344556677" } == true)
    // A frame encrypted by the Android app (printed by ClipCodecTest.printAndroidVector).
    let androidHex = "45484331000102030405060708090a0b765f8e2baccb6f1e92ca8c15cd9b54707dbfebaee2d2b733ca6147f74e7301c066ef4645451e0d295719f773cbfdff89df58072a1683548a75e16904a903226984dbe42346cdcac2d11b30f3c220036152bba9ec65820b3ea9ee210521ada68b68b697fc13a5312d0fda7ac7e62fbaf3862fce7382946c5fce347a00ed13e7fa021a4a"
    let androidFrame = Data(stride(from: 0, to: androidHex.count, by: 2).map { i -> UInt8 in
        UInt8(androidHex[androidHex.index(androidHex.startIndex, offsetBy: i) ..< androidHex.index(androidHex.startIndex, offsetBy: i + 2)], radix: 16)! })
    check("clip reads the Android frame", ClipCodec.decode(androidFrame, secret: "test-secret").map { String(data: $0.data, encoding: .utf8) == "hi from Android" && $0.dev == "phone" } == true)
    check("clip wrong secret refused", ClipCodec.decode(clipFrame, secret: "other") == nil)
    var clipBad = clipFrame; clipBad[clipBad.count - 20] ^= 1
    check("clip tampering refused", ClipCodec.decode(clipBad, secret: "test-secret") == nil)
    let big = ClipCodec.encode(ClipItem(id: "a", dev: "mac", kind: "text", mime: "text/plain", ts: 1, data: Data(repeating: 65, count: 90_000)), secret: "k")!
    let chunks = ClipChunks.split(big, payload: 172, tag: 7)
    let asm = ClipChunks.Assembler()
    var assembled: Data?
    for c in chunks.reversed() { if let w = asm.add(c, from: "x") { assembled = w } }
    // Wi-Fi transport over loopback on a spare port: the frame must arrive whole.
    let loop = ClipTcp(port: 47499)
    var gotFrame: Data?
    loop.onFrame = { gotFrame = $0 }
    loop.start()
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    loop.send(big, to: "127.0.0.1")
    let until = Date().addingTimeInterval(3)
    while gotFrame == nil && Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
    check("clip Wi-Fi loopback", gotFrame == big)
    check("clip chunks reassemble out of order", assembled == big && chunks.count == (big.count + 171) / 172)

    var micPause = MicrophonePause()
    let source = ["com.apple.Music"]
    check("AirPods microphone pauses prior playback through an output route change",
          !micPause.update(mic: false, airPodsMedia: true, now: 1, outputApps: source) &&
          !micPause.update(mic: false, airPodsMedia: false, now: 1.3) &&
          micPause.update(mic: true, airPodsMedia: false, now: 1.6))
    micPause.armResume(42)
    check("a short microphone dropout keeps the original pause and resume ticket",
          !micPause.update(mic: false, airPodsMedia: true, now: 1.8, outputApps: source) &&
          micPause.resumeIfReady(stereoReady: true, now: 1.8) == nil &&
          !micPause.update(mic: true, airPodsMedia: true, now: 2.05, outputApps: source) &&
          micPause.resumeTicket == 42)
    check("AirPods resume waits for the microphone to stay closed and stereo to stabilize",
          !micPause.update(mic: false, airPodsMedia: false, now: 3) &&
          micPause.resumeIfReady(stereoReady: true, now: 3) == nil &&
          !micPause.update(mic: false, airPodsMedia: false, now: 3.5) &&
          micPause.resumeIfReady(stereoReady: true, now: 3.5) == nil &&
          micPause.resumeIfReady(stereoReady: false, now: 3.7) == nil &&
          micPause.resumeIfReady(stereoReady: true, now: 3.8) == nil &&
          micPause.resumeIfReady(stereoReady: true, now: 4.2) == nil &&
          micPause.resumeIfReady(stereoReady: true, now: 4.7) == 42 &&
          micPause.resumeIfReady(stereoReady: true, now: 4.8) == nil)
    micPause.resumeTicket = 43
    check("AirPods resume expires if stereo does not return",
          micPause.resumeIfReady(stereoReady: false, now: 5) == nil &&
          micPause.resumeIfReady(stereoReady: true, now: 10.1) == nil &&
          micPause.resumeTicket == nil)
    check("AirPods microphone pause drops expired playback and clears across monitoring stop",
          !micPause.update(mic: false, airPodsMedia: true, now: 11) &&
          !micPause.update(mic: true, airPodsMedia: false, now: 13) &&
          !micPause.update(mic: nil, airPodsMedia: false, now: 14) &&
          !micPause.update(mic: true, airPodsMedia: true, now: 14.1))

    var mediaResume = MicrophonePause()
    check("microphone resume goes away if a different player produces audio",
          !mediaResume.update(mic: false, airPodsMedia: true, now: 0, outputApps: ["com.apple.Music"]) &&
          mediaResume.update(mic: true, airPodsMedia: false, now: 0.1, outputApps: ["com.apple.Music"]))
    mediaResume.armResume(44)
    _ = mediaResume.update(mic: true, airPodsMedia: false, now: 0.2, outputApps: ["dictation"], inputApps: ["dictation"])
    check("dictation output does not replace the player", mediaResume.resumeTicket == 44)
    _ = mediaResume.update(mic: false, airPodsMedia: false, now: 0.3, outputApps: ["com.spotify.client"])
    check("different player invalidates microphone resume", mediaResume.resumeTicket == nil)

    var cd = CallDetector()
    let t0 = Date(timeIntervalSince1970: 1000)
    let meetings = ["us.zoom.xos"]
    check("call priority requires duplex audio from the same recognized app",
          !cd.update(now: t0, input: ["com.openai.chat"], output: ["com.openai.chat"], meetingApps: meetings) &&
          !cd.update(now: t0, input: ["us.zoom.xos"], output: ["com.apple.Music"], meetingApps: meetings) &&
          cd.update(now: t0, input: ["us.zoom.xos.helper"], output: ["us.zoom.xos"], meetingApps: meetings) &&
          cd.update(now: t0 + 1, input: ["us.zoom.xos"], output: [], meetingApps: meetings) &&
          !cd.update(now: t0 + 3.1, input: ["com.openai.chat"], output: [], meetingApps: meetings))

    // Galaxy Buds frame fixtures: checksums, malformed lengths, truncation (synthetic frames, documented layout).
    func ext(_ place: UInt8) -> [UInt8] { var p = [UInt8](repeating: 0, count: 13); p[0] = 5; p[2] = 80; p[3] = 70; p[6] = place; return p }
    func zeroCrc(_ id: Int, _ p: [UInt8]) -> [UInt8] { var f = BudsProtocol.encode(id, p); f[f.count - 3] = 0; f[f.count - 2] = 0; return f }
    let crcA = BudsProtocol.CrcStats()
    var fa = BudsProtocol.encode(0x61, ext(0x11))
    check("buds good checksum counted", BudsProtocol.extract(&fa, crc: crcA).count == 1 && crcA.good == 1 && crcA.enforcing)
    let crcB = BudsProtocol.CrcStats()
    var fb = zeroCrc(0x61, ext(0x22))
    check("buds bad checksum kept before verified", BudsProtocol.extract(&fb, crc: crcB).count == 1 && crcB.bad == 1)
    var fc = BudsProtocol.encode(0x61, ext(0x11)); _ = BudsProtocol.extract(&fc, crc: crcB)
    var fd = zeroCrc(0x61, ext(0x22)) + BudsProtocol.encode(0x61, ext(0x12))
    let md = BudsProtocol.extract(&fd, crc: crcB)
    var sd = BudsProtocol.State(); if let m = md.first { BudsProtocol.apply(m, &sd) }
    check("buds bad checksum dropped once verified", md.count == 1 && sd.ear == .one)
    var fe = BudsProtocol.encode(0x61, ext(0x11)); fe.swapAt(fe.count - 3, fe.count - 2)
    let crcE = BudsProtocol.CrcStats()
    check("buds big endian checksum accepted", BudsProtocol.extract(&fe, crc: crcE).count == 1 && crcE.good == 1)
    var ff: [UInt8] = [0xFD, 0xFF, 0x03, 0x61] + BudsProtocol.encode(0x61, ext(0x11))
    check("buds oversized length is junk", BudsProtocol.extract(&ff, crc: BudsProtocol.CrcStats()).count == 1 && ff.isEmpty)
    let whole = BudsProtocol.encode(0x61, ext(0x11))
    var fg = Array(whole.dropLast())
    let g0 = BudsProtocol.extract(&fg).count
    fg.append(whole.last!)
    check("buds truncated frame waits", g0 == 0 && BudsProtocol.extract(&fg).count == 1)

    // Packet security: bad HMAC, stale and replayed packets.
    let sec = Proto.encode(Status(dev: "phone", ts: now, seq: 5, playing: true, ear: .both, owner: false), secret: "k")!
    check("bad hmac rejected", Proto.decode(sec, secret: "other", nowMs: now) == nil)
    check("v4 packet from a clock behind decodes", Proto.decode(sec, secret: "k", nowMs: now - 31000) != nil)
    let rc = Controller(cfg: Config(secret: "k"), blue: BlueUtil(path: "/none", address: ""))
    rc.receive(Status(dev: "phone", ts: now, seq: 5, playing: false, ear: .both, owner: false))
    rc.receive(Status(dev: "phone", ts: now - 500, seq: 4, playing: true, ear: .both, owner: false))
    check("older sequence ignored", rc.peerInfos().first?.playing == false)
    check("wrong secret is reported", Proto.rejection(sec, secret: "other", nowMs: now).map { $0.dev == "phone" && $0.reason == "secret" } == true)
    check("v4 clock never reported as wrong secret", Proto.decode(sec, secret: "k", nowMs: now + 60000) != nil)
    check("junk is not reported", Proto.rejection(Data("hello".utf8), secret: "k", nowMs: now) == nil)

    // Speaker fallback: a start with the earbuds out goes to the speakers, a bud back in returns it; nothing else moves.
    func ears(_ e: Ear) -> EarReading { EarReading(ear: e, source: "buds-rfcomm", confidence: .high) }
    var sp = SpeakerPolicy()
    var st = Date()
    func spStep(_ e: Ear, _ playing: Bool, owner: Bool = true, enabled: Bool = true, call: Bool = false, dt: Double = 0.25) -> SpeakerPolicy.Action? {
        st = st.addingTimeInterval(dt)
        return sp.update(now: st, enabled: enabled, owner: owner, ear: ears(e), playing: playing, call: call)
    }
    for _ in 0 ..< 8 { _ = spStep(.both, true) }
    check("speaker: playing when taken out is not moved before the pause", (0 ..< 8).allSatisfy { _ in spStep(.none, true) == nil })
    var sp2 = SpeakerPolicy()
    var t2 = Date()
    for _ in 0 ..< 4 { t2 += 0.25; _ = sp2.update(now: t2, enabled: true, owner: true, ear: ears(.both), playing: true, call: false) }
    t2 += 0.25; let first = sp2.update(now: t2, enabled: true, owner: true, ear: ears(.none), playing: true, call: false, earPaused: true)
    t2 += 1.2; let later = sp2.update(now: t2, enabled: true, owner: true, ear: ears(.none), playing: true, call: false, earPaused: true)
    check("speaker: after the ear pause the output moves while silent", first == nil && later == .toSpeaker)
    for _ in 0 ..< 8 { _ = spStep(.none, false) }
    check("speaker: start with buds out goes to speakers", spStep(.none, true) == .toSpeaker)
    sp.routed(.toSpeaker, ok: true)
    check("speaker: stays while out", spStep(.none, true) == nil && sp.onSpeaker)
    check("speaker: bud back in returns", spStep(.one, true) == .toEarbuds)
    sp.routed(.toEarbuds, ok: true)
    check("speaker: back on earbuds", !sp.onSpeaker && spStep(.both, true) == nil)
    sp = SpeakerPolicy()
    for _ in 0 ..< 8 { _ = spStep(.none, false) }
    check("speaker: off does nothing", spStep(.none, true, enabled: false) == nil)
    _ = spStep(.none, false)
    check("speaker: calls do nothing", spStep(.none, true, call: true) == nil)
    _ = spStep(.none, false)
    check("speaker: other device's earbuds do nothing", spStep(.none, true, owner: false) == nil)

    print(failed.isEmpty ? "selftest OK" : "selftest FAILED: \(failed.joined(separator: ", "))")
    exit(failed.isEmpty ? 0 : 1)
}

/// Prints the shared clipboard test vector (used by the Android unit test): --clip-vector
if CommandLine.arguments.contains("--clip-vector") {
    let item = ClipItem(id: "0011223344556677", dev: "mac", kind: "text", mime: "text/plain", ts: 1700000000000, data: Data("hello EarHop".utf8))
    print(ClipCodec.encode(item, secret: "test-secret", nonce: Data(0 ..< 12))!.map { String(format: "%02x", $0) }.joined())
    exit(0)
}

/// Renders the popover with sample data to PNG files, to check the layout without a menu bar: --snapshot <folder>
if let i = CommandLine.arguments.firstIndex(of: "--snapshot"), i + 1 < CommandLine.arguments.count {
    Log.toFile = false
    Config.readOnly = true
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    NSApplication.shared.setActivationPolicy(.accessory)
    func shot(_ name: String, dark: Bool, section: PopoverSection = .buds, _ setup: (AppState) -> Void) {
        var c = Config(secret: "x"); c.liveMode = true; c.budsAddress = "x"; c.airpodsAddress = "x"
        let st = AppState(cfg: c)
        setup(st)
        let view = PopoverView(state: st, section: section).environment(\.colorScheme, dark ? .dark : .light)
            .background(dark ? Color.black : Color(white: 0.93))
        // Glass and native controls only draw inside a real window, so show one briefly and capture just that window.
        let host = NSHostingView(rootView: view)
        let size = host.fittingSize
        let w = NSWindow(contentRect: NSRect(x: 40, y: 40, width: size.width, height: size.height), styleMask: [.borderless], backing: .buffered, defer: false)
        w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        w.contentView = host
        w.level = .floating
        w.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let out = dir.appendingPathComponent("\(name).png")
        if let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: out)
        } else { print("capture failed for \(name)") }
        w.orderOut(nil)
    }
    let peers = [Controller.PeerInfo(name: "phone", playing: false, ear: .both, owner: false, call: false, age: 0, via: "wifi"),
                 Controller.PeerInfo(name: "tab", playing: false, ear: .unknown, owner: false, call: false, age: 1, via: "wifi")]
    let ev = [HandoffEvent(date: Date(), kind: .claim, text: "Buds connected (playing here)", dry: false),
              HandoffEvent(date: Date().addingTimeInterval(-60), kind: .pause, text: "pause (earbud removed)", dry: false)]
    for dark in [false, true] {
        let tag = dark ? "dark" : "light"
        shot("owner-buds-\(tag)", dark: dark) { s in
            s.cfg.earbuds = "buds"; s.owner = true; s.playing = true; s.ear = .both; s.phase = .ownerPlaying
            s.budsStatus = "connected"; s.buds.battL = 82; s.buds.battR = 79; s.buds.battCase = 45; s.buds.noise = "anc"
            s.peers = peers; s.history = ev; s.earReading = EarReading(ear: .both, source: "buds-rfcomm", confidence: .high)
            s.bleLive = true; s.wifiLive = true
            s.clipBlePeers = 2; s.clipWifiPeers = 2
            s.clipRecent = [ClipRecent(sent: false, dev: "Phone", kind: "text", text: "Meeting moved to 4 pm, room 2B"),
                            ClipRecent(sent: true, dev: "Phone, Tablet", kind: "text", text: "https://example.com/notes"),
                            ClipRecent(sent: false, dev: "Tablet", kind: "image")]
        }
        shot("playback-\(tag)", dark: dark) { s in
            s.cfg.onePlayerAtATime = dark
        }
        shot("clipboard-\(tag)", dark: dark, section: .clipboard) { $0.peers = peers }
        shot("transfers-empty-\(tag)", dark: dark, section: .transfers) { _ in }
        shot("file-transfers-\(tag)", dark: dark, section: .transfers) { s in
            s.peers = peers
            s.fileDestinations = peers.map(\.name)
            s.fileQueue.add(.init(id: "send", name: "Field recording.wav", peer: "phone", size: 24_000_000)) { progress, _, _ in
                progress(14_880_000)
                return nil
            }
            s.fileQueue.add(.init(id: "fail", name: "Session notes.pdf", peer: "tab", size: 104_000, state: .failed)) { _, _, _ in nil }
            s.fileQueue.incoming(.init(id: "receive", name: "Reference photo.jpg", peer: "phone", size: 3_400_000,
                                       incoming: true, state: .receiving, bytes: 2_400_000))
            s.fileQueue.incoming(.init(id: "received", name: "Mixdown.mp3", peer: "phone", size: 800_000,
                                       incoming: true, state: .received, bytes: 800_000))
        }
        shot("switching-airpods-\(tag)", dark: dark) { s in
            s.playing = true; s.ear = .both; s.phase = .claimPending; s.stage = HandoffStage(step: .release, text: "Waiting for phone to let go"); s.holder = "phone"
            s.airPodsConnected = true; s.battery = (90, 80); s.caseBattery = 60
            s.peers = [Controller.PeerInfo(name: "phone", playing: false, ear: .both, owner: true, call: false, age: 0, via: "wifi")]
        }
        shot("held-\(tag)", dark: dark) { s in
            s.playing = true; s.holder = "phone"; s.phase = .playingWithoutEarbuds; s.holdReason = "phone is still playing"
            s.lastFailure = nil; s.safeMode = true
            s.cfg.transport = "ble"; s.bleLive = false
            s.peers = [Controller.PeerInfo(name: "phone", playing: true, ear: .both, owner: true, call: false, age: 0, via: "wifi")]
        }
    }
    // Many devices of every kind: the popover grid and every Settings page.
    func sample(_ s: AppState) {
        s.cfg.earbuds = "buds"; s.owner = true; s.playing = true; s.phase = .ownerPlaying; s.budsStatus = "off"
        s.cfg.knownDevices = ["work-pc", "iphone", "linux-box", "tab2"]
        s.cfg.deviceKinds = ["work-pc": "windows", "iphone": "iphone", "linux-box": "linux", "tab2": "tablet", "phone": "phone", "tab": "tablet"]
        s.cfg.priority = ["mac", "tab", "phone", "work-pc"]
        DeviceName.update(s.cfg)
        s.peers = [Controller.PeerInfo(name: "phone", playing: true, ear: .both, owner: false, call: false, age: 0, via: "ble"),
                   Controller.PeerInfo(name: "tab", playing: false, ear: .unknown, owner: false, call: false, age: 1, via: "ble"),
                   Controller.PeerInfo(name: "work-pc", playing: false, ear: .unknown, owner: false, call: false, age: 2, via: "wifi"),
                   Controller.PeerInfo(name: "iphone", playing: false, ear: .unknown, owner: false, call: true, age: 0, via: "wifi")]
        s.status.devices = ["phone", "tab", "work-pc", "iphone", "linux-box"].map {
            LinkStatus.Device(name: $0, lastHeard: Date().addingTimeInterval($0 == "linux-box" ? -900 : -1), via: "ble", bleAt: Date(), wifiHosts: [], clockOffsetMs: 300)
        }
        s.history = ev
    }
    for dark in [false, true] { shot("many-devices-\(dark ? "dark" : "light")", dark: dark, section: .devices, sample) }
    for page in SettingsPage.allCases {
        var c = Config(secret: "0123456789abcdef0123456789abcdef"); c.liveMode = true; c.budsAddress = "aa-bb-cc-dd-ee-ff"
        let st = AppState(cfg: c)
        sample(st)
        st.settingsPageRequest = page
        let w = NSWindow(contentRect: NSRect(x: 60, y: 60, width: 860, height: 620),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = page.rawValue
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.toolbar = NSToolbar(identifier: "snap")
        w.toolbarStyle = .unified
        w.appearance = NSAppearance(named: page.rawValue.count % 2 == 0 ? .darkAqua : .aqua)
        w.contentViewController = NSHostingController(rootView: SettingsView(state: st))
        w.setContentSize(NSSize(width: 860, height: 620))
        w.orderFrontRegardless()
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        if let img = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(w.windowNumber), [.boundsIgnoreFraming, .bestResolution]) {
            try? NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent("settings-\(page.rawValue.lowercased()).png"))
        }
        w.orderOut(nil)
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
