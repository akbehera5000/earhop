import Foundation

/// The owner's illustration state. Routing continues to use the ordinary status packet.
struct BudsPresentation: Equatable {
    static let kind = "earbuds-picture"
    static let maxAgeMs: Int64 = 16_000
    var left: String
    var right: String
    var playing: Bool

    static func fallback(_ ear: Ear, playing: Bool) -> Self {
        let place = ear == .both ? "wearing" : ear == .none ? "idle" : "unknown"
        return .init(left: place, right: place, playing: playing)
    }

    static func local(ear: Ear, playing: Bool, left: String?, right: String?,
                      worn: Beacon.Side?, inCase: Set<Beacon.Side>) -> Self {
        let fallback = fallback(ear, playing: playing)
        func place(_ reported: String?, _ side: Beacon.Side, _ otherwise: String) -> String {
            if let reported, ["wearing", "case", "idle"].contains(reported) { return reported }
            if inCase.contains(side) { return "case" }
            if ear == .one, let worn { return worn == side ? "wearing" : "idle" }
            return otherwise
        }
        return .init(left: place(left, .left, fallback.left), right: place(right, .right, fallback.right), playing: playing)
    }

    func forPeer(ear: Ear, playing: Bool) -> Self {
        let count = [left, right].filter { $0 == "wearing" }.count
        let expected = ear == .both ? 2 : ear == .one ? 1 : ear == .none ? 0 : -1
        let live = playing && self.playing
        if ear == .unknown && left == "case" && right == "case" {
            return .init(left: left, right: right, playing: false)
        }
        if count != expected || ear == .none && [left, right].contains("unknown") {
            return Self.fallback(ear, playing: live)
        }
        return .init(left: left, right: right, playing: live)
    }

    func encode(profile: String) -> Data { Data("\(profile),\(left),\(right),\(playing ? 1 : 0)".utf8) }

    static func decode(_ text: String) -> (profile: String, picture: Self)? {
        let f = text.split(separator: ",").map(String.init)
        let places = ["wearing", "idle", "case", "unknown"]
        guard f.count == 4, ["airpods", "buds"].contains(f[0]), places.contains(f[1]), places.contains(f[2]),
              ["0", "1"].contains(f[3]) else { return nil }
        return (f[0], .init(left: f[1], right: f[2], playing: f[3] == "1"))
    }
}

struct PeerBudsPresentation: Equatable {
    var device: String
    var profile: String
    var stamp: Int64
    var picture: BudsPresentation
}
