import AppKit
import Foundation

struct PlaybackFocus {
    static let browsers = ["com.google.Chrome": "Chrome", "net.imput.helium": "Helium"]
    private var hadWebKitAudio = false
    private var kasetUsesWebKit = false
    private var previous: Set<String>?
    private var paused: [String: UUID] = [:]
    private var probing: [String: TimeInterval] = [:]
    private var pending: (player: String, older: Set<String>, since: TimeInterval)?

    mutating func didPause(_ app: String) {
        paused[app] = UUID()
        probing[app] = nil
        previous?.remove(app)
    }

    mutating func resumeChecks(_ active: Set<String>, now: TimeInterval) -> [(String, UUID)] {
        for app in Array(paused.keys) where !active.contains(app) {
            paused[app] = nil
            probing[app] = nil
        }
        let candidates = Array(paused)
        return candidates.compactMap { app, ticket in
            guard now >= (probing[app] ?? 0) else { return nil }
            probing[app] = now + 4
            return (app, ticket)
        }
    }

    mutating func resumeChecked(_ app: String, ticket: UUID, playing: Bool, now: TimeInterval) {
        guard paused[app] == ticket else { return }
        probing[app] = now + 0.7
        if playing { paused[app] = nil; probing[app] = nil }
    }

    mutating func players(from sources: [String], foreground: String?) -> Set<String> {
        var active = Set(sources.map(Self.appID))
        let webKit = "com.apple.WebKit.GPU"
        let kaset = MediaControl.kasetBundleIdentifier
        let hasWebKitAudio = active.contains(webKit)
        if !hasWebKitAudio { kasetUsesWebKit = false }
        else if !hadWebKitAudio { kasetUsesWebKit = foreground == kaset || active.contains(kaset) }
        hadWebKitAudio = hasWebKitAudio
        if kasetUsesWebKit {
            active.remove(webKit)
            active.insert(kaset)
        }
        return active
    }

    // Core Audio can keep a paused player's helper open through the next call.
    func callPlayers(_ sources: [String]) -> Set<String> {
        let players = SoundFilter.fixedPairPlayback(sources).map { source in
            source == "com.apple.WebKit.GPU" && kasetUsesWebKit
                ? MediaControl.kasetBundleIdentifier : Self.appID(source)
        }
        return Set(players).subtracting(paused.keys)
    }

    func overlaps(_ appID: String) -> Bool {
        guard let previous else { return false }
        return previous.count > 1 && previous.contains(appID)
    }

    static func appID(_ source: String) -> String {
        browsers.keys.first { source == $0 || source.hasPrefix($0 + ".") } ?? source
    }

    mutating func update(_ reported: Set<String>, now: TimeInterval) -> [String] {
        let active = reported.subtracting(paused.keys)
        defer { previous = active }
        guard let previous else { return [] }
        let started = active.subtracting(previous)
        if !started.isEmpty {
            pending = started.count == 1 && !previous.isDisjoint(with: active)
                ? (started.first!, previous.intersection(active), now) : nil
        }
        guard let candidate = pending else { return [] }
        guard active.contains(candidate.player) else { pending = nil; return [] }
        guard now - candidate.since >= 0.6 else { return [] }
        pending = nil
        return candidate.older.intersection(active).filter { Self.browsers[$0] != nil || $0 == MediaControl.kasetBundleIdentifier }.sorted()
    }

    static func pause(_ appID: String, stillNeeded: @escaping () -> Bool, finished: @escaping (String?) -> Void) {
        if appID == MediaControl.kasetBundleIdentifier {
            guard let player = NSRunningApplication.runningApplications(withBundleIdentifier: appID).first else { return }
            Log.write("playback: requesting Pause in Kaset")
            MediaControl.sendKasetCommand(0x70617573, to: player.processIdentifier, stillNeeded: stillNeeded) { status in // paus
                if status == noErr {
                    Log.write("playback: sent Pause directly to Kaset")
                    finished(nil)
                } else {
                    finished(status == -1743
                             ? "Allow EarHop to control Kaset in System Settings → Privacy & Security → Automation."
                             : "Couldn’t send Pause to Kaset.")
                }
            }
            return
        }
        browserCommand(appID, pause: true) { _, note in finished(note) }
    }

    static func isPlaying(_ appID: String, finished: @escaping (Bool) -> Void) {
        if appID == MediaControl.kasetBundleIdentifier {
            MediaControl.kasetIsPlaying(finished)
        } else {
            browserCommand(appID, pause: false) { playing, _ in finished(playing) }
        }
    }

    struct BrowserPlayback {
        let app: String
        let token = UUID()

        func sample(_ finished: @escaping (Bool) -> Void) {
            Self.run(self, resumeSince: nil, finished: finished)
        }

        func pauseForWear(_ finished: @escaping (Bool) -> Void) {
            browserCommand(app, pause: false, javascript: { deadline in
                javascript(deadline: deadline - 1_000, resumeSince: nil, pauseForWear: true)
            }) { paused, _ in finished(paused) }
        }

        func resume(pausedSince: Date, finished: @escaping (Bool) -> Void) {
            Self.run(self, resumeSince: pausedSince, finished: finished)
        }

        private static func run(_ player: Self, resumeSince: Date?, finished: @escaping (Bool) -> Void) {
            browserCommand(player.app, pause: false, javascript: { deadline in
                player.javascript(deadline: deadline, resumeSince: resumeSince)
            }) { found, _ in finished(found) }
        }

        func checkProgress(_ finished: @escaping (Bool) -> Void) {
            browserCommand(app, pause: false, javascript: { deadline in
                javascript(deadline: deadline, resumeSince: nil, checkProgress: true)
            }) { advanced, _ in finished(advanced) }
        }

        func javascript(deadline: Int64, resumeSince: Date?, pauseForWear: Bool = false, checkProgress: Bool = false) -> String {
            let progress = """
            const last = m.__earhopResume;
            if (last?.token !== '\(token)' || last.src !== m.currentSrc || m.paused || m.ended ||
                m.seeking || m.muted || m.volume <= 0 || m.readyState < 2) continue;
            if (m.currentTime > last.time) count++;
            last.time = m.currentTime;
            """
            let sample = """
            if (m.paused || m.ended || m.muted || m.volume <= 0 || m.srcObject || !m.currentSrc) continue;
            if (m.__earhopCallPlayback?.token !== '\(token)') {
                m.__earhopCallPlayback?.listeners.abort();
                const listeners = new AbortController();
                const snapshot = { token: '\(token)', src: m.currentSrc, pausedAt: 0, listeners };
                m.__earhopCallPlayback = snapshot;
                m.addEventListener('pause', () => { snapshot.pausedAt = Date.now(); }, { once: true, signal: listeners.signal });
                const invalidate = () => { delete m.__earhopCallPlayback; listeners.abort(); };
                m.addEventListener('play', invalidate, { signal: listeners.signal });
                m.addEventListener('emptied', invalidate, { signal: listeners.signal });
            }
            \(pauseForWear ? "m.pause(); if (m.paused) return 1;" : "count++;")
            """
            let since = Int64((resumeSince?.timeIntervalSince1970 ?? 0) * 1000)
            let resume = """
            const snapshot = m.__earhopCallPlayback;
            if (snapshot?.token !== '\(token)' || snapshot.src !== m.currentSrc ||
                !m.paused || m.ended || snapshot.pausedAt < \(since) || snapshot.pausedAt > \(since + 1500)) continue;
            snapshot.listeners.abort();
            delete m.__earhopCallPlayback;
            m.__earhopResume = { token: '\(token)', src: m.currentSrc, time: m.currentTime };
            m.play().catch(() => {});
            count++;
            """
            return """
            (() => { if (Date.now() > \(deadline)) return 0; let count = 0;
            const visit = d => { for (const m of d.querySelectorAll('audio,video')) {
            \(checkProgress ? progress : (resumeSince == nil ? sample : resume))
            } for (const f of d.querySelectorAll('iframe')) if (f.contentDocument && visit(f.contentDocument)) return 1;
            return 0; };
            return visit(document) || count; })()
            """
        }
    }

    private static func browserCommand(_ appID: String, pause: Bool,
                                       javascript: ((Int64) -> String)? = nil,
                                       finished: @escaping (Bool, String?) -> Void) {
        guard let browser = browsers[appID],
              !NSRunningApplication.runningApplications(withBundleIdentifier: appID).isEmpty else {
            finished(false, pause ? "The previous browser closed before Pause." : nil)
            return
        }
        let fast = !pause || appID == "net.imput.helium"
        let deadline = Int64(Date().addingTimeInterval(javascript == nil ? 4 : 2).timeIntervalSince1970 * 1000)
        let fresh = fast ? "if (Date.now() > \(deadline)) return 0;" : ""
        let command = pause ? "m.pause();" : ""
        let mediaCommand = javascript?(deadline) ?? "(() => { \(fresh) let count = 0; const pause = d => { for (const m of d.querySelectorAll('audio,video')) { if (!m.paused && !m.ended && !m.muted && m.volume > 0 && !m.srcObject) { \(command) count++; } } for (const f of d.querySelectorAll('iframe')) if (f.contentDocument) pause(f.contentDocument); }; pause(document); return count; })()"
        let pauseMedia = mediaCommand.replacingOccurrences(of: "\n", with: " ")
        let script = """
        set pausedMediaCount to 0
        set checkedMediaTab to false
        set setupError to false
        set stopAt to (current date) + \(javascript == nil ? 4 : 2)
        tell application id "\(appID)"
            \(fast ? """
            try
                with timeout of 2 seconds
                    set pausedCount to execute active tab of front window javascript "\(pauseMedia)"
                    if pausedCount > 0 then return pausedCount
                end timeout
            on error messageText number errorNumber
                if errorNumber is -1743 then error messageText number errorNumber
            end try
            """ : "")
            repeat with w in windows
                repeat with t in tabs of w
                    if \(fast ? "true" : "false") and (current date) ≥ stopAt then exit repeat
                    try
                        with timeout of \(fast ? 1 : 8) seconds
                            set pausedCount to execute t javascript "\(pauseMedia)"
                        end timeout
                        if \(fast ? "true" : "false") and pausedCount > 0 then return pausedCount
                        set pausedMediaCount to pausedMediaCount + pausedCount
                        set checkedMediaTab to true
                    on error messageText number errorNumber
                        if errorNumber is -1743 then error messageText number errorNumber
                        set setupError to true
                    end try
                end repeat
            end repeat
        end tell
        if setupError and not checkedMediaTab then error "Browser could not execute the media command" number 7201
        return pausedMediaCount
        """
        let process = Process()
        let output = Pipe()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        process.standardOutput = output
        process.standardError = errors
        process.terminationHandler = { result in
            let error = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let media = Int(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let note: String?
            if result.terminationStatus == 0 {
                if pause { Log.write("playback: paused \(media) media elements in \(browser)") }
                note = media > 0 ? nil : "\(browser)’s current player could not be paused."
            } else if error.contains("-1743") { note = "Allow EarHop to control \(browser) in System Settings → Privacy & Security → Automation." }
            else if error.contains("7201") { note = "In \(browser), enable View → Developer → Allow JavaScript from Apple Events." }
            else { note = "Couldn’t send Pause to \(browser)." }
            if pause, let note { Log.write("playback: \(note)") }
            DispatchQueue.main.async { finished(javascript == nil ? media > 0 : media == 1, note) }
        }
        if pause { Log.write("playback: requesting Pause in \(browser)") }
        do { try process.run() } catch { finished(false, "Couldn’t send Pause to \(browser).") }
    }
}
