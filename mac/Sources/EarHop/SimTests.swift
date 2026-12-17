import Foundation

/// A deterministic simulator for HandoffCore: several devices, one pair of earbuds, a fake clock.
/// It models what made real handoffs fail: the Mac's Play/Pause key is a toggle, audio output looks busy for a
/// moment after a pause, disconnects can be slow, and a connect fails while another device still holds the earbuds.
final class HandoffSim {
    final class Dev {
        let name: String
        let core: HandoffCore
        var toggleKeys: Bool
        var playerOn = false
        var staleUntil = Date.distantPast
        var stuckPlaying = false
        /// A player that ignores EarHop's pause (the audio carries on, on the speakers once the earbuds are gone).
        var ignoresPause = false
        /// While audio moves from the earbuds to the speakers the output drops for a moment, then starts again.
        var dropUntil = Date.distantPast
        var ear = EarReading(ear: .both, source: "sim", confidence: .high)
        var inCall = false
        var gate: String?
        var online = true
        var pauses = 0, resumes = 0, claims = 0, releases = 0
        var speakerSeconds = 0.0
        var seen: [String: (since: Date?, last: Date?)] = [:]
        init(_ name: String, toggle: Bool, settings: HandoffSettings) { self.name = name; toggleKeys = toggle; core = HandoffCore(settings: settings) }
    }

    var now = Date(timeIntervalSince1970: 1_700_000_000)
    var holder: String?
    var devs: [Dev] = []
    /// Real switches took 4 to 12 s to connect (2026-11-08 logs); the timelines also run with 7 s (fix 6).
    static var defaultConnect = 1.5
    static var defaultDisconnect = 0.5
    var connectLatency = HandoffSim.defaultConnect
    var disconnectLatency = HandoffSim.defaultDisconnect
    /// The earbuds reconnect by themselves to this device 0.5 s after the next release (once), as Galaxy Buds do.
    var strayTo: String?
    private var timers: [(at: Date, run: () -> Void)] = []

    func add(_ name: String, toggle: Bool = false, _ tweak: (inout HandoffSettings) -> Void = { _ in }) -> Dev {
        var s = HandoffSettings()
        s.deviceName = name
        tweak(&s)
        let d = Dev(name, toggle: toggle, settings: s)
        devs.append(d)
        return d
    }

    private var lastHolder: String?

    func playing(_ d: Dev) -> Bool {
        if now < d.dropUntil { return false }
        return d.stuckPlaying || d.playerOn || now < d.staleUntil
    }

    private func stop(_ d: Dev) { if d.playerOn { d.playerOn = false; d.staleUntil = now.addingTimeInterval(2) } }

    func userPlay(_ d: Dev) { d.playerOn = true }
    func userPause(_ d: Dev) { stop(d) }

    private func after(_ s: Double, _ f: @escaping () -> Void) { timers.append((now.addingTimeInterval(s), f)) }

    private func apply(_ d: Dev, _ actions: [HandoffAction]) {
        for a in actions {
            switch a {
            case .pause:
                d.pauses += 1
                if d.ignoresPause { continue }
                if d.toggleKeys && !d.playerOn { d.playerOn = true } else { stop(d) }
            case .resume:
                d.resumes += 1
                if d.toggleKeys && d.playerOn { stop(d) } else { d.playerOn = true }
            case .claim(_, let manual):
                d.claims += 1
                let start = now
                // Like the app: wait up to 8 s for the holder to let go, then connect.
                func attempt() {
                    let holderOnline = devs.first { $0.name == self.holder }?.online ?? false
                    if holder == nil || holder == d.name || !holderOnline || now.timeIntervalSince(start) >= 8 || manual {
                        after(connectLatency) {
                            let ok = self.holder == nil || self.holder == d.name
                            if ok { self.holder = d.name }
                            self.apply(d, d.core.claimFinished(ok: ok, manual: manual, failure: ok ? nil : "held", now: self.now))
                        }
                    } else { after(0.25, attempt) }
                }
                attempt()
            case .release:
                d.releases += 1
                after(disconnectLatency) {
                    if self.holder == d.name {
                        self.holder = nil
                        if let s = self.strayTo {
                            self.strayTo = nil
                            self.after(0.5) { if self.holder == nil { self.holder = s } }
                        }
                    }
                    d.core.releaseFinished(now: self.now)
                }
            case .info, .safeMode: break
            }
        }
    }

    func step() {
        let due = timers.filter { $0.at <= now }
        timers.removeAll { $0.at <= now }
        due.forEach { $0.run() }
        if holder != lastHolder, let old = devs.first(where: { $0.name == lastHolder }), old.playerOn {
            old.dropUntil = now.addingTimeInterval(0.75)
        }
        lastHolder = holder
        let statuses = devs.map { (d: $0, playing: $0.core.advertisedPlaying(playing($0)), owner: holder == $0.name) }
        for d in devs where d.online {
            var peers: [HandoffPeer] = []
            for s in statuses where s.d !== d && s.d.online {
                var rec = d.seen[s.d.name] ?? (nil, nil)
                if s.playing { rec.last = now; if rec.since == nil { rec.since = now } } else { rec.since = nil }
                d.seen[s.d.name] = rec
                peers.append(HandoffPeer(name: s.d.name, playing: s.playing, ear: s.d.ear.ear, owner: s.owner, call: s.d.inCall,
                                         seenAt: now, playingSince: rec.since, lastPlayingAt: rec.last))
            }
            let input = HandoffInput(now: now, playing: playing(d), ear: d.ear, owner: holder == d.name, inCall: d.inCall, peers: peers, gate: d.gate)
            apply(d, d.core.tick(input))
            if d.playerOn && holder != d.name { d.speakerSeconds += 0.25 }
        }
        now = now.addingTimeInterval(0.25)
    }

    func run(_ seconds: Double) { for _ in 0 ..< Int(seconds * 4) { step() } }
}

/// The handoff timelines from the integration brief, replayed without hardware.
func runHandoffSimTests(_ check: (String, Bool) -> Void) {
    do {
        let now = Date()
        let worn = EarReading(ear: .both, source: "sim", confidence: .high)
        let phone = HandoffPeer(name: "phone", playing: false, ear: .both, owner: true, call: false, seenAt: now)
        var tab = phone
        tab.name = "tab"
        tab.ear = .one
        func requests(_ peers: [HandoffPeer]) -> Bool {
            let core = HandoffCore(settings: HandoffSettings())
            let local = OwnerFilter.localAudio(outputPresent: true, selected: false, peerOwns: true, protected: false)
            for second in 0...3 {
                _ = core.tick(.init(now: now + Double(second), playing: true, ear: .unknown, owner: local,
                    inCall: false, peers: peers, gate: nil, earbudOutput: false))
            }
            return core.pending == .claim && core.advertisedPlaying(core.holdingMediaIntent)
        }
        let interrupted = HandoffCore(settings: HandoffSettings())
        let requester = HandoffPeer(name: "tab", playing: true, ear: .unknown, owner: false,
                                    call: false, seenAt: now + 3, playingSince: now + 3)
        func stream(_ offset: Double, _ playing: Bool) -> [HandoffAction] {
            interrupted.tick(.init(now: now + offset, playing: playing, ear: worn, owner: true,
                                   inCall: false, peers: offset < 3 ? [] : [requester], gate: nil))
        }
        _ = stream(0, true)
        _ = stream(1.5, true)
        _ = stream(3, true)
        _ = stream(3.5, false)
        _ = stream(4.75, true)
        check("a brief owner stream gap cannot defeat an incoming request", interrupted.pending == .release)
        check("a stale link cannot swallow a worn phone request", requests([phone]))
        check("two worn reports still allow the handoff", requests([phone, tab]))
        tab.ear = .none
        check("contradictory wear cannot authorize a switch", !requests([phone, tab]))
        tab.sameEarbuds = false
        tab.playing = true
        check("the other pair cannot hold this request", requests([phone, tab]))
        check("Bluetooth alone cannot announce ownership after wake",
              !OwnerFilter.localAudio(outputPresent: false, selected: false, peerOwns: false, protected: false))
        var speaker = SpeakerPolicy()
        func recover(_ offset: Double, _ output: MediaOutput) -> SpeakerPolicy.Action? {
            speaker.update(now: now + offset, enabled: true, owner: true, ear: worn, output: output,
                           call: false, recoverPlayback: true)
        }
        check("repair initial speaker only after wear settles", recover(0, .speaker) == nil && recover(1, .speaker) == .toEarbuds)
        speaker = SpeakerPolicy()
        check("respect a later speaker selection", recover(0, .earbuds) == nil && recover(2, .speaker) == nil)
    }
    do {
        let start = Date()
        let out = EarReading(ear: .none, source: "sim", confidence: .high)
        let core = HandoffCore(settings: HandoffSettings())
        func tick(_ elapsed: Double, owner: Bool) -> [HandoffAction] {
            core.tick(.init(now: start + elapsed, playing: false, ear: out, owner: owner,
                            inCall: false, peers: [], gate: nil))
        }
        _ = tick(0, owner: true)
        check("unworn idle link releases after the full dwell", tick(121, owner: true).contains(.release(reason: "out of ears")))
        core.releaseFinished(now: start + 122)
        _ = tick(122, owner: false)
        _ = tick(123, owner: true)
        check("quick idle reconnect does not repeat the release", tick(128, owner: true).isEmpty)
        check("unworn reconnected link still releases after the dwell", tick(244, owner: true).contains(.release(reason: "out of ears")))
    }
    check("provisional other output does not cancel a pending Mac claim", !MediaOutput.other.blocksHandoff(settling: true, stableFor: 0.25))
    check("confirmed new output cancels the Mac claim", MediaOutput.other.blocksHandoff(settling: true, stableFor: 0.5))
    check("a selected external output prevents a new claim", MediaOutput.other.blocksHandoff(settling: false, stableFor: 0))
    check("a disappearing Core Audio endpoint cannot cancel a claim", !MediaOutput.unknown.blocksHandoff(settling: true, stableFor: 1))
    check("a verified release shortens settle even when it arrives late",
          Controller.airPodsReleaseDelay(verified: true, reported: true) <
          Controller.airPodsReleaseDelay(verified: false, reported: true))
    for kind in ["hello", "batt", "vol", "airpods-route", "airpods-case", "settings", EarbudSelection.kind] {
        let both = ClipRoute.plan(kind: kind, size: 256, mode: "both", wanted: ["tab", "phone"], ble: ["tab", "phone"], wifi: ["phone"], maxBle: 1024)
        let offline = ClipRoute.plan(kind: kind, size: 256, mode: "ble", wanted: ["tab"], ble: ["tab"], wifi: ["tab"], maxBle: 1024)
        check("one initial link for \(kind), with offline Bluetooth", both.ble == ["tab"] && both.wifi == ["phone"] && offline.ble == ["tab"] && offline.wifi.isEmpty)
    }
    check("a fresh owner release is faster than losing contact",
          Controller.airPodsReleaseDelay(verified: false, reported: true) <
          Controller.airPodsReleaseDelay(verified: false, reported: false))
    check("only pending status connections yield to clipboard traffic",
          ClipRoute.shouldYield(active: "airpods-route", stage: "connecting", waiting: "text") &&
          ClipRoute.shouldYield(active: "batt", stage: "connecting", waiting: "ack") &&
          !ClipRoute.shouldYield(active: "batt", stage: "writing", waiting: "ack") &&
          !ClipRoute.shouldYield(active: "airpods-release", stage: "connecting", waiting: "text") &&
          !ClipRoute.shouldYield(active: "batt", stage: "connecting", waiting: "vol"))
    check("short retries for releases, text and receipts only",
          ClipRoute.retryDelay("airpods-release") == 0.35 && ClipRoute.retryDelay("buds-release") == 0.35 &&
          ClipRoute.retryDelay("airpods-case") == 1.5 && ["text", "ack", "clip-stale"].allSatisfy { ClipRoute.textTraffic($0) && ClipRoute.retryDelay($0) == 0.35 })
    check("repeat the start of a playback request but never a playing owner",
          BleLink.startsRequest(playing: true, owner: false, wasRequesting: false) &&
          !BleLink.startsRequest(playing: true, owner: true, wasRequesting: false) &&
          !BleLink.startsRequest(playing: true, owner: false, wasRequesting: true) &&
          !BleLink.startsRequest(playing: false, owner: false, wasRequesting: false))
    check("periodic battery and art can coalesce while clipboard and release frames remain distinct",
          ClipRoute.replaceable("batt") && ClipRoute.replaceable(BudsPresentation.kind) &&
          !ClipRoute.replaceable("text") && !ClipRoute.replaceable("airpods-release"))
    do {
        var config = Config(secret: "test")
        config.liveMode = true
        let settings = Controller.settings(config)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let out = EarReading(ear: .none, source: "sim", confidence: .high)
        var taking = HandoffCore(settings: settings)
        func take(_ elapsed: Double, ear: EarReading = .unknown, playing: Bool = true,
                  allowMedia: Bool = true, ownerWear: Ear = .unknown) -> [HandoffAction] {
            let peer = HandoffPeer(name: "phone", playing: false, ear: ownerWear, owner: true,
                                   call: false, seenAt: start + elapsed)
            return taking.tick(.init(now: start + elapsed, playing: playing, ear: ear, owner: false,
                                     inCall: false, peers: [peer], gate: nil, allowMediaClaim: allowMedia,
                                     settlingMediaRoute: true))
        }
        _ = take(0)
        check("Mac respects a different output", take(2, allowMedia: false).isEmpty)
        check("unworn or unknown earbuds leave new playback on its current output",
              take(2.5, ownerWear: .none).isEmpty && !taking.mediaReady && take(2.75).isEmpty)
        check("Mac requests the pair after the owner reports wear",
              take(3, ear: out, ownerWear: .one).contains(.claim(reason: "playing here", manual: false)))
        _ = take(5.75, playing: false)
        check("Mac keeps the pending request during a brief playback gap", taking.holdingMediaIntent)
        _ = take(7, playing: false)
        check("Mac withdraws the request after playback stops", taking.cancelMediaClaim && !taking.holdingMediaIntent)
        taking = HandoffCore(settings: settings)
        _ = take(0, ownerWear: .both)
        _ = take(2, ownerWear: .both)
        _ = take(3, ownerWear: .none)
        check("a confirmed removal cancels a Mac takeover", taking.cancelMediaClaim && !taking.holdingMediaIntent)


        let returning = HandoffCore(settings: settings)
        let callReturn = HandoffInput(now: start, playing: true, ear: out, owner: false,
                                      inCall: false, peers: [], gate: nil, callReturn: true)
        _ = returning.tick(callReturn)
        check("Mac call return still waits for wear", !returning.mediaReady)
        let worn = EarReading(ear: .both, source: "sim", confidence: .high)
        func returnTick(_ elapsed: Double, owner: Bool) -> [HandoffAction] {
            returning.tick(.init(now: start + elapsed, playing: !owner, ear: worn, owner: owner,
                                 inCall: false, peers: [], gate: nil, earbudOutput: owner, callReturn: true))
        }
        _ = returnTick(1, owner: false)
        _ = returnTick(2, owner: false)
        check("post-call reconnect pending", returning.pending == .claim)
        _ = returnTick(4, owner: true)
        check("paused video can wait for stereo", !returning.cancelMediaClaim)
        let dropped = returnTick(4.25, owner: false)
        check("partial reconnect preserves interrupted video", !returning.claimBlocked &&
              !dropped.contains(.pause(reason: "lost the earbuds")))
    }
    do {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let core = HandoffCore(settings: HandoffSettings())
        func tick(_ elapsed: TimeInterval, owns: Bool, tabOwns: Bool, wear: Ear = .both) -> [HandoffAction] {
            let now = start + elapsed
            let peers = [
                HandoffPeer(name: "tab", playing: false, ear: .both, owner: tabOwns, call: false, seenAt: now),
                HandoffPeer(name: "phone", playing: true, ear: .unknown, owner: false, call: false, seenAt: now,
                            playingSince: start, lastPlayingAt: now)
            ]
            return core.tick(.init(now: now, playing: false, ear: .init(ear: wear, source: "sim", confidence: .high),
                                   owner: owns, inCall: false, peers: peers, gate: nil))
        }
        _ = core.manualClaim(now: start - 25)
        _ = core.claimFinished(ok: true, manual: true, failure: nil, now: start - 22)
        _ = core.manualRelease(now: start - 17)
        core.releaseFinished(now: start - 16)
        _ = tick(0.5, owns: false, tabOwns: true)
        check("Mac waits for the earlier holder's release", tick(1.8, owns: true, tabOwns: true).isEmpty)
        check("Mac still requires wear when the release arrives late",
              tick(2.05, owns: true, tabOwns: false, wear: .none).isEmpty)
        check("Mac yields an unsolicited reconnect when the old release arrives late",
              tick(2.3, owns: true, tabOwns: false) ==
              [.release(reason: "the earbuds came here by themselves while phone was taking them")])
    }
    do {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var settings = HandoffSettings()
        settings.live = true
        settings.pauseOnWearChange = true
        settings.minPlay = 1
        for request in [false, true] {
            let core = HandoffCore(settings: settings)
            func tick(_ elapsed: TimeInterval, _ wear: Ear, _ playing: Bool, _ since: Date? = nil) -> [HandoffAction] {
                let now = start + elapsed
                let peer = HandoffPeer(name: "tab", playing: since != nil, ear: .unknown, owner: false,
                                       call: false, seenAt: now, playingSince: since, lastPlayingAt: since)
                return core.tick(.init(now: now, playing: playing, ear: .init(ear: wear, source: "sim", confidence: .high),
                                       owner: true, inCall: false, peers: [peer], gate: nil))
            }
            _ = tick(0, .both, true)
            _ = tick(1, .none, true)
            _ = tick(6, .none, false)
            check("Mac defers wear resume briefly for a reachable peer", tick(8, .both, false).isEmpty)
            let since = request ? start + 9.2 : nil
            check("Mac does not resume before the peer intent settles", tick(9.2, .both, false, since).isEmpty)
            let actions = tick(10.5, .both, false, since)
            check("Mac yields to the peer or resumes if nobody requested the pair",
                  request ? actions == [.release(reason: "tab is playing")]
                          : actions == [.resume(reason: "earbuds back in (both/sim/high)")])
        }
    }
    do {
        let w = HandoffSim()
        let mac = w.add("mac"), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(4)
        phone.ear = EarReading(ear: .none, source: "sim", confidence: .high)
        w.userPlay(phone); w.run(1.5)
        check("owner worn overrides receiving device out", mac.releases == 1 && phone.claims == 1)
    }
    do {
        let w = HandoffSim()
        let phone = w.add("phone"), tab = w.add("tab")
        w.holder = "phone"; phone.ear = .unknown; w.userPlay(phone); w.run(4)
        w.userPlay(tab); w.run(15)
        check("owner unknown blocks a device requesting the earbuds", w.holder == "phone" && tab.claims == 0)
        phone.ear = EarReading(ear: .one, source: "sim", confidence: .high)
        w.run(15)
        check("the same playback request can take the earbuds after insertion", w.holder == "tab" && tab.claims == 1)
    }
    do {
        let w = HandoffSim()
        let mac = w.add("mac"), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        mac.core.setPinned(true, eligible: true)
        mac.ear = EarReading(ear: .one, source: "sim", confidence: .high)
        w.run(1)
        mac.ear = EarReading(ear: .both, source: "sim", confidence: .high)
        w.run(1)
        check("pin preserves wear pause and resume", mac.pauses == 1 && mac.resumes == 1)
        w.userPlay(phone); w.run(3)
        check("pin holds automatic playback releases", w.holder == "mac" && mac.releases == 0)
        phone.inCall = true; w.run(15)
        check("remote call leaves a pinned owner and its playback alone", w.holder == "mac" && mac.core.pinned && mac.releases == 0)
        mac.core.setPinned(false, eligible: true)
        w.run(15)
        check("call gets the earbuds after unpinning", w.holder == "phone")
        phone.core.setPinned(true, eligible: true)
        check("manual Release clears pin immediately", !phone.core.manualRelease(now: w.now).isEmpty && !phone.core.pinned)
        phone.core.releaseFinished(now: w.now)
        check("failed manual Release does not re-pin", !phone.core.pinned)
        phone.core.setPinned(true, eligible: true)
        w.holder = nil; w.run(1)
        check("ownership loss clears pin", !phone.core.pinned)
        mac.core.setPinned(true, eligible: true)
        mac.core.earbudsChanged()
        check("changing pairs clears pin", !mac.core.pinned)
    }
    do {
        let core = HandoffCore(settings: HandoffSettings())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func actions(at seconds: Double, call: Bool = true, heard: Bool = true) -> [HandoffAction] {
            let at = now.addingTimeInterval(seconds)
            let peer = HandoffPeer(name: "phone", playing: false, ear: .both, owner: false,
                                   call: call, seenAt: at, playingSince: nil, lastPlayingAt: nil)
            return core.tick(HandoffInput(now: at, playing: true, ear: .init(ear: .both, source: "sim", confidence: .high), owner: true,
                                          inCall: false, peers: heard ? [peer] : [], gate: nil))
        }
        func releases(_ actions: [HandoffAction]) -> Bool {
            actions.contains { if case .release = $0 { return true }; return false }
        }
        check("first call release is immediate", releases(actions(at: 0)))
        core.releaseFinished(now: now.addingTimeInterval(0.5), stillConnected: true)
        check("call release retries once the retry delay elapses", !releases(actions(at: 1)) && releases(actions(at: 1.5)))
        core.releaseFinished(now: now.addingTimeInterval(2), stillConnected: true)
        check("call release retries a second time", releases(actions(at: 3)))
        core.releaseFinished(now: now.addingTimeInterval(3.5), stillConnected: true)
        check("call retry budget is bounded", !releases(actions(at: 5)))
        _ = actions(at: 11, heard: false)
        check("a Bluetooth gap does not reset call release attempts", !releases(actions(at: 12)))
        _ = actions(at: 13, call: false)
        check("a new call gets a fresh retry budget", releases(actions(at: 14)))
    }
    do {
        let core = HandoffCore(settings: HandoffSettings())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func actions(after seconds: Double, calling: Bool) -> [HandoffAction] {
            let at = now.addingTimeInterval(seconds)
            let peer = HandoffPeer(name: "phone", playing: false, ear: .both, owner: true,
                                   call: false, seenAt: at, pinned: true)
            return core.tick(HandoffInput(now: at, playing: true, ear: .init(ear: .both, source: "sim", confidence: .high),
                                          owner: false, inCall: calling, peers: [peer], gate: nil))
        }
        _ = actions(after: 0, calling: false)
        check("peer pin blocks automatic playback claim", actions(after: 3, calling: false).isEmpty)
        check("peer pin blocks a local priority call", actions(after: 4, calling: true).isEmpty)
        check("native disconnect beats stale audio enumeration only away from the selected buds",
              BlueUtil.releaseConfirmed(nativeDisconnected: true, selectedOutput: false) &&
              !BlueUtil.releaseConfirmed(nativeDisconnected: true, selectedOutput: true) &&
              !BlueUtil.releaseConfirmed(nativeDisconnected: false, selectedOutput: false))
        let clock: Int64 = 1_700_000_000_000
        check("expired and future pin announcements are rejected",
              pinLeaseValid(stamp: clock, now: clock) && !pinLeaseValid(stamp: clock - 12_000, now: clock) &&
              !pinLeaseValid(stamp: clock + 2_001, now: clock))
        let settings = ClipRoute.plan(kind: "settings", size: 256, mode: "both", wanted: ["phone"], ble: ["phone"], wifi: ["phone"], maxBle: 1024)
        check("settings use Wi-Fi first in Both mode", settings.ble.isEmpty && settings.wifi == ["phone"])
    }
    // 1. Mac owns and plays, the phone starts playing.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        w.userPlay(phone); w.run(15)
        check("sim1 phone gets the earbuds", w.holder == "phone")
        check("sim1 mac paused exactly once", mac.pauses == 1 && !mac.playerOn)
        check("sim1 no mac speaker playback", mac.speakerSeconds < 1)
        w.userPause(phone); w.run(30)
        check("sim1 earbuds stay on the phone after its pause", w.holder == "phone" && mac.claims == 0)
    }
    // 2. Phone owns and plays, the Mac starts playing.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "phone"; w.userPlay(phone); w.run(5)
        w.userPlay(mac); w.run(15)
        check("sim2 mac gets the earbuds", w.holder == "mac")
        check("sim2 phone paused", phone.pauses == 1 && !phone.playerOn)
        check("sim2 mac still playing", mac.playerOn)
    }
    // 3. The owner pauses and another device starts within two seconds. The Mac still looks busy for a moment, so
    // EarHop sends a pause; with explicit Pause commands (the default on the Mac) that is harmless.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: false), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        w.userPause(mac); w.run(1); w.userPlay(phone); w.run(15)
        check("sim3 phone gets the earbuds", w.holder == "phone")
        check("sim3 mac stays paused", !mac.playerOn && mac.speakerSeconds < 1)
    }
    // 4. The old owner keeps reporting playing (an app holds audio focus).
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "phone"; w.userPlay(phone); w.run(5)
        phone.stuckPlaying = true
        w.userPlay(mac); w.run(15)
        check("sim4 mac gets the earbuds despite the stuck phone", w.holder == "mac")
        w.run(60)
        check("sim4 stuck phone never takes them back", w.holder == "mac" && phone.claims == 0)
    }
    // 5 and 6. Bluetooth disconnect takes 7 s; the new claim starts while the old owner is still connected.
    do {
        let w = HandoffSim()
        w.disconnectLatency = 7
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        w.userPlay(phone); w.run(25)
        check("sim5 slow disconnect still hands over", w.holder == "phone")
        check("sim5 no failed claim on the phone", phone.core.failures == 0 && !phone.core.safeMode)
        check("sim5 mac paused once", mac.pauses == 1 && !mac.playerOn)
    }
    // 7. The holder disappears from the network and never lets go: the claim must not loop.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "mac"; mac.online = false
        w.userPlay(phone); w.run(90)
        check("sim7 failed claim does not repeat during speaker playback", phone.claims == 1)
        _ = phone.core.manualClaim(now: w.now)
        check("sim7 manual take still allowed after automatic failure", phone.core.pending == .claim)
    }
    // 7b. Safe mode ends by itself after two minutes (the earbuds were only in the case), so switching resumes.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone") { $0.safeModeAfter = 1 }
        w.holder = "mac"; mac.online = false
        w.userPlay(phone); w.run(90)
        check("sim7b in safe mode first", phone.core.safeMode)
        w.run(120)
        check("sim7b safe mode expires without interrupting the same playback", !phone.core.safeMode && phone.claims == 1)
    }
    // 7c. Safe mode ends at once when a device has the earbuds again.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone") { $0.safeModeAfter = 1 }
        w.holder = "mac"; mac.online = false
        w.userPlay(phone); w.run(90)
        mac.online = true
        w.run(3)
        check("sim7c safe mode ends when the earbuds are seen again", !phone.core.safeMode)
    }
    // 9. A call on the phone while the Mac owns the earbuds.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        phone.inCall = true; w.run(15)
        check("sim9 the call takes the earbuds", w.holder == "phone")
        check("sim9 mac paused for the call", mac.pauses == 1 && !mac.playerOn)
    }
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "phone"; w.userPlay(phone); w.run(5)
        mac.inCall = true; w.run(15)
        check("sim9b detected Mac call claims without media playback", w.holder == "mac" && !mac.playerOn)
    }
    // 10. Manual Take while automatic switching is gated.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true)
        mac.gate = "quiet hours"; w.userPlay(mac); w.run(5)
        check("sim10 gate holds automatic claims", mac.claims == 0)
        _ = mac.core.manualClaim(now: w.now)
        check("sim10 manual take works while gated", mac.core.pending == .claim)
    }
    // 11. An earbud comes out at the same moment the phone takes over.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        w.userPlay(phone); w.run(0.25)
        mac.ear.ear = .none; w.run(15)
        check("sim11 single pause during removal and handoff", mac.pauses == 1 && !mac.playerOn)
        check("sim11 confirmed owner removal leaves the second player playing on speakers", w.holder == "mac" && phone.claims == 0 && phone.playerOn)
    }
    // 12. Quick Connect moves the earbuds without EarHop.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), _ = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        w.holder = "phone"; w.run(20)
        check("sim12 mac pauses once when the earbuds vanish", mac.pauses == 1 && !mac.playerOn)
        check("sim12 mac does not grab them back", w.holder == "phone" && mac.claims == 0)
    }
    // 13. The 2026-11-08 hop: the Mac lets go for the phone and the Buds reconnect by themselves to the idle tablet.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone"), tab = w.add("tab")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        w.strayTo = "tab"
        w.userPlay(phone); w.run(25)
        check("sim13 the tablet hands on earbuds it did not ask for", tab.releases == 1 && tab.claims == 0)
        check("sim13 the phone gets the earbuds", w.holder == "phone")
        check("sim13 nobody else pauses", mac.pauses == 1 && tab.pauses == 0)
    }
    // 14. Connecting the earbuds by hand to an idle device is kept, also while another device plays without them.
    do {
        let w = HandoffSim()
        let phone = w.add("phone"), tab = w.add("tab")
        phone.gate = "quiet hours"
        w.userPlay(phone); w.run(10)
        w.holder = "tab"; w.run(20)
        check("sim14 a manual connect is not undone", w.holder == "tab" && tab.releases == 0)
    }
    // Ear removal pause and resume, and low confidence readings never act.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true)
        w.holder = "mac"; w.userPlay(mac); w.run(3)
        mac.ear.ear = .one; w.run(2)
        check("ear pause on one out", mac.pauses == 1 && !mac.playerOn)
        mac.ear.ear = .both; w.run(2)
        check("ear resume when back", mac.resumes == 1 && mac.playerOn)
        mac.ear = EarReading(ear: .none, source: "last-known", confidence: .low); w.run(3)
        check("low confidence reading does not pause", mac.pauses == 1 && mac.playerOn)
        mac.ear = EarReading(ear: .both, source: "assumed", confidence: .low); w.run(3)
        check("low confidence reading does not resume", mac.resumes == 1)
    }
    // A pause right before the earbuds leave must not be followed by a second toggle.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true)
        w.holder = "mac"; w.userPlay(mac); w.run(3)
        mac.ear.ear = .none; w.run(0.5)
        w.holder = nil; w.run(5)
        check("no second pause after losing earbuds", mac.pauses == 1 && !mac.playerOn)
    }
    // The 23:22 ping-pong: the old owner's pause has no effect, so its audio carries on after it lets go. The new owner
    // must keep the earbuds, and the old one must not take them back.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: false), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        mac.ignoresPause = true
        w.userPlay(phone); w.run(30)
        check("pingpong phone keeps the earbuds", w.holder == "phone" && phone.releases == 0)
        check("pingpong mac does not take them back", mac.claims == 0)
    }
    // A flickering peer (on, off, on) never counts as a steady new start.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: false), phone = w.add("phone")
        w.holder = "mac"; w.userPlay(mac); w.run(5)
        for _ in 0 ..< 20 { w.userPlay(phone); w.run(0.5); phone.playerOn = false; phone.staleUntil = .distantPast; w.run(0.5) }
        check("flickering peer does not take the earbuds", w.holder == "mac" && mac.releases == 0)
    }
    // The Mac hears no beacon for a moment (reading unknown) while the phone holds the earbuds in both ears: the
    // phone's reading counts, so the Mac still takes them (2026-11-30: 7 s on "not in your ears"). Not when nobody knows.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        mac.ear = .unknown
        w.holder = "phone"; w.userPlay(phone); w.run(5)
        w.userPlay(mac); w.run(15)
        check("owner ear: mac takes them with its own reading unknown", w.holder == "mac" && phone.pauses == 1)
        let w2 = HandoffSim()
        let mac2 = w2.add("mac", toggle: true), phone2 = w2.add("phone")
        mac2.ear = .unknown; phone2.ear = .unknown
        w2.holder = "phone"; w2.userPlay(phone2); w2.run(5)
        w2.userPlay(mac2); w2.run(15)
        check("Mac stays on speakers when both devices report unknown wear", mac2.claims == 0 && w2.holder == "phone")
    }
    // Priority breaks a near tie only.
    do {
        let w = HandoffSim()
        let mac = w.add("mac", toggle: true), phone = w.add("phone")
        w.userPlay(mac); w.userPlay(phone); w.run(10)
        check("tie goes to the higher priority device", w.holder == "mac")
        _ = phone
    }
}
