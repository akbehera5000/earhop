import SwiftUI

/// How clips travel, set apart from the handoff connection. Used in the popover and in Settings, Clipboard.
enum ClipMode: String {
    case ble, both, wifi
    var explanation: String {
        switch self {
        case .both: return "Text prefers Bluetooth LE and falls back to Wi-Fi. Images prefer Wi-Fi."
        case .ble: return "Text goes over Bluetooth LE only, so it works without Wi-Fi, within about one room. Large images require Wi-Fi."
        case .wifi: return "Everything goes over Wi-Fi. The devices must be on the same network. Works across rooms and is fastest for long text."
        }
    }
}

/// The clipboard method switch, shared by the popover card and the Settings page.
struct ClipModePicker: View {
    @ObservedObject var state: AppState
    var body: some View {
        MethodPicker(title: "How clipboard items travel to your other devices", value: $state.cfg.clipTransport)
    }
}

/// A live dot per link for clips: green when it reaches a device, orange when on but nobody is in reach, grey when off.
struct ClipLinks: View {
    @ObservedObject var state: AppState
    private var mode: ClipMode { ClipMode(rawValue: state.cfg.clipTransport) ?? .both }
    var body: some View {
        HStack(spacing: 12) {
            pill("Bluetooth LE", on: mode != .wifi, count: state.clipBlePeers)
            pill("Wi-Fi", on: mode != .ble, count: state.clipWifiPeers, note: mode == .ble ? "big clips" : nil)
            Spacer(minLength: 0)
        }
    }
    private func pill(_ name: String, on: Bool, count: Int, note: String? = nil) -> some View {
        let used = on || note != nil
        let color: Color = !used ? .secondary.opacity(0.5) : (count > 0 ? .green : .orange)
        let word = !used ? "off" : (count > 0 ? "\(count) device\(count == 1 ? "" : "s")" : "nobody in reach") + (on ? "" : " (\(note!))")
        return HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(name): \(word)").font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(name) \(word)")
    }
}

/// One recent clip: direction, preview, device and time. Clicking copies it here again.
struct ClipRecentRow: View {
    @ObservedObject var state: AppState
    let r: ClipRecent
    var body: some View {
        Button { state.onClipRecopy?(r) } label: {
            HStack(spacing: 8) {
                Image(systemName: r.sent ? "arrow.up.circle" : "arrow.down.circle")
                    .foregroundStyle(r.sent ? Color.secondary : state.cfg.accentColor).frame(width: 16)
                if r.kind == "image", let d = r.image, let img = NSImage(data: d) {
                    Image(nsImage: img).resizable().scaledToFill().frame(width: 22, height: 22).clipShape(RoundedRectangle(cornerRadius: 4))
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(preview).font(.caption).lineLimit(1).truncationMode(.tail)
                    if r.kind == "file", r.availableFile == nil {
                        Text("File is no longer available").font(.caption2).foregroundStyle(.secondary)
                    } else if r.sent, !r.receipt.isEmpty {
                        Text(r.receipt).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                Text(r.sent ? "to \(r.dev)" : "from \(r.dev)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if r.text != nil, r.kind != "image", r.kind != "file" || isPinned {
                    Button { togglePin() } label: { Image(systemName: isPinned ? "pin.fill" : "pin") }
                        .buttonStyle(.plain).help(isPinned ? "Unpin" : "Pin: keep it, also after a restart")
                        .accessibilityLabel(isPinned ? "Unpin" : "Pin")
                }
                Text(r.date, style: .time).font(.caption2).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Copy this again")
        .accessibilityLabel("\(r.sent ? "Outgoing" : "Received") \(preview), \(r.sent ? "to" : "from") \(r.dev). \(r.receipt) Copy again.")
    }
    private var isPinned: Bool { state.clipPinned.contains { $0.text == r.text && $0.kind == r.kind } }

    private func togglePin() {
        if isPinned { state.clipPinned.removeAll { $0.text == r.text && $0.kind == r.kind } }
        else { var p = r; p.pinned = true; state.clipPinned.insert(p, at: 0) }
        state.onPinsChanged?()
    }

    private var preview: String {
        if r.kind == "image" { return "Image" }
        if r.kind == "file" { return "File: " + (r.text ?? "") }
        if r.kind == "link" { return "Link: " + (r.text ?? "") }
        let t = (r.text ?? "").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? "Text" : t
    }
}

/// The pause menu used by the clipboard and earbud switching cards: 15 minutes, 1 hour, until tomorrow 7:00, resume.
struct PauseMenu: View {
    let paused: Bool
    let what: String
    let onPause: (Date) -> Void
    var body: some View {
        Menu {
            if paused { Button("Resume now") { onPause(.distantPast) } }
            Button("Pause for 15 minutes") { onPause(Date().addingTimeInterval(15 * 60)) }
            Button("Pause for 1 hour") { onPause(Date().addingTimeInterval(3600)) }
            Button("Pause until tomorrow") {
                onPause(Calendar.current.startOfDay(for: Date().addingTimeInterval(86_400)).addingTimeInterval(7 * 3600))
            }
        } label: { Image(systemName: paused ? "pause.circle.fill" : "pause.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .help("Pause \(what)")
            .accessibilityLabel("Pause \(what)")
    }
}

/// Popover card: on or off, the method with live links, recent clips, Send now and Pause.
struct ClipCard: View {
    @ObservedObject var state: AppState

    private var devices: [String] { state.peers.map(\.name).filter { $0 != state.cfg.deviceName }.sorted() }
    private var copiedLink: Bool {
        let s = (NSPasteboard.general.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.hasPrefix("http://") || s.hasPrefix("https://")
    }

    private func pickFiles(to dev: String?) {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true
        p.canChooseDirectories = false
        p.prompt = "Send"
        p.message = dev.map { "Send to \(DeviceName.pretty($0)) over Wi-Fi" } ?? "Send to your other devices over Wi-Fi"
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK, !p.urls.isEmpty { state.onSendFiles?(p.urls, dev) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Clipboard").font(.caption).foregroundStyle(.secondary)
                if state.cfg.clipSync, state.clipPaused {
                    Text("paused until \(state.clipPausedUntil.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2).padding(.horizontal, 6).padding(.vertical, 1).glassCapsule(tint: .orange)
                }
                Spacer()
                Toggle("Clipboard sync", isOn: $state.cfg.clipSync)
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                    .accessibilityLabel("Clipboard sync")
            }
            if state.cfg.clipSync {
                ClipModePicker(state: state)
                ClipLinks(state: state)
                if !state.clipRecent.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(state.clipRecent.prefix(3)) { r in ClipRecentRow(state: state, r: r) }
                    }
                    .padding(.top, 2)
                } else {
                    Text(statusLine).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                HStack(spacing: 8) {
                    Button { state.onClipSend?() } label: { Label("Send now", systemImage: "paperplane") }
                        .glassButton().controlSize(.small)
                        .help("Send what is on this Mac's clipboard to your other devices")
                    Toggle("Auto", isOn: $state.cfg.clipAuto)
                        .toggleStyle(.switch).controlSize(.mini)
                        .help("Send copies automatically")
                    Menu {
                        Button("Send files…") { pickFiles(to: nil) }
                        ForEach(devices, id: \.self) { d in Button("Send files to \(DeviceName.pretty(d))…") { pickFiles(to: d) } }
                        Divider()
                        ForEach(devices, id: \.self) { d in
                            Button("Open copied link on \(DeviceName.pretty(d))") {
                                if let s = NSPasteboard.general.string(forType: .string) { state.onSendLink?(s.trimmingCharacters(in: .whitespacesAndNewlines), d) }
                            }
                            .disabled(!copiedLink)
                        }
                    } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize()
                        .help("Send files, or open the copied link on another device")
                        .accessibilityLabel("More: send files or open a link on another device")
                    Spacer(minLength: 0)
                    PauseMenu(paused: state.clipPaused, what: "clipboard sync") { until in
                        state.clipPausedUntil = until
                        state.onClipPause?(until)
                    }
                }
            } else {
                Text("Off. Copies stay on this Mac.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassCard()
    }

    private var statusLine: String {
        if !state.clipStatus.isEmpty, Date().timeIntervalSince(state.clipAt) < 600 {
            return "\(state.clipStatus), \(state.clipAt.formatted(date: .omitted, time: .shortened))"
        }
        return state.cfg.clipAuto ? "Copies are sent automatically" : "Automatic sending is off"
    }
}
