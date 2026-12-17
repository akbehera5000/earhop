import SwiftUI
import ServiceManagement

/// Observable state shared by the popover, the settings window and the tick loop.
final class AppState: ObservableObject {
    @Published var cfg: Config {
        didSet {
            guard cfg != oldValue else { return }
            cfg.save()
            onConfigChange?(cfg)
        }
    }
    func chooseEarbuds(_ choice: String) {
        guard EarbudSelection.choices.contains(choice), cfg.sharedEarbuds?.choice != choice else { return }
        cfg.sharedEarbuds = EarbudSelection(choice: choice, stamp: max(Proto.nowMs(), (cfg.sharedEarbuds?.stamp ?? 0) + 1))
    }

    @Published var playing = false
    /// True while the menu bar popover is open. Animations in it run only then (a hidden popover stays loaded).
    @Published var popoverShown = false
    @Published var ear: Ear = .unknown
    @Published var wornAirPod: Beacon.Side?
    @Published var pictureBeacon: Beacon?
    var pictureBeaconAt = Date.distantPast
    private var pendingPicture: Beacon?

    func receivePicture(_ beacon: Beacon) {
        guard owner, !cfg.isBuds else { return }
        pictureBeaconAt = Date()
        if pendingPicture == nil {
            if pictureBeacon?.samePlacement(as: beacon) == true { return }
            // Both transmitters can disagree within the same Bluetooth delivery burst.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.045) { [weak self] in
                guard let self, let latest = self.pendingPicture else { return }
                self.pendingPicture = nil
                if self.owner, !self.cfg.isBuds, self.pictureBeacon?.samePlacement(as: latest) != true {
                    self.pictureBeacon = latest
                }
            }
        }
        pendingPicture = beacon
    }

    @Published var airPodsInCase: Set<Beacon.Side> = []
    @Published var owner = false
    @Published var mediaOutput = MediaOutput.unknown
    @Published var earbudsPinned = false
    @Published var peers: [Controller.PeerInfo] = []
    /// Not published: a log line every few milliseconds redrew the popover and Settings each time. The Activity page
    /// reads it on its own refresh.
    var logLines: [String] = []
    @Published var history: [HandoffEvent] = []
    @Published var safeMode = false
    @Published var phase: HandoffPhase = .idle
    @Published var stage: HandoffStage?
    @Published var holdReason: String?
    @Published var audioMoveBanner: (device: String, token: String)?
    @Published var lastFailure: String?
    @Published var earReading = EarReading.unknown
    /// The other device that holds the earbuds right now, if any.
    @Published var holder: String?
    /// Devices whose packets are refused, with the reason and when it was last seen.
    @Published var rejected: [String: (reason: String, at: Date)] = [:]
    /// Device names used by two devices at once, with when it was last seen.
    @Published var duplicates: [String: Date] = [:]
    @Published var inCall = false
    /// True while EarHop has moved the sound to the Mac's speakers because the earbuds are out (speaker fallback).
    @Published var onSpeaker = false
    @Published var playingApps: [String] = []
    @Published var earbudPicturePlaying = false
    @Published var peerBudsPresentation: PeerBudsPresentation?
    @Published var airPodsConnected = false
    @Published var airPodsInfo: Setup.Found?
    @Published var airPodsRoute: (device: String, kind: String, at: Date)?
    @Published var localAirPodsRoute: String?
    var airPodsCaseReadAt: Date?
    @Published var airPodsCaseEstimated = false
    var airPodsRouteText: String {
        if owner, localAirPodsRoute == "stereo" { return "This Mac · Stereo verified" }
        if !owner, let route = airPodsRoute, route.device == holder, Date().timeIntervalSince(route.at) < 20 {
            let kind = route.kind == "call" ? "Call audio verified"
                : route.kind == "media" ? "Media route selected" : "Stereo verified"
            return "\(DeviceName.pretty(route.device)) · \(kind)"
        }
        if owner { return "This Mac · Audio route unverified" }
        if let holder { return "\(DeviceName.pretty(holder)) · Audio route unverified" }
        return "No AirPods audio route"
    }
    @Published var voiceTypingStereoReady = false
    @Published var airPodsBeaconBattery: (Int, Int)?
    @Published var caseBattery: Int?

    func airPodsBatteryPart(left: Bool) -> (level: Int, source: String, at: Date?, charging: Bool)? {
        guard airPodsConnected else { return nil }
        if owner, let local = pods.map({ left ? $0.left : $0.right }), local >= 0 {
            return (local, "From macOS · Report time unavailable", nil, false)
        }
        if let peer = visibleRemoteBattery, Date().timeIntervalSince(peer.at) < 120 {
            let level = left ? peer.l : peer.r
            let at = left ? peer.airPodsLeftAt : peer.airPodsRightAt
            if level >= 0 {
                let charging = (left ? peer.cl : peer.cr) && at.map { Date().timeIntervalSince($0) < 120 } == true
                return (level, "Last reported by \(DeviceName.pretty(peer.dev))", at, charging)
            }
            if at != nil { return nil }
        }
        if let level = airPodsBeaconBattery.map({ left ? $0.0 : $0.1 }), level >= 0 {
            return (level, "Bluetooth estimate", nil, false)
        }
        return nil
    }

    var airPodsCaseCharging: Bool {
        guard !owner, !airPodsCaseEstimated, let level = caseBattery, let peer = visibleRemoteBattery,
              let at = airPodsCaseReadAt, Date().timeIntervalSince(at) < 120,
              Date().timeIntervalSince(peer.at) < 120 else { return false }
        return peer.c == level && peer.cc
    }

    var airPodsBatteryNote: String? {
        var notes: [String] = []
        let common = airPodsBatteryPart(left: true)?.source
        if let common, common == airPodsBatteryPart(left: false)?.source, !common.hasPrefix("From macOS") {
            notes.append(common)
        } else {
            for left in [true, false] {
                if let source = airPodsBatteryPart(left: left)?.source, !source.hasPrefix("From macOS") {
                    notes.append("\(left ? "Left" : "Right") · \(source)")
                }
            }
        }
        if caseBattery != nil { notes.append(airPodsCaseEstimated ? "Case Bluetooth estimate" : "Case last reported") }
        return notes.isEmpty ? nil : notes.joined(separator: " · ")
    }
    /// AirPods connected to this Mac: exact battery from macOS (AirPodsControl).
    @Published var pods: AirPodsControl.State?
    /// Earbud battery levels shared by the device that holds the earbuds (a "batt" message), for the picture here.
    @Published var remoteBattery: RemoteBattery?
    var visibleRemoteBattery: RemoteBattery? {
        guard let r = remoteBattery, r.fresh, r.profile == cfg.earbuds, r.dev == holder else { return nil }
        return r
    }
    var remoteAirPodsModeNote: String? {
        guard !cfg.isBuds, !owner, let r = visibleRemoteBattery,
              Date().timeIntervalSince(r.at) < 120, let mode = r.airPodsMode else { return nil }
        return "\(mode) · Last reported by \(DeviceName.pretty(r.dev))"
    }
    @Published var budsBatterySender: String?
    var displayedRemoteBattery: RemoteBattery? {
        guard cfg.isBuds else { return visibleRemoteBattery }
        guard !owner, let r = remoteBattery, r.fresh, r.profile == "buds", r.dev == budsBatterySender else { return nil }
        return r
    }
    @Published var budsStatus = "off"
    @Published var keysAllowed = true
    @Published var buds = BudsProtocol.State()
    @Published var budsSettingsNote: String?
    @Published var budsSettingsPending = false
    @Published var budsBatteryLive = false
    @Published var budsCaseLevel = -1
    var budsBatteryNote: String? {
        if let r = displayedRemoteBattery { return "Last reported by \(DeviceName.pretty(r.dev))" }
        if owner && budsConnected && budsCaseLevel >= 0 && (!buds.caseLive || !budsBatteryLive) { return "Case last reported" }
        return nil
    }
    @Published var budsFitActive = false
    @Published var budsFitMessage = ""
    @Published var budsFindActive = false
    @Published var budsFindMessage = ""
    /// Set by the app; the Buds views call its commands directly.
    var budsLink: BudsWear?
    var budsConnected: Bool { budsStatus == "connected" }
    @Published var detectMessage = ""
    @Published var transport = "starting"
    /// Whether news from another device arrived over Bluetooth LE / Wi-Fi in the last 10 s.
    @Published var bleLive = false
    /// The last clipboard event ("Sent text", "Received an image from phone") and when.
    @Published var clipStatus = ""
    @Published var clipProbeStatus = "Ready to test"
    var onClipProbe: (() -> Void)?
    @Published var clipAt = Date.distantPast
    var onClipSend: (() -> Void)?
    /// Recent clips sent and received, newest first. Memory only: never written to disk, gone when EarHop quits.
    let fileQueue = FileQueue()
    @Published var clipRecent: [ClipRecent] = []
    /// Clipboard sync paused until then (not saved; a restart resumes it).
    @Published var clipPausedUntil = Date.distantPast
    /// How many devices each link can reach for clips right now.
    /// The Status page: whether each link really works, refreshed once a second.
    @Published var status = LinkStatus()
    /// Copy diagnostics: the file being collected, or the result to show.
    @Published var diagMessage = ""
    var onDiagnostics: (() -> Void)?
    /// Pinned clips (saved encrypted, see PinStore) and the history search text.
    @Published var clipPinned: [ClipRecent] = []
    @Published var clipSearch = ""
    var onPinsChanged: (() -> Void)?
    /// Send files (to one device, or nil for all) and open a link on a device.
    var onSendFiles: (([URL], String?) -> Void)?
    var onSendLink: ((String, String) -> Void)?
    @Published var clipBlePeers = 0
    @Published var clipWifiPeers = 0
    @Published var fileDestinations: [String] = []
    var onClipRecopy: ((ClipRecent) -> Void)?
    var onClipPause: ((Date) -> Void)?
    var clipPaused: Bool { clipPausedUntil > Date() }
    /// Automatic earbud switching paused until then (not saved; a restart resumes it).
    @Published var switchPausedUntil = Date.distantPast
    var onSwitchPause: ((Date) -> Void)?
    var switchPaused: Bool { switchPausedUntil > Date() }
    @Published var wifiLive = false
    @Published var discovered: [String] = []
    var onClearSafe: (() -> Void)?
    var onDetect: (() -> Void)?
    @Published var paired: [BlueUtil.Paired] = []
    @Published var launchAtLogin: Bool {
        didSet {
            guard launchAtLogin != oldValue else { return }
            do {
                if launchAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                Log.write("launch at login failed: \(error.localizedDescription)")
                launchAtLogin = oldValue
            }
        }
    }

    @Published var playbackFocusNote: String?
    var onConfigChange: ((Config) -> Void)?
    /// Sleep timer: when it pauses and releases (distant past when off). onSleep(minutes), 0 cancels.
    @Published var sleepUntil = Date.distantPast
    var onSleep: ((Int) -> Void)?
    var onTake: (() -> Void)?
    var onRelease: (() -> Void)?
    var onPin: ((Bool) -> Void)?
    var onRestart: (() -> Void)?
    var onOpenSettings: (() -> Void)?
    /// Asks the Settings window to show a page (set by the popover or another page; cleared once shown).
    @Published var settingsPageRequest: SettingsPage?
    /// The page the Settings window shows now (for its title).
    var onSettingsPage: ((SettingsPage) -> Void)?

    /// Values read once at launch. Changing them needs a restart.
    private let startup: (Int, String, Int, Bool, [Int], String)

    init(cfg: Config) {
        self.cfg = cfg
        self.startup = (cfg.port, cfg.secret, cfg.minRSSI, cfg.allowAnyModel, cfg.models, cfg.deviceName)
        self.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    var needsRestart: Bool {
        (cfg.port, cfg.secret, cfg.minRSSI, cfg.allowAnyModel, cfg.models, cfg.deviceName) != startup
    }

    func addEvent(_ e: HandoffEvent) {
        history.insert(e, at: 0)
        if history.count > 100 { history.removeLast(history.count - 100) }
    }

    func appendLog(_ line: String) {
        logLines.append(line)
        if logLines.count > 300 { logLines.removeFirst(logLines.count - 300) }
    }

    func refreshPaired() {
        // Test runs (EARHOP_NO_BT) have no Bluetooth permission; asking would make macOS stop the process.
        guard ProcessInfo.processInfo.environment["EARHOP_NO_BT"] == nil else { return }
        DispatchQueue.main.async { self.paired = BlueUtil.paired() }
    }
}

extension Ear {
    var label: String {
        switch self {
        case .both: return "Both in ears"
        case .one: return "One in ear"
        case .none: return "Out of ears"
        case .unknown: return "Not detected"
        }
    }
    var symbol: String {
        switch self {
        case .both: return "ear.fill"
        case .one: return "ear"
        case .none: return "ear.trianglebadge.exclamationmark"
        case .unknown: return "questionmark.circle"
        }
    }
}

extension Config {
    static let accents: [(id: String, name: String, color: Color)] = [
        ("blue", "Blue", Color(red: 0.18, green: 0.48, blue: 1.0)),
        ("purple", "Purple", Color(red: 0.48, green: 0.36, blue: 1.0)),
        ("green", "Green", Color(red: 0.12, green: 0.72, blue: 0.42)),
        ("orange", "Orange", Color(red: 1.0, green: 0.54, blue: 0.12)),
        ("pink", "Pink", Color(red: 1.0, green: 0.31, blue: 0.55)),
    ]
    /// "auto" follows the earbuds: cool blue for AirPods, violet for Galaxy Buds.
    static let airpodsAccent = Color(red: 0.30, green: 0.62, blue: 1.0)
    static let budsAccent = Color(red: 0.58, green: 0.40, blue: 1.0)
    var accentColor: Color {
        if accent == "auto" { return isBuds ? Config.budsAccent : Config.airpodsAccent }
        return Config.accents.first { $0.id == accent }?.color ?? Config.accents[0].color
    }
}

/// Battery levels another device read from the earbuds: left, right, case (-1 unknown) and charging, with sender and time.
struct RemoteBattery {
    var l: Int, r: Int, c: Int, cl: Bool, cr: Bool, cc: Bool
    var dev: String
    var at: Date
    var profile: String
    var airPodsMode: String? = nil
    var airPodsLeftAt: Date? = nil
    var airPodsRightAt: Date? = nil
    /// Fresh enough to show: from the last 10 minutes.
    var fresh: Bool { Date().timeIntervalSince(at) < 600 }
}
