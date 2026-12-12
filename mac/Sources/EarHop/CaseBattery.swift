import Foundation

struct CaseBattery {
    let level: Int
    let measuredAt: Int64
    let exact: Bool

    func newer(than old: CaseBattery?) -> Bool {
        guard let old else { return true }
        if exact != old.exact, abs(measuredAt - old.measuredAt) <= 120_000 { return exact }
        return measuredAt > old.measuredAt
    }

    var encoded: String { "\(level),\(measuredAt),\(exact ? 1 : 0)" }

    static func holdsThroughOwnerGap(_ age: TimeInterval, moving: Bool) -> Bool {
        (0..<(moving ? 8 : 3)).contains(age)
    }

    static func decode(_ text: String, now: Int64) -> CaseBattery? {
        let fields = text.split(separator: ",", omittingEmptySubsequences: false)
        guard fields.count == 3, let level = Int(fields[0]), (0 ... 100).contains(level),
              let at = Int64(fields[1]), at > 0, at <= now + 60_000,
              fields[2] == "0" || fields[2] == "1" else { return nil }
        return CaseBattery(level: level, measuredAt: at, exact: fields[2] == "1")
    }
}
