import AppKit
import CoreBluetooth
import CryptoKit
import Foundation
import Network
import UniformTypeIdentifiers

// Clipboard sync. Text goes over Bluetooth LE and Wi-Fi at the same time (the first copy to arrive wins, the other is
// recognised by its id and ignored); images go over Wi-Fi only. Every clip is encrypted with AES-256-GCM using a key
// derived from the shared secret, so neither link carries readable data.

/// Text that looks like a password: one word, 8 to 64 characters, at least 3 of lower case, upper case, digits and
/// symbols; links and email addresses never count. Used only when "Skip password-like text" is on (off by default).
/// Same rule as PasswordLike in ClipCodec.kt.
enum PasswordLike {
    static func looks(_ t: String) -> Bool {
        guard (8 ... 64).contains(t.count), !t.contains(where: { $0.isWhitespace }) else { return false }
        if t.contains("://") || t.lowercased().hasPrefix("www.") { return false }
        if t.range(of: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$", options: .regularExpression) != nil { return false }
        let kinds = [t.contains { $0.isLowercase }, t.contains { $0.isUppercase }, t.contains { $0.isNumber },
                     t.contains { !$0.isLetter && !$0.isNumber }].filter { $0 }.count
        return kinds >= 3
    }
}

/// Pinned clips, the only ones saved: encrypted with the shared secret (a ClipCodec frame, kind "pins") in
/// ~/.earhop/pins.bin. Text, links and file names only; unpinned history stays in memory.
enum PinStore {
    static var file: URL { Config.dir.appendingPathComponent("pins.bin") }

    static func load(secret: String) -> [ClipRecent] {
        guard let d = try? Data(contentsOf: file), let item = ClipCodec.decode(d, secret: secret),
              let arr = try? JSONSerialization.jsonObject(with: item.data) as? [[String: Any]] else { return [] }
        return arr.compactMap { o in
            guard let text = o["text"] as? String, let kind = o["kind"] as? String else { return nil }
            var r = ClipRecent(sent: o["sent"] as? Bool ?? false, dev: o["dev"] as? String ?? "", kind: kind, text: text)
            r.date = Date(timeIntervalSince1970: o["at"] as? Double ?? 0)
            r.pinned = true
            return r
        }
    }

    static func save(_ pins: [ClipRecent], secret: String) {
        guard !Config.readOnly else { return }
        let arr: [[String: Any]] = pins.compactMap { r in
            r.text.map { ["text": $0, "kind": r.kind, "dev": r.dev, "sent": r.sent, "at": r.date.timeIntervalSince1970] }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: arr),
              let frame = ClipCodec.encode(ClipItem(id: "pins", dev: "", kind: "pins", mime: "application/json", ts: Proto.nowMs(), data: data), secret: secret)
        else { return }
        try? frame.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}

/// One clip in the popover's recent list.
struct ClipRecent: Identifiable {
    let id = UUID()
    /// The clip's id on the wire, so delivery receipts can be matched to it.
    var clipId = ""
    /// For sent clips: who confirmed it ("Delivered to Mac ✓, Tablet ✓"), who is still waited for, who never answered.
    var receipt = ""
    var sent: Bool
    var dev: String // who it came from, or who it went to
    var kind: String
    var text: String?
    var image: Data?
    var fileURL: URL? = nil
    var date = Date()
    var pinned = false

    var availableFile: URL? {
        guard let url = fileURL, url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
        return url
    }

    func copyFile(to pasteboard: NSPasteboard) -> Bool {
        guard let url = availableFile else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([url as NSURL])
    }
}

struct ClipItem {
    var id: String
    var dev: String
    /// "text" and "image" are clips; "ack" (a delivery receipt, data = clip id), "diag-req" and "diag" (diagnostics)
    /// are control messages between devices.
    var kind: String
    var mime: String
    var ts: Int64
    var data: Data
    /// The one device this is for, or "" for every device.
    var to: String = ""
    var after: String = ""
    var sensitive = false
}

/// Delivery receipts for sent clips: every device that applies a clip answers with an "ack". Devices that did not
/// answer get the clip again after 5 and 15 s (quietly; the clip id stops a second copy there), and after 60 s count as
/// not delivered. Same rule as Receipts in ClipCodec.kt. Pure, tested by the self test.
final class Receipts {
    struct Entry { var targets: Set<String>; var delivered: Set<String> = []; var stale: Set<String> = []; var sentAt: Date; var retries = 0; var lifetime = Receipts.giveUp }
    private(set) var entries: [String: Entry] = [:]
    static let retryAfter: [TimeInterval] = [5, 15]
    static let giveUp: TimeInterval = 60

    func track(_ id: String, targets: Set<String>, now: Date, lifetime: TimeInterval = Receipts.giveUp) {
        entries = entries.filter { now.timeIntervalSince($0.value.sentAt) < 600 }
        entries[id] = Entry(targets: targets, sentAt: now, lifetime: lifetime)
    }

    func expect(_ id: String, peers: Set<String>) {
        entries[id]?.targets.formUnion(peers)
    }

    /// Records a receipt; true when it was new.
    @discardableResult
    func ack(_ id: String, from dev: String) -> Bool {
        guard var e = entries[id], e.targets.contains(dev), !e.delivered.contains(dev) else { return false }
        e.delivered.insert(dev)
        entries[id] = e
        return true
    }

    func decline(_ id: String, from dev: String) {
        guard entries[id]?.targets.contains(dev) == true, entries[id]?.delivered.contains(dev) == false else { return }
        entries[id]?.stale.insert(dev)
    }

    /// Clips to send again now, and to whom.
    func due(now: Date) -> [(id: String, devs: [String])] {
        var out: [(String, [String])] = []
        for (id, var e) in entries {
            let waiting = e.targets.subtracting(e.delivered).subtracting(e.stale)
            guard !waiting.isEmpty, e.retries < Receipts.retryAfter.count,
                  now.timeIntervalSince(e.sentAt) >= Receipts.retryAfter[e.retries] else { continue }
            e.retries += 1
            entries[id] = e
            out.append((id, waiting.sorted()))
        }
        return out
    }

    func state(_ id: String, now: Date) -> (delivered: [String], waiting: [String], failed: [String]) {
        guard let e = entries[id] else { return ([], [], []) }
        let rest = e.targets.subtracting(e.delivered).subtracting(e.stale).sorted()
        let over = now.timeIntervalSince(e.sentAt) >= e.lifetime
        return (e.delivered.sorted(), over ? [] : rest, over ? rest : [])
    }

    /// "Delivered to Mac ✓, Tablet ✓", plus who is still waited for or did not answer.
    func words(_ id: String, now: Date, clipboard: Bool = false) -> String {
        let st = state(id, now: now)
        var parts: [String] = []
        if !st.delivered.isEmpty { parts.append((clipboard ? "Ready to paste on " : "Delivered to ") + st.delivered.map { DeviceName.pretty($0) + (clipboard ? "" : " ✓") }.joined(separator: ", ")) }
        if let stale = entries[id]?.stale, !stale.isEmpty { parts.append("newer clipboard on " + stale.sorted().map(DeviceName.pretty).joined(separator: ", ")) }
        if !st.waiting.isEmpty { parts.append((clipboard ? "waiting for " : "sending to ") + st.waiting.map(DeviceName.pretty).joined(separator: ", ")) }
        if clipboard, let e = entries[id], e.targets.isEmpty {
            return now.timeIntervalSince(e.sentAt) >= e.lifetime ? "Not delivered" : "Waiting for a device"
        }
        if !st.failed.isEmpty { parts.append("not delivered to " + st.failed.map(DeviceName.pretty).joined(separator: ", ")) }
        guard let first = parts.first else { return "" }
        return ([first.prefix(1).uppercased() + first.dropFirst()] + parts.dropFirst()).joined(separator: "; ")
    }
}

/// The encrypted frame, identical on Android (ClipCodec.kt):
/// "EHC1" | nonce (12) | AES-256-GCM ciphertext | tag (16), with "EHC1" as associated data.
/// Plaintext: header length (2 bytes, big endian) | header JSON | data. Key: HMAC-SHA256(secret, "earhop clip v1").
enum ClipCodec {
    static let magic = Data("EHC1".utf8)
    /// Clips older than this are refused (a recording cannot be replayed later).
    static let maxAgeMs: Int64 = 300_000

    static func key(_ secret: String) -> SymmetricKey {
        let mac = HMAC<SHA256>.authenticationCode(for: Data("earhop clip v1".utf8), using: SymmetricKey(data: Data(secret.utf8)))
        return SymmetricKey(data: Data(mac))
    }

    static func encode(_ item: ClipItem, secret: String, nonce: Data? = nil) -> Data? {
        var header: [String: Any] = ["v": 1, "id": item.id, "dev": item.dev, "kind": item.kind, "mime": item.mime, "ts": item.ts]
        if !item.to.isEmpty { header["to"] = item.to }
        if item.sensitive { header["sensitive"] = 1 }
        if !item.after.isEmpty { header["after"] = item.after }
        guard let h = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]), h.count < 65536 else { return nil }
        var plain = Data([UInt8(h.count >> 8), UInt8(h.count & 0xFF)])
        plain.append(h)
        plain.append(item.data)
        do {
            let n = try nonce.map { try AES.GCM.Nonce(data: $0) } ?? AES.GCM.Nonce()
            guard let combined = try AES.GCM.seal(plain, using: key(secret), nonce: n, authenticating: magic).combined else { return nil }
            return magic + combined
        } catch { return nil }
    }

    static func decode(_ frame: Data, secret: String) -> ClipItem? {
        guard frame.count > 4 + 12 + 16, Data(frame.prefix(4)) == magic,
              let box = try? AES.GCM.SealedBox(combined: Data(frame.dropFirst(4))),
              let plain = try? AES.GCM.open(box, using: key(secret), authenticating: magic) else { return nil }
        let p = [UInt8](plain)
        guard p.count >= 2 else { return nil }
        let hl = Int(p[0]) << 8 | Int(p[1])
        guard p.count >= 2 + hl,
              let o = try? JSONSerialization.jsonObject(with: Data(p[2 ..< 2 + hl])) as? [String: Any],
              let id = o["id"] as? String, let dev = o["dev"] as? String, let kind = o["kind"] as? String,
              let mime = o["mime"] as? String, let ts = (o["ts"] as? NSNumber)?.int64Value else { return nil }
        return ClipItem(id: id, dev: dev, kind: kind, mime: mime, ts: ts, data: Data(p[(2 + hl)...]), to: o["to"] as? String ?? "", after: o["after"] as? String ?? "", sensitive: o["sensitive"] as? Int == 1)
    }
}

/// Splits a frame into Bluetooth LE writes and puts them back together.
/// Each chunk: tag (4 bytes) | index (2) | count (2) | payload. The tag tells messages apart.
enum ClipChunks {
    static let maxFrame = 1024 * 1024 + 1024
    static func split(_ frame: Data, payload size: Int, tag: UInt32) -> [Data] {
        let size = max(1, size)
        let count = (frame.count + size - 1) / size
        guard count > 0, count <= 0xFFFF else { return [] }
        return (0 ..< count).map { i in
            var c = Data([UInt8(tag >> 24), UInt8((tag >> 16) & 0xFF), UInt8((tag >> 8) & 0xFF), UInt8(tag & 0xFF),
                          UInt8(i >> 8), UInt8(i & 0xFF), UInt8(count >> 8), UInt8(count & 0xFF)])
            c.append(frame.subdata(in: (frame.startIndex + i * size) ..< min(frame.endIndex, frame.startIndex + (i + 1) * size)))
            return c
        }
    }

    final class Assembler {
        private var parts: [String: (count: Int, got: [Int: Data], bytes: Int, at: Date)] = [:]

        /// Adds one chunk from a sender; returns the whole frame once every chunk has arrived.
        func add(_ chunk: Data, from sender: String, now: Date = Date()) -> Data? {
            parts = parts.filter { now.timeIntervalSince($0.value.at) < 30 }
            let b = [UInt8](chunk)
            guard b.count > 8 else { return nil }
            let tag = "\(sender)/\(b[0]).\(b[1]).\(b[2]).\(b[3])"
            let index = Int(b[4]) << 8 | Int(b[5]), count = Int(b[6]) << 8 | Int(b[7])
            guard count > 0, index < count else { return nil }
            guard parts[tag] != nil || parts.count < 8 else { return nil }
            var entry = parts[tag] ?? (count, [:], 0, now)
            guard entry.count == count else { parts[tag] = nil; return nil }
            entry.bytes += b.count - 8 - (entry.got[index]?.count ?? 0)
            guard entry.bytes <= ClipChunks.maxFrame else { parts[tag] = nil; return nil }
            entry.got[index] = Data(b[8...])
            entry.at = now
            if entry.got.count == entry.count {
                parts[tag] = nil
                return (0 ..< entry.count).reduce(into: Data()) { $0.append(entry.got[$1] ?? Data()) }
            }
            parts[tag] = entry
            return nil
        }
    }
}

/// Wi-Fi: a direct TCP connection to the peer, port 47475, one length prefixed frame per connection.
final class ClipTcp {
    static let defaultPort: UInt16 = 47475
    let port: UInt16
    init(port: UInt16 = ClipTcp.defaultPort) { self.port = port }
    static let maxFrame = 16 * 1024 * 1024
    private var listener: NWListener?
    /// True while the Wi-Fi clipboard port is open (status page).
    private(set) var listening = false
    let queue = DispatchQueue(label: "earhop.clip.tcp")
    var onFrame: ((Data) -> Void)?

    func start() {
        do {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { [weak self] c in self?.serve(c) }
            l.stateUpdateHandler = { [weak self] s in
                if case .failed(let e) = s { Log.write("clip: Wi-Fi listener failed \(e)") }
                if case .ready = s { self?.listening = true } else if case .failed = s { self?.listening = false } else if case .cancelled = s { self?.listening = false }
            }
            l.start(queue: queue)
            listener = l
        } catch { Log.write("clip: Wi-Fi listener not started: \(error)") }
    }

    /// File streams: the secret, where to write an accepted file (nil refuses), and what to do when it is complete.
    var secret = ""
    var acceptFile: ((ClipItem, String, Int64, NWConnection) -> FileDestination?)?
    var onFileProgress: ((ClipItem, Int64) -> Void)?
    var onFile: ((ClipItem, String, FileDestination, Bool) -> Void)?

    /// Whether a connecting address belongs to one of the user's devices (learned from a signed status in the last 10
    /// minutes). Anything else on the network is closed at once, so it cannot tie the listener up with junk.
    var allowed: (String) -> Bool = { _ in true }
    private var open = 0
    static let maxOpen = 4

    private func serve(_ c: NWConnection) {
        var host = ""
        if case .hostPort(let h, _) = c.endpoint {
            host = "\(h)".components(separatedBy: "%").first ?? ""
            if host.hasPrefix("::ffff:") { host = String(host.dropFirst(7)) } // an IPv4 peer on the dual-stack listener
        }
        guard allowed(host), open < ClipTcp.maxOpen else { c.cancel(); return }
        open += 1
        c.stateUpdateHandler = { [weak self] st in
            switch st { case .cancelled, .failed: self?.open -= 1; c.stateUpdateHandler = nil; default: break }
        }
        c.start(queue: queue)
        // The length must arrive within 10 s.
        final class Flag { var got = false; var isFile = false }
        let headGot = Flag()
        queue.asyncAfter(deadline: .now() + 10) { if !headGot.got { c.cancel() } }
        c.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] head, _, _, _ in
            headGot.got = true
            guard let head, head.count == 4 else { c.cancel(); return }
            // A file stream (FileTransfer.swift) instead of one clip frame.
            if head == FileStream.magic, let self, let accept = self.acceptFile, let done = self.onFile {
                headGot.isFile = true
                self.serveFile(c, secret: self.secret, accept: { accept($0, $1, $2, c) }, progress: self.onFileProgress ?? { _, _ in }, done: done)
                return
            }
            let b = [UInt8](head)
            let len = Int(b[0]) << 24 | Int(b[1]) << 16 | Int(b[2]) << 8 | Int(b[3])
            guard len > 0, len <= ClipTcp.maxFrame else { c.cancel(); return }
            self?.read(c, remaining: len, into: Data())
        }
        queue.asyncAfter(deadline: .now() + 30) { if !headGot.isFile { c.cancel() } }
    }

    private func read(_ c: NWConnection, remaining: Int, into buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 65536)) { [weak self] data, _, done, err in
            var b = buf
            if let data { b.append(data) }
            let left = remaining - (data?.count ?? 0)
            if left <= 0 { c.cancel(); self?.onFrame?(b); return }
            if done || err != nil { c.cancel(); return }
            self?.read(c, remaining: left, into: b)
        }
    }

    func send(_ frame: Data, to host: String, kind: String = "frame", onFailure: (() -> Void)? = nil) {
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let n = frame.count
        var msg = Data([UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)])
        msg.append(frame)
        var finished = false
        c.start(queue: queue)
        c.send(content: msg, completion: .contentProcessed { err in
            guard !finished else { return }
            finished = true
            if let err {
                Log.write("\(ClipRoute.logChannel(kind)): Wi-Fi \(kind) send failed: \(err)")
                if let onFailure { DispatchQueue.main.async { onFailure() } }
            }
            c.cancel()
        })
        queue.asyncAfter(deadline: .now() + (onFailure == nil ? 20 : 1.5)) {
            guard !finished else { return }
            finished = true
            Log.write("\(ClipRoute.logChannel(kind)): Wi-Fi \(kind) send failed: timed out")
            c.cancel()
            if let onFailure { DispatchQueue.main.async { onFailure() } }
        }
    }
}

/// Bluetooth LE: a small GATT service other devices write clips into, and a client that connects to a peer for a
/// moment, writes the chunks and disconnects. Peers are found through their status advertisements.
final class ClipBle: NSObject, CBPeripheralManagerDelegate, CBCentralManagerDelegate, CBPeripheralDelegate {
    static let service = CBUUID(string: "EAC1B000-5EED-4C1E-8A00-000000000001")
    static let inbox = CBUUID(string: "EAC1B001-5EED-4C1E-8A00-000000000001")
    /// Read: the device's name (v4 advertisements carry only an id).
    static let nameChar = CBUUID(string: "EAC1B002-5EED-4C1E-8A00-000000000001")
    /// Text frames above this size go over Wi-Fi only.
    static let maxFrame = 64 * 1024

    private var server: CBPeripheralManager!
    private var central: CBCentralManager!
    private let assembler = ClipChunks.Assembler()
    var onFrame: ((Data) -> Void)?

    /// A send of chunks to a device, or (lookup set) reading the name of the device behind a Bluetooth LE id.
    private struct Job {
        let dev: String
        var id: UUID
        let frame: Data
        var attempt = 1
        var lookup: Int? = nil
        var onFail: (() -> Void)? = nil
        var urgent = false
        var quickRetry = false
        var textID: String? = nil
        var kind = "frame"
        var needed: () -> Bool = { true }
    }
    private final class Flight {
        let job: Job
        let peripheral: CBPeripheral
        var chunks: [Data] = []
        var next = 0
        var stage = "connecting"
        var timer: Timer?

        init(_ job: Job, _ peripheral: CBPeripheral) {
            self.job = job
            self.peripheral = peripheral
        }
    }
    let health = BleHealth()
    private var lookedUp: [Int: Date] = [:]
    private var jobs: [Job] = []
    private var flights: [UUID: Flight] = [:]
    private var closing: [UUID: UUID] = [:]
    var freshId: (String) -> UUID? = { _ in nil }

    /// Reads the name of an unknown device id once (at most every 60 s per id) and adds it to the name book.
    func lookupName(id devId: Int, peripheral: UUID) {
        if let at = lookedUp[devId], Date().timeIntervalSince(at) < 60 { return }
        lookedUp[devId] = Date()
        jobs.append(Job(dev: "id \(String(format: "%04x", devId))", id: peripheral, frame: Data(), attempt: 2, lookup: devId))
        nextJobs()
    }

    /// The shared secret, to check a name read from another device against its id.
    var secret = ""

    override init() {
        super.init()
        server = CBPeripheralManager(delegate: self, queue: .main)
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: server

    /// This device's name, served by the name characteristic so others can map its Bluetooth LE id to it.
    var selfName = ""
    /// True once macOS confirmed the clipboard service was added (status page).
    private(set) var serviceUp = false
    var centralOn: Bool { central.state == .poweredOn }

    func peripheralManager(_ p: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        serviceUp = error == nil
        if let error { Log.write("clip: Bluetooth clipboard service not added: \(error.localizedDescription)") }
    }

    func peripheralManagerDidUpdateState(_ p: CBPeripheralManager) {
        guard p.state == .poweredOn else { serviceUp = false; return }
        // Both need an encrypted link: the first connection between two devices asks once to pair them. Paired devices
        // recognise each other's changing Bluetooth addresses, so a send never goes to an address that is gone.
        let ch = CBMutableCharacteristic(type: ClipBle.inbox, properties: [.write, .writeWithoutResponse], value: nil,
                                         permissions: [.writeEncryptionRequired])
        let name = CBMutableCharacteristic(type: ClipBle.nameChar, properties: [.read], value: nil, permissions: [.readEncryptionRequired])
        let svc = CBMutableService(type: ClipBle.service, primary: true)
        svc.characteristics = [ch, name]
        p.removeAllServices()
        p.add(svc)
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveRead r: CBATTRequest) {
        guard r.characteristic.uuid == ClipBle.nameChar else { p.respond(to: r, withResult: .attributeNotFound); return }
        let v = Data(selfName.utf8)
        guard r.offset <= v.count else { p.respond(to: r, withResult: .invalidOffset); return }
        r.value = v.subdata(in: r.offset ..< v.count)
        p.respond(to: r, withResult: .success)
    }

    func peripheralManager(_ p: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        if let first = requests.first { p.respond(to: first, withResult: .success) }
        for r in requests {
            guard r.characteristic.uuid == ClipBle.inbox, let v = r.value else { continue }
            if let frame = assembler.add(v, from: r.central.identifier.uuidString) { onFrame?(frame) }
        }
    }

    // MARK: client

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn { nextJobs() }
        else {
            for flight in Array(flights.values) { finish(flight, ok: false, why: "Bluetooth unavailable") }
            closing.removeAll()
        }
    }

    /// A slow peer cannot hold up the connection or writes to another peer.
    func send(_ frame: Data, to peers: [(dev: String, id: UUID)], first: Bool = false, quickRetry: Bool = false, textID: String? = nil, kind: String,
              needed: @escaping (String) -> Bool = { _ in true }, onFail: @escaping (String) -> Void = { _ in }) {
        guard frame.count <= (textID == nil ? ClipBle.maxFrame : ClipChunks.maxFrame), central.state == .poweredOn else {
            peers.forEach { onFail($0.dev) }
            return
        }
        for peer in peers {
            let dev = peer.dev
            if let textID {
                if flights.values.contains(where: { $0.job.dev == dev && $0.job.textID == textID }) { continue }
                if jobs.contains(where: { $0.dev == dev && $0.textID == textID }) { continue }
                jobs.removeAll { $0.dev == dev && $0.textID != nil }
            } else if ClipRoute.replaceable(kind) {
                jobs.removeAll { $0.dev == dev && $0.kind == kind }
                if jobs.filter({ $0.dev == dev }).count > 30 { continue }
            } else if jobs.filter({ $0.dev == dev }).count > 30 {
                Log.write("clip: Bluetooth control queue is full")
                onFail(dev)
                continue
            }
            let index = first ? jobs.firstIndex { !$0.urgent } ?? jobs.count : jobs.count
            jobs.insert(Job(dev: dev, id: peer.id, frame: frame, onFail: { onFail(dev) }, urgent: first,
                            quickRetry: quickRetry, textID: textID, kind: kind, needed: { needed(dev) }), at: index)
            // Shorten only the pending status connection. Its normal retry keeps the latest snapshot.
            if let flight = flights.values.first(where: { $0.job.dev == dev }),
               ClipRoute.shouldYield(active: flight.job.kind, stage: flight.stage, waiting: kind),
               let timer = flight.timer {
                timer.fireDate = min(timer.fireDate, Date().addingTimeInterval(0.35))
            }
        }
        nextJobs()
    }

    private func nextJobs() {
        guard central.state == .poweredOn else { return }
        while let index = jobs.firstIndex(where: { job in
            let id = job.lookup == nil ? freshId(job.dev) ?? job.id : job.id
            return closing[id] == nil && flights[id] == nil && !flights.values.contains { $0.job.dev == job.dev }
        }) {
            var job = jobs.remove(at: index)
            guard job.needed() else { continue }
            if job.lookup == nil, !health.usable(job.dev, now: Date(), offlineText: job.quickRetry, kind: job.kind) { job.onFail?(); continue }
            if job.lookup == nil { job.id = freshId(job.dev) ?? job.id }
            guard let peer = central.retrievePeripherals(withIdentifiers: [job.id]).first else { job.onFail?(); continue }
            let flight = Flight(job, peer)
            flights[peer.identifier] = flight
            peer.delegate = self
            central.connect(peer)
            arm(flight, for: 6)
        }
    }

    private func arm(_ flight: Flight, for seconds: TimeInterval) {
        flight.timer?.invalidate()
        flight.timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self, weak flight] _ in
            guard let flight else { return }
            self?.finish(flight, ok: false, why: "timed out while \(flight.stage)")
        }
    }

    private func finish(_ flight: Flight, ok: Bool, why: String) {
        let id = flight.peripheral.identifier
        guard flights[id] === flight else { return }
        flights[id] = nil
        flight.timer?.invalidate()
        if central.state == .poweredOn, flight.peripheral.state != .disconnected {
            let token = UUID()
            closing[id] = token
            central.cancelPeripheralConnection(flight.peripheral)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.closing[id] == token else { return }
                self.closing[id] = nil
                self.nextJobs()
            }
        }
        defer { nextJobs() }
        var job = flight.job
        guard job.needed(), job.lookup == nil else { return }
        if central.state != .poweredOn {
            if !ok { job.onFail?() }
            return
        }
        let pairing = !ok && why.hasPrefix("not paired")
        let retryableSetup = flight.stage != "writing"
        let snapshot = ClipRoute.replaceable(job.kind)
        if !ok, !pairing, job.attempt == 1, snapshot || ClipRoute.textTraffic(job.kind) || retryableSetup || freshId(job.dev).map({ $0 != id }) == true {
            job.attempt = 2
            job.id = freshId(job.dev) ?? id
            Log.write("\(ClipRoute.logChannel(job.kind)): Bluetooth \(job.kind) to \(job.dev) retrying (\(why))")
            DispatchQueue.main.asyncAfter(deadline: .now() + ClipRoute.retryDelay(job.kind)) { [weak self] in
                guard let self, job.needed() else { return }
                let index = job.urgent ? self.jobs.firstIndex { !$0.urgent } ?? self.jobs.count : self.jobs.count
                self.jobs.insert(job, at: index)
                self.nextJobs()
            }
        } else {
            if !ok {
                Log.write("\(ClipRoute.logChannel(job.kind)): Bluetooth \(job.kind) send to \(job.dev) failed (\(why))")
            }
            if ok && (job.attempt > 1 || ClipRoute.urgentHandoff(job.kind)) {
                Log.write("\(ClipRoute.logChannel(job.kind)): Bluetooth \(job.kind) to \(job.dev) written on attempt \(job.attempt)")
            }
            if let line = health.report(job.dev, ok: ok, pairing: pairing, now: Date()) { Log.write(line) }
            if !ok { job.onFail?() }
        }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard let flight = flights[p.identifier] else { return }
        flight.stage = "finding the clipboard service"
        arm(flight, for: flight.job.quickRetry ? 8 : 30)
        p.discoverServices([ClipBle.service])
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        if let flight = flights[p.identifier] { finish(flight, ok: false, why: "could not connect") }
        if closing.removeValue(forKey: p.identifier) != nil { nextJobs() }
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        if let flight = flights[p.identifier] { finish(flight, ok: false, why: "disconnected while \(flight.stage)") }
        if closing.removeValue(forKey: p.identifier) != nil { nextJobs() }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let flight = flights[p.identifier] else { return }
        guard let service = p.services?.first(where: { $0.uuid == ClipBle.service }) else {
            finish(flight, ok: false, why: "no clipboard service")
            return
        }
        p.discoverCharacteristics([ClipBle.inbox, ClipBle.nameChar], for: service)
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor s: CBService, error: Error?) {
        guard let flight = flights[p.identifier] else { return }
        if flight.job.lookup != nil {
            guard let ch = s.characteristics?.first(where: { $0.uuid == ClipBle.nameChar }) else {
                finish(flight, ok: false, why: "no name")
                return
            }
            arm(flight, for: 30)
            p.readValue(for: ch)
            return
        }
        // With-response writes may report the maximum long-write length. The no-response limit is one ATT packet.
        let payload = min(172, p.maximumWriteValueLength(for: .withoutResponse) - 8)
        flight.chunks = ClipChunks.split(flight.job.frame, payload: max(12, payload), tag: UInt32.random(in: 0 ... UInt32.max))
        flight.stage = "writing"
        arm(flight, for: 30)
        writeNext(flight)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let flight = flights[p.identifier], let want = flight.job.lookup, ch.uuid == ClipBle.nameChar else { return }
        guard error == nil else { finish(flight, ok: false, why: "clipboard name could not be read"); return }
        let name = String(data: ch.value ?? Data(), encoding: .utf8) ?? ""
        if DeviceNames.valid(name), DeviceNames.id(name, secret: secret) == want {
            if NameBook.shared.add(name) { Log.write("ble: learned a device name") }
            finish(flight, ok: true, why: "")
        } else { finish(flight, ok: false, why: "name does not match its id") }
    }

    private func writeNext(_ flight: Flight) {
        let p = flight.peripheral
        guard flight.job.needed() else { finish(flight, ok: false, why: "superseded"); return }
        guard let ch = p.services?.first(where: { $0.uuid == ClipBle.service })?
            .characteristics?.first(where: { $0.uuid == ClipBle.inbox }), !flight.chunks.isEmpty else {
            finish(flight, ok: false, why: "no inbox")
            return
        }
        if flight.next == flight.chunks.count { finish(flight, ok: true, why: ""); return }
        p.writeValue(flight.chunks[flight.next], for: ch, type: .withResponse)
    }

    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard let flight = flights[p.identifier], flight.stage == "writing", ch.uuid == ClipBle.inbox else { return }
        if let error {
            let e = error as NSError
            let auth = e.domain == CBATTErrorDomain && [CBATTError.insufficientAuthentication.rawValue, CBATTError.insufficientEncryption.rawValue].contains(e.code)
            finish(flight, ok: false, why: auth ? "not paired" : "write refused")
            return
        }
        flight.next += 1
        arm(flight, for: 10)
        writeNext(flight)
    }

}

/// Watches this Mac's clipboard, sends new items to the other devices and applies items that arrive.
final class ClipSync {
    var cfg: Config
    let tcp = ClipTcp()
    let ble = ClipBle()
    /// Wi-Fi addresses of the other devices (from their signed status packets) and their Bluetooth identifiers.
    var wifiPeers: () -> [(dev: String, host: String)] = { [] }
    var blePeers: () -> [(dev: String, id: UUID)] = { [] }
    var onEvent: ((String) -> Void)?
    var onRecord: ((ClipRecent) -> Void)?
    /// Other control messages (battery, notices, volume, settings): handled by the app.
    var onControl: ((ClipItem) -> Void)?
    /// A delivery receipt changed for a sent clip: (clip id, words for the recent list).
    var onReceipt: ((String, String) -> Void)?
    /// Another device asked for diagnostics: return this Mac's part (status and the end of its log).
    var diagnostics: () -> String = { "" }
    /// A diagnostics reply arrived: (device, text).
    var onDiagnostics: ((String, String) -> Void)?
    let receipts = Receipts()
    /// Sent clips kept for a quiet retry until every device confirmed them (at most a minute).
    private var outbox: [String: (frame: Data, kind: String, at: Date)] = [:]
    private var latestStatus: [String: [String: UUID]] = [:]
    private var pendingCopy: TextDelivery?
    private var latestCopyID: String?
    private var latestCopyStatus = ""
    private func updateClipboardDelivery(_ id: String, status: String) {
        onReceipt?(id, status)
        guard id == latestCopyID, status != latestCopyStatus else { return }
        latestCopyStatus = status
        onEvent?(status)
    }

    private func supersedeCopy() {
        if let copy = pendingCopy, receipts.state(copy.id, now: Date()).waiting.count > 0 ||
            receipts.entries[copy.id]?.targets.isEmpty == true {
            let ready = receipts.state(copy.id, now: Date()).delivered.map(DeviceName.pretty)
            onReceipt?(copy.id, ready.isEmpty ? "Replaced by a newer copy" :
                       "Delivered to " + ready.joined(separator: ", ") + " before the next copy")
        }
        pendingCopy = nil
        latestCopyID = nil
    }
    private var textOrder = ClipboardTextOrder()
    private var lastOutgoingText: Int64 = 0
    private var clipboardProbe: ClipboardProbe?
    private var lastProbeAt = Date.distantPast
    var onProbeStatus: ((String) -> Void)?
    /// Sync is paused until then (set from the popover).
    var pausedUntil = Date.distantPast
    private var paused: Bool { pausedUntil > Date() }

    private var lastChange = NSPasteboard.general.changeCount
    private var ownWrite = -1
    private var seen: [String] = []
    private var ackedAt: [String: Date] = [:]
    private func replyToCopy(_ item: ClipItem, via: String, kind: String) {
        guard receiptDue(item.id) else { return }
        let id = Data(item.id.utf8), dev = item.dev
        // Avoid racing the sender's disconnect on the reverse GATT connection.
        if via == "Bluetooth" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                self?.sendControl(kind: kind, data: id, to: dev)
            }
        } else {
            sendControl(kind: kind, data: id, to: dev)
        }
    }

    /// True when a receipt for this clip may go out again (none in the last 3 s). Called under no lock.
    private func receiptDue(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        if let at = ackedAt[id], now.timeIntervalSince(at) < 3 { return false }
        ackedAt[id] = now
        if ackedAt.count > 200 { ackedAt = ackedAt.filter { now.timeIntervalSince($0.value) < 60 } }
        return true
    }
    private let lock = NSLock()
    static let maxText = 1024 * 1024
    static let maxImage = 10 * 1024 * 1024

    let files: FileQueue
    private let fileInbox = FileInbox()
    private var portalReads: [String: NWConnection] = [:]
    private var pastedFiles: (batch: String, change: Int, urls: [URL])?
    private let clipboardFilesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EarHop/ClipboardFiles", isDirectory: true)
    private let outgoingFiles = Config.dir.appendingPathComponent("outgoing-files", isDirectory: true)
    private let fileStaging = DispatchQueue(label: "earhop.file.stage")
    private var fileReceipts: [String: FileReceipt] = [:]

    init(cfg: Config, files: FileQueue) {
        self.cfg = cfg
        self.files = files
    }

    func start() {
        if !Config.readOnly {
            files.restore(from: Config.dir.appendingPathComponent("transfers.json"))
            fileInbox.restore(files.rows.filter { $0.incoming && $0.state == .received }.map(\.id))
            let pending = files.rows.filter { $0.state == .failed && $0.staged != nil }
            let keep = Set(pending.compactMap(\.staged))
            for url in (try? FileManager.default.contentsOfDirectory(at: outgoingFiles, includingPropertiesForKeys: nil)) ?? []
                where UUID(uuidString: url.lastPathComponent) != nil && !keep.contains(url) {
                try? FileManager.default.removeItem(at: url)
            }
            for row in pending {
                guard let staged = row.staged, FileManager.default.fileExists(atPath: staged.path) else { continue }
                files.attach(row.id, releaseSource: { [weak self] in self?.releaseStaged(staged) },
                             attempt: fileAttempt(staged, row: row))
            }
        }
        tcp.secret = cfg.secret
        arrival.cancel = { [weak self] id in self?.cancelPortal(id) }
        tcp.acceptFile = { [weak self] item, name, size, connection in
            DispatchQueue.main.sync { self?.acceptFile(item, name: name, size: size, connection: connection) }
        }
        tcp.onFileProgress = { [weak self] item, bytes in
            DispatchQueue.main.async {
                guard let self else { return }
                let key = "in:\(item.dev):\(item.id)"
                self.files.update(key, bytes: bytes)
                if self.edgeEnabled, item.kind != "clip-file", let route = EdgeRoute(item.after),
                   let row = self.files.rows.first(where: { $0.id == key }), row.hasPortalProgress {
                    self.arrival.progress(route, peer: DeviceName.pretty(item.dev), id: key, queue: self.files)
                }
            }
        }
        tcp.onFile = { [weak self] item, name, destination, ok in
            DispatchQueue.main.async { self?.fileDone(item, name: name, destination: destination, valid: ok) }
        }
        tcp.onFrame = { [weak self] f in DispatchQueue.main.async { self?.receive(f, via: "Wi-Fi") } }
        ble.onFrame = { [weak self] f in self?.receive(f, via: "Bluetooth") }
        tcp.start()
        // Keep copy detection running during menu tracking, independently of the status timer.
        RunLoop.main.add(Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.observeLocalCopy()
        }, forMode: .common)
    }

    /// Called about twice a second from the main loop.
    private let arrival = EdgeArrival()
    private var edgePeers: [String:Date] = [:]
    private var nextEdgeProbe = Date.distantPast
    private var edgeTargets: DropEdges?
    private var edgeEnabled: Bool {
        !Config.readOnly && UserDefaults.standard.bool(forKey:"edgeSharing") && cfg.clipSync && cfg.clipReceive && !paused
    }
    private func destinations() -> [String] {
        let now = Date()
        let live = Set(wifiPeers().map(\.dev)).subtracting(cfg.clipExclude)
        edgePeers = edgePeers.filter { live.contains($0.key) && now.timeIntervalSince($0.value) < 12 }
        return edgeEnabled ? edgePeers.keys.sorted() : []
    }

    private func pollEdges() {
        guard edgeEnabled else {
            edgeTargets?.peers = []
            arrival.hide()
            edgePeers.removeAll()
            return
        }
        if edgeTargets == nil {
            arrival.copy = { [weak self] text in
                let pb = NSPasteboard.general
                pb.clearContents()
                if pb.setString(text,forType:.string) { self?.ownWrite = pb.changeCount }
                else { self?.onEvent?("Could not copy text") }
            }
            edgeTargets = DropEdges { [weak self] items,dev,right,height in
                guard let self, self.destinations().contains(dev) else { return false }
                let route = "edge:" + (right ? "R" : "L") + ":" + String(height)
                var urls: [URL] = []
                for item in items {
                    switch item {
                    case .file(let url): urls.append(url)
                    case .text(let text):
                        guard text.utf8.count <= 65536 else { self.onEvent?("Select up to 64 KB of text"); return false }
                        self.sendControl(kind:"edge-text",data:Data((route+"\n"+text).utf8),to:dev,wifiOnly:true)
                    }
                }
                if !urls.isEmpty { self.sendFiles(urls,to:[dev],edgeRoute:route) }
                return true
            }
        }
        if Date() >= nextEdgeProbe {
            nextEdgeProbe = Date().addingTimeInterval(4)
            for peer in Set(wifiPeers().map(\.dev)).subtracting(cfg.clipExclude) where peer != cfg.deviceName {
                sendControl(kind:"edge-offer",data:Data([1]),to:peer,wifiOnly:true)
            }
        }
        arrival.style = cfg.portalAnimation
        edgeTargets?.style = cfg.portalAnimation
        edgeTargets?.peers = destinations()
    }

    func poll() {
        pollEdges()
        observeLocalCopy()
        retryUnconfirmed()
        flushCopy()
        pollProbe()
    }

    private func observeLocalCopy(forward: Bool = true) {
        let pb = NSPasteboard.general
        let change = pb.changeCount
        if change != lastChange {
            lastChange = change
            supersedeCopy()
            if change != ownWrite { textOrder.localCopy(at: Proto.nowMs()) }
            if forward, cfg.clipSync, cfg.clipAuto, !paused, change != ownWrite {
                // Copies made in an excluded app stay on this Mac.
                if let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, cfg.clipExcludeApps.contains(app) {
                    Log.write("clip: not sent, copied in an excluded app")
                } else { sendCurrent(retryChange: change) }
            }
        }
    }

    func probe(quiet: Bool = false) {
        guard cfg.clipSync, !paused else {
            if !quiet { onProbeStatus?("Enable clipboard sync to test.") }
            return
        }
        let now = Date()
        if clipboardProbe?.visible == true || quiet && (clipboardProbe != nil || now.timeIntervalSince(lastProbeAt) < 30) { return }
        lastProbeAt = now
        clipboardProbe = ClipboardProbe(started: now, visible: !quiet)
        if !quiet { onProbeStatus?("Checking clipboard connection…") }
        pollProbe()
    }

    private func pollProbe() {
        guard let probe = clipboardProbe else { return }
        let now = Date()
        if probe.complete || now.timeIntervalSince(probe.started) >= 16 {
            if probe.visible || !probe.replies.isEmpty { onProbeStatus?(probe.result) }
            clipboardProbe = nil
            return
        }
        let seenBLE = cfg.clipTransport == "wifi" ? [] : blePeers().map(\.dev)
        let peers = Set(seenBLE + wifiPeers().map(\.dev)).subtracting(cfg.clipExclude).subtracting([cfg.deviceName])
        for peer in clipboardProbe?.due(peers, now: now) ?? [] {
            sendControl(kind: "clip-ping", data: Data(probe.token.utf8), to: peer)
        }
    }

    private func flushCopy() {
        guard let text = pendingCopy else { return }
        let now = Proto.nowMs()
        guard cfg.clipSync, !paused, text.kind != "image" || cfg.clipImages,
              !text.sensitive || cfg.clipSyncSensitive, now - text.created < ClipCodec.maxAgeMs else {
            pendingCopy = nil
            let status = now - text.created >= ClipCodec.maxAgeMs ? receipts.words(text.id, now: Date(), clipboard: true) : "Sharing stopped"
            updateClipboardDelivery(text.id, status: status)
            return
        }
        let wifi = Set(wifiPeers().map(\.dev))
        let ble = cfg.clipTransport == "wifi" ? [] : Set(blePeers().map(\.dev))
        let reachable = wifi.union(ble)
            .subtracting(cfg.clipExclude).subtracting([cfg.deviceName])
        guard let peers = pendingCopy?.due(reachable, now: now), !peers.isEmpty else { return }
        receipts.expect(text.id, peers: peers)
        let links = deliver(text.frame, kind: text.kind, to: peers, textID: text.id)
        updateClipboardDelivery(text.id, status: receipts.words(text.id, now: Date(), clipboard: true))
        if !links.isEmpty { Log.write("clip: queued \(text.kind) over \(links.joined(separator: " and "))") }
    }

    /// Sends unconfirmed clips again to the devices that have not answered (after 5 and 15 s), and refreshes the words.
    private func retryUnconfirmed() {
        let now = Date()
        for (id, devs) in receipts.due(now: now) {
            guard let o = outbox[id] else { continue }
            deliver(o.frame, kind: o.kind, to: Set(devs))
            Log.write("clip: no receipt from \(devs.joined(separator: ", ")) yet, sending again")
        }
        for (id, o) in outbox where now.timeIntervalSince(o.at) >= Receipts.giveUp {
            outbox[id] = nil
            onReceipt?(id, receipts.words(id, now: now))
            let st = receipts.state(id, now: now)
            if !st.failed.isEmpty { Log.write("clip: not delivered to \(st.failed.joined(separator: ", ")) (no receipt in 60 s)") }
        }
    }

    /// Sends a frame to the given devices (nil: every device not excluded) over the clipboard's method: text and small
    /// control messages over Bluetooth LE and Wi-Fi, larger items over Wi-Fi. Returns the links used.
    @discardableResult
    private func deliver(_ frame: Data, kind: String, to only: Set<String>?, textID: String? = nil) -> [String] {
        let deviceControl = ClipRoute.isDeviceControl(kind)
        let skip = deviceControl ? [] : Set(cfg.clipExclude)
        let handoffControl = ClipRoute.urgentHandoff(kind)
        let mode = handoffControl ? cfg.transport : (deviceControl ? "both" : cfg.clipTransport)
        func wanted(_ d: String) -> Bool { d != cfg.deviceName && (only.map { $0.contains(d) } ?? !skip.contains(d)) }
        let wifiAll = handoffControl && mode == "ble" ? [] : wifiPeers()
        let now = Date()
        let blePeersNow = blePeers()
        let quickRetry = handoffControl || ["text", "ack", "clip-stale", "clip-ping", "clip-pong"].contains(kind)
        let bleAll = blePeersNow.filter {
            ble.health.usable($0.dev, now: now, offlineText: quickRetry, kind: kind)
        }
        let names = Set(wifiAll.map(\.dev)).union(blePeersNow.map(\.dev)).filter(wanted)
        let route = ClipRoute.plan(kind: kind, size: frame.count, mode: mode, wanted: names,
                                   ble: Set(bleAll.map(\.dev)), wifi: Set(wifiAll.map(\.dev)), maxBle: ClipBle.maxFrame)
        let snapshot = ClipRoute.replaceable(kind) ? UUID() : nil
        if let snapshot {
            for dev in names { latestStatus[dev, default: [:]][kind] = snapshot }
        }
        let current: (String) -> Bool = { [weak self] dev in
            if let snapshot { return self?.latestStatus[dev]?[kind] == snapshot && Date().timeIntervalSince(now) < 45 }
            return (kind != "airpods-release" && kind != "buds-release") || Date().timeIntervalSince(now) < 5
        }
        var links: [String] = []
        if !route.ble.isEmpty {
            // Bluetooth first; a device it cannot reach gets the same frame over Wi-Fi (the copies are recognised by id).
            ble.send(frame, to: bleAll.filter { route.ble.contains($0.dev) }, first: quickRetry || kind == "link",
                     quickRetry: quickRetry, textID: textID, kind: kind, needed: { [weak self] dev in
                guard let textID else { return current(dev) }
                guard let self, let pending = self.pendingCopy, pending.id == textID,
                      self.cfg.clipSync, !self.paused, !self.cfg.clipExclude.contains(dev),
                      !pending.sensitive || self.cfg.clipSyncSensitive else { return false }
                return pending.needsDelivery(to: dev) && Proto.nowMs() - pending.created < ClipCodec.maxAgeMs
            }) { [weak self] dev in
                guard let self, mode != "ble", !route.wifi.contains(dev), current(dev) else { return }
                DispatchQueue.main.async {
                    guard textID == nil || self.pendingCopy?.id == textID else { return }
                    for p in self.wifiPeers() where p.dev == dev { self.tcp.send(frame, to: p.host, kind: kind) }
                }
            }
            links.append("Bluetooth")
        }
        var sentTo: Set<String> = []
        let hosts = wifiAll.filter { p in
            route.wifi.contains(p.dev) && (!ClipRoute.replaceable(kind) || sentTo.insert(p.dev).inserted)
        }
        for peer in hosts {
            let dev = peer.dev
            if snapshot != nil, mode == "both", let backup = bleAll.first(where: { $0.dev == dev }) {
                tcp.send(frame, to: peer.host, kind: kind) { [weak self] in
                    guard let self, current(dev) else { return }
                    Log.write("peer control: Wi-Fi \(kind) unavailable for \(dev), trying Bluetooth")
                    self.ble.send(frame, to: [backup], kind: kind, needed: current)
                }
            } else {
                tcp.send(frame, to: peer.host, kind: kind)
            }
        }
        if !hosts.isEmpty { links.append("Wi-Fi") }
        return links
    }

    /// A control message (receipt or diagnostics) to one device, or to all when `to` is nil.
    func sendControl(kind: String, data: Data, to dev: String?, wifiOnly: Bool = false) {
        let id = (0 ..< 8).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255)) }.joined()
        let item = ClipItem(id: id, dev: cfg.deviceName, kind: kind, mime: "application/octet-stream", ts: Proto.nowMs(), data: data, to: dev ?? "")
        guard let frame = ClipCodec.encode(item, secret: cfg.secret) else { return }
        remember(id)
        if wifiOnly {
            for peer in wifiPeers() where peer.dev == dev { tcp.send(frame, to: peer.host, kind: "file receipt") }
        } else {
            deliver(frame, kind: kind, to: dev.map { [$0] })
        }
    }

    // MARK: files and links

    /// Queues one delivery per file and destination, with fresh addresses and headers on each attempt.
    func sendFiles(_ urls: [URL], to only: Set<String>?, clipboard: Bool = false, edgeRoute: String? = nil) {
        let batch = clipboard ? UUID().uuidString : ""
        let copiedAt = batch.isEmpty ? 0 : max(Proto.nowMs(), lastOutgoingText + 1)
        let copyRevision = clipboard ? NSPasteboard.general.changeCount : nil
        if !batch.isEmpty { lastOutgoingText = copiedAt }
        let devs = only ?? Set(wifiPeers().map(\.dev)).subtracting(cfg.clipExclude)
        let targets = devs.subtracting([cfg.deviceName])
        guard !targets.isEmpty else { onEvent?("Not sent: no device on Wi-Fi"); return }
        if clipboard {
            for url in urls {
                let size = fileSize(url)
                let name = FileStream.safeName(url.lastPathComponent)
                for dev in targets.sorted() {
                    let row = FileDelivery(id: UUID().uuidString, name: name, peer: dev, size: size, clipboard: true)
                    files.add(row, attempt: fileAttempt(url, row: row, batch: batch, copiedAt: copiedAt, revision: copyRevision))
                }
            }
            onEvent?("Queued \(urls.count) \(urls.count == 1 ? "file" : "files")")
            return
        }
        onEvent?("Preparing files to send")
        fileStaging.async { [weak self] in
            guard let self else { return }
            for url in urls {
                let staged = self.outgoingFiles.appendingPathComponent(UUID().uuidString)
                let name = FileStream.safeName(url.lastPathComponent)
                let size: Int64
                do {
                    try FileManager.default.createDirectory(at: self.outgoingFiles, withIntermediateDirectories: true,
                                                            attributes: [.posixPermissions: 0o700])
                    let source = url.resolvingSymlinksInPath()
                    guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        throw CocoaError(.fileReadUnsupportedScheme)
                    }
                    try FileManager.default.copyItem(at: source, to: staged)
                    size = self.fileSize(staged)
                } catch {
                    try? FileManager.default.removeItem(at: staged)
                    size = -1
                }
                DispatchQueue.main.async {
                    for dev in targets.sorted() {
                        var row = FileDelivery(id: UUID().uuidString, name: name, peer: dev, size: size)
                        if size < 0 {
                            row.state = .failed
                            self.files.incoming(row)
                        } else {
                            row.location = url
                            row.edgeRoute = edgeRoute
                            row.staged = staged
                            self.files.add(row, releaseSource: { [weak owner = self] in owner?.releaseStaged(staged) },
                                           attempt: self.fileAttempt(staged, row: row))
                        }
                    }
                }
            }
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? -1
    }

    private func releaseStaged(_ url: URL) {
        guard !files.rows.contains(where: { $0.staged == url && ($0.state.canCancel || $0.state == .failed) }) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func fileAttempt(_ url: URL, row: FileDelivery, batch: String = "", copiedAt: Int64 = 0,
                             revision: Int? = nil) -> FileQueue.Attempt {
        var attempt = 0
        return { [weak self] progress, written, done in
            let number = attempt
            attempt += 1
            guard let self, revision == nil || revision == NSPasteboard.general.changeCount else {
                done(false)
                return nil
            }
            if self.fileReceipts[row.id]?.confirmed == true {
                self.fileReceipts[row.id] = nil
                written()
                Log.write("file: confirmed by a delayed receipt from \(row.peer) (\(row.size) bytes)")
                if !batch.isEmpty { self.recordFileDelivery(row, url: url) }
                done(true)
                return nil
            }
            return self.sendFile(url, row: row, number: number, batch: batch, copiedAt: copiedAt, progress: progress, written: written, done: done)
        }
    }

    private func sendFile(_ url: URL, row: FileDelivery, number: Int, batch: String, copiedAt: Int64, progress: @escaping (Int64) -> Void,
                          written: @escaping () -> Void, done: @escaping (Bool) -> Void) -> (() -> Void)? {
        let hosts = wifiPeers().filter { $0.dev == row.peer }
        guard !hosts.isEmpty, row.size >= 0,
              let meta = try? JSONSerialization.data(withJSONObject: ["name": row.name, "size": row.size]) else { done(false); return nil }
        let secret = cfg.secret
        let item = ClipItem(id: row.id, dev: cfg.deviceName, kind: batch.isEmpty ? "file" : "clip-file", mime: "application/octet-stream",
                            ts: batch.isEmpty ? Proto.nowMs() : copiedAt, data: meta, to: row.peer, after: row.edgeRoute ?? batch)
        guard let header = ClipCodec.encode(item, secret: secret) else { done(false); return nil }
        let receipt = FileReceipt(peer: row.peer)
        fileReceipts[row.id] = receipt
        func finish(_ ok: Bool, failure: String = "") {
            guard fileReceipts[row.id] === receipt else { return }
            receipt.onConfirmation = nil
            if ok || failure == "cancelled" {
                fileReceipts[row.id] = nil
            } else {
                // A delayed receipt can arrive during the retry delay.
                DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
                    if self?.fileReceipts[row.id] === receipt { self?.fileReceipts[row.id] = nil }
                }
            }
            arrival.endProgress(row.id)
            let result = ok ? "confirmed" : failure
            Log.write("file: \(batch.isEmpty ? "send" : "clipboard") to \(row.peer), attempt \(number + 1), \(result) (\(row.size) bytes)")
            if ok, !batch.isEmpty { recordFileDelivery(row, url: url) }
            done(ok)
        }
        var writing = true
        var cancelled = false
        let route = row.edgeRoute.flatMap(EdgeRoute.init)?.sendingSide()
        let stop = tcp.sendFile(url, header: header, id: row.id, secret: secret, to: hosts[number % hosts.count].host,
                     progress: { bytes in DispatchQueue.main.async {
                         progress(bytes)
                         if let route, self.edgeEnabled,
                            self.files.rows.contains(where: { $0.id == row.id && $0.hasPortalProgress }) {
                             self.arrival.progress(route, peer: DeviceName.pretty(row.peer), id: row.id, queue: self.files)
                         }
                     } }) { ok in
            DispatchQueue.main.async {
                writing = false
                guard ok, !cancelled else {
                    finish(receipt.confirmed, failure: cancelled ? "cancelled" : "Wi-Fi write failed")
                    return
                }
                written()
                if receipt.confirmed { finish(true); return }
                receipt.onConfirmation = { finish(true) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
                    receipt.onConfirmation = nil
                    finish(false, failure: "receipt timed out")
                }
            }
        }
        return {
            cancelled = true
            if writing { stop() }
            else {
                receipt.onConfirmation = nil
                finish(receipt.confirmed, failure: "cancelled")
            }
        }
    }

    private func recordFileDelivery(_ row: FileDelivery, url: URL) {
        let peer = DeviceName.pretty(row.peer)
        onRecord?(ClipRecent(clipId: row.id, receipt: "Ready to paste on \(peer)", sent: true,
                             dev: peer, kind: "file", text: row.name, fileURL: url))
    }

    private func cancelPortal(_ id: String, from peer: String? = nil) {
        guard let row = files.rows.first(where: { $0.id == id }), row.edgeRoute != nil,
              !row.clipboard, peer == nil || peer == row.peer else { return }
        if row.incoming {
            guard row.state == .receiving || (peer != nil && row.state == .failed) else { return }
            files.update(id, state: .cancelled)
            portalReads[id]?.cancel()
        } else {
            guard row.state.canCancel else { return }
            files.cancel(id)
        }
        arrival.endProgress(id)
        if peer == nil {
            sendControl(kind: "edge-cancel", data: Data(id.utf8), to: row.peer, wifiOnly: true)
        }
    }

    private func acceptFile(_ item: ClipItem, name: String, size: Int64, connection: NWConnection) -> FileDestination? {
        guard cfg.clipSync, cfg.clipReceive, !paused, DeviceNames.valid(item.dev), !item.id.isEmpty,
              item.dev != cfg.deviceName, item.to.isEmpty || item.to == cfg.deviceName,
              ClockGuard.shared.fresh(dev: item.dev, senderMs: item.ts, nowMs: Proto.nowMs(), maxAgeMs: ClipCodec.maxAgeMs) else { return nil }
        let clipboard = item.kind == "clip-file"
        guard !clipboard || cfg.clipSyncFiles && UUID(uuidString: item.after) != nil else { return nil }
        let key = "in:\(item.dev):\(item.id)"
        if files.rows.contains(where: { $0.id == key && $0.state == .cancelled }) { return nil }
        switch fileInbox.begin(key) {
        case .busy: return nil
        case .completed: return .discard
        case .new:
            let dir: URL
            if clipboard {
                dir = clipboardFilesDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
                do { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                catch { fileInbox.finish(key, saved: false); return nil }
            } else {
                dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? Config.dir
            }
            let part = dir.appendingPathComponent(".earhop-\(UUID().uuidString).part")
            let route = !clipboard && EdgeRoute(item.after) != nil ? item.after : nil
            if route != nil { portalReads[key] = connection }
            files.incoming(FileDelivery(id: key, name: name, peer: item.dev, size: size, incoming: true, state: .receiving, edgeRoute: route, clipboard: clipboard))
            return .save(part)
        }
    }

    private func fileDone(_ item: ClipItem, name: String, destination: FileDestination, valid: Bool) {
        let key = "in:\(item.dev):\(item.id)"
        guard case .save(let part) = destination else {
            if valid, receiptDue(key) { sendControl(kind: "ack", data: Data(item.id.utf8), to: item.dev, wifiOnly: true) }
            return
        }
        let clipboard = item.kind == "clip-file"
        var saved = false
        defer {
            try? FileManager.default.removeItem(at: part)
            if clipboard && !saved { try? FileManager.default.removeItem(at: part.deletingLastPathComponent()) }
            fileInbox.finish(key, saved: saved)
            portalReads[key] = nil
            if !saved { arrival.endProgress(key) }
        }
        guard files.rows.contains(where: { $0.id == key && $0.state == .receiving }) else { return }
        guard valid else { files.update(key, state: .failed); Log.write("file: incoming stream incomplete"); return }
        let dest = FileStream.freePath(part.deletingLastPathComponent(), name)
        do { try FileManager.default.moveItem(at: part, to: dest) }
        catch { files.update(key, state: .failed); Log.write("file: could not stage incoming file"); return }
        guard !clipboard || publishFileCopy(dest, item: item) else {
            files.update(key, state: .failed)
            return
        }
        saved = true
        let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
        files.update(key, state: .received, bytes: size, location: clipboard ? nil : dest, name: dest.lastPathComponent)
        Log.write(clipboard ? "file: incoming stream on clipboard" : "file: incoming stream saved")
        if receiptDue(key) { sendControl(kind: "ack", data: Data(item.id.utf8), to: item.dev, wifiOnly: true) }
        if clipboard {
            onRecord?(ClipRecent(clipId: item.id, sent: false, dev: DeviceName.pretty(item.dev), kind: "file", text: dest.lastPathComponent, fileURL: dest))
            onEvent?("File ready to paste")
        } else if edgeEnabled, let route = EdgeRoute(item.after) {
            arrival.show(route,peer:DeviceName.pretty(item.dev),url:dest,id:key)
        } else if cfg.fileNotify {
            Notifier.post("\(dest.lastPathComponent) from \(DeviceName.pretty(item.dev))", "Saved in Downloads. Click to open.", file: dest)
        }
    }

    private func publishFileCopy(_ url: URL, item: ClipItem) -> Bool {
        guard cfg.clipSync, cfg.clipReceive, cfg.clipSyncFiles, !paused else { return false }
        let pb = NSPasteboard.general
        observeLocalCopy()
        let batch = "\(item.dev):\(item.after)"
        let previous = pastedFiles.flatMap { $0.batch == batch ? $0 : nil }
        let now = Proto.nowMs()
        let mapped = item.ts - (ClockGuard.shared.offset(item.dev) ?? 0)
        guard previous != nil || textOrder.decision(peer: item.dev, id: item.id, stamp: item.ts, mapped: mapped,
                                                      after: "", now: now) == .apply else { return false }
        guard previous == nil || previous?.change == pb.changeCount else { return false }
        let urls = (previous?.urls ?? []) + [url]
        let entries = urls.map { url in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        pb.clearContents()
        guard pb.writeObjects(entries) else { return false }
        ownWrite = pb.changeCount
        lastChange = pb.changeCount
        supersedeCopy()
        if previous == nil { textOrder.didApply(peer: item.dev, id: item.id, stamp: item.ts, mapped: mapped, now: now) }
        pastedFiles = (batch, pb.changeCount, urls)
        let activeDirs = Set(urls.map { $0.deletingLastPathComponent() })
        let cutoff = Date().addingTimeInterval(-86_400)
        for dir in (try? FileManager.default.contentsOfDirectory(at: clipboardFilesDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            if !activeDirs.contains(dir), (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate).map({ $0 < cutoff }) == true {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        return true
    }

    /// Opens a link on another device ("continue on"): http and https only.
    func sendLink(_ url: String, to dev: String) {
        guard let u = URL(string: url), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { onEvent?("Not a web link"); return }
        let id = (0 ..< 8).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255)) }.joined()
        let item = ClipItem(id: id, dev: cfg.deviceName, kind: "link", mime: "text/uri-list", ts: Proto.nowMs(), data: Data(url.utf8), to: dev)
        guard let frame = ClipCodec.encode(item, secret: cfg.secret) else { return }
        remember(id)
        let links = deliver(frame, kind: "link", to: [dev])
        guard !links.isEmpty else { onEvent?("\(DeviceName.pretty(dev)) is not in reach"); return }
        receipts.track(id, targets: [dev], now: Date())
        outbox[id] = (frame, "link", Date())
        Log.write("link: sent to \(dev)")
        onRecord?(ClipRecent(clipId: id, receipt: "Sending to \(DeviceName.pretty(dev))", sent: true, dev: DeviceName.pretty(dev), kind: "link", text: url))
        onEvent?("Opening on \(DeviceName.pretty(dev))")
    }

    /// A link from another device: opened at once in the default browser (web links only).
    private func openLink(_ item: ClipItem) {
        guard let s = String(data: item.data, encoding: .utf8), let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else { return }
        NSWorkspace.shared.open(u)
        Log.write("link: opened a link from \(item.dev)")
        sendControl(kind: "ack", data: Data(item.id.utf8), to: item.dev)
        onRecord?(ClipRecent(clipId: item.id, sent: false, dev: DeviceName.pretty(item.dev), kind: "link", text: s))
    }

    /// Asks every device for its diagnostics; replies arrive through onDiagnostics.
    func requestDiagnostics() {
        sendControl(kind: "diag-req", data: Data(), to: nil)
    }

    /// Send clipboard now (popover button), also when automatic sending is off.
    func sendNow() {
        guard cfg.clipSync else { onEvent?("Clipboard sync is off"); return }
        observeLocalCopy(forward: false)
        sendCurrent(manual: true)
    }

    private func sendCurrent(manual: Bool = false, retryChange: Int? = nil) {
        let pb = NSPasteboard.general
        let types = Set(pb.types ?? [])
        let sensitive = types.contains(NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            || types.contains(NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        if sensitive && !cfg.clipSyncSensitive {
            Log.write("clip: skipped a concealed (password) item")
            return
        }
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty {
            if manual || cfg.clipSyncFiles {
                let files = urls.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                if files.isEmpty { onEvent?("No supported files to send") }
                else {
                    let peers = Set(blePeers().map(\.dev) + wifiPeers().map(\.dev)).subtracting(cfg.clipExclude)
                    sendFiles(files, to: peers, clipboard: true)
                }
            }
            return
        }
        if cfg.clipImages, types.contains(where: { UTType($0.rawValue)?.conforms(to: .image) == true }),
           let img = NSImage(pasteboard: pb), let tiff = img.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            guard png.count <= ClipSync.maxImage else { onEvent?("Image exceeds the 10 MiB clipboard limit"); return }
            send(kind: "image", mime: "image/png", data: png, sensitive: sensitive)
        } else if let s = pb.string(forType: .string), !s.isEmpty {
            if !manual, !cfg.clipSyncSensitive, cfg.clipSkipPasswords, PasswordLike.looks(s) {
                Log.write("clip: skipped text that looks like a password (Skip password-like text is on)")
                return
            }
            let d = Data(s.utf8)
            guard d.count <= ClipSync.maxText else { onEvent?("Text exceeds the 1 MiB clipboard limit"); return }
            send(kind: "text", mime: "text/plain", data: d, sensitive: sensitive)
        } else if manual { onEvent?("Nothing to send") }
        else if let change = retryChange, types.isEmpty || types.contains(.string) {
            // A writer can clear the board and publish text under the same change count.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.cfg.clipSync, self.cfg.clipAuto, !self.paused,
                      self.lastChange == change, self.ownWrite != change,
                      NSPasteboard.general.changeCount == change else { return }
                if let app = NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                   self.cfg.clipExcludeApps.contains(app) { return }
                self.sendCurrent()
            }
        }
    }

    private func send(kind: String, mime: String, data: Data, sensitive: Bool = false) {
        let id = (0 ..< 8).map { _ in String(format: "%02x", UInt8.random(in: 0 ... 255)) }.joined()
        let now = Proto.nowMs()
        let stamp = max(now, lastOutgoingText + 1)
        let item = ClipItem(id: id, dev: cfg.deviceName, kind: kind, mime: mime, ts: stamp, data: data,
                            after: textOrder.lastAppliedID, sensitive: sensitive)
        guard let frame = ClipCodec.encode(item, secret: cfg.secret) else { return }
        supersedeCopy()
        lastOutgoingText = stamp
        textOrder.localCopy(at: stamp, id: id)
        pendingCopy = TextDelivery(id: id, frame: frame, created: now, sensitive: sensitive, kind: kind)
        latestCopyID = id
        let targets = Set(blePeers().map(\.dev) + wifiPeers().map(\.dev)).subtracting(cfg.clipExclude).subtracting([cfg.deviceName])
        receipts.track(id, targets: targets, now: Date(), lifetime: Double(ClipCodec.maxAgeMs) / 1000)
        let status = receipts.words(id, now: Date(), clipboard: true)
        onRecord?(ClipRecent(clipId: id, receipt: status, sent: true,
                             dev: targets.sorted().map(DeviceName.pretty).joined(separator: ", "), kind: kind,
                             text: !sensitive && kind == "text" ? String(data: data, encoding: .utf8) : nil,
                             image: !sensitive && kind == "image" ? data : nil))
        updateClipboardDelivery(id, status: status)
        flushCopy()
    }

    /// Puts a recent clip back on this Mac's clipboard. It counts as a new copy, so it is sent again when automatic.
    func recopy(_ r: ClipRecent) {
        let pb = NSPasteboard.general
        if r.kind == "file" {
            guard r.copyFile(to: pb) else {
                onEvent?(r.availableFile == nil ? "File is no longer available" : "Could not copy the file")
                return
            }
            observeLocalCopy(forward: false)
            ownWrite = pb.changeCount
            onEvent?("File ready to paste")
        } else if let t = r.text { pb.clearContents(); pb.setString(t, forType: .string) }
        else if let d = r.image, let img = NSImage(data: d) { pb.clearContents(); pb.writeObjects([img]) }
    }

    private func remember(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        seen.append(id)
        if seen.count > 100 { seen.removeFirst(seen.count - 100) }
    }

    private func receive(_ frame: Data, via: String) {
        guard let item = ClipCodec.decode(frame, secret: cfg.secret) else { return }
        // A signed message that came over Bluetooth proves the encrypted link to that device works (it was paired
        // again), so its Bluetooth wait ends at once.
        if via == "Bluetooth", item.dev != cfg.deviceName, ble.health.needsPairing(item.dev) || !ble.health.usable(item.dev, now: Date()) {
            ble.health.paired(item.dev)
            Log.write("clip: Bluetooth from \(item.dev) works, sending to it over Bluetooth again")
        }
        // Receipts and diagnostics work whatever the clipboard settings; clips only when receiving is on.
        let content = item.kind == "text" || item.kind == "image" || item.kind == "link"
        guard !content || (cfg.clipSync && cfg.clipReceive && !paused) else { return }
        // Within 5 minutes by the sender's own clock (its offset is learned from its status), so clocks may differ.
        guard item.dev != cfg.deviceName,
              ClockGuard.shared.fresh(dev: item.dev, senderMs: item.ts, nowMs: Proto.nowMs(), maxAgeMs: ClipCodec.maxAgeMs) else { return }
        guard item.to.isEmpty || item.to == cfg.deviceName else { return }
        if item.kind == "text" || item.kind == "image" {
            let limit = item.kind == "text" ? Self.maxText : Self.maxImage
            guard (1 ... limit).contains(item.data.count),
                  item.kind != "text" || String(data: item.data, encoding: .utf8) != nil else { return }
            observeLocalCopy()
            let now = Proto.nowMs()
            let mapped = item.ts - (ClockGuard.shared.offset(item.dev) ?? 0)
            switch textOrder.decision(peer: item.dev, id: item.id, stamp: item.ts, mapped: mapped, after: item.after, now: now) {
            case .apply:
                if apply(item, via: via) { textOrder.didApply(peer: item.dev, id: item.id, stamp: item.ts, mapped: mapped, now: now) }
            case .alreadyApplied:
                replyToCopy(item, via: via, kind: "ack")
            case .stale:
                replyToCopy(item, via: via, kind: "clip-stale")
            }
            return
        }
        // Checked and recorded in one step: the copies over Bluetooth LE and Wi-Fi can arrive at the same moment.
        lock.lock()
        let dup = seen.contains(item.id)
        if !dup { seen.append(item.id); if seen.count > 100 { seen.removeFirst(seen.count - 100) } }
        lock.unlock()
        // A second copy (the other link, or a retry because the first receipt was lost) is confirmed again.
        if dup {
            // At most one receipt per clip every 3 s: on 2026-11-08 one clip arrived over and over during a stuck
            // Bluetooth write, and a receipt for every copy built up 1,400 queued sends.
            if content, receiptDue(item.id) { DispatchQueue.main.async { self.sendControl(kind: "ack", data: Data(item.id.utf8), to: item.dev) } }
            return
        }
        DispatchQueue.main.async {
            switch item.kind {
            case "ack":
                let id = String(data: item.data, encoding: .utf8) ?? ""
                self.fileReceipts[id]?.confirm(from: item.dev)
                if self.pendingCopy?.id == id { self.pendingCopy?.ack(item.dev) }
                if self.receipts.ack(id, from: item.dev) {
                    Log.write("clip: confirmed by \(item.dev) over \(via)")
                    let isClipboard = self.receipts.entries[id]?.lifetime == Double(ClipCodec.maxAgeMs) / 1000
                    self.updateClipboardDelivery(id, status: self.receipts.words(id, now: Date(), clipboard: isClipboard))
                }
            case "clip-stale":
                let id = String(data: item.data, encoding: .utf8) ?? ""
                if self.pendingCopy?.id == id { _ = self.pendingCopy?.decline(item.dev) }
                self.receipts.decline(id, from: item.dev)
                self.updateClipboardDelivery(id, status: self.receipts.words(id, now: Date(), clipboard: true))
            case "clip-ping":
                guard item.to == self.cfg.deviceName, ["Bluetooth", "Wi-Fi"].contains(via),
                      let token = String(data: item.data, encoding: .ascii), ClipboardProbe.validToken(token) else { return }
                self.sendControl(kind: "clip-pong", data: Data("\(token)|\(via)".utf8), to: item.dev)
            case "clip-pong":
                guard item.to == self.cfg.deviceName, let payload = String(data: item.data, encoding: .ascii) else { return }
                if self.clipboardProbe?.receive(payload, from: item.dev, via: via) == true { self.pollProbe() }
            case "edge-cancel":
                guard item.to == self.cfg.deviceName, item.data.count <= 64,
                      let remote = String(data: item.data, encoding: .utf8) else { return }
                let prefix = "in:\(self.cfg.deviceName):"
                let incoming = !remote.hasPrefix(prefix)
                let id = incoming ? remote : String(remote.dropFirst(prefix.count))
                guard UUID(uuidString: id) != nil else { return }
                self.cancelPortal(incoming ? "in:\(item.dev):\(id)" : id, from: item.dev)
            case "edge-offer", "edge-ready":
                if self.edgeEnabled, item.to == self.cfg.deviceName, DeviceNames.valid(item.dev) {
                    guard !self.cfg.clipExclude.contains(item.dev), self.wifiPeers().contains(where: { $0.dev == item.dev }) else { return }
                    self.edgePeers[item.dev] = Date()
                    if item.kind == "edge-offer" {
                        self.sendControl(kind:"edge-ready", data:Data([1]), to:item.dev, wifiOnly:true)
                    }
                }
            case "edge-text":
                guard self.destinations().contains(item.dev), item.to == self.cfg.deviceName,
                      let split = item.data.firstIndex(of:10),
                      let route = EdgeRoute(String(decoding:item.data[..<split],as:UTF8.self)),
                      let text = String(data:item.data.dropFirst(split+1),encoding:.utf8),
                      (1...65536).contains(text.utf8.count) else { return }
                self.arrival.show(route,peer:DeviceName.pretty(item.dev),value:text)
            case "diag-req":
                Log.write("diag: \(item.dev) asked for diagnostics")
                self.sendControl(kind: "diag", data: Data(self.diagnostics().utf8), to: item.dev)
            case "diag":
                self.onDiagnostics?(item.dev, String(data: item.data, encoding: .utf8) ?? "")
            case "link":
                self.openLink(item)
            default:
                self.onControl?(item)
            }
        }
    }

    @discardableResult private func apply(_ item: ClipItem, via: String) -> Bool {
        let pb = NSPasteboard.general
        if item.kind == "text", let s = String(data: item.data, encoding: .utf8) {
            pb.clearContents()
            if item.sensitive {
                let copy = NSPasteboardItem()
                guard copy.setString(s, forType: .string),
                      copy.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
                      pb.writeObjects([copy]) else { return false }
            } else if !pb.setString(s, forType: .string) { return false }
        } else if item.kind == "image", cfg.clipImages, let img = NSImage(data: item.data) {
            pb.clearContents()
            guard pb.writeObjects([img]) else { return false }
        } else { return false }
        supersedeCopy()
        ownWrite = pb.changeCount
        lastChange = pb.changeCount
        Log.write("clip: received \(item.kind) from \(item.dev) over \(via)")
        replyToCopy(item, via: via, kind: "ack")
        if !item.sensitive {
            onRecord?(ClipRecent(sent: false, dev: DeviceName.pretty(item.dev), kind: item.kind,
                                 text: item.kind == "text" ? String(data: item.data, encoding: .utf8) : nil, image: item.kind == "image" ? item.data : nil))
        }
        onEvent?("\(item.kind == "text" ? "Text" : "Image") from \(DeviceName.pretty(item.dev)) ready to paste")
        if cfg.clipNotify {
            let preview = item.sensitive ? "Private copy ready to paste" : item.kind == "text" ? String((String(data: item.data, encoding: .utf8) ?? "").prefix(80)) : "An image"
            Notifier.post("Clipboard from \(DeviceName.pretty(item.dev))", preview)
        }
        return true
    }
}
