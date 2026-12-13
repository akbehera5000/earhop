import Combine
import Foundation

struct FileDelivery: Equatable, Identifiable, Codable {
    enum State: String, Codable {
        case waiting = "Waiting", sending = "Sending", retrying = "Retrying", failed = "Failed", sent = "Sent"
        case receiving = "Receiving", received = "Received", confirming = "Awaiting confirmation", cancelled = "Cancelled"

        var canCancel: Bool {
            self == .waiting || self == .sending || self == .confirming || self == .retrying
        }
        var showsProgress: Bool { self == .sending || self == .receiving || self == .confirming }
    }
    let id: String
    var name: String
    let peer: String
    let size: Int64
    var incoming = false
    var state: State = .waiting
    var bytes: Int64 = 0
    var location: URL?
    var staged: URL?
    var edgeRoute: String?
    var clipboard = false
    var inHistory: Bool {
        !state.canCancel && state != .receiving && (incoming || state != .failed)
    }
    var hasPortalProgress: Bool { (incoming ? state == .receiving : state == .sending && edgeRoute != nil) && !clipboard && bytes > 0 && bytes < size }
    var fraction: Double? {
        if state == .confirming { return 1 }
        return size > 0 ? min(1, Double(bytes) / Double(size)) : nil
    }
}

struct TransferRate {
    private var time: TimeInterval
    private var bytes: Int64 = 0
    private var rate = 0.0

    init(now: TimeInterval = ProcessInfo.processInfo.systemUptime) { time = now }

    mutating func sample(_ total: Int64, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard now > time, total > bytes else { return }
        let recent = Double(total - bytes) / (now - time)
        rate = rate == 0 ? recent : 0.7 * rate + 0.3 * recent
        time = now
        bytes = total
    }

    func label(size: Int64) -> String {
        guard bytes < size else { return "Finishing…" }
        guard rate > 0 else { return "Estimating…" }
        let speed = rate >= 1_000_000 ? String(format: "%.1f MB/s", rate / 1_000_000)
            : rate >= 1000 ? String(format: "%.0f KB/s", rate / 1000) : String(format: "%.0f B/s", rate)
        let seconds = Int(min(86400, ceil(Double(size - bytes) / rate)))
        let eta = seconds >= 86400 ? "1d+" : seconds >= 3600 ? "\(seconds/3600)h \(seconds/60%60)m"
            : seconds >= 60 ? "\(seconds/60)m \(seconds%60)s" : "\(seconds)s"
        return "\(speed) · \(eta) left"
    }
}

final class FileQueue: ObservableObject {
    private(set) var rates: [String: TransferRate] = [:]
    typealias Attempt = (@escaping (Int64) -> Void, @escaping () -> Void, @escaping (Bool) -> Void) -> (() -> Void)?
    @Published private(set) var rows: [FileDelivery] = []
    private var attempts: [String: Attempt] = [:]
    private var cleanup: [String: () -> Void] = [:]
    private var journal: URL?
    private var active: [String: String] = [:]
    private var running: [String: (token: UUID, stop: (() -> Void)?)] = [:]
    private let delay: (Double, @escaping () -> Void) -> Void

    init(delay: @escaping (Double, @escaping () -> Void) -> Void = { seconds, run in
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: run)
    }) {
        self.delay = delay
    }

    func restore(from url: URL) {
        journal = url
        guard let data = try? Data(contentsOf: url),
              let saved = try? JSONDecoder().decode([FileDelivery].self, from: data) else { return }
        rows = saved.map { entry in
            var row = entry
            if row.state.canCancel || row.state == .receiving { row.state = .failed }
            return row
        }
    }

    private func persist() {
        guard let journal else { return }
        do {
            let data = try JSONEncoder().encode(rows.filter { !$0.clipboard })
            try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try data.write(to: journal, options: .atomic)
        } catch { Log.write("file: could not save transfer journal") }
    }

    func attach(_ id: String, releaseSource: (() -> Void)? = nil, attempt: @escaping Attempt) {
        attempts[id] = attempt
        cleanup[id] = releaseSource
    }

    func canRetry(_ id: String) -> Bool { attempts[id] != nil }

    func add(_ row: FileDelivery, releaseSource: (() -> Void)? = nil, attempt: @escaping Attempt) {
        attach(row.id, releaseSource: releaseSource, attempt: attempt)
        rows.append(row)
        if !row.clipboard { persist() }
        pump(row.peer)
    }

    func incoming(_ row: FileDelivery) {
        if row.edgeRoute != nil && row.state == .receiving { rates[row.id] = TransferRate() }
        if let i = rows.firstIndex(where: { $0.id == row.id }) { rows[i] = row }
        else { rows.append(row) }
        if !row.clipboard { persist() }
    }

    func update(_ id: String, state: FileDelivery.State? = nil, bytes: Int64? = nil, location: URL? = nil, name: String? = nil) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        var row = rows[i]
        if let state { row.state = state }
        if let bytes { row.bytes = bytes }
        if let location { row.location = location }
        if let name { row.name = name }
        if row.edgeRoute != nil {
            if let state { rates[id] = state == .sending ? TransferRate() : nil }
            if let bytes { rates[id]?.sample(bytes) }
        }
        if row != rows[i] {
            rows[i] = row
            if !row.clipboard && state != nil { persist() }
        }
    }

    func retry(_ id: String) {
        guard attempts[id] != nil, let row = rows.first(where: { $0.id == id && $0.state == .failed }) else { return }
        update(id, state: .waiting, bytes: 0)
        pump(row.peer)
    }

    func clearHistory() {
        rows.removeAll(where: \.inHistory)
        persist()
    }

    func discard(_ id: String) {
        guard let i = rows.firstIndex(where: { $0.id == id && !$0.incoming && $0.state == .failed }) else { return }
        let row = rows.remove(at: i)
        attempts[id] = nil
        if !row.clipboard { persist() }
        cleanup.removeValue(forKey: id)?()
    }

    func cancel(_ id: String) {
        guard let row = rows.first(where: { $0.id == id && !$0.incoming && $0.state.canCancel }) else { return }
        update(id, state: .cancelled)
        attempts[id] = nil
        if let attempt = running[id] {
            attempt.stop?()
        } else {
            cleanup.removeValue(forKey: id)?()
            if active[row.peer] == id { release(row.peer) }
        }
    }

    private func pump(_ peer: String) {
        guard active[peer] == nil, let row = rows.first(where: { $0.peer == peer && $0.state == .waiting }) else { return }
        active[peer] = row.id
        run(row, number: 0)
    }

    private func release(_ peer: String) {
        active[peer] = nil
        pump(peer)
    }

    private func run(_ row: FileDelivery, number: Int) {
        guard let attempt = attempts[row.id] else { return }
        let token = UUID()
        running[row.id] = (token, nil)
        update(row.id, state: .sending, bytes: 0)
        let stop = attempt({ [weak self] bytes in
            guard let self, self.running[row.id]?.token == token,
                  self.rows.contains(where: { $0.id == row.id && $0.state == .sending }) else { return }
            self.update(row.id, bytes: bytes)
        }, { [weak self] in
            guard let self, self.running[row.id]?.token == token,
                  self.rows.contains(where: { $0.id == row.id && $0.state == .sending }) else { return }
            self.update(row.id, state: .confirming, bytes: row.size)
        }, { [weak self] ok in
            guard let self, self.running[row.id]?.token == token else { return }
            self.running[row.id] = nil
            if self.attempts[row.id] == nil {
                if ok { self.update(row.id, state: .sent, bytes: row.size) }
                self.cleanup.removeValue(forKey: row.id)?()
                self.release(row.peer)
                return
            }
            if !ok, number < 2 {
                self.update(row.id, state: .retrying)
                self.delay(number == 0 ? 5 : 15) { [weak self] in self?.run(row, number: number + 1) }
                return
            }
            self.update(row.id, state: ok ? .sent : .failed, bytes: ok && row.size >= 0 ? row.size : nil)
            if ok {
                self.attempts[row.id] = nil
                self.cleanup.removeValue(forKey: row.id)?()
            }
            self.release(row.peer)
        })
        if running[row.id]?.token == token { running[row.id]?.stop = stop }
    }

}

final class FileReceipt {
    let peer: String
    private(set) var confirmed = false
    var onConfirmation: (() -> Void)?

    init(peer: String) { self.peer = peer }

    func confirm(from sender: String) {
        guard sender == peer, !confirmed else { return }
        confirmed = true
        let callback = onConfirmation
        onConfirmation = nil
        callback?()
    }
}

final class FileInbox {
    enum Admission { case new, busy, completed }
    private var receiving: Set<String> = []
    private var completed: Set<String> = []

    func restore(_ ids: [String]) { completed.formUnion(ids) }

    func begin(_ key: String) -> Admission {
        if completed.contains(key) { return .completed }
        return receiving.insert(key).inserted ? .new : .busy
    }

    func finish(_ key: String, saved: Bool) {
        receiving.remove(key)
        if saved { completed.insert(key) }
    }
}
