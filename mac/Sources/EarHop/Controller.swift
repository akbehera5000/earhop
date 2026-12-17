import AppKit
import Foundation

struct HandoffEvent: Identifiable {
    enum Kind: String { case claim, release, pause, resume, peer, safe, info }
    let id = UUID()
    let date: Date
    let kind: Kind
    let text: String
    let dry: Bool
}

struct MediaRouteHold {
    private var readySince: TimeInterval?

    mutating func update(ready: Bool, now: TimeInterval, interval: TimeInterval) -> Bool {
        guard ready else { readySince = nil; return false }
        let began = readySince ?? now
        readySince = began
        return now - began >= interval
    }
}

struct HandoffStage {
    enum Step {
        case release, settle, connect, confirm

        var progress: Int {
            switch self {
            case .release, .settle: return 2
            case .connect: return 3
            case .confirm: return 4
            }
        }
    }
    let step: Step
    let text: String
}

/// Runs the HandoffCore decisions on this Mac: Bluetooth connect and release, media keys, events and logging.
/// Decisions are only acted on when liveMode is true; otherwise they are logged as a dry run.
enum BudsHandoffTiming {
    static let pageTimeout: UInt16 = 0x1000 // 2.56 seconds in Bluetooth baseband slots.

    static func canConnect(now: Date, waitingSince: Date, confirmedRelease: Date?) -> Bool {
        if let confirmedRelease, now.timeIntervalSince(confirmedRelease) >= 0.2 { return true }
        return now.timeIntervalSince(waitingSince) >= 0.75
    }

    static func retryPage(failed: Bool, alreadyRetried: Bool, stereoReady: Bool, ownerReleased: Bool) -> Bool {
        failed && !alreadyRetried && !stereoReady && ownerReleased
    }
}

final class Controller {
    static let airPodsStereoConfirmation: TimeInterval = 0.95
    static let handoffPlaybackDelay: TimeInterval = 0.05

    struct Peer { var status: Status; var seenAt: Date; var lastPlayingAt: Date?; var playingSince: Date?; var via: String }
    struct PeerInfo: Identifiable, Equatable {
        let name: String; let playing: Bool; let ear: Ear; let owner: Bool; let call: Bool; let age: Int; let via: String
        var profile = ""
        var id: String { name }
    }

    var cfg: Config { didSet { core.settings = Controller.settings(cfg) } }
    var blue: BlueUtil
    var onMediaMove: ((String, String) -> Void)?
    private(set) var releasedTo: (peer: String, profile: String, at: Date)?
    var onEvent: ((HandoffEvent) -> Void)?
    var onSafeMode: ((Bool) -> Void)?
    /// Switching progress for the UI: a short stage name while a claim or release runs, nil otherwise.
    var onStage: ((HandoffStage?) -> Void)?
    /// Returns a reason when automatic claiming should hold off (quiet hours, wrong Wi-Fi). Manual actions ignore it.
    var autoGate: () -> String? = { nil }
    /// Runs on the main thread just before a disconnect, so the Galaxy Buds status channel does not hold the link open.
    var beforeRelease: (() -> Void)?
    var budsRelease: (peer: String, at: Date)?
    var onAirPodsHandoffRelease: ((Bool) -> Void)?
    /// Automatic earbuds only: the other pair ("buds" or "airpods") and how to connect it, or nil.
    var otherPair: (() -> (profile: String, blue: BlueUtil)?)?
    /// The other pair connected instead: switch to it (main thread).
    var onPairSwitch: ((String) -> Void)?

    let core: HandoffCore
    private var peers: [String: Peer] = [:]
    /// Set by the app before each tick: speaker fallback has the sound on the Mac's speakers.
    var onSpeaker = false
    var mediaOutput = MediaOutput.unknown
    private var otherOutputSince: Date?
    private var confirmedOtherOutput: Bool {
        mediaOutput.blocksHandoff(settling: settlingMediaRoute, stableFor: otherOutputSince.map { Date().timeIntervalSince($0) } ?? 0)
    }
    var earbudResumeAfter = Date.distantPast
    private var wearPlayback: (ticket: Int, started: Date, browser: PlaybackFocus.BrowserPlayback?, kaset: MediaControl.KasetPlayback?)?
    private var earbudOutput: Bool { mediaOutput == .earbuds }
    /// Set by the app before each tick: the user was active on this Mac in the last 30 s.
    var attention = false
    /// When a device's copies were last refused because they were far off its clock offset (for the status page).
    private(set) var clockRefused: [String: Date] = [:]
    private let lock = NSLock()
    private let actions = DispatchQueue(label: "earhop.actions")
    private var knownPeers = Set<String>()
    private var lastPhase: HandoffPhase?
    private var lastHold: String?
    private typealias CallPlayback = (peer: String, ticket: Int, pair: String, kaset: MediaControl.KasetPlayback?,
                                      browser: PlaybackFocus.BrowserPlayback?, pausedSince: Date)
    private var callPlayback: CallPlayback?
    private var browserPlayback: (state: PlaybackFocus.BrowserPlayback, seenAt: Date)?
    private var nextBrowserSample = Date.distantPast
    var preservingPairForCall: Bool { callPlayback != nil }
    private var kasetPlayback: (state: MediaControl.KasetPlayback, seenAt: Date)?
    private var nextKasetSample = Date.distantPast
    private var callReturnDeadline: Date?
    private var returningFromCall = false
    private var callReturnStereo = MediaRouteHold()
    private var latestWear = EarReading.unknown
    private var latestPlaying = false
    private var latestCall = false
    private var settlingMediaRoute = false

    func advertisedPlaying(_ playing: Bool, owner: Bool) -> Bool {
        if returningFromCall { return core.advertisedPlaying(core.mediaReady) }
        let wantsEarbuds = owner ? playing && earbudOutput : !autoOff && cfg.liveMode &&
            core.mediaReady && (playing || core.holdingMediaIntent)
        return core.advertisedPlaying(wantsEarbuds)
    }

    static func peerCallEnded(_ peer: String, peers: [HandoffPeer], now: Date) -> Bool {
        let fresh = peers.filter { now.timeIntervalSince($0.seenAt) < 5 }
        return fresh.contains { $0.name == peer } && !fresh.contains(where: { $0.call })
    }

    private func resumeCallPlayback(_ recovery: CallPlayback) {
        if MediaControl.resumeAfterCall(recovery.ticket, kaset: recovery.kaset, browser: recovery.browser, pausedSince: recovery.pausedSince, routeReady: { [weak self] in
            guard let self, !self.autoOff,
                  self.blue.address == recovery.pair, self.core.pending == nil,
                  !MediaControl.otherPlaybackSincePause(),
                  Self.peerCallEnded(recovery.peer, peers: self.handoffPeers(), now: Date()) else { return false }
            return BlueUtil.audioConnected(recovery.pair, stereoOutput: true, selectedOutput: true)
        }) {
            emit(.resume, "sent Play after call")
        }
    }

    private func cancelCallReturn() {
        callPlayback = nil
        callReturnDeadline = nil
        returningFromCall = false
        callReturnStereo = MediaRouteHold()
    }

    private(set) var lastAirPodsMediaClaim = Date.distantPast
    /// The reason the last switch failed, shown until the next success.
    private(set) var lastFailure: String?
    private var pairGeneration = 0

    var safeMode: Bool { core.safeMode }
    var phase: HandoffPhase { core.phase }
    var holdReason: String? { autoOff ? "automatic switching is \(cfg.autoSwitch ? "paused" : "off")" : core.holdReason }
    /// Automatic switching paused until then from the popover (not saved). Take and Release still work.
    var pausedUntil = Date.distantPast
    var autoOff: Bool { !cfg.autoSwitch || pausedUntil > Date() }
    private var wasOff = false

    init(cfg: Config, blue: BlueUtil) {
        self.cfg = cfg
        self.blue = blue
        core = HandoffCore(settings: Controller.settings(cfg))
    }

    static func settings(_ c: Config) -> HandoffSettings {
        var s = HandoffSettings()
        s.deviceName = c.deviceName
        s.priority = c.priority
        s.live = c.liveMode
        s.followAttention = c.followAttention
        s.cooldown = c.cooldownSeconds
        s.minPlay = max(c.debounceSeconds, c.minPlaySeconds)
        s.quiet = c.quietSeconds
        // Out of the ears for releaseAfterOutSeconds lets go of the earbuds, except while speaker fallback plays the sound
        // on the speakers (HandoffInput.onSpeaker): then they stay so the sound can move back to them.
        s.releaseAfterOut = c.releaseAfterOutSeconds
        s.resumeWithin = c.resumeWithinSeconds
        s.pauseOnWearChange = c.isBuds
        s.pauseWhenOneOut = c.pauseWhenOneOut
        s.safeModeAfter = c.safeModeAfterFailures
        s.requireEar = true
        return s
    }

    private var buds: String { cfg.earbudsShort }

    // MARK: peers

    func receive(_ incoming: Status, via: String = "wifi") {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        // v4 carries the sender's clock: refuse copies far off its learned offset (replayed recordings).
        if incoming.v >= 4, !ClockGuard.shared.check(dev: incoming.dev, senderMs: incoming.ts, nowMs: Proto.nowMs(),
                                                      toleranceMs: via == "ble" ? ClockGuard.bleTolerance : ClockGuard.wifiTolerance,
                                                      seq: incoming.seq) {
            clockRefused[incoming.dev] = now
            return
        }
        // The same status arrives over Bluetooth LE and Wi-Fi, often several times. Only a newer copy changes anything;
        // an older or repeated copy still shows the device is alive.
        let prev = peers[incoming.dev]?.status
        let order = PeerOrder.accept(lastSeq: prev?.seq, seq: incoming.seq, ble: via == "ble",
                                     ts: incoming.v >= 4 ? incoming.ts : .max, lastTs: prev?.v ?? 0 >= 4 ? prev!.ts : .min)
        guard order.take else { peers[incoming.dev]?.seenAt = now; return }
        var s = incoming
        s.seq = order.seq
        var last = peers[s.dev]?.lastPlayingAt
        var since = peers[s.dev]?.playingSince
        if s.playing { last = now; if since == nil { since = now } } else { since = nil }
        if let old = peers[s.dev]?.status, old.playing != s.playing || old.owner != s.owner || old.ear != s.ear || old.call != s.call {
            Log.write("peer \(s.dev) (\(via)): playing=\(s.playing ? 1 : 0) ear=\(s.ear.rawValue) owner=\(s.owner ? 1 : 0) call=\(s.call ? 1 : 0)")
        }
        if !s.owner || s.prof != prev?.prof, let oldPin = peerPins[s.dev] {
            peerPins[s.dev] = (max(oldPin.stamp, s.ts), 0, oldPin.profile)
        }
        if verifiedAirPodsRelease?.device == s.dev, s.owner || s.prof != "airpods" {
            verifiedAirPodsRelease = nil
        }
        if verifiedBudsRelease?.device == s.dev, s.owner || s.call || s.prof != "buds" {
            verifiedBudsRelease = nil
        }
        peers[s.dev] = Peer(status: s, seenAt: now, lastPlayingAt: last, playingSince: since, via: via)
    }

    private var verifiedAirPodsRelease: (device: String, stamp: Int64, receivedAt: Date)?
    static func airPodsReleaseDelay(verified: Bool, reported: Bool) -> TimeInterval {
        if verified { return 0.75 }
        return reported ? 1.0 : 2.25
    }

    private func airPodsReleaseProof(from owner: String?) -> (verified: Bool, reported: Bool) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard let owner, let peer = peers[owner], !peer.status.owner, peer.status.prof == "airpods",
              now.timeIntervalSince(peer.seenAt) < 5 else { return (false, false) }
        let verified = verifiedAirPodsRelease.map {
            $0.device == owner && peer.status.ts >= $0.stamp && now.timeIntervalSince($0.receivedAt) < 5
        } ?? false
        return (verified, true)
    }

    func receivedAirPodsRelease(_ status: Status) -> Bool {
        receive(status, via: "handoff")
        lock.lock(); defer { lock.unlock() }
        guard let current = peers[status.dev]?.status else { return false }
        guard !current.owner, current.prof == "airpods", current.ts >= status.ts else { return false }
        verifiedAirPodsRelease = (status.dev, status.ts, Date())
        return true
    }

    func receivedBudsRelease(_ status: Status) {
        receive(status, via: "handoff")
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard let current = peers[status.dev]?.status, !current.owner, !current.call, current.prof == "buds",
              current.ts >= status.ts else { return }
        if verifiedBudsRelease?.device != status.dev || status.ts > (verifiedBudsRelease?.stamp ?? 0) {
            verifiedBudsRelease = (status.dev, status.ts, now)
        }
    }

    func confirmedBudsRelease(from owner: String?, now: Date) -> Date? {
        lock.lock(); defer { lock.unlock() }
        guard let release = verifiedBudsRelease, release.device == owner, now.timeIntervalSince(release.receivedAt) < 5,
              let status = peers[release.device]?.status, !status.owner, !status.call, status.prof == "buds" else { return nil }
        return release.receivedAt
    }

    /// Every device heard since start: when it was last heard and over which link (status page).
    func lastHeard() -> [(name: String, at: Date, via: String)] {
        lock.lock(); defer { lock.unlock() }
        return peers.values.map { ($0.status.dev, $0.seenAt, $0.via) }.sorted { $0.name < $1.name }
    }

    func peerInfos() -> [PeerInfo] {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        return peers.values.filter { now.timeIntervalSince($0.seenAt) < 15 }
            .sorted { $0.status.dev < $1.status.dev }
            .map { PeerInfo(name: $0.status.dev, playing: $0.status.playing, ear: $0.status.ear,
                            owner: $0.status.owner, call: $0.status.call, age: Int(now.timeIntervalSince($0.seenAt)),
                            via: $0.via, profile: $0.status.prof) }
    }

    private var verifiedBudsRelease: (device: String, stamp: Int64, receivedAt: Date)?

    // Encrypted pin announcements expire even if the owner's unpin message is lost.
    private var peerPins: [String: (stamp: Int64, until: Int64, profile: String)] = [:]

    func receivePin(from dev: String, profile: String, pinned: Bool, stamp: Int64) {
        guard let offset = ClockGuard.shared.offset(dev) else { return }
        let now = Proto.nowMs()
        guard pinLeaseValid(stamp: stamp, now: now + offset) else { return }
        lock.lock(); defer { lock.unlock() }
        guard let peer = peers[dev], stamp > (peerPins[dev]?.stamp ?? 0),
              !pinned || (peer.status.owner && peer.status.prof == profile && Date().timeIntervalSince(peer.seenAt) < 5)
        else { return }
        peerPins[dev] = (stamp, pinned ? min(stamp - offset, now) + 12_000 : 0, profile)
    }

    private func handoffPeers() -> [HandoffPeer] {
        lock.lock(); defer { lock.unlock() }
        return peers.values.map {
            HandoffPeer(name: $0.status.dev, playing: $0.status.playing, ear: $0.status.ear, owner: $0.status.owner,
                        call: $0.status.call, seenAt: $0.seenAt, playingSince: $0.playingSince, lastPlayingAt: $0.lastPlayingAt,
                        att: $0.status.att, sameEarbuds: $0.status.prof.isEmpty || $0.status.prof == cfg.earbuds,
                        pinned: peerPins[$0.status.dev].map { $0.profile == cfg.earbuds && $0.until > Proto.nowMs() } ?? false)
        }
    }

    func autoPairHolder() -> (profile: String, worn: Bool)? {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard let peer = peers.values.filter({
            $0.status.owner && ["airpods", "buds"].contains($0.status.prof) && now.timeIntervalSince($0.seenAt) < 5
        }).max(by: { ($0.seenAt, $0.status.dev) < ($1.seenAt, $1.status.dev) }) else { return nil }
        return (peer.status.prof, peer.status.ear == .one || peer.status.ear == .both)
    }

    /// The earbud profile a device last announced ("airpods", "buds", or "" when unknown or never heard).
    func profile(of dev: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return peers[dev]?.status.prof ?? ""
    }

    func ownerPeer(profile: String? = nil, allowUnknownProfile: Bool = true, maxAge: TimeInterval = 5) -> String? {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        return peers.values.filter {
            $0.status.owner && now.timeIntervalSince($0.seenAt) < maxAge &&
                (profile == nil || $0.status.prof == profile || (allowUnknownProfile && $0.status.prof.isEmpty))
        }.max { a, b in
            if a.status.call != b.status.call { return b.status.call }
            if a.status.playing != b.status.playing { return b.status.playing }
            return a.seenAt < b.seenAt
        }?.status.dev
    }

    /// A missed heartbeat can make routing ownership unknown without a Bluetooth disconnect.
    func budsBatteryOwner(_ sender: String, currentOwner: String?, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard currentOwner == nil || currentOwner == sender, let peer = peers[sender] else { return false }
        return peer.status.owner && (peer.status.prof == "buds" || peer.status.prof.isEmpty)
            && now.timeIntervalSince(peer.seenAt) < 40
    }

    // MARK: events

    private func emit(_ kind: HandoffEvent.Kind, _ text: String, dry: Bool = false) {
        Log.write("\(dry ? "DRY RUN " : "")\(kind.rawValue): \(text)")
        let e = HandoffEvent(date: Date(), kind: kind, text: text, dry: dry)
        DispatchQueue.main.async { self.onEvent?(e) }
    }

    private func stage(_ step: HandoffStage.Step?, _ text: String = "") {
        let value = step.map { HandoffStage(step: $0, text: text) }
        DispatchQueue.main.async { self.onStage?(value) }
    }

    private func setSafe(_ on: Bool) {
        DispatchQueue.main.async { self.onSafeMode?(on) }
        if on { emit(.safe, "Safe mode: auto claiming paused after \(core.failures) failed switches") }
        else { emit(.info, "Auto claiming resumed") }
    }

    func clearSafeMode() { core.clearSafeMode(); setSafe(false) }

    // MARK: actions

    private func run(_ list: [HandoffAction], focus: PlaybackFocus = PlaybackFocus()) {
        for a in list {
            switch a {
            case .claim(let reason, let manual): performClaim(reason: reason, manual: manual)
            case .release(let reason): performRelease(reason: reason)
            case .pause(let why):
                let pausedSince = Date()
                if cfg.liveMode, why.hasPrefix("call on "),
                   let ticket = MediaControl.pauseForAudioRouteChange() {
                    MediaControl.rememberCallPlayer(ticket)
                    let kaset = kasetPlayback.flatMap { Date().timeIntervalSince($0.seenAt) < 3 ? $0.state : nil }
                    let browser = browserPlayback.flatMap { sample in
                        let sources = focus.callPlayers(Array(MediaControl.pausedApps))
                        return pausedSince.timeIntervalSince(sample.seenAt) < 4 && sources == [sample.state.app]
                            ? sample.state : nil
                    }
                    browserPlayback = nil
                    callPlayback = (String(why.dropFirst("call on ".count)), ticket, blue.address, kaset, browser, pausedSince)
                    callReturnDeadline = nil
                    emit(.pause, "pause (\(why))")
                } else if cfg.liveMode, cfg.isBuds, why.hasPrefix("earbud removed") {
                    pauseBudsPlayer(why)
                } else {
                    mediaKey("pause (\(why))", kind: .pause)
                }
            case .resume(let why):
                if cfg.liveMode, cfg.isBuds { resumeBudsPlayer(why) }
                else { mediaKey("resume (\(why))", kind: .resume) }
            case .info(let text): emit(.info, text)
            case .safeMode(let on): setSafe(on)
            }
        }
    }

    private func pauseBudsPlayer(_ reason: String) {
        wearPlayback = nil
        guard let removal = core.ears.pausedAt else { return }
        let sources = SoundFilter.fixedPairPlayback(AudioMonitor.outputApps() ?? [])
        let apps = Set(sources.map(PlaybackFocus.appID))
        let address = blue.address
        let started = Date()
        func current() -> Bool {
            core.ears.pausedAt == removal && cfg.liveMode && cfg.isBuds && !autoOff &&
                blue.address == address && !latestCall
        }
        if apps.count == 1, let app = apps.first, PlaybackFocus.browsers[app] != nil {
            let browser = PlaybackFocus.BrowserPlayback(app: app)
            browser.pauseForWear { paused in
                guard current() else { return }
                guard paused else { self.core.cancelWearResume(); return }
                let ticket = MediaControl.recordWearPause(sources: sources, at: started)
                self.wearPlayback = (ticket, started, browser, nil)
                self.emit(.pause, "pause (\(reason))")
            }
        } else if !apps.isEmpty, apps.isSubset(of: ["com.apple.WebKit.GPU", MediaControl.kasetBundleIdentifier]),
                  apps.contains(MediaControl.kasetBundleIdentifier) || kasetPlayback != nil {
            MediaControl.readKasetPlayback { playback in
                guard current() else { return }
                guard let playback, playback.playing, playback.track != nil,
                      let ticket = MediaControl.pauseForAudioRouteChange() else { self.core.cancelWearResume(); return }
                self.wearPlayback = (ticket, started, nil, playback)
                self.emit(.pause, "pause (\(reason))")
            }
        } else {
            // An open output stream cannot prove the player was running before the wear event.
            if MediaControl.pauseForAudioRouteChange() != nil { emit(.pause, "pause (\(reason))") }
            core.cancelWearResume()
        }
    }

    private func resumeBudsPlayer(_ reason: String) {
        guard let player = wearPlayback else { return }
        wearPlayback = nil
        guard !MediaControl.pausedApps.isEmpty, MediaControl.canResumeAfterAudioRouteChange(player.ticket),
              !MediaControl.otherPlaybackSincePause() else { return }
        if let browser = player.browser {
            browser.resume(pausedSince: player.started) { requested in
                if requested {
                    MediaControl.finishWearResume(player.ticket)
                    self.emit(.resume, "resume (\(reason))")
                }
            }
        } else if let kaset = player.kaset {
            let address = blue.address
            _ = MediaControl.resumeAfterCall(player.ticket, kaset: kaset, browser: nil, pausedSince: player.started) {
                self.cfg.isBuds && self.blue.address == address && self.mediaOutput == .earbuds &&
                    !self.latestCall && self.latestWear.trusted && self.latestWear.ear != .none
            }
        }
    }

    private func mediaKey(_ why: String, kind: HandoffEvent.Kind) {
        if cfg.liveMode {
            emit(kind, why)
            if kind == .resume { MediaControl.resumePlayback() } else { MediaControl.pausePlayback() }
        } else {
            emit(kind, "would \(why)", dry: true)
        }
    }

    /// Connect with one retry and verification. Runs off the main thread.
    private func performClaim(reason: String, manual: Bool) {
        releasedAudio = nil
        guard cfg.liveMode else { emit(.claim, "would claim \(buds) (\(reason))", dry: true); return }
        guard blue.available else {
            _ = core.claimFinished(ok: false, manual: manual, failure: "no earbud address set", now: Date())
            emit(.info, "Claim skipped: connect the earbuds to this Mac once, then press Detect")
            return
        }
        let requestedAt = Date()
        let blue = self.blue
        let activeProfile = cfg.earbuds
        let generation = pairGeneration
        let automaticMedia = cfg.earbudsChoice == "auto" && reason == "playing here"
        let verifyConnection = cfg.fixedPair || returningFromCall || automaticMedia
        let settle = activeProfile == "buds" && verifyConnection ? 0.75 : (verifyConnection ? 1.0 : 1.5)
        let airPodsMedia = activeProfile == "airpods" && reason == "playing here"
        let budsMedia = activeProfile == "buds" && reason == "playing here"
        let restoreCallPlayback = (airPodsMedia || budsMedia) && returningFromCall
        let verifyStereo = airPodsMedia || budsMedia || (verifyConnection && reason != "call here")
        let fastBudsMedia = budsMedia && !restoreCallPlayback && !manual
        let waits = cfg.isBuds ? 150 : 60 // checks every 0.1 s; Galaxy Buds can take longer to accept a connection
        let name = buds
        emit(.info, "claiming \(name) (\(reason))")
        let previousOwner = ownerPeer(profile: activeProfile) ??
            lastMediaOwner.flatMap { $0.profile == activeProfile && Date().timeIntervalSince($0.at) < 3 ? $0.peer : nil }
        let heldRecently = Date().timeIntervalSince(lastPeerOwnerAt) < 3
        let mediaMove = airPodsMedia || budsMedia
        let originalOutput = OutputRoute.defaultOutput
        if mediaMove { settlingMediaRoute = true }
        if !cfg.isBuds, !manual, ownerPeer(profile: activeProfile) != nil { onAirPodsHandoffRelease?(false) }
        actions.async {
            var ok = false
            var requestedConnection: BlueUtil?
            var attempts = 0
            var requestedOutput = false
            func cancellation() -> String? {
                DispatchQueue.main.sync {
                    let choice = self.cfg.earbudsChoice
                    let now = Date()
                    if self.handoffPeers().contains(where: {
                        $0.owner && $0.sameEarbuds && $0.pinned && now.timeIntervalSince($0.seenAt) < 5
                    }) { return "pinned on another device" }
                    if !manual, let hold = self.core.handoffWearHold { return hold }
                    if choice != "auto" && choice != activeProfile || mediaMove && generation != self.pairGeneration {
                        return "earbud selection changed"
                    }
                    guard mediaMove else { return nil }
                    if let reason = self.core.mediaClaimCancellation { return reason }
                    if self.autoOff { return "automatic switching is held" }
                    if self.latestCall { return "call priority" }
                    if !restoreCallPlayback && self.confirmedOtherOutput { return "selected output changed" }
                    return nil
                }
            }
            func superseded() -> Bool { cancellation() != nil }
            func holderNow() -> String? { self.ownerPeer(profile: activeProfile) }
            func ready() -> Bool {
                verifyStereo ? BlueUtil.audioConnected(blue.address, stereoOutput: true, selectedOutput: airPodsMedia || budsMedia) :
                    (reason == "call here" ? BlueUtil.audioConnected(blue.address, selectedOutput: true) : (blue.fastConnected() ?? false))
            }
            var releaseDeadline: TimeInterval?
            var overallReleaseDeadline: TimeInterval?
            var waitingOn: String?
            func waitForRelease() -> Bool {
                if manual || ready() { return !superseded() }
                var holder = holderNow()
                while let current = holder, !superseded(), !ready() {
                    let now = ProcessInfo.processInfo.systemUptime
                    if overallReleaseDeadline == nil { overallReleaseDeadline = now + 13 }
                    if waitingOn != current {
                        releaseDeadline = min(now + (waitingOn == nil ? 8 : 5), overallReleaseDeadline ?? now)
                        waitingOn = current
                        self.stage(.release, "Waiting for \(current) to let go")
                        Log.write("claim: waiting for \(current) to let go")
                    }
                    if now >= (releaseDeadline ?? now) { break }
                    Thread.sleep(forTimeInterval: 0.075)
                    holder = holderNow()
                }
                return !superseded() && (holder == nil || ready())
            }
            let holder = manual ? nil : holderNow()
            _ = waitForRelease()
            // The earbuds need a moment to finish with the old device (its "let go" can come before their link is
            // down). Connecting at once skipped their connect chime and left the playing audio muffled (2026-11-30).
            // Also when its "let go" came just before this claim, or was missed: a device held them in the last 3 s.
            if !superseded(), !manual, holderNow() == nil, !ready(),
               holder != nil || heldRecently {
                self.stage(.settle, "Letting the \(name) settle")
                if airPodsMedia {
                    // The peer can report release before the AirPods finish tearing down their audio profiles.
                    let startedSettling = ProcessInfo.processInfo.systemUptime
                    var settledBy = "recorded owner went quiet"
                    while !superseded(), !ready() {
                        let proof = self.airPodsReleaseProof(from: holder ?? previousOwner)
                        let delay = Self.airPodsReleaseDelay(verified: proof.verified, reported: proof.reported)
                        if ProcessInfo.processInfo.systemUptime - startedSettling >= delay {
                            if proof.verified { settledBy = "verified release" }
                            else if proof.reported { settledBy = "owner reported released" }
                            Log.write("claim: AirPods settle \(Int(delay * 1000)) ms (\(settledBy))")
                            break
                        }
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                } else if fastBudsMedia {
                    let waitingSince = Date()
                    while !superseded(), holderNow() == nil, !ready() {
                        let now = Date()
                        let release = self.confirmedBudsRelease(from: holder ?? previousOwner, now: now)
                        if BudsHandoffTiming.canConnect(now: now, waitingSince: waitingSince, confirmedRelease: release) { break }
                        Thread.sleep(forTimeInterval: 0.05)
                    }
                } else {
                    Thread.sleep(forTimeInterval: reason == "call here" && holder != nil ? 0.3 : settle)
                }
            }
            let started = Date()
            let maxAttempts = 2
            for attempt in 1 ... maxAttempts {
                if superseded() || attempts >= maxAttempts { break }
                if !verifyConnection, ready() { ok = true; break }
                let lateHolder = !manual && holderNow() != nil
                if !waitForRelease() { break }
                if lateHolder {
                    Thread.sleep(forTimeInterval: 0.3)
                    if !waitForRelease() { break }
                }
                attempts += 1
                self.stage(.connect, "Connecting here")
                // First try inside the app; the second try uses blueutil when it is installed.
                var proc: Process?
                let firstPage = fastBudsMedia && attempt == 1 ? ConnectWaiter() : nil
                var retriedPage = false
                if airPodsMedia, verifyStereo, attempt == 2, !ready(), BlueUtil.audioConnected(blue.address, stereoOutput: true) {
                    DispatchQueue.main.sync {
                        if self.mediaOutput == .speaker { _ = OutputRoute.toEarbuds(blue.address) }
                    }
                }
                if !ready(), !airPodsMedia || !BlueUtil.audioConnected(blue.address, requireOutput: true) {
                    requestedConnection = blue
                    if let firstPage {
                        blue.startConnectInApp(pageTimeout: BudsHandoffTiming.pageTimeout, waiter: firstPage)
                    } else if attempt == 2, blue.hasTool {
                        proc = blue.startConnect()
                    } else {
                        blue.startConnectInApp()
                    }
                }
                requestedOutput = false
                var consecutive = 0
                var routeHold = MediaRouteHold()
                let holdPlayback = restoreCallPlayback
                let stereoPoll = airPodsMedia && holdPlayback ? Self.handoffPlaybackDelay : 0.1
                for i in 0 ..< (stereoPoll == 0.1 ? waits : waits * 2) {
                    if superseded() { break }
                    let confirmingBuds = budsMedia && holdPlayback && consecutive >= 6
                    Thread.sleep(forTimeInterval: confirmingBuds ? Self.handoffPlaybackDelay : stereoPoll)
                    if !manual, !ready(), holderNow() != nil, !waitForRelease() { break }
                    if i == (stereoPoll == 0.1 ? 10 : 21) {
                        self.stage(.confirm, verifyStereo ? "Confirming stereo output" : "Confirming connection")
                    }
                    if mediaMove, verifyStereo, !requestedOutput,
                       BlueUtil.audioConnected(blue.address, stereoOutput: true) {
                        requestedOutput = DispatchQueue.main.sync {
                            self.mediaOutput == .speaker && OutputRoute.toEarbuds(blue.address)
                        }
                    }
                    let routed = ready()
                    if let firstPage, BudsHandoffTiming.retryPage(failed: firstPage.failed, alreadyRetried: retriedPage,
                                                                  stereoReady: routed, ownerReleased: holderNow() == nil),
                       blue.fastConnected() != true, !superseded() {
                        retriedPage = true
                        attempts += 1
                        Log.write("claim: first Buds Bluetooth page failed, retrying with the normal timeout")
                        blue.startConnectInApp()
                    }
                    if airPodsMedia && verifyStereo {
                        let interval = Self.airPodsStereoConfirmation +
                            (holdPlayback ? Self.handoffPlaybackDelay : 0)
                        if routeHold.update(ready: routed, now: ProcessInfo.processInfo.systemUptime, interval: interval) {
                            ok = true
                            break
                        }
                    } else {
                        consecutive = routed ? consecutive + 1 : 0
                        let confirmed = consecutive >= (verifyStereo ? 6 : 1)
                        if budsMedia, holdPlayback {
                            if consecutive == 6 { self.stage(.confirm, "Confirming stereo output") }
                            if !routeHold.update(ready: confirmed, now: ProcessInfo.processInfo.systemUptime,
                                                 interval: Self.handoffPlaybackDelay) { continue }
                        }
                        if confirmed { ok = true; break }
                    }
                }
                if ok, !superseded() { break }
                if proc?.isRunning == true { proc?.terminate() }
                if superseded() { break }
                if attempts < maxAttempts { self.emit(.info, "Claim did not connect, retrying once") }
            }
            // Automatic earbuds: the active pair did not come and nobody else holds any earbuds, so maybe you switched
            // pairs. Try the other pair once; if it connects, it becomes the active pair and the others follow it.
            var switchedTo: String?
            var selectedBlue = blue
            if manual, !superseded(), !mediaMove, !ok, self.ownerPeer() == nil,
               blue.fastConnected() != true, let other = DispatchQueue.main.sync(execute: { self.otherPair?() }) {
                let otherName = other.profile == "buds" ? "Buds" : "AirPods"
                Log.write("claim: the \(name) did not connect and no device holds earbuds, trying the \(otherName) (Automatic)")
                self.stage(.connect, "Trying the \(otherName)")
                attempts += 1
                other.blue.startConnectInApp()
                requestedConnection = other.blue
                for _ in 0 ..< (other.profile == "buds" ? 150 : 60) {
                    if superseded() { break }
                    Thread.sleep(forTimeInterval: 0.1)
                    if ready() { ok = true; break }
                    let confirmed = other.blue.fastConnected() ?? false
                    if confirmed {
                        ok = true
                        switchedTo = other.profile
                        selectedBlue = other.blue
                        break
                    }
                }
                if switchedTo != nil { Log.write("claim: the \(otherName) connected, using them from now on") }
            }
            let cancelled = cancellation()
            if (cancelled != nil || !ok), mediaMove, let requestedConnection {
                let shouldDisconnect = DispatchQueue.main.sync {
                    guard !self.latestCall else { return false }
                    self.core.preserveMediaOnDisconnect(now: Date())
                    OutputRoute.restore(originalOutput, ifUsing: requestedConnection.address)
                    return true
                }
                if shouldDisconnect { requestedConnection.disconnect() }
            } else if cancelled != nil, let requestedConnection {
                let selectedAddress = DispatchQueue.main.sync { self.cfg.activeAddress }
                if requestedConnection.address != selectedAddress { requestedConnection.disconnect() }
            }
            let stillHeld = holderNow()
            DispatchQueue.main.async {
                self.stage(nil)
                self.settlingMediaRoute = false
                if let why = cancelled ?? (mediaMove ? self.core.mediaClaimCancellation : nil) {
                    Log.write("claim: cancelled (\(why))")
                    self.core.claimCancelled()
                    if mediaMove, !restoreCallPlayback, !self.latestCall {
                        OutputRoute.restore(originalOutput, ifUsing: blue.address)
                    }
                    return
                }
                let success = ok && (!mediaMove || (verifyStereo
                    ? BlueUtil.audioConnected(selectedBlue.address, stereoOutput: true, selectedOutput: true)
                    : selectedBlue.fastConnected() == true))
                    && (reason != "call here" || BlueUtil.audioConnected(selectedBlue.address, selectedOutput: true))
                if success {
                    Log.write("claim: \(verifyStereo ? "stereo confirmed" : "link up") \(String(format: "%.1f", Date().timeIntervalSince(started))) s after connect started")
                }
                let failure: String?
                if success { failure = nil }
                else if attempts == 0, let stillHeld { failure = "\(stillHeld) did not release the \(name)" }
                else if verifyStereo, mediaMove, BlueUtil.audioConnected(blue.address, requireOutput: true) {
                    failure = AudioMonitor.inputIsRunning(on: blue.address)
                        ? "The \(name) microphone is in use. End microphone use for stereo playback."
                        : "\(name) connected, but the Mac’s stereo output did not settle"
                } else {
                    failure = stillHeld.map { "\($0) is still connected to the \(name)" }
                        ?? "the \(name) did not accept the connection. Connect them from Bluetooth settings"
                }
                if generation == self.pairGeneration { self.lastFailure = failure }
                if success, let p = switchedTo { self.onPairSwitch?(p) }
                self.run(self.core.claimFinished(ok: success, manual: manual, failure: failure, now: Date()))
                let selectedProfile = switchedTo ?? activeProfile
                let selectedName = switchedTo == nil ? name : (selectedProfile == "buds" ? "Buds" : "AirPods")
                if success { self.applyVolume(mediaAddress: (airPodsMedia || budsMedia) && selectedProfile == "airpods" ? selectedBlue.address : nil) }
                if !success, mediaMove, !restoreCallPlayback, !self.latestCall {
                    OutputRoute.restore(originalOutput, ifUsing: blue.address)
                }
                if restoreCallPlayback, success, !self.autoOff,
                   let recovery = self.callPlayback, recovery.pair == blue.address,
                   !MediaControl.pausedApps.isEmpty,
                   Self.peerCallEnded(recovery.peer, peers: self.handoffPeers(), now: Date()) {
                    self.resumeCallPlayback(recovery)
                    self.cancelCallReturn()
                }
                if success, mediaMove, !verifyStereo, self.latestPlaying,
                   OutputRoute.defaultOutput == originalOutput, self.mediaOutput == .speaker {
                    _ = OutputRoute.toEarbuds(selectedBlue.address)
                }
                if mediaMove || reason == "call here" {
                    let routed = success && OutputRoute.mediaOutput(for: selectedBlue.address) == .earbuds
                    let route = !success ? "unverified" : reason == "call here" ? "call-output" :
                        verifyStereo ? "stereo" : routed ? "earbuds" : "bluetooth-only"
                    Log.write("audio move: \(selectedProfile) route=\(route) attempts=\(attempts) elapsedMs=\(Int(Date().timeIntervalSince(requestedAt) * 1000))")
                    if routed, !manual, !restoreCallPlayback, let previousOwner, switchedTo == nil {
                        self.onMediaMove?(previousOwner, selectedProfile)
                    }
                    if success, mediaMove, !verifyStereo, !routed {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            guard self.pairGeneration == generation, self.letGoAt < requestedAt,
                                  self.core.pending == nil, self.latestPlaying, !self.latestCall,
                                  selectedBlue.fastConnected() == true else { return }
                            if OutputRoute.defaultOutput == originalOutput, self.mediaOutput == .speaker {
                                _ = OutputRoute.toEarbuds(selectedBlue.address)
                            }
                            guard OutputRoute.mediaOutput(for: selectedBlue.address) == .earbuds else { return }
                            Log.write("audio move: \(selectedProfile) output selected after Bluetooth connected")
                            if let previousOwner { self.onMediaMove?(previousOwner, selectedProfile) }
                        }
                    }
                }
                if success {
                    if (airPodsMedia || budsMedia) && selectedProfile == "airpods" { self.lastAirPodsMediaClaim = Date() }
                    self.emit(.claim, "\(selectedName) connected (\(reason))")
                }
            }
        }
    }

    private var releasedAudio: (address: String, at: Date)?
    func recentlyReleasedAudio(_ address: String, now: Date) -> Bool {
        guard let release = releasedAudio, release.address == address,
              now.timeIntervalSince(release.at) < 5 || ownerPeer(profile: cfg.earbuds) != nil else { return false }
        return !BlueUtil.audioConnected(address, selectedOutput: true)
    }

    private func performRelease(reason: String) {
        guard cfg.liveMode else { emit(.release, "would release \(buds) (\(reason))", dry: true); return }
        guard blue.available else { core.releaseFinished(now: Date(), stillConnected: true); return }
        beforeRelease?()
        letGoAt = Date()
        let profile = cfg.earbuds
        let generation = pairGeneration
        let destination = handoffPeers().first {
            reason == "\($0.name) started playing" || reason == "\($0.name) is playing" ||
                reason == "the earbuds came here by themselves while \($0.name) was taking them"
        }?.name
        releasedTo = destination.map { ($0, profile, letGoAt) }
        let releaseAt = letGoAt
        let budsDestination = profile == "buds" ? destination ?? handoffPeers().first { reason == "call on " + $0.name }?.name : nil
        let blue = self.blue
        let name = buds
        let handoff = !cfg.isBuds && reason != "manual" && reason != "out of ears"
        if handoff { onAirPodsHandoffRelease?(false) }
        stage(.release, "Releasing \(name)")
        actions.async {
            let started = Date()
            let detached = blue.disconnect()
            Thread.sleep(forTimeInterval: 0.3)
            var still = !detached && (blue.fastConnected() ?? blue.isConnected())
            if profile == "buds" || destination != nil {
                let deadline = ProcessInfo.processInfo.systemUptime + (destination == nil ? 2.5 : 1.2)
                while still && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                    still = blue.fastConnected() ?? blue.isConnected()
                }
            }
            if still, let destination, DispatchQueue.main.sync(execute: {
                self.pairGeneration == generation && !self.latestCall &&
                    self.handoffPeers().contains { $0.name == destination && $0.sameEarbuds && !$0.owner && $0.playing &&
                        Date().timeIntervalSince($0.seenAt) < 5 }
            }) {
                Log.write("release: still connected, retrying for \(destination)")
                if blue.disconnect() { still = false }
                let deadline = ProcessInfo.processInfo.systemUptime + 1.2
                while still && ProcessInfo.processInfo.systemUptime < deadline {
                    Thread.sleep(forTimeInterval: 0.1)
                    still = blue.fastConnected() ?? blue.isConnected()
                }
            }
            let stillConnected = still
            let took = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                self.stage(nil)
                guard profile != "buds" || (self.cfg.activeAddress == blue.address && self.letGoAt == releaseAt) else {
                    self.core.releaseFinished(now: Date())
                    return
                }
                let still = stillConnected
                self.core.releaseFinished(now: Date(), stillConnected: still)
                if still {
                    if generation == self.pairGeneration { self.lastFailure = "the \(name) are still connected to this Mac" }
                    self.emit(.info, "release: \(name) still connected after \(String(format: "%.1f", took)) s")
                } else {
                    if generation == self.pairGeneration { self.releasedAudio = (blue.address, Date()) }
                    if handoff { self.onAirPodsHandoffRelease?(true) }
                    if let peer = budsDestination { self.budsRelease = (peer, Date()) }
                    if generation == self.pairGeneration { self.lastFailure = nil }
                    self.emit(.release, "\(name) disconnected (\(reason)) in \(String(format: "%.1f", took)) s")
                }
            }
        }
    }

    /// Per-device volume profile: set the output volume when the earbuds arrive.
    private func applyVolume(mediaAddress: String?) {
        guard cfg.volumeEnabled else { return }
        let pct = min(100, max(0, cfg.volumePercent))
        if let mediaAddress {
            guard OutputRoute.matches(OutputRoute.defaultOutput, address: mediaAddress) else { return }
            OutputRoute.volume = Float(pct) / 100
            Log.write("volume profile: set selected AirPods to \(pct)%")
            return
        }
        DispatchQueue.global().async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "set volume output volume \(pct)"]
            try? p.run(); p.waitUntilExit()
            Log.write("volume profile: set to \(pct)%")
        }
    }

    func earbudsChanged() {
        earbudResumeAfter = .distantPast
        wearPlayback = nil
        lock.lock()
        verifiedBudsRelease = nil
        lock.unlock()
        pairGeneration += 1
        lastFailure = nil
        core.earbudsChanged()
        letGoAt = Date()
        budsRelease = nil
        stage(nil)
    }
    /// When EarHop last let the earbuds go or changed pairs: a loss of the earbuds right after it is real (OwnerFilter).
    private(set) var letGoAt = Date.distantPast
    /// When another device was last seen holding the earbuds (for the settle wait before a claim). Main thread writes.
    private var lastPeerOwnerAt = Date.distantPast
    private var lastMediaOwner: (peer: String, profile: String, at: Date)?
    func claimNow() {
        if let peer = handoffPeers().first(where: { $0.owner && $0.sameEarbuds && $0.pinned }) {
            emit(.info, "Earbuds are pinned on \(DeviceName.pretty(peer.name))")
            return
        }
        run(core.manualClaim(now: Date()))
    }

    func releaseNow() { cancelCallReturn(); run(core.manualRelease(now: Date())) }


    // MARK: tick

    /// Called four times a second on the main thread.
    func tick(playing: Bool, ear: EarReading, owner: Bool, inCall: Bool, focus: PlaybackFocus = PlaybackFocus()) {
        let names = Set(peerInfos().map { $0.name })
        for n in names.subtracting(knownPeers) { emit(.peer, "\(n) joined") }
        for n in knownPeers.subtracting(names) { emit(.peer, "\(n) went quiet") }
        knownPeers = names
        if let peer = ownerPeer(profile: cfg.earbuds) {
            lastPeerOwnerAt = Date()
            lastMediaOwner = (peer, cfg.earbuds, lastPeerOwnerAt)
        }

        // Off or paused: no automatic decisions at all, like the Android app (Take and Release still work).
        if autoOff != wasOff {
            wasOff = autoOff
            Log.write(autoOff ? "handoff: automatic switching \(cfg.autoSwitch ? "paused" : "off")" : "handoff: automatic switching on")
        }
        if autoOff || !cfg.liveMode { core.setPinned(false, eligible: false) }
        if autoOff { cancelCallReturn(); return }

        let now = Date()
        if cfg.liveMode, playing, owner, !inCall, now >= nextKasetSample {
            let sources = focus.callPlayers(AudioMonitor.outputApps() ?? [])
            if !sources.isEmpty, sources.allSatisfy({ $0 == "com.apple.WebKit.GPU" || $0 == MediaControl.kasetBundleIdentifier }) {
                nextKasetSample = now.addingTimeInterval(1.5)
                MediaControl.readKasetPlayback { [weak self] state in
                    self?.kasetPlayback = state.flatMap { $0.playing && $0.track != nil ? ($0, now) : nil }
                }
            } else {
                kasetPlayback = nil
            }
        }
        if cfg.liveMode, playing, owner, !inCall, callPlayback == nil, now >= nextBrowserSample {
            let sources = focus.callPlayers(AudioMonitor.outputApps() ?? [])
            if sources.count == 1, let app = sources.first, PlaybackFocus.browsers[app] != nil {
                nextBrowserSample = now.addingTimeInterval(2.5)
                let player = browserPlayback.flatMap { $0.state.app == app ? $0.state : nil } ?? PlaybackFocus.BrowserPlayback(app: app)
                player.sample { [weak self] found in
                    guard let self, self.callPlayback == nil else { return }
                    if found, self.browserPlayback?.state.app != app {
                        Log.write("media: exact browser video identified for post-call resume")
                    }
                    self.browserPlayback = found ? (player, now) : nil
                }
            } else {
                browserPlayback = nil
            }
        }
        let peers = handoffPeers()
        let gate = autoGate()
        returningFromCall = false
        if let recovery = callPlayback {
            if !cfg.liveMode || blue.address != recovery.pair ||
                MediaControl.pausedApps.isEmpty || !MediaControl.canResumeAfterAudioRouteChange(recovery.ticket) ||
                MediaControl.otherPlaybackSincePause() ||
                (callReturnDeadline.map { now >= $0 } ?? false) {
                cancelCallReturn()
            } else if !inCall, Self.peerCallEnded(recovery.peer, peers: peers, now: now) {
                if callReturnDeadline == nil { callReturnDeadline = now.addingTimeInterval(20) }
                let stereo = owner && BlueUtil.audioConnected(blue.address, stereoOutput: true, selectedOutput: true)
                if callReturnStereo.update(ready: stereo && core.pending == nil, now: ProcessInfo.processInfo.systemUptime,
                                           interval: Self.airPodsStereoConfirmation + Self.handoffPlaybackDelay) {
                    if !playing { resumeCallPlayback(recovery) }
                    cancelCallReturn()
                } else if !owner && gate == nil && !core.claimBlocked && !core.safeMode {
                    // Advertise the paused player's intent so the call device yields without playing on Mac speakers.
                    returningFromCall = true
                }
            } else {
                callReturnStereo = MediaRouteHold()
            }
        }

        if !owner || inCall || (onSpeaker && playing) { wearPlayback = nil }
        if mediaOutput == .other {
            if otherOutputSince == nil { otherOutputSince = now }
        } else {
            otherOutputSince = nil
        }
        latestPlaying = playing
        latestWear = ear
        latestCall = inCall
        let input = HandoffInput(now: now, playing: playing || returningFromCall, ear: ear, owner: owner, inCall: inCall,
                                 peers: peers, gate: gate, onSpeaker: onSpeaker, attention: attention,
                                 earbudOutput: earbudOutput, callReturn: returningFromCall || (callPlayback != nil && core.pending == .claim),
                                 allowMediaClaim: !confirmedOtherOutput,
                                 settlingMediaRoute: settlingMediaRoute, settlingWearReturn: now < earbudResumeAfter)
        let list = core.tick(input)
        if core.phase != lastPhase || !list.isEmpty {
            let acts = list.map { "\($0)" }.joined(separator: "; ")
            Log.write("sm: \(lastPhase?.rawValue ?? "start") -> \(core.phase.rawValue) \(core.describe(input, profile: cfg.earbuds))"
                + (acts.isEmpty ? "" : " actions=[\(acts)]"))
            lastPhase = core.phase
        }
        if core.holdReason != lastHold {
            if let h = core.holdReason { Log.write("hold: not taking the \(buds): \(h)") }
            lastHold = core.holdReason
        }
        if owner, lastFailure != nil, earbudOutput,
           BlueUtil.audioConnected(blue.address, stereoOutput: !inCall, selectedOutput: true) { lastFailure = nil }
        run(list, focus: focus)
    }
}
