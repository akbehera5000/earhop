import Foundation

/// How much an ear reading can be trusted. Only medium or high readings may pause or resume playback.
enum EarConfidence: String { case high, medium, low }

/// One ear reading plus where it came from: buds-rfcomm, airpods-beacon, airpods-direct, last-known, assumed or none.
struct EarReading: Equatable {
    var ear: Ear
    var source: String
    var confidence: EarConfidence
    static let unknown = EarReading(ear: .unknown, source: "none", confidence: .low)
    var trusted: Bool { confidence != .low && ear != .unknown }
    var summary: String { "\(ear.rawValue)/\(source)/\(confidence.rawValue)" }
}

/// The explicit handoff states. Exactly one is current after every tick.
enum HandoffPhase: String {
    case idle, ownerIdle, playingWithoutEarbuds, claimPending, ownerPlaying, ownerPausedByEarRemoval
    case releasePending, lostOwnership, callPriority, safeMode

    var label: String {
        switch self {
        case .idle: return "Ready"
        case .ownerIdle: return "Connected, paused"
        case .playingWithoutEarbuds: return "Playing without earbuds"
        case .claimPending: return "Switching here"
        case .ownerPlaying: return "Playing"
        case .ownerPausedByEarRemoval: return "Paused, earbud out"
        case .releasePending: return "Letting go"
        case .lostOwnership: return "Earbuds moved away"
        case .callPriority: return "Call priority"
        case .safeMode: return "Safe mode"
        }
    }
}

enum HandoffAction: Equatable {
    case claim(reason: String, manual: Bool)
    case release(reason: String)
    case pause(reason: String)
    case resume(reason: String)
    case info(String)
    case safeMode(Bool)
}

struct HandoffPeer {
    var name: String
    var playing: Bool
    var ear: Ear
    var owner: Bool
    var call: Bool
    var seenAt: Date
    var playingSince: Date?
    var lastPlayingAt: Date?
    /// The user was active on that device (unlocked it or typed) in the last 30 s.
    var att: Bool = false
    /// That device reports the same earbuds as this one (or does not say which), so its ear reading is about them.
    var sameEarbuds: Bool = true
    var pinned: Bool = false
}

struct HandoffSettings {
    var deviceName = "mac"
    /// Follow my attention: audio started on the device the user is using wins over a busy owner they are not using.
    var followAttention = false
    var priority = ["mac", "tab", "phone"]
    var live = true
    var cooldown: TimeInterval = 2
    var minPlay: TimeInterval = 1
    var quiet: TimeInterval = 2
    var releaseAfterOut: TimeInterval = 120
    var resumeWithin: TimeInterval = 120
    var pauseOnWearChange = true
    var pauseWhenOneOut = true
    var safeModeAfter = 3
    /// Safe mode ends by itself after this long, or earlier when any device has the earbuds connected.
    var safeModeSeconds: TimeInterval = 120
    /// When false, an unknown ear state counts as "in" for claims (Android without a working ear source).
    var requireEar = true
    /// The Mac treats a busy microphone as a call only while it also plays; Android knows real call states.
    var callNeedsPlaying = false
}

func pinLeaseValid(stamp: Int64, now: Int64) -> Bool {
    stamp > 0 && stamp > now - 12_000 && stamp <= now + 2_000
}

struct HandoffInput {
    var now: Date
    var playing: Bool
    var ear: EarReading
    var owner: Bool
    var inCall: Bool
    var peers: [HandoffPeer]
    /// Why automatic claims are held right now (quiet hours, wrong Wi-Fi), or nil.
    var gate: String?
    /// Speaker fallback has the sound on this device's own speakers while the earbuds are out.
    var onSpeaker: Bool = false
    /// The user was active on this device (unlocked it or typed) in the last 30 s.
    var attention: Bool = false
    var earbudOutput: Bool? = nil
    var callReturn = false
    var allowMediaClaim = true
    var settlingMediaRoute = false
    var settlingWearReturn = false
}

/// Pause and resume on ear removal, the same rules as Android's EarPolicy. Only trusted readings count.
struct EarPolicy {
    enum Action: Equatable { case none, pause, removedNotPlaying, resume, expired }

    var lastKnown: Ear = .unknown
    var lastKnownAt = Date.distantPast
    var pausedAt: Date?
    var pausedFromNone = true

    var waiting: Bool { pausedAt != nil }
    mutating func clear() { pausedAt = nil }
    /// Another pair became active: its first reading is a baseline, not a removal or a return of the old pair.
    mutating func newPair() { pausedAt = nil; lastKnown = .unknown; lastKnownAt = .distantPast }

    static func isOut(_ e: Ear, pauseOnOne: Bool) -> Bool { e == .none || (pauseOnOne && e == .one) }

    mutating func update(now: Date, reading: EarReading, playing: Bool, owner: Bool, pauseOnOne: Bool, resumeWithin: TimeInterval) -> Action {
        let ear = reading.trusted ? reading.ear : .unknown
        let was = lastKnown, wasAt = lastKnownAt
        if ear != .unknown { lastKnown = ear; lastKnownAt = now }
        guard owner else { return .none }
        let out = { EarPolicy.isOut($0, pauseOnOne: pauseOnOne) }
        // Both buds out always counts as a removal, even if the last reading was a late "one".
        let becameNone = ear == .none && was != .none && was != .unknown
        if was != .unknown, ear != .unknown, now.timeIntervalSince(wasAt) < 30,
           (!out(was) && out(ear)) || (becameNone && pausedAt == nil) {
            guard playing else { return .removedNotPlaying }
            pausedAt = now
            pausedFromNone = ear == .none
            return .pause
        }
        if let at = pausedAt {
            if now.timeIntervalSince(at) > resumeWithin { pausedAt = nil; return .expired }
            if ear == .none { pausedFromNone = true }
            // Paused with both out: one bud back is enough. Paused with one out: wait for both.
            let back = pausedFromNone ? (ear == .one || ear == .both) : ear == .both
            if back {
                pausedAt = nil
                // Core Audio can report the paused player's stream as active until it closes.
                return .resume
            }
        }
        return .none
    }
}

/// The handoff rule as a pure state machine: no Bluetooth, no keys, no timers. The app feeds it one snapshot
/// per tick and carries out the actions it returns, so every timeline can be replayed in tests.
/// Newest playback wins; priority only breaks a near tie; calls override; a device that let go or lost the
/// earbuds may not take them back until its own audio has really stopped.
/// Steadies "this device has the earbuds" (pure, tested, same as OwnerFilter on Android). Having them shows at once.
/// Losing them shows at once when EarHop let them go (within 15 s) or another device reports it has them; otherwise
/// the loss must last 2 s. The Mac's connection check dropped for a moment 3 times in 8 s with nobody taking the
/// AirPods, and one drop paused the music as "lost the earbuds" (2026-12-01).
struct OwnerFilter {
    // A Bluetooth control link can survive a transfer to another device.
    static func localAudio(outputPresent: Bool, selected: Bool, peerOwns: Bool, protected: Bool) -> Bool {
        outputPresent && (selected || protected || !peerOwns)
    }

    private(set) var shown = false
    private var lostSince: Date?

    mutating func update(_ raw: Bool, now: Date, releasedAt: Date, peerOwns: Bool, lossGrace: TimeInterval = 2) -> Bool {
        if raw { shown = true; lostSince = nil; return true }
        guard shown else { return false }
        if now.timeIntervalSince(releasedAt) < 15 || peerOwns { shown = false; lostSince = nil; return false }
        if lostSince == nil { lostSince = now }
        if let s = lostSince, now.timeIntervalSince(s) >= lossGrace { shown = false; lostSince = nil }
        return shown
    }
}

final class HandoffCore {
    enum Pending: String { case claim, release }

    var settings: HandoffSettings {
        didSet { if oldValue.pauseOnWearChange != settings.pauseOnWearChange { ears.newPair() } }
    }
    private(set) var phase: HandoffPhase = .idle
    private(set) var pending: Pending?
    private(set) var safeMode = false
    private(set) var failures = 0
    /// Why this device is not taking the earbuds while it plays, or nil.
    private(set) var holdReason: String?
    private(set) var claimBlocked = false
    private(set) var ears = EarPolicy()

    private var playingSince: Date?
    private var lastLocalPlayingAt = Date.distantPast
    private var earOutSince: Date?
    private var wearResumeReadyAt: Date?
    private var lastHandoff = Date.distantPast
    private var prevOwner = false
    private var playedOnEarbuds = false
    private var preserveOnLossUntil = Date.distantPast
    private var mediaAttempted = false
    private var confirmedOut = false
    private var pendingMedia = false
    var holdingMediaIntent: Bool { pendingMedia && mediaReady && !cancelMediaClaim }
    private(set) var mediaReady = false
    private(set) var mediaClaimCancellation: String?
    var cancelMediaClaim: Bool { mediaClaimCancellation != nil }
    private var blockedAt = Date.distantPast
    private var lastPauseAt = Date.distantPast
    private var lastReleaseAt = Date.distantPast
    private var lostAt = Date.distantPast
    /// When this device last became the owner. An idle owner only lets go for playback that started after this.
    private var ownerSince: Date?
    private var yieldedForCall: String?
    private var callReleaseAttempts = 0
    private var lastCallReleasePeer: (name: String, seen: Date)?
    private var callReleaseRetryAt = Date.distantPast
    private var gateLoggedAt = Date.distantPast
    private var inCallPhase = false
    /// The earbuds reconnect by themselves to a device they know when the owner lets go. If that happens here while
    /// another device is taking them, this device did not ask for them and gives them up at once.
    private var claimStartedAt = Date.distantPast
    private var claimWearFromOwner = false
    private var claimHasWearProof = false
    private(set) var handoffWearHold: String?
    private var strayOwner = false
    private var peerOwners = Set<String>()
    private var peerLetGoAt = Date.distantPast

    private(set) var pinned = false

    func setPinned(_ value: Bool, eligible: Bool) {
        pinned = value && eligible && settings.live && pending == nil
    }

    init(settings: HandoffSettings) { self.settings = settings }

    private func prio(_ n: String) -> Int { settings.priority.firstIndex(of: n) ?? Int.max }

    /// After a failed claim the wait doubles (2, 4, 8 s) so a failing claim cannot loop quickly.
    private var cooldownNow: TimeInterval { settings.cooldown * pow(2, Double(min(failures, 3))) }

    private func block(_ now: Date) { claimBlocked = true; blockedAt = now }

    private func startClaim(_ reason: String, manual: Bool, _ now: Date, wearFromOwner: Bool = false) -> [HandoffAction] {
        guard pending == nil else { return [] }
        lastHandoff = now
        claimStartedAt = now
        claimWearFromOwner = wearFromOwner
        claimHasWearProof = !manual
        if reason == "playing here", settings.live {
            mediaAttempted = true
            pendingMedia = true
            mediaClaimCancellation = nil
        }
        if settings.live { pending = .claim }
        return [.claim(reason: reason, manual: manual)]
    }

    private func startRelease(_ reason: String, _ now: Date) -> [HandoffAction] {
        guard pending == nil else { return [] }
        lastHandoff = now
        pinned = false
        if settings.live { pending = .release; block(now); lastReleaseAt = now }
        return [.release(reason: reason)]
    }

    private func pause(_ reason: String, _ now: Date) -> HandoffAction {
        lastPauseAt = now
        return .pause(reason: reason)
    }

    /// A pause before letting go, skipped when EarHop paused a moment ago (a second toggle would restart the audio).
    private func pauseBeforeRelease(_ reason: String, _ now: Date) -> [HandoffAction] {
        if now.timeIntervalSince(lastPauseAt) < 6 { return [.info("already paused by EarHop, letting go without a second key")] }
        return [pause(reason, now)]
    }

    // MARK: results from the app

    /// The active pair changed (Automatic earbuds): the old pair's ear state and "out of ears" time no longer apply.
    /// Without this, a change of pair read as an earbud removal and paused, then resumed (2026-12-01).
    func earbudsChanged() {
        pinned = false
        claimHasWearProof = false
        ears.newPair()
        wearResumeReadyAt = nil
        earOutSince = nil
        ownerSince = nil
        pairChanged = true
        confirmedOut = false
        mediaAttempted = false
        playedOnEarbuds = false
    }

    private var pairChanged = false

    func manualClaim(now: Date) -> [HandoffAction] { startClaim("manual", manual: true, now) }
    func manualRelease(now: Date) -> [HandoffAction] { startRelease("manual", now) }

    private var safeSince = Date.distantPast

    func claimFinished(ok: Bool, manual: Bool, failure: String?, now: Date) -> [HandoffAction] {
        if pending == .claim { pending = nil }
        pendingMedia = false
        mediaClaimCancellation = nil
        lastHandoff = now
        if ok {
            failures = 0
            mediaAttempted = false
            claimBlocked = false
            if manual && safeMode { safeMode = false; return [.safeMode(false)] }
            return []
        }
        failures += 1
        var out: [HandoffAction] = [.info("Claim failed (\(failures) in a row): \(failure ?? "the earbuds did not connect")")]
        if failures >= settings.safeModeAfter && !manual && !safeMode {
            safeMode = true
            safeSince = now
            out.append(.safeMode(true))
        }
        return out
    }

    func releaseFinished(now: Date, stillConnected: Bool = false) {
        if stillConnected, yieldedForCall != nil, callReleaseAttempts < 3 {
            yieldedForCall = nil
            callReleaseRetryAt = now.addingTimeInterval(1)
        }
        if pending == .release { pending = nil }
        lastHandoff = now
        lastReleaseAt = now
    }

    func preserveMediaOnDisconnect(now: Date) { preserveOnLossUntil = now.addingTimeInterval(8) }

    func claimCancelled() {
        if pending == .claim { pending = nil }
        pendingMedia = false
        mediaClaimCancellation = nil
    }

    func cancelWearResume() { ears.clear() }

    func clearSafeMode() { safeMode = false; failures = 0 }

    /// What this device tells the others. Right after it let go or lost the earbuds its audio is stale (still fading,
    /// or moving to the speakers), so it does not announce "playing": the others must not take that as a new start.
    func advertisedPlaying(_ playing: Bool) -> Bool {
        playing && !claimBlocked && (!mediaAttempted || pendingMedia)
    }

    // MARK: tick

    func tick(_ i: HandoffInput) -> [HandoffAction] {
        let now = i.now
        let earbudOutput = i.earbudOutput ?? i.owner
        var out: [HandoffAction] = []
        if !i.owner { pinned = false }
        if pairChanged {
            prevOwner = i.owner
            strayOwner = false
            pairChanged = false
        }
        defer {
            prevOwner = i.owner
            playedOnEarbuds = i.owner && earbudOutput
            phase = computePhase(i)
        }

        // Read before this tick updates it: the output can drop out for a moment when the earbuds leave.
        let playedJustNow = i.playing || now.timeIntervalSince(lastLocalPlayingAt) < 1.5
        // Unblock only after a real stop: quiet for 2 s, counted from at least 4 s after the block, so the short
        // flicker while the sound moves from the earbuds to the speakers does not count as a new start.
        if claimBlocked, !i.playing, now.timeIntervalSince(lastLocalPlayingAt) >= 2, now.timeIntervalSince(blockedAt) >= 4 {
            claimBlocked = false
        }
        if !i.playing, pending == nil, now.timeIntervalSince(lastLocalPlayingAt) >= 2 { mediaAttempted = false }
        // A short gap in the holder's stream must not turn it into a newer play than an incoming request.
        if i.playing {
            if playingSince == nil { playingSince = now }
            lastLocalPlayingAt = now
        } else if !i.owner || now.timeIntervalSince(lastLocalPlayingAt) >= 2 ||
                    !i.peers.contains(where: { !$0.owner && $0.playing && $0.sameEarbuds && now.timeIntervalSince($0.seenAt) < 5 }) {
            playingSince = nil
        }
        if i.ear.trusted, i.ear.ear == .none { if earOutSince == nil { earOutSince = now } } else { earOutSince = nil }
        if i.owner { if ownerSince == nil { ownerSince = now } } else { ownerSince = nil }
        let fresh = i.peers.filter { now.timeIntervalSince($0.seenAt) < 5 }
        let wearOwners = fresh.filter { $0.owner && $0.sameEarbuds }
        let ownerWear: Ear? = i.owner || wearOwners.isEmpty ? nil : wearOwners.count == 1 ? wearOwners[0].ear :
            (wearOwners.allSatisfy { $0.ear == .one || $0.ear == .both } ? .one : .unknown)
        let wear = ownerWear ?? (i.ear.trusted ? i.ear.ear : .unknown)
        let worn = wear == .one || wear == .both
        let reportedOut = wearOwners.contains { $0.ear == .none } ||
            (wear == .none && (i.owner || !claimWearFromOwner || pending != .claim))
        // The original report can bridge teardown. A confirmed removal by either holder ends the claim.
        let bridgingRelease = claimHasWearProof && pending == .claim &&
            now.timeIntervalSince(claimStartedAt) < 15 && !reportedOut
        handoffWearHold = reportedOut ? "earbuds are out of your ears" :
            (worn || bridgingRelease ? nil : "waiting for the earbuds to be worn")
        let locallyWorn = i.ear.trusted && (i.ear.ear == .one || i.ear.ear == .both)
        if wear == .none { confirmedOut = true }
        if confirmedOut && (wear == .one || wear == .both) { mediaAttempted = false; confirmedOut = false }
        let eligibleMedia = handoffWearHold == nil && (i.callReturn || i.allowMediaClaim)
        func peerWantsEarbuds(_ peer: HandoffPeer) -> Bool {
            locallyWorn && !peer.owner && peer.playing && peer.sameEarbuds
        }
        func newMediaTaker(_ peer: HandoffPeer) -> Bool {
            guard peerWantsEarbuds(peer), let since = peer.playingSince else { return false }
            return ownerSince.map { since > $0 } ?? true
        }
        // A fresh device that had the earbuds a tick ago and has them no more let go of them just now.
        let ownersNow = Set(wearOwners.map(\.name))
        let peerJustLetGo = peerOwners.subtracting(ownersNow).contains { name in
            fresh.contains { $0.name == name && !$0.owner && $0.sameEarbuds }
        }
        if peerJustLetGo { peerLetGoAt = now }
        peerOwners = ownersNow
        let asked = pending == .claim ||
            (claimStartedAt > lastReleaseAt && now.timeIntervalSince(claimStartedAt) < 30)
        if !i.owner { strayOwner = false }
        else if !prevOwner {
            let handoffJustNow = now.timeIntervalSince(peerLetGoAt) < 15 || now.timeIntervalSince(lastReleaseAt) < 15
            strayOwner = !asked && handoffJustNow
        } else if peerJustLetGo, !asked, !i.playing, let ownerSince, now.timeIntervalSince(ownerSince) < 5,
                  fresh.contains(where: { peer in
                      guard !peer.owner, peer.playing, peer.sameEarbuds, let since = peer.playingSince else { return false }
                      return since <= ownerSince
                  }) {
            // The old owner's BLE release can arrive after our unsolicited reconnect.
            strayOwner = true
        }
        // Safe mode is a pause, not a stop: it ends after safeModeSeconds, or as soon as some device has the earbuds,
        // which shows they work again (they were often just in the case while a call tried to take them).
        if safeMode, now.timeIntervalSince(safeSince) >= settings.safeModeSeconds || i.owner || fresh.contains(where: { $0.owner }) {
            safeMode = false
            failures = 0
            out.append(.safeMode(false))
        }
        let cooled = now.timeIntervalSince(lastHandoff) >= cooldownNow
        inCallPhase = false
        let peerCall = fresh.first { $0.call }
        let canRequestMedia = i.gate == nil && !safeMode && !claimBlocked && !i.inCall && peerCall == nil
        mediaReady = canRequestMedia && eligibleMedia && (!mediaAttempted || pendingMedia || i.callReturn)
        if pendingMedia, !cancelMediaClaim {
            // Starting Bluetooth can briefly remove the player's output while it recreates its stream.
            let quietFor = now.timeIntervalSince(lastLocalPlayingAt)
            if i.inCall || peerCall != nil { mediaClaimCancellation = "call priority" }
            else if !canRequestMedia { mediaClaimCancellation = "automatic switching is held" }
            else if let handoffWearHold { mediaClaimCancellation = handoffWearHold }
            else if !i.allowMediaClaim && !i.callReturn { mediaClaimCancellation = "selected output changed" }
            else if !i.callReturn && !i.playing && quietFor >= (i.settlingMediaRoute ? 4 : 1) { mediaClaimCancellation = "playback stopped" }
        }
        if cancelMediaClaim { mediaReady = false }

        let pinnedPeer = i.peers.first { $0.owner && $0.sameEarbuds && $0.pinned }
        // A call can interrupt playback, but a pinned owner keeps the link.
        if let cp = peerCall, !i.inCall, !(i.owner && pinned) {
            inCallPhase = true
            ears.clear()
            holdReason = "call on \(cp.name)"
            if lastCallReleasePeer?.name != cp.name {
                yieldedForCall = nil
                callReleaseAttempts = 0
                callReleaseRetryAt = .distantPast
            }
            lastCallReleasePeer = (cp.name, now)
            if i.owner, locallyWorn, cp.sameEarbuds, (!cp.owner || (i.playing && earbudOutput)), callReleaseAttempts < 3, yieldedForCall != cp.name, pending == nil, now >= callReleaseRetryAt {
                callReleaseAttempts += 1
                yieldedForCall = cp.name
                if i.playing && earbudOutput { out += pauseBeforeRelease("call on \(cp.name)", now) }
                out += startRelease("call on \(cp.name)", now)
            }
            return out
        }
        if let last = lastCallReleasePeer,
           fresh.contains(where: { $0.name == last.name && !$0.call }) || now.timeIntervalSince(last.seen) >= 15 {
            lastCallReleasePeer = nil
            yieldedForCall = nil
            callReleaseAttempts = 0
            callReleaseRetryAt = .distantPast
        }
        if i.inCall {
            inCallPhase = true
            ears.clear()
            holdReason = pinnedPeer.map { "earbuds pinned on \($0.name)" } ?? (i.owner ? nil : handoffWearHold)
            if !i.owner, pinnedPeer == nil, i.playing || !settings.callNeedsPlaying, cooled, pending == nil, !safeMode, handoffWearHold == nil {
                out += startClaim("call here", manual: false, now, wearFromOwner: ownerWear != nil)
            }
            return out
        }

        // macOS handles AirPods Automatic Ear Detection.
        if settings.pauseOnWearChange {
            if i.owner && i.onSpeaker && !earbudOutput && i.playing { ears.clear() }
            // Keep a removal pause pending while the speaker fallback restores the earbud route.
            let waitingForRoute = ears.waiting && (!earbudOutput || i.settlingWearReturn) && i.ear.ear != .none
            // The next device can announce playback only after receiving this owner's in-ear report.
            if !i.owner || !ears.waiting || !locallyWorn { wearResumeReadyAt = nil }
            else if wearResumeReadyAt == nil { wearResumeReadyAt = now }
            let waitingForPeer = wearResumeReadyAt.map { readyAt in
                settings.live && !pinned && (pending == .release || (!i.playing && fresh.contains {
                    newMediaTaker($0) || (!$0.owner && $0.sameEarbuds && now.timeIntervalSince(readyAt) < 2.5)
                }))
            } ?? false
            switch ears.update(now: now, reading: waitingForRoute || waitingForPeer ? .unknown : i.ear,
                               playing: i.playing && earbudOutput, owner: i.owner && (earbudOutput || ears.waiting),
                               pauseOnOne: settings.pauseWhenOneOut, resumeWithin: settings.resumeWithin) {
            case .pause: out.append(pause("earbud removed (\(i.ear.summary))", now))
            case .resume: out.append(.resume(reason: "earbuds back in (\(i.ear.summary))"))
            case .expired: out.append(.info("resume window expired"))
            case .removedNotPlaying, .none: break
            }
        }

        // Lost the earbuds without asking for it (another device took them, Quick Connect, out of range).
        if prevOwner && !i.owner {
            lostAt = now
            // Play/Pause is a toggle on the Mac. After our own pause or release the audio is already paused and the
            // output only looks busy; a second key would start the music again on the speakers.
            // A partial reconnect during call return is not playback. A second pause invalidates the resume ticket.
            let preserveMedia = now < preserveOnLossUntil || (pendingMedia && i.callReturn)
            preserveOnLossUntil = .distantPast
            let ours = preserveMedia || pending == .release || now.timeIntervalSince(lastReleaseAt) < 15
            let pausedRecently = now.timeIntervalSince(lastPauseAt) < 6
            // The output often drops out for a moment as the sound moves to the speakers, so "playing a moment ago" counts.
            if playedOnEarbuds && playedJustNow && !ours && !pausedRecently {
                out.append(pause("lost the earbuds", now))
            } else if playedOnEarbuds && playedJustNow && !preserveMedia {
                out.append(.info("earbuds left, audio was already paused by EarHop, no second key"))
            }
            if playedOnEarbuds && !preserveMedia { block(now) }
        }

        if i.owner && pinned { holdReason = nil; return out }

        // The current owner blocks a claim only while it still plays and started after us, or played a moment ago.
        let ownerBusy = pinnedPeer ?? fresh.first { p in
            guard p.owner, p.sameEarbuds else { return false }
            if p.pinned { return true }
            // Follow my attention: the user is here and not on the owner, so the owner's audio does not hold the earbuds.
            if settings.followAttention, i.attention, !p.att { return false }
            if p.playing {
                guard let theirs = p.playingSince, let mine = playingSince else { return true }
                return !(mine > theirs.addingTimeInterval(1))
            }
            if let l = p.lastPlayingAt, now.timeIntervalSince(l) < settings.quiet { return true }
            return false
        }
        // Priority only breaks a near tie (both started within 2.5 s). Otherwise the newest playback wins.
        let outranker = fresh.first { p in
            guard !p.owner, p.playing, p.sameEarbuds,
                  prio(p.name) < prio(settings.deviceName),
                  let theirs = p.playingSince, let mine = playingSince else { return false }
            return abs(theirs.timeIntervalSince(mine)) <= 2.5
        }
        // Reliability over speed: the newcomer must have played steadily for the full minimum before the owner yields.
        let relNeed = settings.minPlay
        let playedLongEnough = playingSince.map { now.timeIntervalSince($0) >= settings.minPlay } ?? false

        holdReason = nil
        if !i.owner && i.playing && pending == nil {
            if safeMode { holdReason = "safe mode after repeated failures" }
            else if claimBlocked { holdReason = "just let go, waiting for this device's audio to stop" }
            else if let p = ownerBusy { holdReason = "\(p.name) is still playing" }
            else if let p = outranker { holdReason = "\(p.name) has priority" }
            else if mediaAttempted && !i.callReturn { holdReason = "waiting for new playback or earbud insertion" }
            else if !i.allowMediaClaim { holdReason = "keeping the selected audio output" }
            else if let handoffWearHold { holdReason = handoffWearHold }
            else if let g = i.gate { holdReason = "held: \(g)" }
            else if !cooled { holdReason = "cooling down after the last switch" }
            else if !playedLongEnough { holdReason = "waiting for playback to settle" }
        }

        if !i.owner, i.playing, cooled, pending == nil, !safeMode, !claimBlocked, ownerBusy == nil, outranker == nil,
           eligibleMedia, (!mediaAttempted || i.callReturn), playedLongEnough {
            if let g = i.gate {
                if now.timeIntervalSince(gateLoggedAt) > 60 { gateLoggedAt = now; out.append(.info("auto claim held: \(g)")) }
            } else {
                out += startClaim("playing here", manual: false, now, wearFromOwner: ownerWear != nil)
            }
        } else if i.owner, cooled, pending == nil, let eo = earOutSince, let heldSince = ownerSince,
                  now.timeIntervalSince(max(eo, heldSince)) >= settings.releaseAfterOut,
                  // While the sound plays on the speakers (speaker fallback) the earbuds stay, so it can move back to
                  // them; once that has been quiet as long, they are let go as usual.
                  !i.onSpeaker || now.timeIntervalSince(lastLocalPlayingAt) >= settings.releaseAfterOut {
            out += startRelease("out of ears", now)
        } else if i.owner, cooled, pending == nil, i.playing, let mine = playingSince,
                  let taker = fresh.first(where: { p in
                      peerWantsEarbuds(p)
                          && (p.playingSince.map { now.timeIntervalSince($0) >= relNeed
                              && (($0 > mine.addingTimeInterval(1) && $0 > (ownerSince ?? .distantPast))
                                  // Follow my attention: the user moved to that device and is not on this one.
                                  || (settings.followAttention && p.att && !i.attention)) } ?? false)
                  }) {
            // Another device started after this one: pause first, then let go, so the two never stream together.
            if earbudOutput { out += pauseBeforeRelease("\(taker.name) started playing", now) }
            out += startRelease("\(taker.name) started playing", now)
        } else if i.owner, strayOwner, pending == nil, !i.playing, let os = ownerSince, now.timeIntervalSince(os) < 20,
                  let taker = fresh.first(where: { p in
                      peerWantsEarbuds(p) && (p.playingSince.map { now.timeIntervalSince($0) >= relNeed } ?? false)
                  }) {
            // The earbuds came here by themselves in the middle of a handoff (seen with Galaxy Buds on 2026-11-08: the
            // Mac let go for the phone and the Buds reconnected to the idle tablet first). Hand them on at once.
            strayOwner = false
            out += startRelease("the earbuds came here by themselves while \(taker.name) was taking them", now)
        } else if i.owner, cooled, pending == nil, !i.playing, now.timeIntervalSince(lastLocalPlayingAt) >= settings.quiet,
                  let taker = fresh.first(where: { p in
                      guard newMediaTaker(p), let since = p.playingSince else { return false }
                      // Audio that was already playing when this device got the earbuds (Quick Connect, a manual take)
                      // is not a new start, so it does not pull them away.
                      return now.timeIntervalSince(since) >= relNeed
                  }) {
            out += startRelease("\(taker.name) is playing", now)
        }
        return out
    }

    private func computePhase(_ i: HandoffInput) -> HandoffPhase {
        if pending == .claim { return .claimPending }
        if pending == .release { return .releasePending }
        if inCallPhase { return .callPriority }
        if i.owner {
            if ears.waiting { return .ownerPausedByEarRemoval }
            return i.playing ? .ownerPlaying : .ownerIdle
        }
        if safeMode { return .safeMode }
        if i.now.timeIntervalSince(lostAt) < 10 { return .lostOwnership }
        return i.playing ? .playingWithoutEarbuds : .idle
    }

    /// One line describing the inputs, for the transition log.
    func describe(_ i: HandoffInput, profile: String) -> String {
        let peer = i.peers.filter { i.now.timeIntervalSince($0.seenAt) < 5 }.map { p -> String in
            let since = p.playingSince.map { String(format: "%.1fs", i.now.timeIntervalSince($0)) } ?? "-"
            return "\(p.name)(owner=\(p.owner ? 1 : 0) playing=\(p.playing ? 1 : 0) since=\(since))"
        }.joined(separator: ",")
        let playing = i.playing ? 1 : 0, owner = i.owner ? 1 : 0, call = i.inCall ? 1 : 0
        let head = "dev=\(settings.deviceName) profile=\(profile) playing=\(playing) owner=\(owner)"
        return head + " ear=\(i.ear.summary) call=\(call) peers=[\(peer)]"
    }
}
