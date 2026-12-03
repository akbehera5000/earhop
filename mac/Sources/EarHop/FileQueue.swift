import Combine
import Foundation

struct FileDelivery: Equatable, Identifiable {
    enum State: String {
        case waiting = "Waiting", sending = "Sending", retrying = "Retrying", failed = "Failed", sent = "Sent"
        case receiving = "Receiving", received = "Received", confirming = "Awaiting confirmation", cancelled = "Cancelled"

        var canCancel: Bool {
            self == .waiting || self == .sending || self == .confirming || self == .retrying
        }
        var showsProgress: Bool { self == .sending || self == .receiving || self == .confirming }
    }
    let id: String
    let name: String
    let peer: String
    let size: Int64
    var incoming = false
    var state: State = .waiting
    var bytes: Int64 = 0
    var fraction: Double? {
        if state == .confirming { return 1 }
        return size > 0 ? min(1, Double(bytes) / Double(size)) : nil
    }
}

final class FileQueue: ObservableObject {
    typealias Attempt = (@escaping (Int64) -> Void, @escaping () -> Void, @escaping (Bool) -> Void) -> (() -> Void)?
    @Published private(set) var rows: [FileDelivery] = []
    private var attempts: [String: Attempt] = [:]
    private var active: [String: String] = [:]
    private var running: [String: (token: UUID, stop: (() -> Void)?)] = [:]
    private let delay: (Double, @escaping () -> Void) -> Void

    init(delay: @escaping (Double, @escaping () -> Void) -> Void = { seconds, run in
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: run)
    }) {
        self.delay = delay
    }

    func add(_ row: FileDelivery, attempt: @escaping Attempt) {
        attempts[row.id] = attempt
        rows.append(row)
        pump(row.peer)
    }

    func incoming(_ row: FileDelivery) {
        if let i = rows.firstIndex(where: { $0.id == row.id }) { rows[i] = row }
        else { rows.append(row) }
    }

    func update(_ id: String, state: FileDelivery.State? = nil, bytes: Int64? = nil) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        var row = rows[i]
        if let state { row.state = state }
        if let bytes { row.bytes = bytes }
        if row != rows[i] { rows[i] = row }
    }

    func retry(_ id: String) {
        guard attempts[id] != nil, let row = rows.first(where: { $0.id == id && $0.state == .failed }) else { return }
        update(id, state: .waiting, bytes: 0)
        pump(row.peer)
    }

    func cancel(_ id: String) {
        guard let row = rows.first(where: { $0.id == id && !$0.incoming && $0.state.canCancel }) else { return }
        update(id, state: .cancelled)
        attempts[id] = nil
        if let attempt = running[id] {
            attempt.stop?()
        } else if active[row.peer] == id {
            release(row.peer)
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
                self.release(row.peer)
                return
            }
            if !ok, number < 2 {
                self.update(row.id, state: .retrying)
                self.delay(number == 0 ? 5 : 15) { [weak self] in self?.run(row, number: number + 1) }
                return
            }
            self.update(row.id, state: ok ? .sent : .failed, bytes: ok && row.size >= 0 ? row.size : nil)
            if ok { self.attempts[row.id] = nil }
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
    // shortcut: completed IDs live for this process, persist them if the queue survives restarts.
    private var completed: Set<String> = []

    func begin(_ key: String) -> Admission {
        if completed.contains(key) { return .completed }
        return receiving.insert(key).inserted ? .new : .busy
    }

    func finish(_ key: String, saved: Bool) {
        receiving.remove(key)
        if saved { completed.insert(key) }
    }
}
