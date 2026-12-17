import Foundation

/// Pure parser for the AirPods proximity pairing beacon. `md` includes the 2 byte company id.
struct Beacon: Equatable {
    enum Side { case left, right }

    let model: UInt16
    let ear: Ear
    let wornSide: Side?
    let inCase: Set<Side>
    /// Battery by physical side, in tenths (0...10), nil when not reported.
    let leftBattery: Int?
    let rightBattery: Int?
    /// Charging case battery in tenths, nil when the case is not reported.
    let caseLevel: Int?
    let lidOpen: Bool?

    func samePlacement(as other: Beacon) -> Bool {
        ear == other.ear && wornSide == other.wornSide && inCase == other.inCase && lidOpen == other.lidOpen
    }

    /// Your own AirPods are the strongest signal nearby. Only sources within 8 dB of the strongest (smoothed) signal
    /// count, so a weaker pair (someone else's, in their case or ears) cannot change the reading. Among those the lowest
    /// in-ear count wins, because your earbuds can broadcast from more than one address and a removal shows on one first.
    static func pick(_ sources: [(count: Int, rssi: Double)]) -> Int? {
        guard let top = sources.map({ $0.rssi }).max() else { return nil }
        return sources.filter { $0.rssi >= top - 8 }.map { $0.count }.min()
    }

    static func pickWornSide(_ sources: [(side: Side?, rssi: Double)]) -> Side? {
        guard let top = sources.map({ $0.rssi }).max() else { return nil }
        let sides = Set(sources.filter { $0.rssi >= top - 8 }.compactMap { $0.side })
        return sides.count == 1 ? sides.first : nil
    }

    static func parse(_ md: Data) -> Beacon? {
        let b = [UInt8](md)
        guard b.count >= 9, b[0] == 0x4C, b[1] == 0x00, b[2] == 0x07 else { return nil }
        let model = (UInt16(b[6]) << 8) | UInt16(b[5])
        let status = b[7]
        var n = 0
        if status & 0x02 != 0 { n += 1 }
        if status & 0x08 != 0 { n += 1 }
        func level(_ v: UInt8) -> Int? { v <= 10 ? Int(v) : nil }
        // A bud whose battery reads 0xF is not reporting (the buds briefly lost each other): its in-ear flag says
        // nothing, so the reading is unknown, not "one out". That false "one" paused and resumed 4 times in 30 s with
        // both AirPods in (2026-12-01).
        let silentBud = level(b[8] >> 4) == nil || level(b[8] & 0x0F) == nil
        let ear: Ear = n == 2 ? .both : silentBud ? .unknown : (n == 1 ? .one : .none)
        let c: Int? = b.count > 9 ? level(b[9] & 0x0F) : nil
        // Bit 0x20 identifies the broadcasting bud, so the in-ear flags can be mapped to physical sides.
        let broadcastsLeft = status & 0x20 != 0
        let leftIn = status & (broadcastsLeft ? 0x02 : 0x08) != 0
        let rightIn = status & (broadcastsLeft ? 0x08 : 0x02) != 0
        let primary = level(b[8] & 0x0F), other = level(b[8] >> 4)
        var inCase: Set<Side> = []
        if status & 0x04 != 0 { inCase = [.left, .right] }
        else if status & 0x40 != 0 { inCase = [broadcastsLeft ? .left : .right] }
        else if status & 0x10 != 0 { inCase = [broadcastsLeft ? .right : .left] }
        if status & 0x40 == 0 {
            if leftIn { inCase.remove(.left) }
            if rightIn { inCase.remove(.right) }
        }
        let soleInCase = inCase.count == 1 ? inCase.first : nil
        let wornSide: Side? = ear != .one ? nil : soleInCase == .left ? .right :
            soleInCase == .right ? .left : leftIn ? .left : .right
        // USB-C Pro 2 captures: 0x33 -> 0x3b on closure. Outside the case the counter can freeze.
        let lidOpen: Bool? = model == 0x2024 && b.count > 10 && c != nil && !inCase.isEmpty && ear != .both
            ? b[10] & 0x08 == 0 : nil
        return Beacon(model: model, ear: ear, wornSide: wornSide, inCase: inCase,
                      leftBattery: broadcastsLeft ? primary : other, rightBattery: broadcastsLeft ? other : primary, caseLevel: c, lidOpen: lidOpen)
    }
}

/// Steadies the beacon's in-ear reading (pure, tested). Fewer buds in ("out") must hold for 1 s before it shows, more
/// buds in shows at once. When no beacon arrives (the case is closed, or the buds are out of range) the last reading
/// stays for 30 s instead of turning "unknown" at once: that flip sent a status every few seconds (2026-12-01).
struct BeaconSmoother {
    private(set) var shown: Ear = .unknown
    private var shownAt = Date.distantPast
    private var candidate: Ear?
    private var candidateSince = Date.distantPast

    private static func rank(_ e: Ear) -> Int { e == .both ? 2 : e == .one ? 1 : 0 }

    mutating func update(_ raw: Ear?, now: Date) -> Ear {
        guard let raw, raw != .unknown else {
            candidate = nil
            if shown != .unknown, now.timeIntervalSince(shownAt) > 30 { shown = .unknown }
            return shown
        }
        shownAt = now
        if raw == shown || shown == .unknown || Self.rank(raw) > Self.rank(shown) { shown = raw; candidate = nil; return shown }
        if candidate != raw { candidate = raw; candidateSince = now }
        if now.timeIntervalSince(candidateSince) >= 1 { shown = raw; candidate = nil }
        return shown
    }
}
