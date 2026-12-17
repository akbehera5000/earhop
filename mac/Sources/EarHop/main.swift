import AppKit
import CoreAudio
import IOBluetooth
import Network
import SwiftUI
import ServiceManagement
import JavaScriptCore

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
    private var pictureCheckedAt = Date.distantPast
    private var picturePlayer: (app: String, playing: Bool, at: Date)?
    private var picturePublishedAt = Date.distantPast
    private var pictureSent: Data?
    private var playbackFocus = PlaybackFocus()
    private var microphonePause = MicrophonePause()
    private var voiceTypingInput = VoiceTypingInput()
    var discovery: Discovery!
    var ble: BleLink!
    let startedAt = Date()
    var probing = false
    let budsWear = BudsWear()
    var speaker = SpeakerPolicy()
    private var speakerFadeTask: Task<Void, Never>?
    private var speakerFade: (device: AudioDeviceID, original: Float, applied: Float)?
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
            ears?.onPicture = { [weak self] in self?.state.receivePicture($0) }
            ears?.onServiceUUIDs = { [weak self] u, id in self?.ble.handle(u, from: id) }
        }

        controller.onEvent = { [weak self] e in
            guard let self = self else { return }
            self.state.addEvent(e)
            if self.state.cfg.notifications, !e.dry, e.kind == .safe {
                Notifier.post("EarHop", e.text, id: "earhop.switch")
            }
        }
        controller.onMediaMove = { [weak self] peer, profile in self?.announceMove(to: peer, profile: profile) }
        controller.onAirPodsHandoffRelease = { [weak self] released in
            guard let self else { return }
            if released {
                self.airPodsReleasePendingUntil = Date().addingTimeInterval(3)
                self.nextAirPodsReleaseNotice = .distantPast
            } else { self.airPodsHandoffUntil = Date().addingTimeInterval(15) }
        }
        budsWear.onState = { [weak self] st in
            guard let self = self else { return }
            if self.state.buds != st { self.state.buds = st }
            if st.battCase >= 0, st.caseLive || self.state.budsCaseLevel < 0,
               self.state.budsCaseLevel != st.battCase { self.state.budsCaseLevel = st.battCase }
            if self.state.budsSettingsNote != self.budsWear.settingMessage { self.state.budsSettingsNote = self.budsWear.settingMessage }
            if self.state.budsSettingsPending != self.budsWear.settingPending { self.state.budsSettingsPending = self.budsWear.settingPending }
            if self.state.budsFitActive != self.budsWear.fitActive { self.state.budsFitActive = self.budsWear.fitActive }
            if self.state.budsFitMessage != self.budsWear.fitMessage { self.state.budsFitMessage = self.budsWear.fitMessage }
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
            self.finishSpeakerFade(cancel: true)
            if self.state.cfg.isBuds { self.budsWear.suspend(5) }
        }
        Notifier.requestAuth()

        HotKey.fire = { [weak self] in
            guard let self = self else { return }
            if self.state.owner { self.controller.releaseNow() } else { self.controller.claimNow() }
        }
        if cfg.hotkeyEnabled { HotKey.register() }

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
        state.onPin = { [weak self] value in
            guard let self else { return }
            self.controller.core.setPinned(value, eligible: self.state.owner && !self.state.inCall && !self.controller.autoOff)
            self.state.earbudsPinned = self.controller.core.pinned
        }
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
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.restoreVoiceTypingInput()
            self?.finishSpeakerFade(cancel: true)
            Log.write("system: going to sleep")
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Log.write("system: woke up")
            if self?.state.cfg.isBuds == false {
                self?.ownerFilter = OwnerFilter()
                self?.cachedOwner = false
            }
            self?.lastSentKey = ""
            self?.clip.poll()
            self?.clip.probe(quiet: true)
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let kind = path.status != .satisfied ? "offline" : (path.usesInterfaceType(.wifi) ? "Wi-Fi" : (path.usesInterfaceType(.wiredEthernet) ? "Ethernet" : "other"))
            DispatchQueue.main.async {
                guard let self else { return }
                if kind != self.networkKind {
                    Log.write("network: \(kind)")
                    self.networkKind = kind
                    self.lastSentKey = ""
                    self.clip.poll()
                }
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
    func speakerTick(reading: EarReading, owner: Bool, inCall: Bool, recoverPlayback: Bool) {
        let address = state.cfg.activeAddress
        let output = OutputRoute.mediaOutput(for: address)
        let enabled = state.cfg.speakerFallback && state.cfg.liveMode
        let blocked = inCall || controller.core.pending != nil
        if speakerFadeTask != nil, !owner || blocked || !enabled || !reading.trusted || reading.ear == .none {
            finishSpeakerFade(cancel: true)
        }
        let act = speaker.update(now: Date(), enabled: enabled, owner: owner, ear: reading, output: output,
                                 call: blocked, wearSettle: state.cfg.isBuds ? SpeakerPolicy.budsWearSettle : 1,
                                 recoverPlayback: recoverPlayback)
        if let act {
            if act == .toEarbuds, state.cfg.isBuds, enabled, reading.trusted, reading.ear != .none,
               let device = OutputRoute.speakers, OutputRoute.defaultOutput == device,
               let level = OutputRoute.volume(of: device), level > 0 {
                fadeSpeakersToBuds(device: device, level: level, address: address)
            } else {
                routeSpeakerAction(act, address: address)
            }
        }
        let verified = speaker.onSpeaker && OutputRoute.mediaOutput(for: address) == .speaker
        if state.onSpeaker != verified { state.onSpeaker = verified }
    }

    private func routeSpeakerAction(_ act: SpeakerPolicy.Action, address: String) {
        let ok = act == .toSpeaker ? OutputRoute.toSpeakers() : OutputRoute.toEarbuds(address)
        speaker.routed(act, ok: ok)
        if ok, state.cfg.isBuds, act == .toEarbuds {
            controller.earbudResumeAfter = Date().addingTimeInterval(SpeakerPolicy.budsOutputSettle)
        }
    }

    private func fadeSpeakersToBuds(device: AudioDeviceID, level: Float, address: String) {
        speakerFade = (device, level, level)
        speakerFadeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for gain: Float in [0.82, 0.63, 0.40, 0.20, 0.07, 0] {
                guard !Task.isCancelled else { return }
                guard OutputRoute.defaultOutput == device else {
                    self.finishSpeakerFade(cancel: true)
                    return
                }
                guard let fade = self.speakerFade,
                      let current = OutputRoute.volume(of: device), abs(current - fade.applied) < 0.02,
                      OutputRoute.setVolume(level * gain, on: device) else { break }
                self.speakerFade?.applied = level * gain
                try? await Task.sleep(nanoseconds: 45_000_000)
            }
            guard !Task.isCancelled else { return }
            guard OutputRoute.defaultOutput == device else {
                self.finishSpeakerFade(cancel: true)
                return
            }
            self.routeSpeakerAction(.toEarbuds, address: address)
            if OutputRoute.defaultOutput != device { try? await Task.sleep(nanoseconds: 180_000_000) }
            if !Task.isCancelled { self.finishSpeakerFade() }
        }
    }

    private func finishSpeakerFade(cancel: Bool = false) {
        if cancel, let task = speakerFadeTask {
            task.cancel()
            speaker.routed(.toEarbuds, ok: false)
        }
        speakerFadeTask = nil
        if let fade = speakerFade, let current = OutputRoute.volume(of: fade.device),
           abs(current - fade.applied) < 0.02 {
            _ = OutputRoute.setVolume(fade.original, on: fade.device)
        }
        speakerFade = nil
    }

    // MARK: battery, volume and other messages between devices

    /// Battery levels reported by another device (left, right, case and charging), and when.
    private var batteryAlerts = BatteryAlerts()
    private var lastBatteryKey = ""
    private var lastBudsPacket: (sender: String, stamp: Int64)?
    private var lastAirPodsBatteryPacket: (sender: String, stamp: Int64)?
    private var pinAnnouncement: (profile: String, sentAt: Date)?
    private var lastBatterySentAt = Date.distantPast
    private var batteryCheckedAt = Date.distantPast
    private var podsReadAt = Date.distantPast
    private var podsInfoReadAt = Date.distantPast
    private var podsInfoAddress = ""
    private var nextAirPodsRouteSend = Date.distantPast
    private var lastAirPodsRouteKind: String?
    private var lastAirPodsRoutePacket: (sender: String, stamp: Int64)?
    /// The levels shown came from another device, so this Mac does not share them as its own.
    private var airPodsCase: CaseBattery?
    private var airPodsHandoffUntil = Date.distantPast
    private var lastAirPodsCaseOwnerAt = Date.distantPast
    private var airPodsReleasePendingUntil = Date.distantPast
    private var nextAirPodsReleaseNotice = Date.distantPast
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

    private func announceMove(to peer: String, profile: String) {
        let token = UUID().uuidString
        clip.sendControl(kind: "audio-move", data: Data("offer|\(profile)|\(token)".utf8), to: peer)
    }
    private func receiveMove(_ item: ClipItem, text: String) {
        let now = Date()
        guard item.to == state.cfg.deviceName, let message = AudioMove.parse(text),
              ClockGuard.shared.fresh(dev: item.dev, senderMs: item.ts, nowMs: Proto.nowMs(), maxAgeMs: 25_000),
              message.profile == state.cfg.earbuds, !state.inCall else { return }
        guard message.verb == "offer", let release = controller.releasedTo,
              release.peer == item.dev, release.profile == message.profile,
              now.timeIntervalSince(release.at) < 25 else { return }
        let title = item.dev == "phone" ? "phone" : DeviceName.pretty(item.dev)
        if state.popoverShown || !state.cfg.notifications {
            state.audioMoveBanner = (title, message.token)
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                if self?.state.audioMoveBanner?.token == message.token { self?.state.audioMoveBanner = nil }
            }
        } else {
            Notifier.moved(to: title, token: message.token)
        }
    }

    func control(_ item: ClipItem) {
        let text = String(data: item.data, encoding: .utf8) ?? ""
        switch item.kind {
        case "audio-move": receiveMove(item, text: text)
        case "buds-release":
            let now = Proto.nowMs()
            guard state.cfg.isBuds, item.to == state.cfg.deviceName,
                  let status = Proto.decode(item.data, secret: state.cfg.secret, nowMs: now),
                  status.dev == item.dev, status.v == 4, !status.owner, status.prof == "buds",
                  ClockGuard.shared.fresh(dev: item.dev, senderMs: status.ts, nowMs: now, maxAgeMs: 5000) else { return }
            controller.receivedBudsRelease(status)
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
        case "earbuds-pin":
            let fields = text.split(separator: ",")
            guard fields.count == 2, fields[0] == "airpods" || fields[0] == "buds",
                  fields[1] == "0" || fields[1] == "1" else { return }
            controller.receivePin(from: item.dev, profile: String(fields[0]), pinned: fields[1] == "1", stamp: item.ts)
        case BudsPresentation.kind:
            let now = Proto.nowMs()
            guard let (profile, picture) = BudsPresentation.decode(text), !state.owner,
                  controller.ownerPeer(profile: profile, allowUnknownProfile: false) == item.dev,
                  ClockGuard.shared.fresh(dev: item.dev, senderMs: item.ts, nowMs: now, maxAgeMs: BudsPresentation.maxAgeMs)
            else { return }
            if let last = state.peerBudsPresentation, last.device == item.dev, last.stamp >= item.ts { return }
            state.peerBudsPresentation = .init(device: item.dev, profile: profile, stamp: item.ts, picture: picture)
        case "airpods-route":
            guard !state.cfg.isBuds, ["stereo", "media", "call", "unverified"].contains(text),
                  controller.ownerPeer(profile: "airpods", allowUnknownProfile: false) == item.dev,
                  ClockGuard.shared.fresh(dev: item.dev, senderMs: item.ts, nowMs: Proto.nowMs(), maxAgeMs: 20_000) else { return }
            if let last = lastAirPodsRoutePacket, last.sender == item.dev, last.stamp >= item.ts { return }
            lastAirPodsRoutePacket = (item.dev, item.ts)
            let age = ClockGuard.shared.offset(item.dev).map { max(0, Proto.nowMs() - (item.ts - $0)) } ?? 0
            state.airPodsRoute = text == "unverified" ? nil : (item.dev, text, Date().addingTimeInterval(-Double(age) / 1000))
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
            let age: TimeInterval
            if profile == "buds", p.count > 7 {
                guard let ms = Int(p[7]), (0 ..< 600_000).contains(ms) else { return }
                let delay = ClockGuard.shared.offset(item.dev).map { max(0, Proto.nowMs() - (item.ts - $0)) } ?? 0
                guard Int64(ms) + delay < 600_000 else { return }
                age = Double(Int64(ms) + delay) / 1000
            } else { age = 0 }
            func level(_ index: Int) -> Int {
                guard let n = Int(p[index]), (0 ... 100).contains(n) else { return -1 }
                return n
            }
            if profile == "buds" {
                if let holder = controller.ownerPeer(profile: "buds"), holder != item.dev { return }
                if let last = lastBudsPacket, last.sender == item.dev, last.stamp > item.ts { return }
                lastBudsPacket = (item.dev, item.ts)
            } else if profile == "airpods" {
                if let holder = controller.ownerPeer(profile: "airpods", allowUnknownProfile: false, maxAge: 10),
                   holder != item.dev { return }
                guard level(0) >= 0 || level(1) >= 0 else { return }
                if let last = lastAirPodsBatteryPacket, last.sender == item.dev, last.stamp >= item.ts { return }
                lastAirPodsBatteryPacket = (item.dev, item.ts)
            }
            let caseLive = profile != "buds" || (level(2) >= 0 && p.count > 8 && p[8] == "1")
            if profile == "buds", level(2) >= 0, caseLive || p.count <= 8 || state.budsCaseLevel < 0, state.budsCaseLevel != level(2) {
                state.budsCaseLevel = level(2)
            }
            let ages = profile == "airpods" && p.count > 8 && p[8].hasPrefix("age=") ?
                p[8].dropFirst(4).split(separator: ":").compactMap { Int64($0) } : []
            func reportAt(_ index: Int) -> Date? {
                guard ages.count == 2, (0 ..< 600_000).contains(ages[index]) else { return nil }
                let transit = ClockGuard.shared.offset(item.dev).map { max(0, Proto.nowMs() - (item.ts - $0)) } ?? 0
                return Date().addingTimeInterval(-Double(ages[index] + transit) / 1000)
            }
            state.remoteBattery = RemoteBattery(l: level(0), r: level(1), c: profile == "buds" ? state.budsCaseLevel : level(2),
                                                cl: level(0) >= 0 && p[3] == "1", cr: level(1) >= 0 && p[4] == "1",
                                                cc: level(2) >= 0 && p[5] == "1" && caseLive, dev: item.dev, at: Date().addingTimeInterval(-age), profile: profile,
                                                airPodsMode: profile == "airpods" && p.count > 7 ? ["mode=off": "Off", "mode=anc": "Noise Cancellation",
                                                    "mode=transparency": "Transparency", "mode=adaptive": "Adaptive"][p[7]] : nil,
                                                airPodsLeftAt: reportAt(0), airPodsRightAt: reportAt(1))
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
        if state.cfg.isBuds, state.budsConnected, state.owner, budsWear.batteryAge != nil {
            let b = state.buds
            return (b.battL, b.battR, state.budsCaseLevel, b.chargeL, b.chargeR, b.chargeCase && b.caseLive, true)
        } else if !state.cfg.isBuds {
            let l = state.airPodsBatteryPart(left: true), r = state.airPodsBatteryPart(left: false)
            guard l != nil || r != nil || state.caseBattery != nil else { return nil }
            let hasExact = state.pods.map { $0.left >= 0 || $0.right >= 0 } ?? false
            return (l?.level ?? -1, r?.level ?? -1, state.caseBattery ?? -1, l?.charging == true, r?.charging == true,
                    state.airPodsCaseCharging, state.owner && hasExact)
        }
        if let r = state.visibleRemoteBattery, !state.owner {
            return (r.l, r.r, r.c, r.cl, r.cr, r.cc, false)
        }
        return nil
    }

    private func updateAirPodsCase(owner: Bool) {
        let connected = !state.cfg.isBuds && (owner || controller.ownerPeer(profile: "airpods", allowUnknownProfile: false, maxAge: 10) != nil)
        if connected && !state.airPodsConnected { airPodsHandoffUntil = .distantPast }
        if state.airPodsConnected != connected { state.airPodsConnected = connected }
        if connected {
            lastAirPodsCaseOwnerAt = Date()
            let exact = owner ? state.pods?.caseLevel : nil
            if let exact, exact >= 0, exact != lastMacCaseLevel {
                let reading = CaseBattery(level: exact, measuredAt: Proto.nowMs(), exact: true)
                if reading.newer(than: airPodsCase) {
                    airPodsCase = reading
                    lastCaseKey = nil
                }
            } else if (exact ?? -1) < 0, let reading = ears?.caseBattery, reading.newer(than: airPodsCase) {
                airPodsCase = reading
            }
            lastMacCaseLevel = exact
            if !owner { lastCaseKey = nil }
            if owner, let reading = airPodsCase {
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
        let now = Date()
        let ownerGap = now.timeIntervalSince(lastAirPodsCaseOwnerAt)
        let moving = !connected && (3..<8).contains(ownerGap) &&
            (controller.core.pending != nil || controller.peerInfos().contains {
                $0.profile == "airpods" && $0.age < 5 && ($0.playing || $0.call)
            })
        let visible = !state.cfg.isBuds &&
            (connected || now < airPodsHandoffUntil || CaseBattery.holdsThroughOwnerGap(ownerGap, moving: moving))
            ? airPodsCase?.level : nil
        state.airPodsCaseReadAt = visible == nil ? nil : airPodsCase.map { Date(timeIntervalSince1970: Double($0.measuredAt) / 1000) }
        let estimated = visible != nil && airPodsCase?.exact == false
        if state.airPodsCaseEstimated != estimated { state.airPodsCaseEstimated = estimated }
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
        guard let b = batteryLevels() else { lastBatteryKey = ""; return }
        if b.local {
            let isBuds = state.cfg.isBuds
            let left = isBuds ? b.l : state.pods?.left ?? -1
            let right = isBuds ? b.r : state.pods?.right ?? -1
            let key = "\(left),\(right),\(b.c),\(isBuds && b.cl ? 1 : 0),\(isBuds && b.cr ? 1 : 0),\(isBuds && b.cc ? 1 : 0),\(state.cfg.earbuds)"
            let sig = state.cfg.isBuds ? "\(key),\(state.buds.caseLive)" : key
            if sig != lastBatteryKey || Date().timeIntervalSince(lastBatterySentAt) > 60 {
                lastBatteryKey = sig; lastBatterySentAt = Date()
                let payload = state.cfg.isBuds ? "\(key),\(Int((budsWear.batteryAge ?? 0) * 1000)),\(state.buds.caseLive ? 1 : 0)"
                    : "\(key),mode=,age=-1:-1"
                clip.sendControl(kind: "batt", data: Data(payload.utf8), to: nil)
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
        guard owner, speakerFadeTask == nil, Date().timeIntervalSince(ownerAt) >= 5, let v = OutputRoute.volume else { return }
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
        finishSpeakerFade(cancel: true)
        restoreVoiceTypingInput()
        if speaker.onSpeaker, state.earReading.trusted, state.earReading.ear != .none,
           OutputRoute.mediaOutput(for: state.cfg.activeAddress) == .speaker {
            _ = OutputRoute.toEarbuds(state.cfg.activeAddress)
        }
    }

    private func restoreVoiceTypingInput() {
        _ = voiceTypingInput.update(enabled: false, stereo: false, capturing: false, current: OutputRoute.defaultInput,
                                    currentIsAirPods: false, builtIn: nil, set: OutputRoute.setInput)
    }

    func detectEarbuds() {
        let c = state.cfg
        if c.fixedPair, state.owner, !speaker.onSpeaker, state.earReading.trusted,
           state.earReading.ear == .one || state.earReading.ear == .both, !c.budsAddress.isEmpty, !c.airpodsAddress.isEmpty {
            _ = OutputRoute.follow(active: c.activeAddress, other: c.isBuds ? c.airpodsAddress : c.budsAddress)
        }
        guard c.earbudsChoice == "auto", !controller.preservingPairForCall, controller.core.pending == nil else {
            pendingPair = nil
            return
        }
        func connected(_ address: String) -> Bool {
            if address == c.airpodsAddress { return BlueUtil.audioConnected(address, requireOutput: true) }
            return BlueUtil(path: "", address: address).fastConnected() ?? false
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
        finishSpeakerFade(cancel: true)
        speaker = SpeakerPolicy()
        pendingPair = nil
        pairSwitchedAt = Date()
        controller.earbudsChanged()
        state.lastFailure = nil
        airPodsReleasePendingUntil = .distantPast
        airPodsHandoffUntil = .distantPast
        lastAirPodsCaseOwnerAt = .distantPast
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
        let micActive = microphone ||
            (watchMicrophone && AudioMonitor.inputIsRunning(on: nil, separateFromOutput: true))
        let address = state.cfg.airpodsAddress
        let wantsVoiceStereo = state.cfg.keepStereoDuringVoiceTyping && watchMicrophone &&
            OutputRoute.matches(OutputRoute.defaultOutput, address: address)
        let stereo = wantsVoiceStereo &&
            BlueUtil.audioConnected(address, stereoOutput: true, selectedOutput: true, checkAirPodsInput: micActive)
        let input = wantsVoiceStereo ? OutputRoute.defaultInput : 0
        let voiceStereoReady: Bool
        if wantsVoiceStereo {
            voiceStereoReady = voiceTypingInput.update(enabled: true, stereo: stereo, capturing: micActive,
                current: input, currentIsAirPods: OutputRoute.matches(input, address: address),
                builtIn: OutputRoute.builtInMic, set: OutputRoute.setInput)
        } else {
            if !micActive { restoreVoiceTypingInput() }
            voiceStereoReady = false
        }
        if state.voiceTypingStereoReady != voiceStereoReady { state.voiceTypingStereoReady = voiceStereoReady }
        let airPodsMicrophoneActive = micActive && !voiceStereoReady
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

        let peerOwns = controller.ownerPeer(profile: state.cfg.earbuds) != nil
        if !state.cfg.isBuds {
            let present = BlueUtil.audioConnected(controller.blue.address, requireOutput: true)
            cachedOwner = OwnerFilter.localAudio(outputPresent: present,
                selected: present && OutputRoute.mediaOutput(for: controller.blue.address) == .earbuds,
                peerOwns: peerOwns || controller.core.holdingMediaIntent, protected: inCall || controller.core.pinned || speaker.onSpeaker)
        } else if let fast = controller.blue.fastConnected() {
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
        let releasedLocally = controller.recentlyReleasedAudio(controller.blue.address, now: ownerNow)
        let owner = ownerFilter.update(cachedOwner && !releasedLocally, now: ownerNow,
                                       releasedAt: recentAirPodsHandoff ? .distantPast : controller.letGoAt,
                                       peerOwns: peerOwns || (!state.cfg.isBuds && controller.core.holdingMediaIntent),
                                       lossGrace: recentAirPodsHandoff ? 4 : 2)
        if micActive && !owner && !inCall { playing = false }
        if MediaControl.videoAdvancingAfterCall(playing: playing, apps: active,
            routeReady: owner && !inCall && !pauseForMic && !controller.autoOff &&
                BlueUtil.audioConnected(controller.blue.address, stereoOutput: true, selectedOutput: true)) {
            playing = true
        }
        budsWear.update(address: state.cfg.budsAddress, owner: owner, wanted: state.cfg.isBuds,
                        pollForWear: state.cfg.fixedBuds && state.cfg.pauseWhenOneOut && (playing || controller.core.ears.waiting))
        if state.inCall, budsWear.fitActive { budsWear.cancelFit() }
        if state.budsStatus != budsWear.status { state.budsStatus = budsWear.status }
        let budsBatteryLive = state.budsConnected && budsWear.batteryAge != nil
        if state.budsBatteryLive != budsBatteryLive { state.budsBatteryLive = budsBatteryLive }

        ears?.setGentle(state.cfg.gentleScan && owner && playing)
        // Speaker fallback first, so when a bud goes back in the sound is on the earbuds before the resume key is sent.
        speakerTick(reading: reading, owner: owner, inCall: inCall,
                    recoverPlayback: !state.cfg.isBuds && playing && !peerOwns && cachedOwner &&
                        state.cfg.liveMode && !controller.autoOff && controller.core.mediaReady &&
                        BlueUtil.audioConnected(controller.blue.address, stereoOutput: true))
        batteryTick()
        volumeTick(owner: owner)
        sleepTick(owner: owner)
        if Date().timeIntervalSince(settingsCheckedAt) >= 1 { settingsCheckedAt = Date(); settingsTick() }
        controller.onSpeaker = state.onSpeaker
        controller.mediaOutput = OutputRoute.mediaOutput(for: state.cfg.activeAddress)
        if state.mediaOutput != controller.mediaOutput { state.mediaOutput = controller.mediaOutput }
        controller.attention = attentionNow()
        controller.tick(playing: playing, ear: reading, owner: owner, inCall: inCall, focus: playbackFocus)
        if state.earbudsPinned != controller.core.pinned { state.earbudsPinned = controller.core.pinned }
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
        let holder = controller.ownerPeer(profile: state.cfg.earbuds)
        if state.holder != holder { state.holder = holder }
        if let route = state.airPodsRoute, route.0 != holder { state.airPodsRoute = nil }
        let batterySender = state.cfg.isBuds && !owner ? state.remoteBattery?.dev : nil
        let budsBatterySender = batterySender.flatMap { sender in
            controller.budsBatteryOwner(sender, currentOwner: holder) ? sender : nil
        }
        if state.budsBatterySender != budsBatterySender { state.budsBatterySender = budsBatterySender }
        // Send immediately when something changed, otherwise once a second as a heartbeat.
        let shown = controller.advertisedPlaying(playing, owner: owner)
        let wireEar: Ear = reading.trusted && (owner || !shown || ear != .none) ? ear : .unknown
        let key = "\(shown)|\(wireEar.rawValue)|\(owner)|\(inCall)|\(state.cfg.earbuds)|\(attentionNow())"
        if ownerNow < airPodsReleasePendingUntil, controller.ownerPeer(profile: "airpods") != nil {
            airPodsReleasePendingUntil = .distantPast
        }
        let released = !owner && !state.cfg.isBuds && ownerNow < airPodsReleasePendingUntil && ownerNow >= nextAirPodsReleaseNotice
        if let release = controller.budsRelease, Date().timeIntervalSince(release.at) >= 5 {
            controller.budsRelease = nil
        }
        let budsRelease = state.cfg.isBuds && !owner ? controller.budsRelease : nil
        if released || budsRelease != nil || key != lastSentKey || Date().timeIntervalSince(lastSendAt) >= 1 {
            lastSentKey = key
            lastSendAt = Date()
            seq += 1
            let status = Status(dev: state.cfg.deviceName, ts: Proto.nowMs(), seq: seq, playing: shown, ear: wireEar, owner: owner,
                                call: inCall, prof: state.cfg.isBuds ? "buds" : "airpods", att: attentionNow())
            sendStatus(status)
            if let budsRelease {
                controller.budsRelease = nil
                if let data = Proto.encode(status, secret: state.cfg.secret) {
                    clip.sendControl(kind: "buds-release", data: data, to: budsRelease.peer)
                }
            }
            if released {
                nextAirPodsReleaseNotice = ownerNow.addingTimeInterval(1)
                if let data = Proto.encode(status, secret: state.cfg.secret) {
                    let target = controller.releasedTo
                    clip.sendControl(kind: "airpods-release", data: data, to: target?.profile == "airpods" ? target?.peer : nil)
                }
            }
        }
        if let previous = pinAnnouncement,
           !owner || !controller.core.pinned || previous.profile != state.cfg.earbuds {
            clip.sendControl(kind: "earbuds-pin", data: Data("\(previous.profile),0".utf8), to: nil)
            pinAnnouncement = nil
        }
        if owner && controller.core.pinned,
           Date().timeIntervalSince(pinAnnouncement?.sentAt ?? .distantPast) >= 5 {
            clip.sendControl(kind: "earbuds-pin", data: Data("\(state.cfg.earbuds),1".utf8), to: nil)
            pinAnnouncement = (state.cfg.earbuds, Date())
        }
        let keys = AudioMonitor.canPostKeys
        if state.keysAllowed != keys { state.keysAllowed = keys }
        if state.playing != playing { state.playing = playing }
        if state.ear != ear { state.ear = ear }
        if state.wornAirPod != wornAirPod { state.wornAirPod = wornAirPod }
        let inCase = owner && !state.cfg.isBuds && ear != .both ? (ears?.inCase ?? []) : []
        if state.airPodsInCase != inCase { state.airPodsInCase = inCase }
        updateBudsPresentation(owner: owner, shown: shown, ear: wireEar, worn: wornAirPod,
                               inCase: inCase, call: inCall, apps: active, now: ownerNow)
        if state.owner != owner { state.owner = owner }
        if state.pictureBeacon != nil, !owner || state.cfg.isBuds || Date().timeIntervalSince(state.pictureBeaconAt) > (state.cfg.gentleScan ? 6 : 2.5) {
            state.pictureBeacon = nil
        }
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
        let airPodsAddress = state.cfg.airpodsAddress
        if podsInfoAddress != airPodsAddress {
            podsInfoAddress = airPodsAddress
            podsInfoReadAt = .distantPast
            state.airPodsInfo = nil
        }
        if owner && !state.cfg.isBuds && !airPodsAddress.isEmpty && Date().timeIntervalSince(podsInfoReadAt) >= 60 {
            podsInfoReadAt = Date()
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let info = Setup.detectConnectedAirPods(address: airPodsAddress)
                DispatchQueue.main.async {
                    guard let self, self.podsInfoAddress == airPodsAddress, let info else { return }
                    self.state.airPodsInfo = info
                }
            }
        }
        let airPodsRoute: String?
        if owner, !state.cfg.isBuds, !inCall,
           BlueUtil.audioConnected(airPodsAddress, stereoOutput: true, selectedOutput: true) {
            airPodsRoute = "stereo"
        } else { airPodsRoute = nil }
        if state.localAirPodsRoute != airPodsRoute { state.localAirPodsRoute = airPodsRoute }
        if owner, !state.cfg.isBuds,
           airPodsRoute != lastAirPodsRouteKind || Date() >= nextAirPodsRouteSend {
            // Repeat the transition once after the ownership heartbeat can reach the other devices.
            nextAirPodsRouteSend = airPodsRoute != lastAirPodsRouteKind ? Date() + 2 : airPodsRoute == nil ? .distantFuture : Date() + 10
            clip.sendControl(kind: "airpods-route", data: Data((airPodsRoute ?? "unverified").utf8), to: nil)
        }
        lastAirPodsRouteKind = airPodsRoute
        let estimate = ears?.battery
        if estimate?.0 != state.airPodsBeaconBattery?.0 || estimate?.1 != state.airPodsBeaconBattery?.1 {
            state.airPodsBeaconBattery = estimate
        }
        updateAirPodsCase(owner: owner)
        // Published only on a change: assigning every tick redrew the popover and Settings four times a second.
        let peers = controller.peerInfos()
        if peers != state.peers { state.peers = peers }
        let holders = state.peers.filter { $0.owner && $0.age < 5 }.map(\.name)
        BlueUtil.setPeerOwners(holders.isEmpty ? nil : holders.joined(separator: ", "))
        updateIcon()
    }

    private func updateBudsPresentation(owner: Bool, shown: Bool, ear: Ear, worn: Beacon.Side?,
                                        inCase: Set<Beacon.Side>, call: Bool, apps: [String], now: Date) {
        let playing = owner && shown && !call
        let sources = Set(apps.map(PlaybackFocus.appID))
        let app = sources.count == 1 ? sources.first : nil
        if playing, let app, app != "unknown", now.timeIntervalSince(pictureCheckedAt) >= 0.75 {
            pictureCheckedAt = now
            MediaControl.readPlayerPlaying(app: app) { [weak self] playing in
                self?.picturePlayer = (app, playing, now)
            }
        }
        if !playing { picturePlayer = nil }
        let paused = picturePlayer.map { $0.app == app && !$0.playing && now.timeIntervalSince($0.at) < 2 } ?? false
        let animate = playing && state.playing && state.mediaOutput == .earbuds && !paused
        if state.earbudPicturePlaying != animate { state.earbudPicturePlaying = animate }
        if !owner { pictureSent = nil; return }

        let buds = state.cfg.isBuds && state.budsConnected && ear != .unknown ? state.buds : nil
        let picture = BudsPresentation.local(ear: ear, playing: animate, left: buds?.placeL, right: buds?.placeR,
                                             worn: worn, inCase: inCase)
        let needed = animate || picture != .fallback(ear, playing: false)
        let data = picture.encode(profile: state.cfg.earbuds)
        if needed && (pictureSent != data || now.timeIntervalSince(picturePublishedAt) >= 8) ||
            !needed && pictureSent != nil {
            clip.sendControl(kind: BudsPresentation.kind, data: data, to: nil)
            picturePublishedAt = now
            pictureSent = needed ? data : nil
        }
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
        let remoteBuds = state.cfg.isBuds ? state.displayedRemoteBattery : nil
        let localOrAirPods = inUse ? batteryLevels().flatMap { b in
            !state.cfg.isBuds || b.local ? [b.l, b.r] : nil
        } : nil
        let levels = remoteBuds.map { [$0.l, $0.r] } ?? localOrAirPods
        if state.cfg.menuBarBattery, let m = levels?.filter({ $0 >= 0 }).min() {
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
    rr.track("image", targets: [], now: rc0, lifetime: 300)
    check("clipboard waits for reconnection without claiming delivery",
          rr.words("image", now: rc0, clipboard: true) == "Waiting for a device")
    rr.expect("image", peers: ["phone", "tab"])
    rr.decline("image", from: "tab")
    _ = rr.ack("image", from: "phone")
    check("clipboard confirms paste readiness and preserves stale outcomes per peer",
          rr.words("image", now: rc0, clipboard: true) == "Ready to paste on Phone; newer clipboard on Tablet")
    var mixedCopyOrder = ClipboardTextOrder()
    mixedCopyOrder.localCopy(at: 20, id: "new-text")
    check("older media uses the same ordering as text",
          mixedCopyOrder.decision(peer: "phone", id: "old-image", stamp: 10, mapped: 10, after: "", now: 30) == .stale)
    check("an image without a pasteboard write is not a repeat",
          mixedCopyOrder.decision(peer: "phone", id: "new-image", stamp: 25, mapped: 25, after: "", now: 30) == .apply
          && mixedCopyOrder.decision(peer: "phone", id: "new-image", stamp: 25, mapped: 25, after: "", now: 31) == .apply)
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
    for kind in ["text", "ack", "clip-stale"] {
        let bluetooth: Set<String> = bh.usable("tab", now: bt0, kind: kind) ? ["tab"] : []
        let route = ClipRoute.plan(kind: kind, size: 256, mode: "both", wanted: ["tab"], ble: bluetooth, wifi: ["tab"], maxBle: 65536)
        check("a remembered Wi-Fi host and status backoff cannot suppress Bluetooth \(kind)", route.ble == ["tab"] && route.wifi.isEmpty)
    }
    _ = bh.report("phone", ok: false, pairing: true, now: bt0)
    check("text respects Bluetooth pairing refusal", !bh.usable("phone", now: bt0, kind: "text"))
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
    SettingsSync.apply("portalAnimation", "aurora", to: &sc)
    let portal = SettingsSync.decode(SettingsSync.encode(sc, stamps: ["portalAnimation": 7]))
    check("portal style sync", portal["portalAnimation"]?.value as? String == "aurora" &&
          SettingsSync.merge(local: [:], remote: ["portalAnimation": ("invalid", 9)], offsetMs: 0).isEmpty)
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
    do {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journal = dir.appendingPathComponent("transfers.json")
        let first = FileQueue()
        first.restore(from: journal)
        let received = dir.appendingPathComponent("report.txt")
        first.incoming(.init(id: "in:phone:report", name: "report.txt", peer: "phone", size: 4,
                             incoming: true, state: .received, location: received))
        first.incoming(.init(id: "out", name: "pending.txt", peer: "phone", size: 2,
                             state: .sending, staged: dir.appendingPathComponent("staged")))
        first.incoming(.init(id: "temporary", name: "copy.txt", peer: "phone", size: 2, clipboard: true))
        let next = FileQueue()
        next.restore(from: journal)
        let replay = FileInbox()
        replay.restore(next.rows.filter { $0.state == .received }.map(\.id))
        check("transfer journal retains received file paths and duplicate IDs",
              next.rows.first?.location == received && replay.begin("in:phone:report") == .completed)
        check("transfer journal marks interrupted sends for retry and excludes clipboard",
              next.rows.count == 2 && next.rows.last?.state == .failed && next.rows.last?.staged != nil)
        var released = false
        next.attach("out", releaseSource: { released = true }) { _, _, _ in nil }
        try? Data("test".utf8).write(to: received)
        next.incoming(.init(id: "active", name: "video", peer: "phone", size: 8, incoming: true, state: .receiving))
        next.incoming(.init(id: "done", name: "photo", peer: "phone", size: 4, state: .sent))
        next.clearHistory()
        let restored = FileQueue()
        restored.restore(from: journal)
        check("clear history persists and keeps files, active transfers and failed sends",
              next.rows.map(\.id) == ["out", "active"] && next.rows.last?.state == .receiving &&
              restored.rows.map(\.id) == ["out", "active"] && !released && next.canRetry("out") &&
              (try? Data(contentsOf: received)) == Data("test".utf8))
        next.discard("out")
        check("discard removes a failed send and releases staging", released && next.rows.map(\.id) == ["active"])
    }
    check("edge drops accept Finder generic and prefer copy without moving originals",
          DropEdges.operation(.generic) == .generic && DropEdges.operation([.generic,.copy]) == .copy &&
          DropEdges.operation([.move,.delete]).isEmpty)
    var rate = TransferRate(now: 0)
    rate.sample(2_000_000, now: 1)
    check("portal rate and ETA", rate.label(size: 126_000_000).hasSuffix("MB/s · 1m 2s left"))
    rate.sample(3_000_000, now: 2)
    check("portal speed smooths short dips", rate.label(size: 20_000_000).hasSuffix("10s left"))
    check("portal final bytes", rate.label(size: 3_000_000) == "Finishing…")
    var receiving = FileDelivery(id: "r", name: "test", peer: "phone", size: 80, incoming: true, state: .receiving, bytes: 20)
    check("portal progress uses received bytes", receiving.hasPortalProgress && receiving.fraction == 0.25)
    var sending = FileDelivery(id: "s", name: "test", peer: "phone", size: 80, state: .sending, bytes: 20)
    check("ordinary sends have no portal popup", !sending.hasPortalProgress)
    sending.edgeRoute = "edge:L:0.5"
    check("outgoing progress uses the departure edge", sending.hasPortalProgress &&
          EdgeRoute("edge:L:0.5")?.sendingSide().entersFromLeft == true)
    receiving.bytes = 80
    check("complete file skips progress", !receiving.hasPortalProgress)
    check("portal direction and bounds", EdgeRoute("edge:R:0.3")?.entersFromLeft == true &&
          EdgeRoute("edge:L:1")?.entersFromLeft == false && EdgeRoute("edge:L:nan") == nil &&
          EdgeRoute("edge:R:1.01") == nil && EdgeRoute("edge:X:0") == nil)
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
    let clipTestFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try? Data("fixture".utf8).write(to: clipTestFile)
    let fileRow = ClipRecent(sent: false, dev: "fixture", kind: "file", text: "sample.txt", fileURL: clipTestFile)
    let clipTestBoard = NSPasteboard.withUniqueName()
    check("file history copies a native file URL", fileRow.copyFile(to: clipTestBoard) &&
          (clipTestBoard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first == clipTestFile)
    try? FileManager.default.removeItem(at: clipTestFile)
    let priorClipChange = clipTestBoard.changeCount
    check("expired file history preserves the current clipboard",
          !fileRow.copyFile(to: clipTestBoard) && clipTestBoard.changeCount == priorClipChange)
    clipTestBoard.releaseGlobally()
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
    var voicePayload = Array(repeating: UInt8(0), count: 46)
    voicePayload[0] = 14; voicePayload[14] = 0x46; voicePayload[15] = 1
    voicePayload[26] = 1; voicePayload[27] = 1
    var voiceState = BudsProtocol.State()
    let voiceAck = BudsProtocol.Msg(id: 0x42, payload: [0x7B, 2], verified: true)
    BudsProtocol.apply(voiceAck, &voiceState)
    BudsProtocol.apply(.init(id: 0x61, payload: voicePayload), &voiceState)
    check("Voice Detect waits for a verified model report", voiceState.voiceDetect == nil && voiceState.voiceSeconds == nil)
    BudsProtocol.apply(.init(id: 0x61, payload: voicePayload, verified: true), &voiceState)
    check("Buds2 Pro Voice Detect report", voiceState.voiceDetect == true && voiceState.voiceSeconds == 10)
    BudsProtocol.apply(voiceAck, &voiceState)
    BudsProtocol.apply(.init(id: 0x61, payload: Array(voicePayload.prefix(27)), verified: true), &voiceState)
    check("Voice Detect duration confirmation matches the setting", voiceState.voiceSeconds == 15 &&
          voiceAck.confirms(id: 0x7B, value: 2) && !voiceAck.confirms(id: 0x7A, value: 2))
    check("Voice Detect commands use the supported duration indices",
          [5, 10, 15].compactMap { BudsProtocol.voiceDurationCommand($0)?[4] } == [0, 1, 2] &&
          BudsProtocol.voiceDurationCommand(20) == nil)
    var soundPayload = voicePayload
    soundPayload[23] = 2; soundPayload[28] = 1
    var soundState = BudsProtocol.State()
    BudsProtocol.apply(.init(id: 0x61, payload: soundPayload), &soundState)
    check("Buds sound controls need a verified report", soundState.ambientLevel == nil && soundState.oneEarNoise == nil)
    let soundReport = BudsProtocol.Msg(id: 0x61, payload: soundPayload, verified: true)
    BudsProtocol.apply(soundReport, &soundState)
    check("Buds ambient and one-ear noise readback", soundState.ambientLevel == 2 && soundState.oneEarNoise == true &&
          soundReport.confirms(id: 0x84, value: 2) && !soundReport.confirms(id: 0x6F, value: 0))
    BudsProtocol.apply(.init(id: 0x42, payload: [0x6F, 0], verified: true), &soundState)
    check("Buds one-ear noise acknowledgement", soundState.oneEarNoise == false)
    soundPayload[23] = 3; soundPayload[45] = 1
    BudsProtocol.apply(.init(id: 0x61, payload: soundPayload, verified: true), &soundState)
    check("Buds extra-high ambient is reported explicitly", soundState.ambientLevel == 3 && soundState.extraHighAmbient)
    soundPayload[45] = 0
    BudsProtocol.apply(.init(id: 0x61, payload: soundPayload, verified: true), &soundState)
    check("Buds extra-high ambient clears when unavailable", soundState.ambientLevel == nil && !soundState.extraHighAmbient)
    var gesturePayload = voicePayload
    gesturePayload[11] = 0x24; gesturePayload[32] = 1
    var gesture = BudsProtocol.State()
    let gestureReport = BudsProtocol.Msg(id: 0x61, payload: gesturePayload, verified: true)
    BudsProtocol.apply(gestureReport, &gesture)
    check("Buds touch actions preserve side and pair volume", gesture.holdActions == 0x24 && gesture.edgeVolume == true &&
          BudsProtocol.holdActionsFor(0x21, left: false, action: 4) == 0x24 &&
          BudsProtocol.holdActionsFor(0x24, left: true, action: 3) == 0x33 &&
          BudsProtocol.holdActionsFor(0x33, left: true, action: 1) == 0x12)
    let gestureAck = BudsProtocol.Msg(id: 0x42, payload: [0x92, 2, 4], verified: true)
    check("Buds touch report confirms both sides", gestureReport.confirms(id: 0x92, value: 0x24) &&
          gestureAck.confirms(id: 0x92, value: 0x24) && !gestureAck.confirms(id: 0x92, value: 0x22))
    gesture.tap = true; gesture.doubleCall = true
    check("Buds hold override preserves other gestures", Array(BudsProtocol.touchCommand(true, gesture, hold: true).dropFirst(4).prefix(7)) ==
          [1, 1, 0, 0, 1, 1, 0])
    check("Buds fit result requires both verified sides",
          BudsProtocol.Msg(id: 0x9E, payload: [1, 0], verified: true).fitResult == "Left: Good fit · Right: Adjust fit" &&
          BudsProtocol.Msg(id: 0x9E, payload: [1, 3], verified: true).fitResult == nil &&
          BudsProtocol.Msg(id: 0x9E, payload: [1, 0]).fitResult == nil)
    let noiseAck = BudsProtocol.Msg(id: Int(BudsProtocol.idAck), payload: [UInt8(BudsProtocol.idNoise), 1], verified: true)
    check("Buds confirmation must match the requested setting and value",
          noiseAck.confirms(id: BudsProtocol.idNoise, value: 1) &&
          !noiseAck.confirms(id: BudsProtocol.idNoise, value: 2) &&
          !noiseAck.confirms(id: BudsProtocol.idEqualizer, value: 1))
    var eqPayload = [UInt8](repeating: 0, count: 13)
    eqPayload[9] = 4
    let unverifiedEq = BudsProtocol.Msg(id: BudsProtocol.idExtended, payload: eqPayload)
    let verifiedEq = BudsProtocol.Msg(id: BudsProtocol.idExtended, payload: eqPayload, verified: true)
    check("Buds equalizer restore needs matching verified readback",
          !unverifiedEq.confirms(id: BudsProtocol.idEqualizer, value: 4) &&
          !verifiedEq.confirms(id: BudsProtocol.idEqualizer, value: 1) &&
          verifiedEq.confirms(id: BudsProtocol.idEqualizer, value: 4))
    check("Buds closed case retains the last level without calling it live", ks.battCase == fs.battCase && !ks.caseLive && !ks.chargeCase)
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
    var touchPayload = Array(repeating: UInt8(0), count: 13)
    var touchState = BudsProtocol.State()
    for enabled in [false, true] {
        touchPayload[10] = enabled ? 0x8F : 0x0F
        let report = BudsProtocol.Msg(id: BudsProtocol.idExtended, payload: touchPayload, verified: true)
        BudsProtocol.apply(report, &touchState)
        let expected = enabled ? 1 : 0
        let ack = BudsProtocol.Msg(id: BudsProtocol.idAck, payload: [UInt8(BudsProtocol.idLockTouchpad), UInt8(1 - expected)], verified: true)
        BudsProtocol.apply(ack, &touchState)
        check("Buds touch state stays set by the extended report (\(enabled))",
              touchState.touchOn == enabled && report.confirms(id: BudsProtocol.idLockTouchpad, value: expected) &&
              !ack.confirms(id: BudsProtocol.idLockTouchpad, value: 1 - expected))
        let fullAck = BudsProtocol.Msg(id: BudsProtocol.idAck,
            payload: [UInt8(BudsProtocol.idLockTouchpad), UInt8(1 - expected), 1, 0, 0, 1, 1, 1], verified: true)
        BudsProtocol.apply(fullAck, &touchState)
        check("Buds touch reply confirms the reported enabled value and retains gestures (\(enabled))",
              touchState.touchOn == !enabled && touchState.tap && !touchState.double && touchState.hold &&
              touchState.doubleCall && touchState.holdCall &&
              fullAck.confirms(id: BudsProtocol.idLockTouchpad, value: 1 - expected) &&
              !fullAck.confirms(id: BudsProtocol.idLockTouchpad, value: expected))
    }
    func lidReport(_ status: UInt8, _ lid: UInt8) -> Beacon? {
        var bytes = beacon(status)
        bytes[9] = 0x9a; bytes[10] = lid
        return Beacon.parse(bytes)
    }
    let artState = AppState(cfg: Config(secret: "test-secret"))
    artState.cfg.earbuds = "airpods"; artState.owner = true; artState.ear = .both
    artState.pictureBeacon = lidReport(0x73, 0x33)
    check("one in open case updates picture ahead of confirmed wear",
          artState.budsModel.showOpenCase && artState.budsModel.left.place == "case" &&
          artState.budsModel.right.place == "wearing" && artState.ear == .both)
    artState.pictureBeacon = lidReport(0x73, 0x3b)
    check("closing lid hides only the docked AirPod", !artState.budsModel.showOpenCase &&
          !artState.budsModel.bothDocked && artState.budsModel.right.place == "wearing")
    check("both docked can open or close and both worn ignore old lid bits",
          lidReport(0x55, 0x33)?.lidOpen == true && lidReport(0x55, 0x3b)?.lidOpen == false &&
          lidReport(0x0b, 0x12)?.lidOpen == nil && Beacon.parse(beacon(0x73))?.lidOpen == nil)
    if let out = lidReport(0x31, 0x11), let worn = lidReport(0x53, 0x32), let alternate = lidReport(0x33, 0x11) {
        artState.pictureBeacon = worn
        artState.receivePicture(out)
        artState.receivePicture(alternate)
        check("short contradictory burst does not interrupt wear", artState.pictureBeacon == worn)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        check("equivalent transmitter reports leave the picture still", artState.pictureBeacon == worn)
        artState.receivePicture(out)
        RunLoop.current.run(until: Date().addingTimeInterval(0.08))
        check("a single stable change still reaches the picture", artState.pictureBeacon == out)
    } else { check("picture burst fixtures decode", false) }
    var lidBuds = BudsProtocol.State()
    for code: UInt8 in [0x13, 0x14, 0x31, 0x41] {
        BudsProtocol.apply(.init(id: BudsProtocol.idStatus, payload: [0,88,82,0,0,code,92]), &lidBuds)
        check("Buds case placement preserves wear and lid \(code)", lidBuds.wearing == 1 &&
              lidBuds.lidOpen == (code == 0x13 || code == 0x31))
    }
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
    let mixedOutputs = [chrome + ".helper", webKit]
    check("call recovery refuses two active players", kasetFocus.callPlayers(mixedOutputs) == [chrome, kaset])
    kasetFocus.didPause(kaset)
    check("paused Kaset output does not hide the interrupted Chrome video", kasetFocus.callPlayers(mixedOutputs) == [chrome])
    _ = kasetFocus.resumeChecks([chrome], now: 2)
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
    batteryState.cfg.earbuds = "airpods"
    batteryState.remoteBattery?.airPodsMode = "Adaptive"
    check("AirPods mode belongs to the current remote owner",
          batteryState.remoteAirPodsModeNote?.hasPrefix("Adaptive") == true)
    batteryState.airPodsRoute = ("phone", "stereo", Date())
    check("AirPods stereo report belongs to the current remote owner",
          batteryState.airPodsRouteText.contains("Stereo verified"))
    batteryState.holder = "tab"
    check("AirPods stereo report hides when another peer owns the earbuds",
          !batteryState.airPodsRouteText.contains("Stereo verified"))
    check("AirPods mode hides when another peer takes the audio", batteryState.remoteAirPodsModeNote == nil)
    batteryState.holder = "phone"
    batteryState.remoteBattery?.at = Date().addingTimeInterval(-121)
    check("An old AirPods mode expires before last-reported battery", batteryState.remoteAirPodsModeNote == nil &&
          batteryState.visibleRemoteBattery?.c == 52)
    batteryState.remoteBattery?.at = Date()
    batteryState.cfg.earbuds = "buds"
    batteryState.remoteBattery?.profile = "buds"
    check("Buds battery shows the matching owner’s reading", batteryState.visibleRemoteBattery?.c == 52)
    let batteryController = Controller(cfg: batteryState.cfg, blue: BlueUtil(path: "/none", address: ""))
    var batteryOwner = Status(dev: "battery-test", ts: now, seq: 1, playing: false, ear: .both,
                              owner: true, call: true, prof: "buds", v: 3)
    batteryController.receive(batteryOwner)
    let lastHeartbeat = batteryController.lastHeard().first!.at
    batteryController.receive(Status(dev: "playing-test", ts: now, seq: 1, playing: true, ear: .both,
                                     owner: true, call: false, prof: "airpods", v: 3))
    batteryController.receive(Status(dev: "idle-test", ts: now, seq: 1, playing: false, ear: .both,
                                     owner: true, call: false, prof: "airpods", v: 3))
    check("Active same-pair holder wins over a competing idle report",
          batteryController.ownerPeer(profile: "airpods") == "playing-test")
    check("Buds battery retention covers a missing heartbeat without extending routing ownership",
          batteryController.budsBatteryOwner(batteryOwner.dev, currentOwner: nil, now: lastHeartbeat + 39))
    check("Buds battery retention expires or yields to another owner",
          !batteryController.budsBatteryOwner(batteryOwner.dev, currentOwner: nil, now: lastHeartbeat + 40) &&
          !batteryController.budsBatteryOwner(batteryOwner.dev, currentOwner: "tab", now: lastHeartbeat + 8))
    batteryState.holder = nil
    batteryState.budsBatterySender = "phone"
    check("Buds battery stays visible without using cached readings for battery alerts",
          batteryState.displayedRemoteBattery?.c == 52 && batteryState.visibleRemoteBattery == nil)
    batteryState.owner = true
    check("Local ownership hides the old peer battery", batteryState.displayedRemoteBattery == nil)
    batteryState.owner = false
    batteryOwner.seq += 1
    batteryOwner.owner = false
    batteryController.receive(batteryOwner)
    check("A peer disconnect immediately ends Buds battery retention",
          !batteryController.budsBatteryOwner(batteryOwner.dev, currentOwner: nil))
    batteryState.budsBatterySender = nil
    check("Buds battery hides after the peer disconnects", batteryState.displayedRemoteBattery == nil)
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
    check("earbud selection avoids a duplicate write", selectionRoute.ble.isEmpty && selectionRoute.wifi == ["phone"])
    let budsReleaseRoute = ClipRoute.plan(kind: "buds-release", size: 320, mode: "both", wanted: ["phone"], ble: ["tab", "phone"], wifi: ["tab", "phone"], maxBle: 65536)
    check("Buds release targets only the receiver on both links",
          budsReleaseRoute.ble == ["phone"] && budsReleaseRoute.wifi == ["phone"])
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
    check("case battery uses one initial link", caseRoute.ble.isEmpty && caseRoute.wifi == ["phone"])
    let concealed = ClipItem(id: "private", dev: "mac", kind: "text", mime: "text/plain", ts: 1, data: Data(), sensitive: true)
    check("Private copy retains its flag", ClipCodec.encode(concealed, secret: "test-secret").flatMap {
        ClipCodec.decode($0, secret: "test-secret")
    }?.sensitive == true)
    let sharedArt = BudsPresentation(left: "wearing", right: "case", playing: true)
    check("Idle artwork suppresses remote playback intent",
          !BudsPresentation.fallback(.both, playing: false).forPeer(ear: .both, playing: true).playing)
    let sharedArtWire = String(decoding: sharedArt.encode(profile: "airpods"), as: UTF8.self)
    check("picture detail preserves the owner's per-bud placement",
          BudsPresentation.decode(sharedArtWire)?.picture == sharedArt &&
          sharedArt.forPeer(ear: .one, playing: true) == sharedArt)
    check("newer aggregate wear and paused status override old picture detail",
          sharedArt.forPeer(ear: .none, playing: false) == .fallback(.none, playing: false) &&
          !sharedArt.forPeer(ear: .one, playing: false).playing)
    check("malformed picture detail is ignored", BudsPresentation.decode("airpods,wearing,case,2") == nil)
    let artRoute = ClipRoute.plan(kind: BudsPresentation.kind, size: 180, mode: "both",
                                 wanted: ["phone", "tab"], ble: ["phone", "tab"], wifi: ["phone"], maxBle: 65_536)
    check("picture detail prefers Wi-Fi and can reach a Bluetooth-only peer", artRoute.wifi == ["phone"] && artRoute.ble == ["tab"])
    let illustratedBud = BudsPicture.Bud(battery: 80, place: "wearing")
    check("disconnected illustration stows buds without changing connected placement",
          BudsPicture.Model(stowed: true).place(of: illustratedBud) == "case" &&
          BudsPicture.Model(here: true).place(of: illustratedBud) == "wearing")
    let chargingBud = BudsPicture.Bud(place: "unknown", charging: true)
    let single = BudsPicture.Model(left: illustratedBud, right: chargingBud)
    var soundArt = single
    soundArt.playing = true
    check("playback waves follow each worn side only",
          soundArt.showsSound(soundArt.left) && !soundArt.showsSound(soundArt.right) &&
          !single.showsSound(single.left) && !soundArt.showsSound(.init(place: "idle")))
    soundArt.stowed = true
    check("stowed pair suppresses sound waves", !soundArt.showsSound(soundArt.left))
    check("the closed case hides only docked buds",
          !single.bothDocked && single.place(of: single.left) == "wearing" && single.place(of: single.right) == "case" &&
          BudsPicture.Model(left: chargingBud, right: chargingBud).bothDocked &&
          single.place(of: .init(place: "wearing", charging: true)) == "wearing")
    let dockedArt = BudsPresentation(left: "case", right: "case", playing: false)
    check("fresh docked picture survives unknown wear but yields to both worn",
          dockedArt.forPeer(ear: .unknown, playing: false) == dockedArt &&
          dockedArt.forPeer(ear: .both, playing: false) == .fallback(.both, playing: false))
    let display = AppState(cfg: Config(secret: "test-secret"))
    display.airPodsBeaconBattery = (89, 95)
    display.airPodsConnected = true
    check("AirPods battery visible while connected", display.airPodsBatteryPart(left: false)?.level == 95)
    display.owner = true
    display.pods = .init(left: 92, right: -1)
    check("AirPods exact and fallback readings keep separate sources",
          display.airPodsBatteryPart(left: true)?.level == 92 &&
          display.airPodsBatteryPart(left: true)?.at == nil &&
          display.airPodsBatteryPart(left: false)?.source == "Bluetooth estimate")
    display.localAirPodsRoute = "call"
    check("A selected Mac call output is not verified call audio",
          display.airPodsRouteText == "This Mac · Audio route unverified")
    display.airPodsConnected = false
    check("cached AirPods battery hidden after disconnect", display.airPodsBatteryPart(left: false) == nil)
    let caseReading = CaseBattery(level: 84, measuredAt: 1000, exact: true)
    check("case display covers a brief owner gap and an active handoff",
          CaseBattery.holdsThroughOwnerGap(2.9, moving: false) &&
          !CaseBattery.holdsThroughOwnerGap(4.2, moving: false) &&
          CaseBattery.holdsThroughOwnerGap(4.2, moving: true) &&
          !CaseBattery.holdsThroughOwnerGap(8, moving: true))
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
    let moveToken = UUID().uuidString
    if let js = JSContext() {
        let browser = PlaybackFocus.BrowserPlayback(app: "net.imput.helium")
        let pausedSince = Date(timeIntervalSince1970: 1)
        let sample = browser.javascript(deadline: 2000, resumeSince: nil)
        let resume = browser.javascript(deadline: 2000, resumeSince: pausedSince)
        js.evaluateScript("""
        let now = 900; Date.now = () => now;
        class AbortController {
            signal = { aborted: false };
            abort() { this.signal.aborted = true; }
        }
        const video = {
            currentSrc: 'original', paused: false, volume: 1, currentTime: 10, readyState: 4, events: {},
            addEventListener(type, handler, options) { this.events[type] = [handler, options]; },
            dispatch(type) {
                const [handler, options] = this.events[type];
                if (!options.signal.aborted) handler();
            },
            play() { this.paused = false; return Promise.resolve(); }
        };
        const document = { querySelectorAll: selector => selector === 'audio,video' ? [video] : [] };
        """)
        check("browser samples audible video before the call", js.evaluateScript(sample)?.toInt32() == 1)
        js.evaluateScript("now = 1100; video.paused = true; video.dispatch('pause');")
        check("browser resumes the original video", js.evaluateScript(resume)?.toInt32() == 1)
        check("browser resume token cannot be reused", js.evaluateScript(resume)?.toInt32() == 0)
        let progress = browser.javascript(deadline: 2000, resumeSince: nil, checkProgress: true)
        check("a play request alone is not progress", js.evaluateScript(progress)?.toInt32() == 0)
        js.evaluateScript("video.currentTime += 0.3")
        check("interrupted video advances", js.evaluateScript(progress)?.toInt32() == 1)
        check("stalled video stays idle", js.evaluateScript(progress)?.toInt32() == 0)
        js.evaluateScript("video.paused = true; video.currentTime += 1")
        check("manual pause stops confirmation", js.evaluateScript(progress)?.toInt32() == 0)
        js.evaluateScript("video.paused = false; video.currentSrc = 'other'")
        check("replacement cannot confirm progress", js.evaluateScript(progress)?.toInt32() == 0)
        js.evaluateScript("video.currentSrc = 'original'; video.paused = false; now = 900;")
        js.evaluateScript(sample)
        js.evaluateScript("now = 1100; video.paused = true; video.dispatch('pause'); video.currentSrc = 'replacement';")
        check("browser does not start a replacement video", js.evaluateScript(resume)?.toInt32() == 0)
        js.evaluateScript("video.currentSrc = 'original'; video.paused = false; video.dispatch('play');")
        js.evaluateScript(sample)
        js.evaluateScript("now = 950; video.paused = true; video.dispatch('pause');")
        check("browser does not resume a video paused before the call", js.evaluateScript(resume)?.toInt32() == 0)
    } else {
        check("browser playback test has a JavaScript context", false)
    }

    let interruptedKaset = MediaControl.KasetPlayback(pid: 42, playing: true, track: "original")
    check("Kaset call recovery resumes only the interrupted paused track",
          MediaControl.KasetPlayback(pid: 42, playing: false, track: "original").canResume(interruptedKaset) &&
          !MediaControl.KasetPlayback(pid: 42, playing: false, track: "new").canResume(interruptedKaset) &&
          !MediaControl.KasetPlayback(pid: 43, playing: false, track: "original").canResume(interruptedKaset) &&
          !MediaControl.KasetPlayback(pid: 42, playing: true, track: "original").canResume(interruptedKaset))
    check("move notices cannot initiate a reverse handoff",
          AudioMove.parse("offer|airpods|"+moveToken)?.token == moveToken &&
          AudioMove.parse("offer|wrong|"+moveToken) == nil &&
          AudioMove.parse("back|airpods|"+moveToken) == nil &&
          AudioMove.parse("ready|airpods|"+moveToken) == nil)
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
    var inputPolicy = VoiceTypingInput()
    var inputWrites: [UInt32] = []
    func selectInput(_ id: UInt32) -> Bool { inputWrites.append(id); return true }
    check("voice typing protects only a confirmed stereo route using the built-in mic",
          !inputPolicy.update(enabled: true, stereo: false, capturing: false, current: 8,
                              currentIsAirPods: true, builtIn: 1, set: selectInput) &&
          !inputPolicy.update(enabled: true, stereo: true, capturing: true, current: 8,
                              currentIsAirPods: true, builtIn: 1, set: selectInput) && inputWrites.isEmpty &&
          !inputPolicy.update(enabled: true, stereo: true, capturing: false, current: 8,
                              currentIsAirPods: true, builtIn: 1, set: selectInput) && inputWrites == [1] &&
          inputPolicy.update(enabled: true, stereo: true, capturing: true, current: 1,
                             currentIsAirPods: false, builtIn: 1, set: selectInput))
    check("voice typing restores the previous input unless the user changed it",
          !inputPolicy.update(enabled: false, stereo: false, capturing: false, current: 1,
                              currentIsAirPods: false, builtIn: nil, set: selectInput) && inputWrites == [1, 8] &&
          !inputPolicy.update(enabled: true, stereo: true, capturing: false, current: 9,
                              currentIsAirPods: false, builtIn: 1, set: selectInput) && inputWrites == [1, 8])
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
    check("buds bad placement checksum dropped before first good frame", BudsProtocol.extract(&fb, crc: crcB).isEmpty && crcB.bad == 1 && !crcB.enforcing)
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

    var speakerCheck = SpeakerPolicy()
    var speakerNow = Date()
    func speakerStep(_ ear: Ear, _ output: MediaOutput = .earbuds, call: Bool = false) -> SpeakerPolicy.Action? {
        speakerNow += 0.25
        let wear = EarReading(ear: ear, source: "test", confidence: .high)
        return speakerCheck.update(now: speakerNow, enabled: true, owner: true, ear: wear, output: output, call: call)
    }
    check("speaker waits for confirmed removal", (0..<4).allSatisfy { _ in speakerStep(.none) == nil })
    check("speaker routes after removal even without a playback edge", speakerStep(.none) == .toSpeaker)
    speakerCheck.routed(.toSpeaker, ok: true)
    check("speaker waits for confirmed reinsertion", (0..<4).allSatisfy { _ in speakerStep(.one, .speaker) == nil })
    check("speaker returns to the earbuds once", speakerStep(.one, .speaker) == .toEarbuds && speakerStep(.one, .speaker) == nil)
    speakerCheck = SpeakerPolicy()
    check("speaker ignores calls and external output",
          (0..<6).allSatisfy { _ in speakerStep(.none, call: true) == nil } &&
          (0..<6).allSatisfy { _ in speakerStep(.none, .other) == nil })

    let protectedCore = HandoffCore(settings: HandoffSettings(deviceName: "mac"))
    let base = Date()
    func protectedTick(_ time: Double, worn: EarReading, owner: Bool, earbudOutput: Bool) -> [HandoffAction] {
        protectedCore.tick(.init(now: base + time, playing: true, ear: worn, owner: owner, inCall: false,
                                 peers: [], gate: nil, earbudOutput: earbudOutput))
    }
    let lowWear = EarReading(ear: .both, source: "assumed", confidence: .low)
    let highWear = EarReading(ear: .both, source: "test", confidence: .high)
    _ = protectedTick(0, worn: lowWear, owner: false, earbudOutput: false)
    check("speaker media waits for trusted wear", protectedTick(5, worn: lowWear, owner: false, earbudOutput: false).isEmpty)
    check("confirmed wear can start the same playback request",
          protectedTick(6, worn: highWear, owner: false, earbudOutput: false).contains(.claim(reason: "playing here", manual: false)))
    _ = protectedCore.claimFinished(ok: false, manual: false, failure: nil, now: base + 8)
    check("failed claim cannot hunt during the same playback", protectedTick(38, worn: highWear, owner: false, earbudOutput: false).isEmpty)
    _ = protectedTick(39, worn: lowWear, owner: true, earbudOutput: false)
    check("loss of an unused earbud connection does not pause speakers",
          !protectedTick(40, worn: lowWear, owner: false, earbudOutput: false).contains {
        if case .pause = $0 { return true }; return false
    })

    _ = protectedTick(41, worn: lowWear, owner: true, earbudOutput: true)
    protectedCore.preserveMediaOnDisconnect(now: base + 41)
    check("intentional speaker rollback preserves playback",
          protectedTick(42, worn: lowWear, owner: false, earbudOutput: false).isEmpty && !protectedCore.claimBlocked)

    do {
        let claim = HandoffCore(settings: HandoffSettings())
        let start = Date()
        func step(_ elapsed: Double, playing: Bool = true, gate: String? = nil, peers: [HandoffPeer] = [],
                  settlingRoute: Bool = false) -> [HandoffAction] {
            claim.tick(.init(now: start + elapsed, playing: playing, ear: highWear, owner: false, inCall: false,
                             peers: peers, gate: gate, settlingMediaRoute: settlingRoute))
        }
        _ = step(0, gate: "Quiet hours")
        _ = step(2, gate: "Quiet hours")
        check("quiet hours suppresses media intent", !claim.mediaReady)
        check("clearing gate allows claim", step(3).contains(.claim(reason: "playing here", manual: false)))
        _ = step(4.5, playing: false)
        check("playback stop cancels media claim", claim.cancelMediaClaim && !claim.mediaReady)
        claim.claimCancelled()
        _ = step(7, playing: false)
        _ = step(8)
        _ = step(10)
        var peer = HandoffPeer(name: "phone", playing: false, ear: .unknown, owner: false, call: true,
                               seenAt: start + 10.25, playingSince: nil, lastPlayingAt: nil)
        _ = step(11.5, playing: false, settlingRoute: true)
        check("a brief playback gap during route settlement keeps the media claim", !claim.cancelMediaClaim)
        _ = step(12, playing: false, peers: [peer], settlingRoute: true)
        check("peer call cancels media claim even while the route settles", claim.cancelMediaClaim && !claim.mediaReady)

        let idle = HandoffCore(settings: HandoffSettings())
        _ = idle.tick(.init(now: start, playing: false, ear: EarReading(ear: .none, source: "test", confidence: .high), owner: true,
                            inCall: false, peers: [], gate: nil))
        peer.call = false
        peer.playing = true
        peer.playingSince = start + 2
        let result = idle.tick(.init(now: start + 11, playing: false, ear: EarReading(ear: .none, source: "test", confidence: .high), owner: true,
                                     inCall: false, peers: [peer], gate: nil))
        check("owner keeps unworn earbuds even when a peer starts playing", result.isEmpty)
        peer.seenAt = start + 12
        check("the owner can release after local wear confirms insertion", idle.tick(.init(now: start + 12, playing: false,
            ear: highWear, owner: true, inCall: false, peers: [peer], gate: nil)).contains(.release(reason: "phone is playing")))
    }
    speakerCheck = SpeakerPolicy()
    for _ in 0..<4 { _ = speakerStep(.none) }
    check("first speaker switch", speakerStep(.none) == .toSpeaker)
    speakerCheck.routed(.toSpeaker, ok: false)
    check("speaker retries after a short delay", (0..<7).allSatisfy { _ in speakerStep(.none) == nil } &&
          speakerStep(.none) == .toSpeaker)
    speakerCheck.routed(.toSpeaker, ok: false)
    check("speaker retry is bounded", (0..<12).allSatisfy { _ in speakerStep(.none) == nil })
    do {
        var fallback = SpeakerPolicy()
        let start = Date()
        let out = EarReading(ear: .none, source: "test", confidence: .high)
        func route(_ elapsed: Double, _ ear: EarReading, _ output: MediaOutput) -> SpeakerPolicy.Action? {
            fallback.update(now: start + elapsed, enabled: true, owner: true, ear: ear, output: output,
                            call: false, wearSettle: SpeakerPolicy.budsWearSettle)
        }
        _ = route(0, out, .earbuds)
        check("Buds speaker fallback waits an extra half second", route(1, out, .earbuds) == nil &&
              route(1.5, out, .earbuds) == .toSpeaker)
        fallback.routed(.toSpeaker, ok: true)
        _ = route(2, highWear, .speaker)
        check("Buds return also waits an extra half second", route(3, highWear, .speaker) == nil &&
              route(3.5, highWear, .speaker) == .toEarbuds)

        var wear = HandoffCore(settings: .init())
        func wearTick(_ elapsed: Double, ear: EarReading, playing: Bool, output: Bool,
                      settling: Bool = false, onSpeaker: Bool = false) -> [HandoffAction] {
            wear.tick(.init(now: start + elapsed, playing: playing, ear: ear, owner: true, inCall: false,
                            peers: [], gate: nil, onSpeaker: onSpeaker, earbudOutput: output, settlingWearReturn: settling))
        }
        _ = wearTick(0, ear: highWear, playing: true, output: true)
        _ = wearTick(1, ear: out, playing: true, output: true)
        _ = wearTick(2, ear: out, playing: false, output: false)
        check("wear resume waits while the selected output settles",
              wearTick(3, ear: highWear, playing: false, output: true, settling: true).isEmpty)
        let resumed = wearTick(3.5, ear: highWear, playing: false, output: true)
        check("wear resume runs when the selected output has settled", resumed.contains {
            if case .resume = $0 { return true }; return false
        })

        wear = HandoffCore(settings: .init())
        _ = wearTick(0, ear: highWear, playing: true, output: true)
        _ = wearTick(0.25, ear: highWear, playing: false, output: true)
        _ = wearTick(1, ear: out, playing: false, output: true)
        check("manually paused playback does not arm wear resume", !wear.ears.waiting &&
              wearTick(2, ear: highWear, playing: false, output: true).isEmpty)

        wear = HandoffCore(settings: .init())
        _ = wearTick(0, ear: highWear, playing: true, output: true)
        _ = wearTick(1, ear: out, playing: true, output: true)
        _ = wearTick(2, ear: out, playing: false, output: false, onSpeaker: true)
        _ = wearTick(3, ear: out, playing: true, output: false, onSpeaker: true)
        check("restarting playback on speakers clears the pending wear resume",
              wearTick(5, ear: highWear, playing: false, output: true, settling: true).isEmpty &&
              wearTick(5.5, ear: highWear, playing: true, output: true).isEmpty)
    }
    do {
        var config = Config(secret: "buds-release-selftest")
        config.earbuds = "buds"
        let receiver = Controller(cfg: config, blue: BlueUtil(path: "/none", address: ""))
        let stamp = Proto.nowMs()
        var phone = Status(dev: "buds-release-test", ts: stamp, seq: 1, playing: true, ear: .both,
                           owner: true, call: false, prof: "buds")
        receiver.receive(phone, via: "ble")
        phone.ts += 1
        phone.seq += 1
        phone.owner = false
        phone.playing = false
        phone.ear = .unknown
        receiver.receivedBudsRelease(phone)
        let start = Date()
        let release = receiver.confirmedBudsRelease(from: phone.dev, now: start)
        check("only the releasing Buds owner shortens the wait",
              release != nil && receiver.confirmedBudsRelease(from: "other-peer", now: start) == nil)
        if let release {
            check("confirmed release skips the extra wait after its 200 ms guard",
                  !BudsHandoffTiming.canConnect(now: release + 0.15, waitingSince: release, confirmedRelease: release) &&
                   BudsHandoffTiming.canConnect(now: release + 0.25, waitingSince: release, confirmedRelease: release))
            check("unconfirmed release keeps the existing 750 ms wait",
                  !BudsHandoffTiming.canConnect(now: release + 0.25, waitingSince: release, confirmedRelease: nil) &&
                   BudsHandoffTiming.canConnect(now: release + 0.75, waitingSince: release, confirmedRelease: nil))
        }
        check("retry the page once after a reported failure and confirmed loss of remote ownership",
              BudsHandoffTiming.retryPage(failed: true, alreadyRetried: false, stereoReady: false, ownerReleased: true) &&
              !BudsHandoffTiming.retryPage(failed: false, alreadyRetried: false, stereoReady: false, ownerReleased: true) &&
              !BudsHandoffTiming.retryPage(failed: true, alreadyRetried: true, stereoReady: false, ownerReleased: true) &&
              !BudsHandoffTiming.retryPage(failed: true, alreadyRetried: false, stereoReady: false, ownerReleased: false) &&
              !BudsHandoffTiming.retryPage(failed: true, alreadyRetried: false, stereoReady: true, ownerReleased: true))
        phone.ts += 1
        phone.seq += 1
        phone.ear = .none
        receiver.receive(phone, via: "ble")
        check("a wear update does not revoke a verified release",
              receiver.confirmedBudsRelease(from: phone.dev, now: Date()) != nil)
    }
    do {
        let browser = PlaybackFocus.BrowserPlayback(app: "net.imput.helium")
        let context = JSContext()!
        _ = context.evaluateScript("""
            var media = {paused: true, ended: false, muted: false, volume: 1, currentSrc: 'test',
                addEventListener() {}, pause() { this.paused = true; this.pauseCount++; },
                play() { this.paused = false; return {catch() {}}; }, pauseCount: 0};
            var document = {querySelectorAll(s) { return s === 'audio,video' ? [media] : []; }};
            function AbortController() { this.abort = () => {}; }
            """)
        let deadline = Int64(Date().addingTimeInterval(30).timeIntervalSince1970 * 1000)
        let pause = browser.javascript(deadline: deadline, resumeSince: nil, pauseForWear: true)
        check("wear pause leaves an already paused browser element untouched",
              context.evaluateScript(pause)?.toInt32() == 0 &&
              context.evaluateScript("media.__earhopCallPlayback === undefined")?.toBool() == true)
        _ = context.evaluateScript("media.paused = false;")
        check("wear pause actually pauses a running browser element",
              context.evaluateScript(pause)?.toInt32() == 1 &&
              context.evaluateScript("media.paused && media.pauseCount === 1")?.toBool() == true)
        let started = Date()
        _ = context.evaluateScript("media.__earhopCallPlayback.pausedAt = Date.now();")
        let resume = browser.javascript(deadline: deadline, resumeSince: started)
        check("wear resume plays only the marked element once",
              context.evaluateScript(resume)?.toInt32() == 1 &&
              context.evaluateScript(resume)?.toInt32() == 0)
    }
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
            s.earbudPicturePlaying = true; s.mediaOutput = .earbuds
            s.cfg.autoSwitch = true; s.earbudsPinned = true
            s.buds.voiceDetect = true
            s.buds.voiceSeconds = 10
            s.buds.touchOn = dark
            s.buds.oneEarNoise = true; s.buds.ambientLevel = 1
            s.budsStatus = "connected"; s.budsBatteryLive = true; s.buds.battL = 82; s.buds.battR = 79; s.budsCaseLevel = 45; s.buds.noise = "ambient"
            s.peers = peers; s.history = ev; s.earReading = EarReading(ear: .both, source: "buds-rfcomm", confidence: .high)
            s.bleLive = true; s.wifiLive = true
            s.clipBlePeers = 2; s.clipWifiPeers = 2
            s.clipRecent = [ClipRecent(sent: false, dev: "Phone", kind: "text", text: "Meeting moved to 4 pm, room 2B"),
                            ClipRecent(sent: true, dev: "Phone, Tablet", kind: "text", text: "https://example.com/notes"),
                            ClipRecent(sent: false, dev: "Tablet", kind: "image")]
        }
        shot("disconnected-airpods-\(tag)", dark: dark) { _ in }
        shot("disconnected-buds-\(tag)", dark: dark) { $0.cfg.earbuds = "buds" }
        shot("one-in-case-\(tag)", dark: dark) { s in
            s.owner = true; s.ear = .one
            s.pictureBeacon = Beacon.parse(Data([0x4c,0,7,0x19,1,0x24,0x20,0x73,0xaa,0x9a,dark ? 0x3b : 0x33]))
        }
        shot("docked-airpods-\(tag)", dark: dark) { s in
            s.owner = true; s.ear = .none; s.airPodsInCase = [.left, .right]
        }
        shot("remote-earbuds-picture-\(tag)", dark: dark) { s in
            s.holder = "phone"
            s.peers = [.init(name: "phone", playing: dark, ear: .one, owner: true, call: false, age: 0, via: "ble", profile: "airpods")]
            s.peerBudsPresentation = .init(device: "phone", profile: "airpods", stamp: Proto.nowMs(),
                                           picture: .init(left: "wearing", right: "case", playing: dark))
        }
        shot("playback-\(tag)", dark: dark) { s in
            s.cfg.onePlayerAtATime = dark
        }
        shot("audio-moved-\(tag)", dark: dark) { s in
            s.audioMoveBanner = (dark ? "phone" : "Mac", UUID().uuidString)
        }
        shot("clipboard-\(tag)", dark: dark, section: .clipboard) { $0.peers = peers }
        shot("clipboard-delivery-\(tag)", dark: dark, section: .clipboard) { s in
            s.peers = peers
            s.clipStatus = dark ? "Waiting for a device" : "Ready to paste on Phone"
            s.clipAt = Date()
            s.clipRecent = [ClipRecent(receipt: s.clipStatus, sent: true, dev: "Phone", kind: "text", text: "Clipboard test")]
        }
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
            s.airPodsConnected = true; s.airPodsBeaconBattery = (90, 80); s.caseBattery = 60
            s.peers = [Controller.PeerInfo(name: "phone", playing: false, ear: .both, owner: true, call: false, age: 0, via: "wifi")]
        }
        shot("buds-battery-last-reported-\(tag)", dark: dark) { s in
            s.cfg.earbuds = "buds"
            s.budsBatterySender = "phone"
            s.remoteBattery = RemoteBattery(l: 87, r: 82, c: 64, cl: false, cr: false, cc: false,
                                            dev: "phone", at: Date(), profile: "buds")
        }
        shot("voice-stereo-\(tag)", dark: dark) { s in
            s.owner = true; s.airPodsConnected = true; s.airPodsBeaconBattery = (92, 81); s.caseBattery = 68
            s.pods = .init(left: 92, right: 81); s.cfg.keepStereoDuringVoiceTyping = true
            s.voiceTypingStereoReady = true
        }
        shot("airpods-peer-mode-\(tag)", dark: dark) { s in
            s.peers = [.init(name: "phone", playing: false, ear: .both, owner: true, call: false, age: 0, via: "ble", profile: "airpods")]
            s.airPodsRoute = ("phone", "stereo", Date())
            s.owner = false; s.airPodsConnected = true; s.holder = "phone"; s.airPodsBeaconBattery = (92, 81); s.caseBattery = 68
            s.remoteBattery = RemoteBattery(l: 92, r: 81, c: 68, cl: false, cr: false, cc: false,
                                            dev: "phone", at: Date(), profile: "airpods", airPodsMode: "Adaptive")
        }
        shot("held-\(tag)", dark: dark) { s in
            s.peers = [.init(name: "phone", playing: true, ear: .both, owner: true, call: false, age: 0, via: "ble", profile: "airpods")]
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
        if page == .earbuds {
            st.cfg.earbuds = "airpods"; st.cfg.keepStereoDuringVoiceTyping = true; st.voiceTypingStereoReady = true
            st.airPodsConnected = true; st.airPodsBeaconBattery = (88, 82); st.caseBattery = 70
            st.pods = .init(left: 88, right: 82)
            st.localAirPodsRoute = "stereo"
            st.airPodsCaseReadAt = Date().addingTimeInterval(-240)
            st.airPodsInfo = Setup.Found(name: "AirPods", address: "", model: 0x2024, firmware: "9B47")
        }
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
        w.setContentSize(NSSize(width: 860, height: page == .earbuds ? 800 : 620))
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
