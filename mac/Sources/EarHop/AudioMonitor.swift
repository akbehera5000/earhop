import Foundation
import CoreAudio
import AppKit
import ApplicationServices

enum AudioMonitor {
    /// True when the default output device has a running stream anywhere.
    static func isPlaying() -> Bool {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    /// True when the default input device (a microphone) is in use, a sign of a call or dictation.
    static func isMicInUse() -> Bool { inputIsRunning(on: nil) }

    static func inputIsRunning(on address: String?, separateFromOutput: Bool = false) -> Bool {
        var dev = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr else { return false }
        if separateFromOutput, dev == OutputRoute.defaultOutput { return false }
        if let address, !OutputRoute.matches(dev, address: address) { return false }
        var running: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &running) == noErr else { return false }
        return running != 0
    }

    /// Bundle ids of processes currently producing audio output, or nil if the API is unavailable.
    static func outputApps() -> [String]? { processActivity().apps }

    static func processActivity(includeInput: Bool = false) -> (apps: [String]?, inputApps: [String]?) {
        guard #available(macOS 14.2, *) else { return (nil, nil) }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else { return (nil, nil) }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return (nil, nil) }
        var apps: [String] = []
        var inputApps: [String] = []
        for id in ids {
            var running: UInt32 = 0
            var s = UInt32(MemoryLayout<UInt32>.size)
            var a = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                               mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            let output = AudioObjectGetPropertyData(id, &a, 0, nil, &s, &running) == noErr && running != 0
            var input = false
            if includeInput {
                a.mSelector = kAudioProcessPropertyIsRunningInput
                s = UInt32(MemoryLayout<UInt32>.size)
                input = AudioObjectGetPropertyData(id, &a, 0, nil, &s, &running) == noErr && running != 0
            }
            if input {
                // A system-audio tap can report active input with no recording device.
                a.mSelector = kAudioProcessPropertyDevices
                a.mScope = kAudioObjectPropertyScopeInput
                var inputDeviceBytes: UInt32 = 0
                input = AudioObjectGetPropertyDataSize(id, &a, 0, nil, &inputDeviceBytes) == noErr && inputDeviceBytes > 0
                a.mScope = kAudioObjectPropertyScopeGlobal
            }
            guard output || input else { continue }
            var cf: Unmanaged<CFString>?
            var bs = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            a.mSelector = kAudioProcessPropertyBundleID
            let name: String
            if AudioObjectGetPropertyData(id, &a, 0, nil, &bs, &cf) == noErr, let b = cf?.takeRetainedValue() as String?, !b.isEmpty {
                name = b
            } else {
                name = "unknown"
            }
            if output { apps.append(name) }
            if input { inputApps.append(name) }
        }
        return (apps, includeInput ? inputApps : nil)
    }

    /// Posting a media key needs the Accessibility permission. Rebuilding the app resets it, so check and ask.
    static var canPostKeys: Bool { AXIsProcessTrusted() || CGPreflightPostEventAccess() }

    static func requestKeyPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        _ = CGRequestPostEventAccess()
    }

    /// Opens the pane where Accessibility (Device Control and Data Access on newer macOS) is allowed.
    static func openKeyPermissionSettings() {
        let urls = ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
                    "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
                    "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
                    "x-apple.systempreferences:"]
        for u in urls {
            if let url = URL(string: u), NSWorkspace.shared.open(url) { return }
        }
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/System Settings.app"))
    }

    /// Sends the system Play/Pause media key.
    static func sendPlayPause() {
        if !canPostKeys {
            Log.write("media key blocked: allow EarHop in System Settings > Privacy & Security > Accessibility, then try again")
            requestKeyPermission()
        }
        let keyPlay = 16
        for down in [true, false] {
            let state = down ? 0xA : 0xB
            let data1 = (keyPlay << 16) | (state << 8)
            let ev = NSEvent.otherEvent(with: .systemDefined, location: .zero,
                                        modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                        timestamp: 0, windowNumber: 0, context: nil,
                                        subtype: 8, data1: data1, data2: -1)
            ev?.cgEvent?.post(tap: .cghidEventTap)
        }
    }
}

/// Tracks the default input only while AirPods are the output. Never changes an input the user selected.
struct VoiceTypingInput {
    private var previous: AudioDeviceID?
    private var selected: AudioDeviceID?
    private var verified = false
    private var overridden = false

    mutating func update(enabled: Bool, stereo: Bool, capturing: Bool, current: AudioDeviceID,
                         currentIsAirPods: Bool, builtIn: AudioDeviceID?, set: (AudioDeviceID) -> Bool) -> Bool {
        guard enabled else {
            if let previous, current == selected { _ = set(previous) }
            self = Self()
            return false
        }
        if let selected {
            if current == selected {
                verified = true
                return stereo
            }
            if verified || current != previous {
                overridden = true
                previous = nil
                self.selected = nil
            }
            return false
        }
        guard stereo, !capturing, !overridden, currentIsAirPods, let builtIn, set(builtIn) else {
            return stereo && current == builtIn
        }
        previous = current
        selected = builtIn
        return false
    }
}

/// Pause and play for the Mac. The Play/Pause key is a toggle: pressing it when the audio is already paused starts it
/// again, on the speakers once the earbuds are gone. So EarHop only sends explicit Pause and Play commands through the
/// system media service; they cannot restart paused audio.
///
/// EarHop never presses the toggle key on its own. It used to press it when audio still seemed to play 6 s after a
/// pause, but browsers keep their audio output open long after pausing, so that check was wrong and the key restarted
/// the music (logs of 2026-10-28, "apps: helper"). The key is used only when the user picks it in Settings, or when the
/// system media service is missing.
enum MediaControl {
    private typealias SendFn = @convention(c) (Int32, CFDictionary?) -> Bool
    private static let send: SendFn? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW),
              let p = dlsym(h, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(p, to: SendFn.self)
    }()
    private typealias NowPlayingPID = @convention(c) (DispatchQueue, @escaping @convention(block) (pid_t) -> Void) -> Void
    private static let playerPID: NowPlayingPID? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW),
              let symbol = dlsym(library, "MRMediaRemoteGetNowPlayingApplicationPID") else { return nil }
        return unsafeBitCast(symbol, to: NowPlayingPID.self)
    }()
    private typealias NowPlayingActivity = @convention(c) (DispatchQueue, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let playerPlaying: NowPlayingActivity? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW),
              let symbol = dlsym(library, "MRMediaRemoteGetNowPlayingApplicationIsPlaying") else { return nil }
        return unsafeBitCast(symbol, to: NowPlayingActivity.self)
    }()

    static func readPlayerPlaying(app: String, finished: @escaping (Bool) -> Void) {
        guard let playerPlaying else { return }
        playerPID?(.main) { pid in
            guard pid > 0, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == app else { return }
            playerPlaying(.main, finished)
        }
    }

    private static var callPlayerPID: pid_t?
    static func rememberCallPlayer(_ ticket: Int) {
        callPlayerPID = nil
        playerPID?(.main) { pid in
            if generation == ticket, pid > 0 { callPlayerPID = pid }
        }
    }

    static func otherPlaybackSincePause() -> Bool {
        let outputs = SoundFilter.fixedPairPlayback(AudioMonitor.outputApps() ?? [])
        return !PausedApps.playing(outputs, paused: pausedApps).isEmpty
    }

    private static let play: Int32 = 0, pause: Int32 = 1

    static var useKeyOnly = false
    /// Set by the app: whether this Mac is producing sound right now (only used for the log).
    static var isPlaying: () -> Bool = { AudioMonitor.isPlaying() }
    private static var generation = 0

    static var mode: String { (useKeyOnly || send == nil) ? "Play/Pause key" : "Pause and Play commands" }

    /// Short names of the apps producing sound, for the log.
    static func appNames() -> String {
        let a = AudioMonitor.outputApps() ?? []
        return a.isEmpty ? "none" : a.map { $0.split(separator: ".").last.map(String.init) ?? $0 }.joined(separator: ",")
    }

    static func pausePlayback() { remember(paused: true); command(pause, wantPlaying: false) }
    static func resumePlayback() { remember(paused: false); command(play, wantPlaying: true) }

    static func pauseForAudioRouteChange() -> Int? {
        guard command(pause, wantPlaying: false, explicitOnly: true) else { return nil }
        remember(paused: true)
        return generation
    }

    static func recordWearPause(sources: [String], at: Date) -> Int {
        generation += 1
        pausedApps = Set(sources)
        pausedAt = at
        return generation
    }

    static func finishWearResume(_ ticket: Int) {
        guard generation == ticket else { return }
        generation += 1
        remember(paused: false)
    }

    static func canResumeAfterAudioRouteChange(_ ticket: Int) -> Bool {
        generation == ticket && lastMediaKeyAt <= pausedAt
    }

    static func resumeAfterAudioRouteChange(_ ticket: Int) -> Bool {
        guard canResumeAfterAudioRouteChange(ticket),
              command(play, wantPlaying: true, explicitOnly: true) else { return false }
        remember(paused: false)
        return true
    }

    static let kasetBundleIdentifier = "com.sertacozercan.Kaset"

    // A browser output can stay open while paused, and the default device can lag a route change.
    private static var resumedVideo: (player: PlaybackFocus.BrowserPlayback, ticket: Int, start: Date,
                                      next: TimeInterval, confirmed: TimeInterval)?

    static func videoAdvancingAfterCall(playing: Bool, apps: [String], routeReady: @autoclosure () -> Bool) -> Bool {
        guard let video = resumedVideo else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        guard !playing, generation == video.ticket, Date().timeIntervalSince(video.start) < 20,
              lastMediaKeyAt <= video.start, routeReady() else {
            resumedVideo = nil
            return false
        }
        guard apps.contains(where: { PlaybackFocus.appID($0) == video.player.app }) else { return false }
        if now >= video.next {
            resumedVideo?.next = .infinity
            video.player.checkProgress { advanced in
                guard resumedVideo?.ticket == video.ticket else { return }
                let at = ProcessInfo.processInfo.systemUptime
                resumedVideo?.next = at + 0.4
                resumedVideo?.confirmed = advanced ? at : -.infinity
                if advanced && !video.confirmed.isFinite {
                    Log.write("media: interrupted video advancing after call in \(Int(Date().timeIntervalSince(video.start) * 1000)) ms")
                }
            }
        }
        return now - video.confirmed < 0.9
    }

    static func resumeAfterCall(_ ticket: Int, kaset: KasetPlayback?, browser: PlaybackFocus.BrowserPlayback?,
                                pausedSince: Date, routeReady: @escaping () -> Bool) -> Bool {
        if let browser {
            guard canResumeAfterAudioRouteChange(ticket), !isPlaying(), routeReady() else { return false }
            browser.resume(pausedSince: pausedSince) { requested in
                if requested {
                    Log.write("media: requested Play on the interrupted browser video after call")
                    if canResumeAfterAudioRouteChange(ticket) {
                        remember(paused: false)
                        let now = ProcessInfo.processInfo.systemUptime
                        resumedVideo = (browser, ticket, Date(), now + 0.2, -.infinity)
                    }
                } else {
                    Log.write("media: post-call browser resume skipped because the interrupted video was no longer available")
                }
            }
            return false
        }
        if let kaset, canResumeAfterAudioRouteChange(ticket) {
            readKasetPlayback { current in
                guard current?.canResume(kaset) == true else {
                    Log.write("media: post-call Kaset resume skipped because the track or player changed")
                    return
                }
                sendKasetCommand(0x706C6179, to: kaset.pid, stillNeeded: { // play
                    canResumeAfterAudioRouteChange(ticket) && !isPlaying() && routeReady()
                }) { status in
                    guard canResumeAfterAudioRouteChange(ticket) && routeReady() else { return }
                    if status == noErr {
                        Log.write("media: sent Play directly to the interrupted Kaset track after call")
                        generation += 1
                        remember(paused: false)
                    }
                }
            }
            return true
        }
        guard let expected = callPlayerPID, let playerPID else {
            Log.write("media: post-call resume skipped because the interrupted player could not be identified")
            return false
        }
        playerPID(.main) { current in
            guard current == expected, canResumeAfterAudioRouteChange(ticket), !otherPlaybackSincePause(),
                  !isPlaying(), routeReady() else {
                Log.write("media: post-call resume skipped because playback or the route changed")
                return
            }
            _ = resumeAfterAudioRouteChange(ticket)
        }
        return true
    }

    struct KasetPlayback {
        let pid: pid_t
        let playing: Bool
        let track: String?

        func canResume(_ interrupted: Self) -> Bool {
            !playing && interrupted.playing && pid == interrupted.pid && track != nil && track == interrupted.track
        }
    }

    static func kasetIsPlaying(_ finished: @escaping (Bool) -> Void) {
        readKasetPlayback { finished($0?.playing == true) }
    }

    static func readKasetPlayback(_ finished: @escaping (KasetPlayback?) -> Void) {
        guard let player = NSRunningApplication.runningApplications(withBundleIdentifier: kasetBundleIdentifier).first else {
            finished(nil)
            return
        }
        let pid = player.processIdentifier
        DispatchQueue.global(qos: .userInitiated).async {
            let target = NSAppleEventDescriptor(processIdentifier: pid)
            guard AEDeterminePermissionToAutomateTarget(target.aeDesc, 0x4B617374, 0x696E666F, false) == noErr else {
                DispatchQueue.main.async { finished(nil) }
                return
            }
            let event = NSAppleEventDescriptor(eventClass: 0x4B617374, eventID: 0x696E666F, targetDescriptor: target,
                                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            let reply = try? event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            let json = reply?.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))?.stringValue?.data(using: .utf8)
            let state = json.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let track = (state?["currentTrack"] as? [String: Any])?["videoId"] as? String
            let playback = (state?["isPlaying"] as? Bool).map {
                KasetPlayback(pid: pid, playing: $0, track: track?.isEmpty == false ? track : nil)
            }
            DispatchQueue.main.async { finished(playback) }
        }
    }

    static func sendKasetCommand(_ eventID: AEEventID, to pid: pid_t, stillNeeded: @escaping () -> Bool,
                                 finished: @escaping (OSStatus) -> Void) {
        let eventClass: AEEventClass = 0x4B617374 // Kast
        DispatchQueue.global(qos: .userInitiated).async {
            let target = NSAppleEventDescriptor(processIdentifier: pid)
            let permission = AEDeterminePermissionToAutomateTarget(target.aeDesc, eventClass, eventID, true)
            DispatchQueue.main.async {
                guard stillNeeded() else { return }
                guard permission == noErr, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == kasetBundleIdentifier else {
                    Log.write("media: Kaset automation unavailable (\(permission))")
                    finished(permission == noErr ? OSStatus(procNotFound) : permission)
                    return
                }
                let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: eventID, targetDescriptor: target,
                                                   returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                do {
                    _ = try event.sendEvent(options: [.noReply, .neverInteract], timeout: 1)
                    finished(noErr)
                } catch {
                    let code = (error as NSError).code
                    Log.write("media: Kaset command failed (\(code))")
                    finished(OSStatus(clamping: code))
                }
            }
        }
    }

    /// The apps that were producing sound when EarHop paused them, and when. Browsers keep (and reopen) their output
    /// after a pause without making a sound; that once counted as new playback and took the earbuds from the phone
    /// (2026-11-30). See `PausedApps`.
    private(set) static var pausedApps: Set<String> = []
    private(set) static var pausedAt = Date.distantPast

    private static func remember(paused: Bool) {
        pausedApps = paused ? Set(AudioMonitor.outputApps() ?? []) : []
        pausedAt = paused ? Date() : .distantPast
    }

    private static var lastActionSeen = Date.distantPast

    static var lastMediaKeyAt: Date {
        let type = CGEventType(rawValue: 14) ?? .keyDown
        return Date().addingTimeInterval(-CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: type))
    }

    /// Called every tick: a paused app is released when the user presses a media key, or presses a key or clicks while
    /// that app is in front. Typing in another app (a chat, an editor) does not release it.
    static func checkUserAction() {
        guard !pausedApps.isEmpty else { return }
        func ago(_ t: CGEventType) -> Date {
            Date().addingTimeInterval(-CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t))
        }
        let mediaKeyAt = lastMediaKeyAt
        let actionAt = [ago(.keyDown), ago(.leftMouseDown), ago(.rightMouseDown), ago(.otherMouseDown)].max() ?? .distantPast
        defer { lastActionSeen = max(actionAt, lastActionSeen) }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let mediaKey = mediaKeyAt > pausedAt
        let actedInApp = actionAt > pausedAt && actionAt > lastActionSeen && PausedApps.belongs(front, to: pausedApps)
        if mediaKey || actedInApp {
            Log.write("media: \(mediaKey ? "media key" : "you used \(front ?? "the app")"), paused apps count as playing again")
            pausedApps = []
        }
    }

    @discardableResult
    private static func command(_ cmd: Int32, wantPlaying: Bool, explicitOnly: Bool = false) -> Bool {
        if explicitOnly && (useKeyOnly || send == nil) { return false }
        generation += 1
        guard !useKeyOnly, let send = send else {
            Log.write("media: Play/Pause key (\(wantPlaying ? "play" : "pause"))")
            AudioMonitor.sendPlayPause()
            return true
        }
        let gen = generation
        let ok = send(cmd, nil)
        Log.write("media: explicit \(wantPlaying ? "play" : "pause") sent (accepted=\(ok), apps: \(appNames()))")
        // Observe only, never act: a browser's output can stay open for many seconds after a real pause.
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
            guard gen == generation, isPlaying() != wantPlaying else { return }
            Log.write("media: output still \(wantPlaying ? "silent" : "open") 6 s after explicit \(wantPlaying ? "play" : "pause") (apps: \(appNames())); no key is sent")
        }
        return ok
    }
}

struct MicrophonePause {
    private(set) var microphone: Bool?
    private var microphoneQuietSince: TimeInterval?
    private var lastPlayback = -Double.infinity
    private var playbackSources: Set<String> = []
    var resumeTicket: Int?
    private var quietSince: TimeInterval?
    private var stereo = MediaRouteHold()

    mutating func resumeIfReady(stereoReady: Bool, now: TimeInterval) -> Int? {
        guard resumeTicket != nil else { return nil }
        if microphone == false {
            if quietSince == nil { quietSince = now }
            if now - (quietSince ?? now) >= 5 { cancelResume(); return nil }
        } else {
            quietSince = nil
        }
        // Core Audio can report stereo before the AirPods finish switching profiles.
        guard stereo.update(ready: microphone == false && stereoReady, now: now, interval: 0.85) else { return nil }
        let ticket = resumeTicket
        cancelResume()
        return ticket
    }

    mutating func armResume(_ ticket: Int) {
        cancelResume()
        if !playbackSources.isEmpty { resumeTicket = ticket }
    }

    mutating func cancelResume() {
        resumeTicket = nil
        quietSince = nil
        stereo = MediaRouteHold()
    }

    mutating func update(mic: Bool?, airPodsMedia: Bool, now: TimeInterval,
                         outputApps: [String] = [], inputApps: [String] = []) -> Bool {
        guard let mic else {
            microphone = nil
            microphoneQuietSince = nil
            lastPlayback = -.infinity
            playbackSources = []
            return false
        }
        // Voice tools can briefly reopen their input while starting capture.
        if mic || microphone != true { microphoneQuietSince = nil }
        else if microphoneQuietSince == nil { microphoneQuietSince = now }
        let capturing = mic || microphoneQuietSince.map { now - $0 < 0.5 } == true
        defer { microphone = capturing }
        let sources = Set(SoundFilter.fixedPairPlayback(outputApps).filter {
            $0 != "unknown" && !SoundFilter.ignored($0, inputApps)
        })
        // shortcut: Core Audio sees audible sources, upgrade when macOS exposes the media session identity.
        if resumeTicket != nil && !sources.isSubset(of: playbackSources) { cancelResume() }
        // The audio route can briefly lose its output stream before capture becomes visible.
        if airPodsMedia && (!capturing || microphone == false) {
            lastPlayback = now
            if resumeTicket == nil { playbackSources = sources }
        }
        guard capturing else { return false }
        let shouldPause = microphone == false && now - lastPlayback <= 1.5
        lastPlayback = -.infinity
        return shouldPause
    }
}

/// Call priority needs duplex activity from the same recognized call app.
struct CallDetector {
    private var callApp: String?
    private var confirmedAt = Date.distantPast

    mutating func update(now: Date, input: [String], output: [String], meetingApps: [String]) -> Bool {
        if let app = meetingApps.first(where: {
            let app = [$0]
            return input.contains { SoundFilter.ignored($0, app) } && output.contains { SoundFilter.ignored($0, app) }
        }) {
            callApp = app
            confirmedAt = now
        } else if let callApp, now.timeIntervalSince(confirmedAt) < 2,
                  input.contains(where: { SoundFilter.ignored($0, [callApp]) }) {
            confirmedAt = now
        }
        return callApp != nil && now.timeIntervalSince(confirmedAt) < 2
    }
}

/// Apps EarHop paused do not count as playing again, even with their output open, until the user presses a media key or
/// uses that app (a key or a click while it is in front), or EarHop plays them itself. Pure, tested by the self test.
enum PausedApps {
    /// The apps with open output that count as playing: all except the ones EarHop paused and not yet released.
    static func playing(_ apps: [String], paused: Set<String>) -> [String] {
        apps.filter { !paused.contains($0) }
    }

    /// Whether the app in front is one of the paused apps or the app they belong to ("net.example.browser" for its
    /// audio process "net.example.browser.helper").
    static func belongs(_ front: String?, to paused: Set<String>) -> Bool {
        guard let f = front, !f.isEmpty else { return false }
        return paused.contains { $0 == f || $0.hasPrefix(f + ".") }
    }
}

/// Processes whose sound never counts as playback. macOS plays alert and notification sounds through
/// systemsoundserverd (each one switched the earbuds, 2026-11-30); an equalizer only carries other apps' sound, which
/// those apps' own output already shows. Pure, tested by the self test.
enum SoundFilter {
    static let notPlayback: Set<String> = ["systemsoundserverd", "usernoted", "com.apple.UserNotificationCenter",
                                           "com.apple.notificationcenterui", "com.andreypudov.coreeq"]
    static func playback(_ apps: [String]) -> [String] { apps.filter { !notPlayback.contains($0) } }

    private static let fixedPairSystemSounds: Set<String> = [
        "com.apple.PowerChime", "com.apple.controlcenter", "com.apple.systemuiserver", "com.apple.universalaccessd"
    ]

    static func fixedPairPlayback(_ apps: [String]) -> [String] {
        playback(apps).filter { app in !fixedPairSystemSounds.contains { $0.caseInsensitiveCompare(app) == .orderedSame } }
    }

    /// Apps that never switch the earbuds (Settings, Switching). An app counts as ignored with its helper processes:
    /// browsers play from "<app id>.helper" and the like, so an exact match never caught them (2026-12-01).
    static func ignored(_ app: String, _ list: [String]) -> Bool {
        list.contains { app == $0 || app.hasPrefix($0 + ".") }
    }
}

struct FixedPairMediaGate {
    private var since: TimeInterval?
    private var known = false

    mutating func update(output: Bool, apps: [String]?, now: TimeInterval) -> Bool {
        guard output, apps?.isEmpty != true else {
            since = nil
            return false
        }
        let identified = apps?.contains { $0 != "unknown" } ?? false
        if since == nil || identified != known { since = now; known = identified }
        return now - (since ?? now) >= (identified ? 0.75 : 1.75)
    }
}
