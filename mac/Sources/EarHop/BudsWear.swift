import Foundation
import IOBluetooth

/// Galaxy Buds serial protocol: framing, wear status and the controls EarHop uses. Byte positions follow the open
/// source omarchy-galaxy-buds-pro project (MIT licensed), which documents them per model.
/// Frame: 0xFD, 2 length bytes (low 10 bits = id + payload + crc), id, payload, 2 crc bytes (CRC16 XModem, little endian), 0xDD.
enum BudsProtocol {
    static let idStatus = 0x60, idExtended = 0x61, idAck = 66, idNoiseUpdate = 119, idNoise = 120, idSpatial = 124
    static let idEqualizer = 134, idLockTouchpad = 144, idFindStart = 160, idFindStop = 161, idMute = 162, idMuteUpdated = 163, idSeamless = 175
    static let idHoldActions = 0x92, idEdgeVolume = 0x95, idFit = 0x9D, idFitResult = 0x9E
    static let holdActions = [1: "Voice assistant", 2: "Noise controls", 3: "Volume", 4: "Spotify"]
    static let idAmbientLevel = 0x84, idOneEarNoise = 0x6F
    static let ambientLevels = ["Low", "Medium", "High", "Extra high"]
    static let idVoiceDetect = 0x7A, idVoiceDuration = 0x7B
    static let voiceSeconds = [5, 10, 15]
    static let noiseModes = ["off", "anc", "ambient"]
    static let eqPresets = ["off", "bass", "soft", "dynamic", "clear", "treble"]
    // Manager Info requests a new extended report on Buds that don't push a single-bud change.
    static let requestStatus = encode(136, [1, 1, 34])

    struct Msg {
        let id: Int
        let payload: [UInt8]
        var verified = false
        private var buds2ProStatus: Bool {
            guard verified, id == BudsProtocol.idExtended, payload.count > 17 else { return false }
            return [14, 16].contains { (325 ... 328).contains(Int(payload[$0]) | (Int(payload[$0 + 1]) << 8)) }
        }

        var reportsVoiceDetect: Bool { buds2ProStatus && payload.count > 27 }
        var extraHighAmbient: Bool? {
            guard buds2ProStatus else { return nil }
            if payload[0] < 13 { return false }
            guard payload.count > 45, payload[45] <= 1 else { return nil }
            return payload[45] == 1
        }
        var ambientLevel: UInt8? {
            guard buds2ProStatus, payload.count > 23, payload[23] <= (extraHighAmbient == true ? 3 : 2) else { return nil }
            return payload[23]
        }
        var oneEarNoise: UInt8? {
            guard buds2ProStatus, payload.count > 28, payload[28] <= 1 else { return nil }
            return payload[28]
        }

        var holdActions: UInt8? { buds2ProStatus ? payload[11] : nil }
        var edgeVolume: UInt8? {
            guard buds2ProStatus, payload.count > 32, payload[32] <= 1 else { return nil }
            return payload[32]
        }

        var fitResult: String? {
            guard verified, id == BudsProtocol.idFitResult, payload.count >= 2 else { return nil }
            let results = ["Adjust fit", "Good fit", "Couldn’t measure"]
            let left = Int(payload[0]), right = Int(payload[1])
            guard results.indices.contains(left), results.indices.contains(right) else { return nil }
            return "Left: \(results[left]) · Right: \(results[right])"
        }

        var touchAcknowledgment: ArraySlice<UInt8>? {
            guard verified, id == BudsProtocol.idAck, payload.count == 8,
                  payload[0] == BudsProtocol.idLockTouchpad, payload.dropFirst().allSatisfy({ $0 <= 1 }) else { return nil }
            return payload.dropFirst()
        }

        func confirms(id setting: Int, value: Int) -> Bool {
            guard verified else { return false }
            let p = payload
            let reported: UInt8?
            switch id {
            case BudsProtocol.idAck where setting == BudsProtocol.idLockTouchpad:
                reported = touchAcknowledgment.map { value >= 2 ? 2 + $0[5] : $0[1] }
            case BudsProtocol.idAck where setting == BudsProtocol.idHoldActions && p.count >= 3 &&
                Int(p[0]) == setting && p[1] <= 15 && p[2] <= 15: reported = (p[1] << 4) | p[2]
            case BudsProtocol.idAck where setting != BudsProtocol.idHoldActions && setting != BudsProtocol.idLockTouchpad && p.count >= 2 && Int(p[0]) == setting: reported = p[1]
            case BudsProtocol.idNoiseUpdate where setting == BudsProtocol.idNoise: reported = p.first
            case BudsProtocol.idExtended where p.count > 12:
                switch setting {
                case BudsProtocol.idNoise: reported = p[12]
                case BudsProtocol.idEqualizer: reported = p[9]
                case BudsProtocol.idLockTouchpad: reported = value >= 2 ? 2 + (p[10] & 1) : p[10] >> 7
                case BudsProtocol.idSeamless: reported = p.count > 19 ? p[19] : nil
                case BudsProtocol.idHoldActions: reported = holdActions
                case BudsProtocol.idEdgeVolume: reported = edgeVolume
                case BudsProtocol.idAmbientLevel: reported = ambientLevel
                case BudsProtocol.idOneEarNoise: reported = oneEarNoise
                case BudsProtocol.idVoiceDetect: reported = reportsVoiceDetect ? p[26] : nil
                case BudsProtocol.idVoiceDuration: reported = reportsVoiceDetect ? p[27] : nil
                default: reported = nil
                }
            default: reported = nil
            }
            return reported.map(Int.init) == value
        }
        var reportsPlacement: Bool { (id == idStatus && payload.count > 6) || (id == idExtended && payload.count > 12) }
    }

    struct State: Equatable {
        var revision = -1
        var battL = -1, battR = -1, battCase = -1
        var caseLive = false
        var lidOpen: Bool?
        mutating func updatePlacement(_ value: Int) {
            let l = value >> 4, r = value & 15
            placeL = BudsProtocol.place(l); placeR = BudsProtocol.place(r)
            lidOpen = l == 4 || r == 4 ? false : (l == 3 || r == 3 ? true : nil)
        }
        var placeL = "unknown", placeR = "unknown"
        var chargeL = false, chargeR = false, chargeCase = false
        var noise = "unknown", eq = "unknown"
        var spatial: Bool?, touchOn: Bool?, seamless: Bool?
        var holdActions: Int?
        var edgeVolume: Bool?
        var ambientLevel: Int?
        var extraHighAmbient = false
        var oneEarNoise: Bool?
        var voiceDetect: Bool?
        var voiceSeconds: Int?
        var tap = false, double = false, triple = false, hold = false, doubleCall = false, holdCall = false
        var muteL = false, muteR = false
        var findEnded = false
        var wearing: Int { (placeL == "wearing" ? 1 : 0) + (placeR == "wearing" ? 1 : 0) }
        var ear: Ear { wearing == 2 ? .both : (wearing == 1 ? .one : Ear.none) }
    }

    static let crcTable: [UInt16] = (0 ..< 256).map { i in
        var c = UInt16(i) << 8
        for _ in 0 ..< 8 { c = (c & 0x8000) != 0 ? (c << 1) ^ 0x1021 : c << 1 }
        return c
    }

    static func crc16(_ data: [UInt8]) -> UInt16 {
        var crc: UInt16 = 0
        for b in data { crc = (crc << 8) ^ crcTable[Int(((crc >> 8) ^ UInt16(b)) & 0xFF)] }
        return crc
    }

    static func encode(_ id: Int, _ payload: [UInt8] = []) -> [UInt8] {
        let size = 1 + payload.count + 2
        let body = [UInt8(id)] + payload
        let crc = crc16(body)
        return [0xFD, UInt8(size & 0xFF), UInt8(size >> 8)] + body + [UInt8(crc & 0xFF), UInt8(crc >> 8), 0xDD]
    }

    /// Largest frame EarHop accepts. Real status frames are well under 100 bytes; a bigger length is junk.
    static let maxSize = 600

    /// Status frames always need a valid checksum. Other frame types keep the compatibility fallback until the
    /// first valid frame.
    final class CrcStats {
        var good = 0, bad = 0
        var enforcing: Bool { good > 0 }
    }

    /// True when the two checksum bytes match id + payload, in either byte order.
    static func crcOk(_ id: Int, _ payload: [UInt8], _ lo: UInt8, _ hi: UInt8) -> Bool {
        let c = crc16([UInt8(id)] + payload)
        return c == UInt16(lo) | (UInt16(hi) << 8) || c == UInt16(hi) | (UInt16(lo) << 8)
    }

    /// Takes complete frames off the front of buf. With crc set, frames are checked as described on CrcStats.
    static func extract(_ buf: inout [UInt8], crc: CrcStats? = nil) -> [Msg] {
        var out: [Msg] = []
        while true {
            guard let start = buf.firstIndex(of: 0xFD) else { buf.removeAll(); break }
            if start > 0 { buf.removeFirst(start) }
            if buf.count < 4 { break }
            let size = (Int(buf[1]) | (Int(buf[2]) << 8)) & 0x3FF
            if size < 3 || size > maxSize { buf.removeFirst(); continue }
            let total = 4 + size
            if buf.count < total { break }
            if buf[total - 1] != 0xDD { buf.removeFirst(); continue }
            let id = Int(buf[3])
            let payload = Array(buf[4 ..< (4 + size - 3)])
            let verified = crcOk(id, payload, buf[total - 3], buf[total - 2])
            if let crc {
                if verified { crc.good += 1 }
                else {
                    crc.bad += 1
                    if crc.enforcing || id == idStatus || id == idExtended { buf.removeFirst(); continue }
                }
            }
            out.append(Msg(id: id, payload: payload, verified: verified))
            buf.removeFirst(total)
        }
        return out
    }

    static func noiseCommand(_ mode: String) -> [UInt8] { encode(idNoise, [UInt8(max(0, noiseModes.firstIndex(of: mode) ?? 0))]) }
    static func voiceDetectCommand(_ on: Bool) -> [UInt8] { encode(idVoiceDetect, [on ? 1 : 0]) }
    static func voiceDurationCommand(_ seconds: Int) -> [UInt8]? {
        voiceSeconds.firstIndex(of: seconds).map { encode(idVoiceDuration, [UInt8($0)]) }
    }
    static func eqCommand(_ preset: String) -> [UInt8] { encode(idEqualizer, [UInt8(max(0, eqPresets.firstIndex(of: preset) ?? 0))]) }
    /// Quick connect is inverted on the wire: 0 means on.
    static func seamlessCommand(_ on: Bool) -> [UInt8] { encode(idSeamless, [on ? 0 : 1]) }
    static func holdActionsFor(_ current: Int, left: Bool, action: Int) -> Int? {
        guard holdActions[action] != nil else { return nil }
        if action == 3 { return 0x33 }
        let other = left ? current & 15 : current >> 4
        let paired = other == 3 ? 2 : other
        return left ? (action << 4) | paired : (paired << 4) | action
    }

    static func touchCommand(_ on: Bool, _ s: State, hold: Bool? = nil) -> [UInt8] {
        var g = [s.tap, s.double, s.triple, hold ?? s.hold]
        if hold == nil, on, !g.contains(true) { g = [true, true, true, true] }
        return encode(idLockTouchpad, [on ? 1 : 0] + g.map { $0 ? 1 : 0 } + [s.doubleCall ? 1 : 0, s.holdCall ? 1 : 0])
    }

    private static func place(_ n: Int) -> String {
        switch n { case 0: return "disconnected"; case 1: return "wearing"; case 2: return "idle"; case 3, 4: return "case"; default: return "unknown" }
    }
    private static func battery(_ v: Int) -> Int { (1 ... 100).contains(v) ? v : -1 }

    /// Applies one message to the state. Returns true when something changed.
    @discardableResult
    static func apply(_ m: Msg, _ s: inout State) -> Bool {
        let before = s
        let p = m.payload.map { Int($0) }
        switch m.id {
        case idExtended where p.count > 12:
            s.revision = p[0]
            s.battL = battery(p[2]); s.battR = battery(p[3])
            s.updatePlacement(p[6])
            s.caseLive = battery(p[7]) >= 0
            if s.caseLive { s.battCase = battery(p[7]) }
            if s.placeL != "case" { s.chargeL = false }
            if s.placeR != "case" { s.chargeR = false }
            if !s.caseLive { s.chargeCase = false }
            s.eq = p[9] < eqPresets.count ? eqPresets[p[9]] : (p[9] == 6 ? "custom" : "unknown")
            let t = p[10]
            s.touchOn = t & 0x80 != 0
            s.tap = t & 0x08 != 0; s.double = t & 0x04 != 0; s.triple = t & 0x02 != 0; s.hold = t & 0x01 != 0
            s.doubleCall = t & 0x10 != 0; s.holdCall = t & 0x20 != 0
            s.noise = p[12] < noiseModes.count ? noiseModes[p[12]] : "unknown"
            if let actions = m.holdActions { s.holdActions = Int(actions) }
            if let edge = m.edgeVolume { s.edgeVolume = edge == 1 }
            if let extraHigh = m.extraHighAmbient {
                s.extraHighAmbient = extraHigh
                if !extraHigh, s.ambientLevel == 3 { s.ambientLevel = nil }
            }
            if let level = m.ambientLevel { s.ambientLevel = Int(level) }
            if let enabled = m.oneEarNoise { s.oneEarNoise = enabled == 1 }
            if m.reportsVoiceDetect {
                if p[26] <= 1 { s.voiceDetect = p[26] == 1 }
                if voiceSeconds.indices.contains(p[27]) { s.voiceSeconds = voiceSeconds[p[27]] }
            }
            if p.count > 19 { s.seamless = p[19] == 0 }
            if p.count > 35, s.revision >= 1 { s.spatial = p[35] == 1 }
        case idStatus where p.count > 6:
            s.battL = battery(p[1]); s.battR = battery(p[2])
            s.updatePlacement(p[5])
            s.caseLive = battery(p[6]) >= 0
            if s.caseLive { s.battCase = battery(p[6]) }
            if p.count > 7 {
                let c = p[7]
                s.chargeL = c & 0x10 != 0; s.chargeR = c & 0x04 != 0; s.chargeCase = s.caseLive && c & 0x01 != 0
                if s.chargeL { s.placeL = "case" }
                if s.chargeR { s.placeR = "case" }
            } else {
                if s.placeL != "case" { s.chargeL = false }
                if s.placeR != "case" { s.chargeR = false }
                if !s.caseLive { s.chargeCase = false }
            }
        case idNoiseUpdate where !p.isEmpty:
            s.noise = p[0] < noiseModes.count ? noiseModes[p[0]] : "unknown"
        case idMuteUpdated where p.count >= 2:
            s.muteL = p[0] != 0; s.muteR = p[1] != 0
        case idFindStop:
            s.findEnded = true
        case idAck where p.count >= 2:
            let v = p[1]
            switch p[0] {
            case idNoise: if v < noiseModes.count { s.noise = noiseModes[v] }
            case idSpatial: s.spatial = v == 1
            case idSeamless: if v <= 1 { s.seamless = v == 0 }
            case idLockTouchpad:
                if let touch = m.touchAcknowledgment {
                    s.touchOn = touch[1] == 1
                    s.tap = touch[2] == 1; s.double = touch[3] == 1; s.triple = touch[4] == 1; s.hold = touch[5] == 1
                    s.doubleCall = touch[6] == 1; s.holdCall = touch[7] == 1
                }
            case idEqualizer: s.eq = v < eqPresets.count ? eqPresets[v] : (v == 6 ? "custom" : "unknown")
            case idHoldActions:
                if m.verified, s.holdActions != nil, p.count >= 3, v <= 15, p[2] <= 15 { s.holdActions = (v << 4) | p[2] }
            case idEdgeVolume:
                if m.verified, s.edgeVolume != nil, v <= 1 { s.edgeVolume = v == 1 }
            case idAmbientLevel:
                if m.verified, s.ambientLevel != nil, v <= (s.extraHighAmbient ? 3 : 2) { s.ambientLevel = v }
            case idOneEarNoise:
                if m.verified, s.oneEarNoise != nil, v <= 1 { s.oneEarNoise = v == 1 }
            case idVoiceDetect:
                if m.verified, s.voiceDetect != nil, v <= 1 { s.voiceDetect = v == 1 }
            case idVoiceDuration:
                if m.verified, s.voiceSeconds != nil, voiceSeconds.indices.contains(v) { s.voiceSeconds = voiceSeconds[v] }
            case idMute: if p.count >= 3 { s.muteL = v != 0; s.muteR = p[2] != 0 }
            default: break
            }
        default: break
        }
        return s != before
    }

    private static let outOfEar: Set<String> = ["idle", "case"]
    static func findRefusal(_ s: State) -> String? {
        if s.wearing != 0 { return "Take both Buds out of your ears" }
        if !outOfEar.contains(s.placeL) || !outOfEar.contains(s.placeR) { return "Couldn’t confirm both Buds are out of your ears" }
        if s.placeL != "idle" && s.placeR != "idle" { return "Take at least one bud out of the case" }
        return nil
    }
}

/// EXPERIMENTAL wear status for Galaxy Buds on the Mac. While the Buds are connected here, open Samsung's serial channel
/// and read the status messages they push. May be refused by the Buds or the system; every outcome is logged.
final class BudsWear: NSObject, IOBluetoothRFCOMMChannelDelegate {
    private(set) var ear: Ear?
    private(set) var status = "off"
    private(set) var state = BudsProtocol.State()
    /// Called on the main thread when the earbuds report something new.
    var onState: ((BudsProtocol.State) -> Void)?
    private(set) var findActive = false
    private(set) var findMessage = ""
    private var findPlacementVerified = false
    private var findTimer: Timer?
    private var findStopPending = false
    private var seenAt = Date.distantPast
    private var channel: IOBluetoothRFCOMMChannel?
    private var buffer: [UInt8] = []
    private var crc = BudsProtocol.CrcStats()
    private var address = ""
    private var connecting = false
    private var failures = 0
    private var nextTryAt = Date.distantPast
    private var holdUntil = Date.distantPast
    private var reportOnChannel = false
    private var nextWearPoll = Date.distantPast
    private var nextBatteryPoll = Date.distantPast
    private(set) var batteryAt = Date.distantPast
    var batteryAge: TimeInterval? {
        let age = Date().timeIntervalSince(batteryAt)
        return age >= 0 && age < 600 ? age : nil
    }
    private let wearPollInterval: TimeInterval = 0.65
    private let uuidBytes: [UInt8] = [0x2E, 0x73, 0xA4, 0xAD, 0x33, 0x2D, 0x41, 0xFC, 0x90, 0xE2, 0x16, 0xBE, 0xF0, 0x65, 0x23, 0xF2]


    /// The wear state with its source: live from the channel (high), the last report for 20 s after the channel
    /// closes (low, never pauses or resumes), or assumed in the ears when nothing is known (low).
    var reading: EarReading {
        if channel?.isOpen() == true, reportOnChannel, let e = ear {
            return EarReading(ear: e, source: "buds-rfcomm", confidence: .high)
        }
        if let e = ear, Date().timeIntervalSince(seenAt) < 20 { return EarReading(ear: e, source: "last-known", confidence: .low) }
        return EarReading(ear: .both, source: "assumed", confidence: .low)
    }

    /// Call about once a second on the main thread.
    func update(address: String, owner: Bool, wanted: Bool, pollForWear: Bool = false) {
        self.address = address
        guard wanted, owner else { if channel != nil || status != "off" { close(); status = "off" }; return }
        if channel?.isOpen() == true,
           Date() >= nextBatteryPoll || (pollForWear && Date() >= nextWearPoll) {
            nextWearPoll = Date().addingTimeInterval(wearPollInterval)
            nextBatteryPoll = Date().addingTimeInterval(60)
            send(BudsProtocol.requestStatus)
        }
        guard channel == nil, !connecting, Date() >= nextTryAt, Date() >= holdUntil, !address.isEmpty else { return }
        connect()
    }

    private func fail(_ why: String) {
        connecting = false
        failures += 1
        status = "refused (\(why))"
        if failures == 1 || failures % 5 == 0 { Log.write("buds: wear channel failed: \(why)") }
        // Back off 2, 4, 8, 15 s so a refused channel never becomes a busy loop but comes back soon.
        nextTryAt = Date().addingTimeInterval(min(15, 2 * pow(2, Double(min(failures - 1, 3)))))
    }

    private func connect() {
        // IOBluetooth's own isConnected() can miss a connected pair, so ask the same check the claims use.
        guard let dev = IOBluetoothDevice(addressString: address), BlueUtil(path: "", address: address).fastConnected() == true else { return }
        connecting = true
        status = "connecting"
        let uuid = IOBluetoothSDPUUID(bytes: uuidBytes, length: 16)
        guard let record = dev.getServiceRecord(for: uuid) else {
            dev.performSDPQuery(nil)
            fail("service not found yet")
            nextTryAt = Date().addingTimeInterval(3)
            return
        }
        var id: BluetoothRFCOMMChannelID = 0
        guard record.getRFCOMMChannelID(&id) == kIOReturnSuccess else { fail("no serial channel"); return }
        var ch: IOBluetoothRFCOMMChannel?
        let r = dev.openRFCOMMChannelAsync(&ch, withChannelID: id, delegate: self)
        if r != kIOReturnSuccess { fail("open error \(r)"); return }
        channel = ch
    }

    // MARK: commands

    @discardableResult
    func send(_ bytes: [UInt8]) -> Bool {
        guard let ch = channel, ch.isOpen() else { return false }
        var b = bytes
        return ch.writeSync(&b, length: UInt16(b.count)) == kIOReturnSuccess
    }
    var onEqualizerChoice: ((String) -> Void)?
    var ownEqualizer: () -> String? = { nil }

    private var setting: (token: UUID, id: Int, value: Int, commit: () -> Void)?
    private(set) var settingMessage: String?
    var settingPending: Bool { setting != nil }

    private func finishSetting(_ message: String?) {
        setting = nil
        settingMessage = message
        onState?(state)
    }

    private func set(_ bytes: [UInt8], expected: Int? = nil, commit: @escaping () -> Void = {}) {
        guard setting == nil, !fitActive else { return }
        let token = UUID()
        setting = (token, Int(bytes[3]), expected ?? Int(bytes[4]), commit)
        settingMessage = "Waiting for the Buds to confirm."
        guard send(bytes) else { finishSetting("Couldn’t send the change to the Buds."); return }
        onState?(state)
        if [BudsProtocol.idEqualizer, BudsProtocol.idVoiceDetect, BudsProtocol.idVoiceDuration, BudsProtocol.idAmbientLevel, BudsProtocol.idOneEarNoise,
            BudsProtocol.idHoldActions, BudsProtocol.idEdgeVolume].contains(Int(bytes[3])) || expected != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.setting?.token == token else { return }
                self.send(BudsProtocol.requestStatus)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.setting?.token == token else { return }
            self.finishSetting("The Buds didn’t confirm the change.")
        }
    }

    func setNoise(_ m: String) { set(BudsProtocol.noiseCommand(m)) }
    func setEq(_ p: String) { set(BudsProtocol.eqCommand(p)) { [weak self] in self?.onEqualizerChoice?(p) } }
    func setHoldAction(_ action: Int, left: Bool) {
        guard let current = state.holdActions, let pair = BudsProtocol.holdActionsFor(current, left: left, action: action) else { return }
        set(BudsProtocol.encode(BudsProtocol.idHoldActions, [UInt8(pair >> 4), UInt8(pair & 15)]), expected: pair)
    }

    func setHoldEnabled(_ on: Bool) {
        guard state.holdActions != nil, state.touchOn == true else { return }
        set(BudsProtocol.touchCommand(true, state, hold: on), expected: on ? 3 : 2)
    }

    func setEdgeVolume(_ on: Bool) {
        if state.edgeVolume != nil { set(BudsProtocol.encode(BudsProtocol.idEdgeVolume, [on ? 1 : 0])) }
    }

    private(set) var fitActive = false
    private(set) var fitMessage = ""
    private var fitTimer: Timer?
    private var fitReadyAt = Date.distantPast

    func startFit() {
        guard !fitActive, !settingPending, !findActive, channel?.isOpen() == true, Date() >= fitReadyAt else { return }
        guard state.holdActions != nil, findPlacementVerified, state.wearing == 2 else {
            fitMessage = "Wear both Buds to start the fit test."
            onState?(state)
            return
        }
        guard send(BudsProtocol.encode(BudsProtocol.idFit, [1])) else {
            fitMessage = "Couldn’t start the fit test."
            onState?(state)
            return
        }
        fitActive = true
        fitMessage = "Checking the fit. Keep both Buds in."
        fitTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { [weak self] _ in
            self?.finishFit("No fit result received. Try again.")
        }
        onState?(state)
    }

    func cancelFit() { finishFit("Fit test cancelled.") }

    private func finishFit(_ message: String) {
        guard fitActive else { return }
        fitActive = false
        fitMessage = message
        fitTimer?.invalidate()
        fitTimer = nil
        fitReadyAt = Date().addingTimeInterval(1)
        send(BudsProtocol.encode(BudsProtocol.idFit, [0]))
        onState?(state)
    }

    func setAmbientLevel(_ level: Int) {
        guard state.noise == "ambient", state.ambientLevel != nil, (0 ... (state.extraHighAmbient ? 3 : 2)).contains(level) else { return }
        set(BudsProtocol.encode(BudsProtocol.idAmbientLevel, [UInt8(level)]))
    }

    func setOneEarNoise(_ on: Bool) {
        if state.oneEarNoise != nil { set(BudsProtocol.encode(BudsProtocol.idOneEarNoise, [on ? 1 : 0])) }
    }

    func setVoiceDetect(_ on: Bool) {
        if state.voiceDetect != nil { set(BudsProtocol.voiceDetectCommand(on)) }
    }

    func setVoiceDuration(_ seconds: Int) {
        if state.voiceDetect == true, state.voiceSeconds != nil, let command = BudsProtocol.voiceDurationCommand(seconds) { set(command) }
    }

    func setSeamless(_ on: Bool) { set(BudsProtocol.seamlessCommand(on)) }
    func setTouch(_ on: Bool) {
        set(BudsProtocol.touchCommand(on, state), expected: on ? 1 : 0)
    }

    func findStart() {
        guard !findActive, !fitActive else { return }
        guard channel?.isOpen() == true else { findMessage = "Buds are not connected to this Mac"; onState?(state); return }
        guard findPlacementVerified else { findMessage = "Waiting for the Buds to report their position"; onState?(state); return }
        if let why = BudsProtocol.findRefusal(state) { findMessage = why; onState?(state); return }
        guard send(BudsProtocol.encode(BudsProtocol.idFindStart)) else { findMessage = "Couldn’t ring the Buds"; onState?(state); return }
        findActive = true
        findMessage = "Ringing"
        findTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: false) { [weak self] _ in self?.findStop() }
        onState?(state)
    }

    func findStop() {
        guard findActive, !findStopPending else { return }
        guard send(BudsProtocol.encode(BudsProtocol.idFindStop)) else {
            finishFind("Couldn’t send Stop to the Buds")
            return
        }
        findStopPending = true
        findMessage = "Stopping search…"
        findTimer?.invalidate()
        findTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            self?.finishFind("Stop sent. The Buds didn’t confirm.")
        }
        onState?(state)
    }

    private func finishFind(_ message: String) {
        guard findActive else { return }
        findActive = false
        findStopPending = false
        findMessage = message
        findTimer?.invalidate(); findTimer = nil
        onState?(state)
    }

    /// Closes the status channel before EarHop disconnects the Buds, and keeps it closed for a few seconds.
    /// An open channel kept the Bluetooth link alive and made the disconnect take about 10 s.
    func suspend(_ seconds: TimeInterval) {
        holdUntil = Date().addingTimeInterval(seconds)
        if channel != nil { Log.write("buds: closing wear channel before disconnect"); close(); status = "off" }
    }

    private func close() {
        finishFit("The Buds disconnected. Reconnect and try again.")
        if findActive {
            if !findStopPending { send(BudsProtocol.encode(BudsProtocol.idFindStop)) }
            finishFind("Connection closed before the Buds confirmed Stop")
        }
        let old = channel
        channel = nil
        batteryAt = .distantPast
        if settingPending { finishSetting("Connection closed before the Buds confirmed the change.") }
        if reportOnChannel { seenAt = Date() }
        reportOnChannel = false
        findPlacementVerified = false
        buffer.removeAll()
        connecting = false
        old?.close()
    }

    func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        guard let rfcommChannel, channel === rfcommChannel else { return }
        connecting = false
        if error == kIOReturnSuccess {
            failures = 0
            crc = BudsProtocol.CrcStats()
            let caseLevel = state.battCase
            state = BudsProtocol.State()
            state.battCase = caseLevel
            settingMessage = nil
            fitMessage = ""
            onState?(state)
            status = "connected"
            send(BudsProtocol.requestStatus)
            nextWearPoll = Date().addingTimeInterval(wearPollInterval)
            nextBatteryPoll = Date().addingTimeInterval(60)
            Log.write("buds: wear channel open")
            // Restore the equalizer only after a stable connection. The Buds retain their current noise mode.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak rfcommChannel] in
                guard let self, let rfcommChannel, self.channel === rfcommChannel else { return }
                guard self.reportOnChannel, let eq = self.ownEqualizer(), self.state.eq != eq else { return }
                self.set(BudsProtocol.eqCommand(eq)) { Log.write("buds: confirmed this Mac's equalizer \(eq)") }
            }
        } else {
            channel = nil
            fail("open status \(error)")
        }
    }

    func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let rfcommChannel, channel === rfcommChannel else { return }
        buffer.append(contentsOf: UnsafeBufferPointer(start: dataPointer.assumingMemoryBound(to: UInt8.self), count: dataLength))
        let hadGood = crc.good, hadBad = crc.bad
        let msgs = BudsProtocol.extract(&buffer, crc: crc)
        if hadGood == 0 && crc.good > 0 { Log.write("buds: frame checksums verified, bad frames are now dropped") }
        if crc.bad > hadBad && (crc.bad == 1 || crc.bad % 20 == 0) {
            Log.write("buds: \(crc.bad) frames with a bad checksum")
        }
        for m in msgs {
            let wasEar = ear
            let hadRevision = state.revision
            let changed = BudsProtocol.apply(m, &state)
            if hadRevision < 0, state.revision >= 0 {
                Log.write("buds: status rev \(state.revision) noise=\(state.noise) eq=\(state.eq) battery L\(state.battL) R\(state.battR) case \(state.battCase) spatial=\(String(describing: state.spatial)) touch=\(String(describing: state.touchOn)) quickConnect=\(String(describing: state.seamless))")
            }
            if state.findEnded {
                state.findEnded = false
                if m.verified { finishFind("The Buds stopped the search") }
            }
            if m.reportsPlacement {
                if m.verified {
                    batteryAt = state.battL >= 0 || state.battR >= 0 || state.caseLive ? Date() : .distantPast
                }
                let e = state.ear
                if e != wasEar { Log.write("buds: wear \(wasEar.map { "\($0)" } ?? "?") -> \(e) (L=\(state.placeL) R=\(state.placeR))") }
                ear = e
                seenAt = Date()
                reportOnChannel = true
                findPlacementVerified = m.verified
                if findActive {
                    if !findPlacementVerified || BudsProtocol.findRefusal(state) != nil { findStop() }
                }
            }
            if fitActive, m.verified {
                if m.reportsPlacement, state.wearing != 2 { finishFit("A Bud was removed. Wear both and try again.") }
                else if let result = m.fitResult { finishFit(result) }
            }
            if let request = setting, m.confirms(id: request.id, value: request.value) {
                finishSetting(nil)
                request.commit()
            } else if changed { onState?(state) }
        }
    }

    func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        guard let rfcommChannel, channel === rfcommChannel else { return }
        Log.write("buds: wear channel closed")
        close()
        status = "closed"
        nextTryAt = Date().addingTimeInterval(3)
    }
}
