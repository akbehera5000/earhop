import AudioToolbox
import CoreAudio
import Foundation

/// Low battery alerts: at 20 % and again at 10 % for each part (left, right, case), once each until it charges or
/// rises above 25 %. Same rule as BatteryAlerts in EarPolicy.kt. Pure, tested by the self test.
struct BatteryAlerts {
    private var fired: [String: Int] = [:]

    /// The threshold just crossed (20 or 10) for this part, or nil.
    mutating func update(_ part: String, level: Int, charging: Bool) -> Int? {
        guard level >= 0 else { return nil }
        if charging || level > 25 { fired[part] = nil; return nil }
        let f = fired[part] ?? 101
        if level <= 10 && f > 10 { fired[part] = 10; return 10 }
        if level <= 20 && f > 20 { fired[part] = 20; return 20 }
        return nil
    }
}

enum MediaOutput {
    case speaker, earbuds, other, unknown

    func blocksHandoff(settling: Bool, stableFor: TimeInterval) -> Bool {
        self == .other && (!settling || stableFor >= 0.5)
    }
}

struct SpeakerPolicy {
    enum Action { case toSpeaker, toEarbuds }

    static let budsWearSettle: TimeInterval = 1.5
    static let budsOutputSettle: TimeInterval = 0.5

    private(set) var onSpeaker = false
    private var wear: Ear = .unknown
    private var lastKnownWear: Ear = .unknown
    private var wearSince = Date.distantPast
    private var attempted: Action?
    private var attempts = 0
    private var retryAt = Date.distantPast
    private var pending: Action?
    private var sawSelectedOutput = false

    mutating func routed(_ action: Action, ok: Bool) {
        guard pending == action else { return }
        pending = nil
        if ok { onSpeaker = action == .toSpeaker; attempts = 2 }
    }

    mutating func update(now: Date, enabled: Bool, owner: Bool, ear: EarReading, output: MediaOutput, call: Bool,
                         wearSettle: TimeInterval = 1, recoverPlayback: Bool = false) -> Action? {
        guard owner else { self = SpeakerPolicy(); return nil }
        let verifiedWear: Ear = !ear.trusted ? .unknown : (ear.ear == .none ? .none : .both)
        if verifiedWear != wear {
            if verifiedWear != .unknown && verifiedWear != lastKnownWear {
                lastKnownWear = verifiedWear
                attempted = nil
                attempts = 0
                pending = nil
            }
            wear = verifiedWear
            wearSince = now
        }
        // Leave a subsequent explicit change away from a known output alone.
        if output == .earbuds || output == .other { sawSelectedOutput = true }
        if output == .other || (output == .earbuds && onSpeaker) {
            onSpeaker = false
            if wear == .none {
                attempted = .toSpeaker
                attempts = 2
            }
        }
        guard !call, output != .unknown, now.timeIntervalSince(wearSince) >= wearSettle else { return nil }
        let action: Action
        if enabled && wear == .none && output == .earbuds { action = .toSpeaker }
        else if output == .speaker && ((onSpeaker && (!enabled || wear == .both)) ||
            (recoverPlayback && !sawSelectedOutput && wear == .both)) { action = .toEarbuds }
        else { return nil }
        guard pending == nil, attempted != action || attempts < 2 && now >= retryAt else { return nil }
        if attempted != action { attempts = 0 }
        attempted = action
        attempts += 1
        retryAt = now.addingTimeInterval(2)
        pending = action
        return action
    }
}

/// Switches the Mac's sound output between the built-in speakers and the earbuds, which stay connected throughout.
enum OutputRoute {
    private static func prop(_ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func devices() -> [AudioDeviceID] {
        var a = prop(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func transport(_ id: AudioDeviceID) -> UInt32 {
        var a = prop(kAudioDevicePropertyTransportType)
        var t: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &t) == noErr ? t : 0
    }

    static func hasOutput(_ id: AudioDeviceID) -> Bool {
        hasStreams(id, scope: kAudioObjectPropertyScopeOutput)
    }

    private static func hasStreams(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Bool {
        var a = prop(kAudioDevicePropertyStreams, scope)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &size) == noErr && size > 0
    }

    private static func uid(_ id: AudioDeviceID) -> String {
        var a = prop(kAudioDevicePropertyDeviceUID)
        var u: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &size, &u) == noErr, let s = u?.takeRetainedValue() else { return "" }
        return s as String
    }

    static var defaultOutput: AudioDeviceID {
        defaultDevice(kAudioHardwarePropertyDefaultOutputDevice)
    }

    static var defaultInput: AudioDeviceID {
        defaultDevice(kAudioHardwarePropertyDefaultInputDevice)
    }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var a = prop(selector)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &id)
        return id
    }

    static func mediaOutput(for address: String) -> MediaOutput {
        let current = defaultOutput
        if current == 0 { return .unknown }
        if matches(current, address: address) { return .earbuds }
        if current == speakers { return .speaker }
        // Core Audio can still select an endpoint whose properties have disappeared during a route change.
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var property = prop(kAudioDevicePropertyDeviceIsAlive)
        guard AudioObjectGetPropertyData(current, &property, 0, nil, &size, &alive) == noErr,
              alive != 0, hasOutput(current), !uid(current).isEmpty else { return .unknown }
        return .other
    }

    /// The Mac's own speakers.
    static var speakers: AudioDeviceID? {
        devices().first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasOutput($0) }
    }

    static var builtInMic: AudioDeviceID? {
        devices().first { transport($0) == kAudioDeviceTransportTypeBuiltIn && hasStreams($0, scope: kAudioObjectPropertyScopeInput) }
    }

    static func setInput(_ id: AudioDeviceID) -> Bool {
        guard devices().contains(id), hasStreams(id, scope: kAudioObjectPropertyScopeInput) else { return false }
        return setDevice(id, selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    static func matches(_ device: AudioDeviceID, address: String) -> Bool {
        let want = address.lowercased().filter { $0.isHexDigit }
        guard want.count == 12 else { return false }
        let t = transport(device)
        return (t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE) &&
            uid(device).lowercased().filter { $0.isHexDigit }.contains(want)
    }

    /// The earbuds' output device: Bluetooth, with this address in its ID.
    static func earbuds(_ address: String) -> AudioDeviceID? {
        devices().first { hasOutput($0) && matches($0, address: address) }
    }

    @discardableResult
    private static func setDefault(_ id: AudioDeviceID) -> Bool {
        setDevice(id, selector: kAudioHardwarePropertyDefaultOutputDevice) && defaultOutput == id
    }

    private static func setDevice(_ id: AudioDeviceID, selector: AudioObjectPropertySelector) -> Bool {
        var a = prop(selector)
        var dev = id
        let r = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &dev)
        return r == noErr
    }

    /// The default output's volume, 0 to 1 (nil when the device has no volume control).
    static var volume: Float? {
        get { volume(of: defaultOutput) }
        set { if let newValue { _ = setVolume(newValue, on: defaultOutput) } }
    }

    static func volume(of id: AudioDeviceID) -> Float? {
        var a = prop(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
        var v = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &size, &v) == noErr ? v : nil
    }

    static func setVolume(_ volume: Float, on id: AudioDeviceID) -> Bool {
        var a = prop(kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioObjectPropertyScopeOutput)
        var v = Float32(min(1, max(0, volume)))
        return AudioObjectSetPropertyData(id, &a, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    static func restore(_ original: AudioDeviceID, ifUsing address: String) {
        guard matches(defaultOutput, address: address), original != 0,
              !matches(original, address: address), devices().contains(original), hasOutput(original) else { return }
        if setDefault(original) { Log.write("speaker: restored previous output after an unconfirmed handoff") }
    }

    static func toSpeakers() -> Bool {
        guard let s = speakers else { Log.write("speaker: no built-in speakers found"); return false }
        let ok = setDefault(s)
        Log.write(ok ? "speaker: sound on the Mac's speakers" : "speaker: could not switch the sound output to the speakers")
        return ok
    }

    /// Both pairs connected to this Mac: macOS plays on the one connected last, which can be the pair in its case.
    /// When the sound is on the other pair, move it to the pair EarHop uses. Any other output (speakers, a display)
    /// is left alone. Returns true when it moved the sound.
    static func follow(active: String, other: String) -> Bool {
        guard let a = earbuds(active), let o = earbuds(other), defaultOutput == o else { return false }
        let ok = setDefault(a)
        Log.write(ok ? "earbuds: sound moved to the pair in use (both pairs connected)" : "earbuds: could not move the sound to the pair in use")
        return ok
    }

    static func toEarbuds(_ address: String) -> Bool {
        guard let e = earbuds(address) else { Log.write("speaker: the earbuds' audio device is gone, nothing to switch back to"); return false }
        let ok = setDefault(e)
        Log.write(ok ? "speaker: sound back on the earbuds" : "speaker: could not switch the sound output back to the earbuds")
        return ok
    }
}
