import Foundation

/// Which link carries a clipboard message to which device (same rule as ClipRoute in ClipCodec.kt). Pure, tested.
/// "both" (the default): text and small control messages over Bluetooth, Wi-Fi only for devices Bluetooth cannot reach
/// right now; images and large replies over Wi-Fi, Bluetooth only for devices with no Wi-Fi route (when small enough).
/// "ble": Bluetooth only for what fits, Wi-Fi only when Bluetooth reaches nobody. "wifi": Wi-Fi only.
enum ClipRoute {
    static let large: Set<String> = ["image", "diag"]
    static func isDeviceControl(_ kind: String) -> Bool {
        kind == BudsPresentation.kind || kind == "audio-move" || kind == "airpods-case" || kind == "airpods-route" || kind == "airpods-release" || kind == "buds-release" || kind == "earbuds-pin" || kind == EarbudSelection.kind
    }

    static func replaceable(_ kind: String) -> Bool {
        [EarbudSelection.kind, BudsPresentation.kind, "settings", "hello", "airpods-case", "airpods-route", "batt", "vol"].contains(kind)
    }

    static func urgentHandoff(_ kind: String) -> Bool {
        ["airpods-release", "buds-release", "earbuds-pin", "audio-move"].contains(kind)
    }

    static func textTraffic(_ kind: String) -> Bool {
        kind == "text" || kind == "ack" || kind == "clip-stale"
    }

    static func shouldYield(active: String, stage: String, waiting: String) -> Bool {
        stage == "connecting" && replaceable(active) && textTraffic(waiting)
    }

    static func retryDelay(_ kind: String) -> TimeInterval {
        urgentHandoff(kind) || textTraffic(kind) ? 0.35 : 1.5
    }

    static func logChannel(_ kind: String) -> String {
        if isDeviceControl(kind) || ["batt", "vol", "hello", "settings", "diag", "diag-req"].contains(kind) {
            return "peer control"
        }
        return kind == "file receipt" ? "file" : "clip"
    }

    static func plan(kind: String, size: Int, mode: String, wanted: Set<String>, ble: Set<String>, wifi: Set<String>,
                     maxBle: Int) -> (ble: Set<String>, wifi: Set<String>) {
        let fits = size <= maxBle || kind == "text" && size <= ClipChunks.maxFrame
        let b = wanted.intersection(ble), w = wanted.intersection(wifi)
        if mode == "wifi" { return ([], w) }
        if large.contains(kind) {
            if mode == "ble" { return fits && !b.isEmpty ? (b, []) : ([], w) }
            return (fits ? b.subtracting(w) : [], w)
        }
        if !fits { return ([], w) }
        if kind == "earbuds-pin" || replaceable(kind), mode == "both" { return (b.subtracting(w), w) }
        if isDeviceControl(kind), mode == "both" { return (b, w) }
        if mode == "ble" { return (b, b.isEmpty ? w : []) }
        return (b, w.subtracting(b))
    }
}

/// Bluetooth health per device (same rule as BleHealth in ClipCodec.kt). A device that refused for lack of pairing gets
/// no Bluetooth tries, so no pairing requests, for 6 hours (or until EarHop restarts); other failures wait 2, 4, 8 and
/// at most 10 minutes from the second in a row. Pure, tested.
final class BleHealth {
    private var until: [String: Date] = [:]
    private var fails: [String: Int] = [:]
    private var auth: Set<String> = []
    private var failedAt: [String: Date] = [:]
    /// Devices that sent or received over Bluetooth with this Mac since EarHop started: they are paired.
    private var worked: Set<String> = []

    func usable(_ dev: String, now: Date, offlineText: Bool = false, kind: String = "") -> Bool {
        // Text and its receipts already have per-copy retry limits. A failed status write must not stall them.
        if !auth.contains(dev), ClipRoute.textTraffic(kind) { return true }
        let until = until[dev] ?? .distantPast
        if offlineText, !auth.contains(dev), let failed = failedAt[dev] { return now.timeIntervalSince(failed) >= 4 }
        return now >= until
    }
    func needsPairing(_ dev: String) -> Bool { auth.contains(dev) }
    /// True when Bluetooth with that device worked since EarHop started, so a timed out write is not a pairing problem.
    func knownGood(_ dev: String) -> Bool { worked.contains(dev) }

    /// Records a result; returns a line for the log when the state of that device changed.
    func report(_ dev: String, ok: Bool, pairing: Bool, now: Date) -> String? {
        if ok {
            let was = until[dev] != nil || (fails[dev] ?? 0) >= 2 || auth.contains(dev)
            paired(dev)
            return was ? "clip: Bluetooth to \(dev) works again" : nil
        }
        if pairing {
            auth.insert(dev); until[dev] = now.addingTimeInterval(6 * 3600)
            return "clip: Bluetooth to \(dev) needs pairing again (remove each from the other's Bluetooth list, then pair); no Bluetooth tries to it for 6 hours, Wi-Fi carries its clips"
        }
        failedAt[dev] = now
        let n = (fails[dev] ?? 0) + 1
        fails[dev] = n
        if n < 2 { return nil }
        let wait = min(600, 120 * pow(2, Double(min(n - 2, 3))))
        until[dev] = now.addingTimeInterval(wait)
        return "clip: Bluetooth to \(dev) failed \(n) times in a row; next try in \(Int(wait / 60)) min, Wi-Fi carries its clips"
    }

    func paired(_ dev: String) { until[dev] = nil; fails[dev] = nil; failedAt[dev] = nil; auth.remove(dev); worked.insert(dev) }
}

/// The current text remains eligible for delivery while a peer reconnects. A newer clipboard item replaces it.
struct TextDelivery {
    let id: String
    let frame: Data
    let created: Int64
    let sensitive: Bool
    let kind: String
    private(set) var confirmed: Set<String> = []
    private var declined: Set<String> = []
    private var tried: [String: Int64] = [:]

    func needsDelivery(to peer: String) -> Bool {
        !confirmed.contains(peer) && !declined.contains(peer)
    }

    mutating func due(_ reachable: Set<String>, now: Int64) -> Set<String> {
        let ready = reachable.filter { peer in
            needsDelivery(to: peer) && (tried[peer].map { now - $0 >= 5_000 } ?? true)
        }
        for peer in ready { tried[peer] = now }
        return ready
    }

    mutating func ack(_ peer: String) {
        if tried[peer] != nil { confirmed.insert(peer) }
    }

    mutating func decline(_ peer: String) -> Bool {
        guard tried[peer] != nil, needsDelivery(to: peer) else { return false }
        declined.insert(peer)
        return true
    }

    init(id: String, frame: Data, created: Int64, sensitive: Bool = false, kind: String = "text") {
        self.id = id
        self.frame = frame
        self.created = created
        self.sensitive = sensitive
        self.kind = kind
    }
}


/// Orders copied text independently of transport. A causal reply can advance the current copy despite clock skew.
struct ClipboardTextOrder {
    enum Decision: Equatable { case apply, alreadyApplied, stale }

    private struct ClipKey: Hashable { let peer: String; let id: String }
    private var applied: [ClipKey: Int64] = [:]
    private var lastByPeer: [String: (stamp: Int64, observedAt: Int64)] = [:]
    private var headID = ""
    private var headTime = Int64.min
    private(set) var lastAppliedID = ""

    mutating func localCopy(at time: Int64, id: String = "") {
        headID = id
        headTime = time
    }

    mutating func decision(peer: String, id: String, stamp: Int64, mapped: Int64, after: String, now: Int64) -> Decision {
        applied = applied.filter { now - $0.value < ClipCodec.maxAgeMs }
        lastByPeer = lastByPeer.filter { now - $0.value.observedAt < ClipCodec.maxAgeMs }
        if applied[ClipKey(peer: peer, id: id)] != nil { return .alreadyApplied }
        if let last = lastByPeer[peer], stamp <= last.stamp { return .stale }
        if !after.isEmpty, after == headID { return .apply }
        return min(mapped, now) >= headTime ? .apply : .stale
    }

    mutating func didApply(peer: String, id: String, stamp: Int64, mapped: Int64, now: Int64) {
        applied[ClipKey(peer: peer, id: id)] = now
        lastByPeer[peer] = (stamp, now)
        lastAppliedID = id
        headID = id
        headTime = max(headTime, min(mapped, now))
    }
}

struct ClipboardProbe {
    let token = UUID().uuidString.lowercased()
    let started: Date
    let visible: Bool
    private var lastContact: [String: Date] = [:]
    private(set) var replies: [String: (outbound: String, inbound: String)] = [:]

    static func validToken(_ token: String) -> Bool {
        (16 ... 36).contains(token.utf8.count) && token.utf8.allSatisfy { b in
            (48 ... 57).contains(b) || (65 ... 70).contains(b) || (97 ... 102).contains(b) || b == 45
        }
    }

    mutating func due(_ peers: Set<String>, now: Date) -> Set<String> {
        let ready = peers.filter { peer in
            replies[peer] == nil && (lastContact[peer].map { now.timeIntervalSince($0) >= 4 } ?? true)
        }
        for peer in ready { lastContact[peer] = now }
        return ready
    }

    @discardableResult
    mutating func receive(_ payload: String, from peer: String, via: String) -> Bool {
        guard lastContact[peer] != nil, replies[peer] == nil,
              ["Bluetooth", "Wi-Fi"].contains(via) else { return false }
        let parts = payload.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0] == token,
              parts[1] == "Bluetooth" || parts[1] == "Wi-Fi" else { return false }
        replies[peer] = (String(parts[1]), via)
        return true
    }

    var complete: Bool { !lastContact.isEmpty && replies.count == lastContact.count }

    var result: String {
        let confirmed = replies.keys.sorted().compactMap { peer -> String? in
            guard let path = replies[peer] else { return nil }
            let transport = path.outbound == path.inbound ? path.outbound : "\(path.outbound) out, \(path.inbound) back"
            return "\(DeviceName.pretty(peer)) via \(transport)"
        }
        let silent = lastContact.keys.filter { replies[$0] == nil }.sorted().map(DeviceName.pretty)
        if confirmed.isEmpty {
            return silent.isEmpty ? "No clipboard peer in reach." : "No reply from \(silent.joined(separator: ", "))."
        }
        var status = "Connected to \(confirmed.joined(separator: "; "))."
        if !silent.isEmpty { status += " No reply from \(silent.joined(separator: ", "))." }
        return status
    }

    init(started: Date, visible: Bool) {
        self.started = started
        self.visible = visible
    }
}
