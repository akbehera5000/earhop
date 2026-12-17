import Foundation
import IOBluetooth
import CoreAudio

/// Connects and disconnects the earbuds. Everything runs inside the app through macOS Bluetooth (IOBluetooth); the
/// Homebrew tool blueutil is optional and only used as a second try when it is installed.
struct BlueUtil {
    let path: String
    let address: String

    var available: Bool { !address.isEmpty }
    /// Whether the optional blueutil tool is installed at the configured path.
    var hasTool: Bool { FileManager.default.isExecutableFile(atPath: path) }

    @discardableResult
    private func run(_ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { Log.write("blueutil: \(error)"); return nil }
        p.waitUntilExit()
        return String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Instant connection check (no process spawn). nil if the device is unknown.
    /// IOBluetooth's isConnected() can keep answering "not connected" after macOS connected the earbuds (seen with
    /// Galaxy Buds: macOS's Bluetooth log showed HFP, AVRCP and A2DP up while both the address lookup and the paired list
    /// said false, so every claim "failed"). The earbuds' audio device in CoreAudio, whose ID carries the Bluetooth
    /// address, is the dependable sign, so it counts too. Any one saying connected counts.
    func fastConnected() -> Bool? {
        guard !address.isEmpty, let d = IOBluetoothDevice(addressString: address) else { return nil }
        if d.isConnected() { return true }
        if BlueUtil.pairedDevice(address)?.isConnected() ?? false { return true }
        let audio = BlueUtil.audioConnected(address)
        BlueUtil.stateLock.lock(); defer { BlueUtil.stateLock.unlock() }
        if audio != BlueUtil.lastAudioOnly {
            BlueUtil.lastAudioOnly = audio
            BlueUtil.audioOnlySince = audio ? Date() : nil
            BlueUtil.disagreeLogged = false
            if audio { Log.write("connect: IOBluetooth says not connected but the earbuds' audio device is present; counting them as connected") }
        } else if audio, let since = BlueUtil.audioOnlySince, Date().timeIntervalSince(since) > 5, !BlueUtil.disagreeLogged {
            // Rechecked after 5 s (fix 7): still only the audio device says so. Logged once with what the others report,
            // so a wrong "owner" shows up in the log.
            BlueUtil.disagreeLogged = true
            Log.write("connect: after 5 s IOBluetooth still says not connected while the audio device is alive\(BlueUtil.peerOwners().map { "; \($0) reports it has the earbuds" } ?? "")")
        }
        return audio
    }

    private static var lastAudioOnly = false
    private static let stateLock = NSLock()
    private static var audioOnlySince: Date?
    private static var disagreeLogged = false
    /// The other devices that report having the earbuds, for the disagreement line (set by the app from the main
    /// thread, read from the claim thread, hence the lock).
    private static var holders: String?
    private static let holdersLock = NSLock()
    static func setPeerOwners(_ v: String?) { holdersLock.lock(); holders = v; holdersLock.unlock() }
    static func peerOwners() -> String? { holdersLock.lock(); defer { holdersLock.unlock() }; return holders }

    /// True when CoreAudio lists a Bluetooth audio device for this address (present exactly while its audio is connected).
    static func audioConnected(_ address: String, stereoOutput: Bool = false, selectedOutput: Bool = false,
                               checkAirPodsInput: Bool = true, requireOutput: Bool = false) -> Bool {
        let want = address.lowercased().filter { $0.isHexDigit }
        guard want.count == 12 else { return false }
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &size, &ids) == noErr else { return false }
        let selected = selectedOutput ? OutputRoute.defaultOutput : nil
        for id in ids {
            if let selected, id != selected { continue }
            var tp = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
            var transport: UInt32 = 0
            var tz = UInt32(MemoryLayout<UInt32>.size)
            guard AudioObjectGetPropertyData(id, &tp, 0, nil, &tz, &transport) == noErr,
                  transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE else { continue }
            var up = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
            var uid: Unmanaged<CFString>?
            var uz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            guard AudioObjectGetPropertyData(id, &up, 0, nil, &uz, &uid) == noErr, let s = uid?.takeRetainedValue() as String? else { continue }
            guard s.lowercased().filter({ $0.isHexDigit }).contains(want) else { continue }
            // A device that is still listed but no longer alive is the moment after the earbuds left (fix 7): it does
            // not count, or the Mac would think it still has them.
            var al = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
                                                mElement: kAudioObjectPropertyElementMain)
            var alive: UInt32 = 1
            var az = UInt32(MemoryLayout<UInt32>.size)
            let live = AudioObjectGetPropertyData(id, &al, 0, nil, &az, &alive) == noErr
            if live && alive == 0 { continue }
            if requireOutput || selectedOutput || stereoOutput {
                guard live, OutputRoute.hasOutput(id) else { continue }
            }
            if stereoOutput {
                var fs = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamFormat,
                                                    mScope: kAudioDevicePropertyScopeOutput,
                                                    mElement: kAudioObjectPropertyElementMain)
                var format = AudioStreamBasicDescription()
                var fsz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
                guard AudioObjectGetPropertyData(id, &fs, 0, nil, &fsz, &format) == noErr,
                      format.mChannelsPerFrame >= 2, format.mSampleRate >= 44_100 else { continue }
                if selectedOutput, checkAirPodsInput, AudioMonitor.inputIsRunning(on: address) { continue }
                if selectedOutput, !physicalStereo(ifAvailableOn: id) { continue }
            }
            return true
        }
        return false
    }
    /// A Bluetooth voice link can keep Core Audio's virtual stream at 48 kHz while the physical link is mono.
    private static func physicalStereo(ifAvailableOn id: AudioDeviceID) -> Bool {
        var property = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                  mScope: kAudioObjectPropertyScopeOutput,
                                                  mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &property, 0, nil, &size) == noErr, size > 0 else { return true }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(id, &property, 0, nil, &size, &streams) == noErr else { return true }
        property.mSelector = kAudioStreamPropertyPhysicalFormat
        property.mScope = kAudioObjectPropertyScopeGlobal
        var found = false
        for stream in streams {
            var format = AudioStreamBasicDescription()
            size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioObjectGetPropertyData(stream, &property, 0, nil, &size, &format) == noErr,
                  format.mSampleRate > 0, format.mChannelsPerFrame > 0 else { continue }
            found = true
            if format.mChannelsPerFrame >= 2, format.mSampleRate >= 44_100 { return true }
        }
        return !found
    }

    private static var pairedCache: (at: Date, list: [IOBluetoothDevice]) = (.distantPast, [])
    private static let cacheLock = NSLock()

    /// The paired device with this address, from a list refreshed at most twice a second.
    static func pairedDevice(_ address: String) -> IOBluetoothDevice? {
        let want = normalize(address)
        cacheLock.lock(); defer { cacheLock.unlock() }
        if Date().timeIntervalSince(pairedCache.at) > 0.5 {
            pairedCache = (Date(), (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? [])
        }
        return pairedCache.list.first { normalize($0.addressString ?? "") == want }
    }

    static func normalize(_ a: String) -> String { a.lowercased().replacingOccurrences(of: ":", with: "-") }

    func isConnected() -> Bool { fastConnected() ?? (hasTool && run(["--is-connected", address]) == "1") }

    /// Asks macOS to connect the earbuds, without waiting: the caller watches the link and moves on once it is up.
    /// macOS then brings up the audio profiles of a paired audio device by itself, as it does from the Bluetooth menu.
    func startConnectInApp(pageTimeout: BluetoothHCIPageTimeout? = nil, waiter: ConnectWaiter = .shared) {
        let addr = address
        DispatchQueue.main.async {
            guard let d = IOBluetoothDevice(addressString: addr) else { Log.write("connect: device \(addr) unknown to macOS"); return }
            let r: IOReturn
            if let pageTimeout {
                // Keep the callback target alive even if the claim is cancelled before macOS replies.
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { withExtendedLifetime(waiter) {} }
                r = d.openConnection(waiter, withPageTimeout: pageTimeout, authenticationRequired: false)
                if r != kIOReturnSuccess { waiter.recordFailure() }
                Log.write("connect: Buds first page timeout \(pageTimeout) Bluetooth slots")
            } else {
                r = d.openConnection(waiter)
            }
            Log.write("connect: asked macOS to connect (status \(r))")
        }
    }

    /// Starts blueutil --connect without waiting for it. Only used when the tool is installed.
    func startConnect() -> Process? {
        guard hasTool else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["--connect", address]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { Log.write("blueutil: \(error)"); return nil }
        return p
    }
    /// Disconnects in process first (fast), and falls back to blueutil only when the link is still up after 3 s.
    @discardableResult
    func disconnect() -> Bool {
        if let d = IOBluetoothDevice(addressString: address) {
            var r: IOReturn = kIOReturnError
            if Thread.isMainThread { r = d.closeConnection() } else { DispatchQueue.main.sync { r = d.closeConnection() } }
            for _ in 0 ..< 20 {
                if !(fastConnected() ?? true) { Log.write("disconnect: closed in app (status \(r))"); return true }
                Thread.sleep(forTimeInterval: 0.15)
            }
            Log.write("disconnect: still connected after in-app close (status \(r)), using blueutil")
        }
        let result = run(["--disconnect", address])
        Log.write("blueutil disconnect: \(result ?? "failed")")
        // Core Audio can retain the device after the Bluetooth link has gone down.
        if fastConnected() == false { return true }
        return Self.releaseConfirmed(nativeDisconnected: run(["--is-connected", address]) == "0",
                                          selectedOutput: Self.audioConnected(address, selectedOutput: true))
    }

    static func releaseConfirmed(nativeDisconnected: Bool, selectedOutput: Bool) -> Bool {
        nativeDisconnected && !selectedOutput
    }

    struct Paired: Identifiable { let name: String; let address: String; var id: String { address } }

    /// Lists paired devices from macOS Bluetooth.
    static func paired() -> [Paired] {
        let list = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        return list.compactMap { d in
            guard let a = d.addressString else { return nil }
            return Paired(name: d.name ?? a, address: a.lowercased().replacingOccurrences(of: ":", with: "-"))
        }
    }

    /// Lists paired devices using `blueutil --paired --format json`.
    static func paired(path: String) -> [Paired] {
        guard FileManager.default.isExecutableFile(atPath: path) else { return [] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["--paired", "--format", "json"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = Pipe()
        guard (try? p.run()) != nil else { return [] }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr.compactMap {
            guard let a = $0["address"] as? String else { return nil }
            return Paired(name: ($0["name"] as? String) ?? a, address: a)
        }
    }
}

/// Receives the result of an in-app connect, for the log. The link itself is watched by the caller.
final class ConnectWaiter: NSObject {
    static let shared = ConnectWaiter()
    private let resultLock = NSLock()
    private var didFail = false

    var failed: Bool {
        resultLock.lock(); defer { resultLock.unlock() }
        return didFail
    }

    func recordFailure() {
        resultLock.lock(); defer { resultLock.unlock() }
        didFail = true
    }

    @objc func connectionComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        if status != kIOReturnSuccess { recordFailure() }
        let addr = device?.addressString ?? ""
        Log.write("connect: macOS finished connecting (status \(status)), IOBluetooth says \(device?.isConnected() ?? false), " +
            "audio device \(BlueUtil.audioConnected(addr) ? "present" : "not yet")")
    }
}
