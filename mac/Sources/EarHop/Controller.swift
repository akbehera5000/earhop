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
final class Controller {
    static let airPodsStereoConfirmation: TimeInterval = 0.95
    static let handoffPlaybackDelay: TimeInterval = 0.05

    struct Peer { var status: Status; var seenAt: Date; var lastPlayingAt: Date?; var playingSince: Date?; var via: String }
    struct PeerInfo: Identifiable, Equatable {
        let name: String; let playing: Bool; let ear: Ear; let owner: Bool; let call: Bool; let age: Int; let via: String
        var id: String { name }
    }

    var cfg: Config { didSet { core.settings = Controller.settings(cfg) } }
    var blue: BlueUtil
    var onEvent: ((HandoffEvent) -> Void)?
    var onSafeMode: ((Bool) -> Void)?
    /// Switching progress for the UI: a short stage name while a claim or release runs, nil otherwise.
    var onStage: ((HandoffStage?) -> Void)?
    /// Returns a reason when automatic claiming should hold off (quiet hours, wrong Wi-Fi). Manual actions ignore it.
    var autoGate: () -> String? = { nil }
    /// Runs on the main thread just before a disconnect, so the Galaxy Buds status channel does not hold the link open.
    var beforeRelease: (() -> Void)?
    var onAirPodsHandoffRelease: ((Bool) -> Void)?
    /// Automatic earbuds only: the other pair ("buds" or "airpods") and how to connect it, or nil.
    var otherPair: (() -> (profile: String, blue: BlueUtil)?)?
    /// The other pair connected instead: switch to it (main thread).
    var onPairSwitch: ((String) -> Void)?

    let core: HandoffCore
    private var peers: [String: Peer] = [:]
    /// Set by the app before each tick: speaker fallback has the sound on the Mac's speakers.
    var onSpeaker = false
    /// Set by the app before each tick: the user was active on this Mac in the last 30 s.
    var attention = false
    /// When a device's copies were last refused because they were far off its clock offset (for the status page).
    private(set) var clockRefused: [String: Date] = [:]
    private let lock = NSLock()
    private let actions = DispatchQueue(label: "earhop.actions")
    private var knownPeers = Set<String>()
    private var lastPhase: HandoffPhase?
    private var lastHold: String?
    private(set) var lastClaimKind: HandoffEvent.Kind?
    private var callPlayback: (peer: String, ticket: Int, pair: String, kasetPID: pid_t?)?
    var preservingPairForCall: Bool { callPlayback != nil }
    private var kasetPlayback: (pid: pid_t, seenAt: Date)?
    private var callReturnDeadline: Date?
    private var returningFromCall = false
    private var callReturnStereo = MediaRouteHold()
    private var automaticPlaybackTicket: Int?
    func advertisedPlaying(_ playing: Bool) -> Bool {
        let holdingPlayback = automaticPlaybackTicket.map { MediaControl.canResumeAfterAudioRouteChange($0) } ?? false
        return core.advertisedPlaying(playing || returningFromCall || holdingPlayback)
    }

    static func peerCallEnded(_ peer: String, peers: [HandoffPeer], now: Date) -> Bool {
        let fresh = peers.filter { now.timeIntervalSince($0.seenAt) < 5 }
        return fresh.contains { $0.name == peer } && !fresh.contains(where: { $0.call })
    }

    private func resumeCallPlayback(_ recovery: (peer: String, ticket: Int, pair: String, kasetPID: pid_t?)) {
        if MediaControl.resumeAfterCall(recovery.ticket, kasetPID: recovery.kasetPID, routeReady: { [weak self] in
            guard let self, !self.autoOff,
                  self.blue.address == recovery.pair, self.core.pending == nil,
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
        peers[s.dev] = Peer(status: s, seenAt: now, lastPlayingAt: last, playingSince: since, via: via)
    }

    func receivedAirPodsRelease(_ status: Status) -> Bool {
        receive(status, via: "handoff")
        lock.lock(); defer { lock.unlock() }
        guard let current = peers[status.dev]?.status else { return false }
        return !current.owner && current.ts == status.ts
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
                            owner: $0.status.owner, call: $0.status.call, age: Int(now.timeIntervalSince($0.seenAt)), via: $0.via) }
    }

    private func handoffPeers() -> [HandoffPeer] {
        lock.lock(); defer { lock.unlock() }
        return peers.values.map {
            HandoffPeer(name: $0.status.dev, playing: $0.status.playing, ear: $0.status.ear, owner: $0.status.owner,
                        call: $0.status.call, seenAt: $0.seenAt, playingSince: $0.playingSince, lastPlayingAt: $0.lastPlayingAt,
                        att: $0.status.att, sameEarbuds: $0.status.prof.isEmpty || $0.status.prof == cfg.earbuds)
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
        return peers.values.first {
            $0.status.owner && now.timeIntervalSince($0.seenAt) < maxAge &&
                (profile == nil || $0.status.prof == profile || (allowUnknownProfile && $0.status.prof.isEmpty))
        }?.status.dev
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

    private func run(_ list: [HandoffAction]) {
        for a in list {
            switch a {
            case .claim(let reason, let manual): performClaim(reason: reason, manual: manual)
            case .release(let reason): performRelease(reason: reason)
            case .pause(let why):
                if cfg.liveMode, why.hasPrefix("call on "),
                   let ticket = MediaControl.pauseForAudioRouteChange() {
                    let kasetPID = kasetPlayback.flatMap { Date().timeIntervalSince($0.seenAt) < 2 ? $0.pid : nil }
                    callPlayback = (String(why.dropFirst("call on ".count)), ticket, blue.address, kasetPID)
                    callReturnDeadline = nil
                    emit(.pause, "pause (\(why))")
                } else {
                    mediaKey("pause (\(why))", kind: .pause)
                }
            case .resume(let why): mediaKey("resume (\(why))", kind: .resume)
            case .info(let text): emit(.info, text)
            case .safeMode(let on): setSafe(on)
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
        guard cfg.liveMode else { emit(.claim, "would claim \(buds) (\(reason))", dry: true); return }
        guard blue.available else {
            _ = core.claimFinished(ok: false, manual: manual, failure: "no earbud address set", now: Date())
            emit(.info, "Claim skipped: connect the earbuds to this Mac once, then press Detect")
            return
        }
        let blue = self.blue
        let activeProfile = cfg.earbuds
        let automaticMedia = cfg.earbudsChoice == "auto" && reason == "playing here"
        let verifyConnection = cfg.fixedPair || returningFromCall || automaticMedia
        let settle = activeProfile == "buds" && verifyConnection ? 0.75 : (verifyConnection ? 1.0 : 1.5)
        let verifyStereo = verifyConnection && reason != "call here"
        let airPodsMedia = activeProfile == "airpods" && reason == "playing here"
        let budsMedia = activeProfile == "buds" && reason == "playing here"
        let restoreCallPlayback = (airPodsMedia || budsMedia) && returningFromCall
        let waits = cfg.isBuds ? 150 : 60 // checks every 0.1 s; Galaxy Buds can take longer to accept a connection
        let name = buds
        emit(.info, "claiming \(name) (\(reason))")
        let heldRecently = Date().timeIntervalSince(lastPeerOwnerAt) < 3
        // Keep the play request visible to the old owner while this player is paused for routing.
        let initialHold = automaticMedia && !restoreCallPlayback ? MediaControl.pauseForAudioRouteChange() : nil
        automaticPlaybackTicket = initialHold
        if !cfg.isBuds, !manual, ownerPeer(profile: activeProfile) != nil { onAirPodsHandoffRelease?(false) }
        actions.async {
            var ok = false
            var requestedConnection: BlueUtil?
            func superseded() -> Bool {
                DispatchQueue.main.sync {
                    let choice = self.cfg.earbudsChoice
                    return choice != "auto" && choice != activeProfile
                }
            }
            func holderNow() -> String? { self.ownerPeer(profile: activeProfile) }
            func ready() -> Bool {
                verifyStereo ? BlueUtil.audioConnected(blue.address, stereoOutput: true, selectedOutput: airPodsMedia || budsMedia) :
                    (blue.fastConnected() ?? false)
            }
            // Connecting while another device still holds the earbuds is slow and often fails, so give it up to 8 s to let go.
            let holder = manual ? nil : holderNow()
            if let holder {
                self.stage(.release, "Waiting for \(holder) to let go")
                var waited = 0.0
                // The Buds' Bluetooth link can appear before Mac stereo is usable.
                while waited < 8, !superseded(), holderNow() != nil, !(budsMedia ? ready() : (blue.fastConnected() ?? false)) {
                    Thread.sleep(forTimeInterval: 0.15)
                    waited += 0.15
                }
                Log.write("claim: waited \(String(format: "%.1f", waited)) s for \(holder) to let go")
            }
            var playbackHold = initialHold
            let pauseAirPodsBeforeSettle = playbackHold == nil && !superseded() && airPodsMedia && !restoreCallPlayback && (holderNow() == nil || ready())
            if pauseAirPodsBeforeSettle {
                playbackHold = DispatchQueue.main.sync {
                    AudioMonitor.isPlaying() ? MediaControl.pauseForAudioRouteChange() : nil
                }
            }
            // The earbuds need a moment to finish with the old device (its "let go" can come before their link is
            // down). Connecting at once skipped their connect chime and left the playing audio muffled (2026-11-30).
            // Also when its "let go" came just before this claim, or was missed: a device held them in the last 3 s.
            if !superseded(), !manual, holderNow() == nil, !ready(),
               holder != nil || heldRecently {
                self.stage(.settle, "Letting the \(name) settle")
                if airPodsMedia {
                    // The peer can report release before the AirPods finish tearing down their audio profiles.
                    let deadline = ProcessInfo.processInfo.systemUptime + 2.25
                    while ProcessInfo.processInfo.systemUptime < deadline, !superseded(), !ready() {
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                } else {
                    Thread.sleep(forTimeInterval: settle)
                }
            }
            let started = Date()
            for attempt in 1 ... 2 {
                if superseded() { break }
                if !verifyConnection, ready() { ok = true; break }
                if verifyConnection, !manual, holderNow() != nil, !ready() { break }
                self.stage(.connect, "Connecting here")
                if attempt == 1, playbackHold == nil, !restoreCallPlayback, budsMedia || (airPodsMedia && !pauseAirPodsBeforeSettle) {
                    playbackHold = DispatchQueue.main.sync {
                        AudioMonitor.isPlaying() ? MediaControl.pauseForAudioRouteChange() : nil
                    }
                }
                // First try inside the app; the second try uses blueutil when it is installed.
                var proc: Process?
                if !ready(), !airPodsMedia || !(blue.fastConnected() ?? false) {
                    requestedConnection = blue
                    if attempt == 2, blue.hasTool { proc = blue.startConnect() } else { blue.startConnectInApp() }
                }
                var consecutive = 0
                var routeHold = MediaRouteHold()
                let holdPlayback = playbackHold != nil || restoreCallPlayback
                let stereoPoll = airPodsMedia && holdPlayback ? Self.handoffPlaybackDelay : 0.1
                for i in 0 ..< (stereoPoll == 0.1 ? waits : waits * 2) {
                    if superseded() { break }
                    let confirmingBuds = budsMedia && holdPlayback && consecutive >= 6
                    Thread.sleep(forTimeInterval: confirmingBuds ? Self.handoffPlaybackDelay : stereoPoll)
                    if i == (stereoPoll == 0.1 ? 10 : 21) { self.stage(.confirm, verifyStereo ? "Confirming stereo output" : "Confirming connection") }
                    let routed = ready()
                    if airPodsMedia {
                        let interval = Self.airPodsStereoConfirmation +
                            (holdPlayback ? Self.handoffPlaybackDelay : 0)
                        if routeHold.update(ready: routed, now: ProcessInfo.processInfo.systemUptime, interval: interval) {
                            ok = true
                            break
                        }
                    } else {
                        consecutive = routed ? consecutive + 1 : 0
                        let confirmed = consecutive >= (verifyConnection ? 6 : 1)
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
                if attempt == 1 { self.emit(.info, "Claim did not connect, retrying once") }
            }
            // Automatic earbuds: the active pair did not come and nobody else holds any earbuds, so maybe you switched
            // pairs. Try the other pair once; if it connects, it becomes the active pair and the others follow it.
            var switchedTo: String?
            var selectedBlue = blue
            if !superseded(), !restoreCallPlayback, !ok, self.ownerPeer() == nil,
               !automaticMedia || !(blue.fastConnected() ?? false), let other = DispatchQueue.main.sync(execute: { self.otherPair?() }) {
                let otherName = other.profile == "buds" ? "Buds" : "AirPods"
                Log.write("claim: the \(name) did not connect and no device holds earbuds, trying the \(otherName) (Automatic)")
                self.stage(.connect, "Trying the \(otherName)")
                if automaticMedia, playbackHold == nil {
                    playbackHold = DispatchQueue.main.sync {
                        AudioMonitor.isPlaying() ? MediaControl.pauseForAudioRouteChange() : nil
                    }
                }
                other.blue.startConnectInApp()
                requestedConnection = other.blue
                var stereoHold = MediaRouteHold()
                let interval = (other.profile == "airpods" ? Self.airPodsStereoConfirmation : 0.5) +
                    (playbackHold == nil ? 0 : Self.handoffPlaybackDelay)
                for _ in 0 ..< (other.profile == "buds" ? 150 : 60) {
                    if superseded() { break }
                    Thread.sleep(forTimeInterval: 0.1)
                    let confirmed = automaticMedia
                        ? stereoHold.update(ready: BlueUtil.audioConnected(other.blue.address, stereoOutput: true, selectedOutput: true),
                                            now: ProcessInfo.processInfo.systemUptime, interval: interval)
                        : (other.blue.fastConnected() ?? false)
                    if confirmed {
                        ok = true
                        switchedTo = other.profile
                        selectedBlue = other.blue
                        break
                    }
                }
                Log.write(ok ? "claim: the \(otherName) connected, using them from now on" : "claim: the \(otherName) did not connect either")
            }
            let cancelled = superseded()
            if cancelled, let requestedConnection {
                let selected = DispatchQueue.main.sync { self.cfg.earbudsChoice }
                let selectedAddress = DispatchQueue.main.sync { selected == "buds" ? self.cfg.budsAddress : self.cfg.airpodsAddress }
                if requestedConnection.address != selectedAddress { requestedConnection.disconnect() }
            }
            let stillHeld = holderNow()
            DispatchQueue.main.async {
                self.automaticPlaybackTicket = nil
                self.stage(nil)
                if cancelled {
                    self.core.claimCancelled()
                    if let playbackHold, !OutputRoute.matches(OutputRoute.defaultOutput, address: blue.address) {
                        _ = MediaControl.resumeAfterAudioRouteChange(playbackHold)
                    }
                    return
                }
                let success = ok && (!(airPodsMedia || budsMedia) ||
                    BlueUtil.audioConnected(selectedBlue.address, stereoOutput: true, selectedOutput: true))
                if success {
                    Log.write("claim: \(airPodsMedia || budsMedia ? "stereo confirmed" : "link up") \(String(format: "%.1f", Date().timeIntervalSince(started))) s after connect started")
                }
                let failure: String?
                if success { failure = nil }
                else if (airPodsMedia || budsMedia) && (blue.fastConnected() ?? false) {
                    failure = AudioMonitor.inputIsRunning(on: blue.address)
                        ? "The \(name) microphone is in use. End microphone use for stereo playback."
                        : "\(name) connected, but the Mac’s stereo output did not settle"
                } else {
                    failure = stillHeld.map { "\($0) is still connected to the \(name)" }
                        ?? "the \(name) did not accept the connection. Connect them from Bluetooth settings"
                }
                self.lastFailure = failure
                if success, let p = switchedTo { self.onPairSwitch?(p) }
                self.run(self.core.claimFinished(ok: success, manual: manual, failure: failure, now: Date()))
                let selectedProfile = switchedTo ?? activeProfile
                let selectedName = switchedTo == nil ? name : (selectedProfile == "buds" ? "Buds" : "AirPods")
                if success { self.applyVolume(mediaAddress: (airPodsMedia || budsMedia) && selectedProfile == "airpods" ? selectedBlue.address : nil) }
                let canRestorePlayback = success || (!automaticMedia && !budsMedia &&
                    !OutputRoute.matches(OutputRoute.defaultOutput, address: blue.address))
                if restoreCallPlayback, success, !self.autoOff,
                   let recovery = self.callPlayback, recovery.pair == blue.address,
                   !MediaControl.pausedApps.isEmpty,
                   Self.peerCallEnded(recovery.peer, peers: self.handoffPeers(), now: Date()) {
                    self.resumeCallPlayback(recovery)
                    self.cancelCallReturn()
                }
                if let playbackHold, canRestorePlayback, MediaControl.resumeAfterAudioRouteChange(playbackHold), success {
                    Log.write("media: resumed after \(selectedName) stereo settled")
                }
                if success {
                    if (airPodsMedia || budsMedia) && selectedProfile == "airpods" { self.lastAirPodsMediaClaim = Date() }
                    self.lastClaimKind = .claim
                    self.emit(.claim, "\(selectedName) connected (\(reason))")
                }
            }
        }
    }

    private func performRelease(reason: String) {
        guard cfg.liveMode else { emit(.release, "would release \(buds) (\(reason))", dry: true); return }
        guard blue.available else { core.releaseFinished(now: Date()); return }
        beforeRelease?()
        letGoAt = Date()
        let blue = self.blue
        let name = buds
        let handoff = !cfg.isBuds && reason != "manual" && reason != "out of ears"
        if handoff { onAirPodsHandoffRelease?(false) }
        stage(.release, "Releasing \(name)")
        actions.async {
            let started = Date()
            blue.disconnect()
            Thread.sleep(forTimeInterval: 0.3)
            let took = Date().timeIntervalSince(started)
            let still = blue.fastConnected() ?? blue.isConnected()
            DispatchQueue.main.async {
                self.stage(nil)
                self.core.releaseFinished(now: Date())
                self.lastClaimKind = .release
                if still {
                    self.lastFailure = "the \(name) are still connected to this Mac"
                    self.emit(.info, "release: \(name) still connected after \(String(format: "%.1f", took)) s")
                } else {
                    if handoff { self.onAirPodsHandoffRelease?(true) }
                    self.lastFailure = nil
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

    func earbudsChanged() { core.earbudsChanged(); letGoAt = Date() }
    /// When EarHop last let the earbuds go or changed pairs: a loss of the earbuds right after it is real (OwnerFilter).
    private(set) var letGoAt = Date.distantPast
    /// When another device was last seen holding the earbuds (for the settle wait before a claim). Main thread writes.
    private var lastPeerOwnerAt = Date.distantPast
    func claimNow() { run(core.manualClaim(now: Date())) }
    func releaseNow() { cancelCallReturn(); run(core.manualRelease(now: Date())) }

    func undoLast() {
        switch lastClaimKind {
        case .claim: releaseNow()
        case .release: claimNow()
        default: break
        }
    }

    // MARK: tick

    /// Called four times a second on the main thread.
    func tick(playing: Bool, ear: EarReading, owner: Bool, inCall: Bool) {
        let names = Set(peerInfos().map { $0.name })
        for n in names.subtracting(knownPeers) { emit(.peer, "\(n) joined") }
        for n in knownPeers.subtracting(names) { emit(.peer, "\(n) went quiet") }
        knownPeers = names
        if ownerPeer(profile: cfg.earbuds) != nil { lastPeerOwnerAt = Date() }

        // Off or paused: no automatic decisions at all, like the Android app (Take and Release still work).
        if autoOff != wasOff {
            wasOff = autoOff
            Log.write(autoOff ? "handoff: automatic switching \(cfg.autoSwitch ? "paused" : "off")" : "handoff: automatic switching on")
        }
        if autoOff { cancelCallReturn(); return }

        let now = Date()
        if playing, owner, !inCall,
           let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier == MediaControl.kasetBundleIdentifier {
            let sources = SoundFilter.fixedPairPlayback(AudioMonitor.outputApps() ?? [])
            if !sources.isEmpty, sources.allSatisfy({ $0 == "com.apple.WebKit.GPU" || $0 == MediaControl.kasetBundleIdentifier }) {
                kasetPlayback = (front.processIdentifier, now)
            }
        }
        let peers = handoffPeers()
        let gate = autoGate()
        returningFromCall = false
        if let recovery = callPlayback {
            if !cfg.liveMode || blue.address != recovery.pair ||
                MediaControl.pausedApps.isEmpty || !MediaControl.canResumeAfterAudioRouteChange(recovery.ticket) ||
                (callReturnDeadline.map { now >= $0 } ?? false) {
                cancelCallReturn()
            } else if !inCall, Self.peerCallEnded(recovery.peer, peers: peers, now: now) {
                if callReturnDeadline == nil { callReturnDeadline = now.addingTimeInterval(20) }
                let stereo = owner && BlueUtil.audioConnected(blue.address, stereoOutput: true, selectedOutput: true)
                if callReturnStereo.update(ready: stereo && core.pending == nil, now: ProcessInfo.processInfo.systemUptime,
                                           interval: Self.airPodsStereoConfirmation + Self.handoffPlaybackDelay) {
                    if !playing { resumeCallPlayback(recovery) }
                    cancelCallReturn()
                } else if !owner && gate == nil && !core.claimBlocked && !core.safeMode && ear.ear != .none {
                    // Advertise the paused player's intent so the call device yields without playing on Mac speakers.
                    returningFromCall = true
                }
            } else {
                callReturnStereo = MediaRouteHold()
            }
        }

        let input = HandoffInput(now: now, playing: playing || returningFromCall, ear: ear, owner: owner, inCall: inCall,
                                 peers: peers, gate: gate, onSpeaker: onSpeaker, attention: attention)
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
        if owner { lastFailure = nil }
        run(list)
    }
}
