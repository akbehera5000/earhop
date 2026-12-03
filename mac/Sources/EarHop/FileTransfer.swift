import CryptoKit
import Foundation
import Network

/// Files and photos over Wi-Fi, on the clipboard port, any size, streamed straight to and from disk.
/// Stream: "EHF1" | header length (4, big endian) | header (a ClipCodec frame, kind "file", data = JSON {"name","size"})
/// | records | a record of length 0 at the end. Record: length (4) | AES-256-GCM combined (nonce, ciphertext, tag) of
/// up to 1 MB of the file, with "EHF1" + file id + record number (4) as associated data, so records cannot be reordered,
/// cut or mixed between files. Same format as FileStream in FileTransfer.kt.
enum FileStream {
    static let magic = Data("EHF1".utf8)
    static let chunk = 1 << 20

    static func aad(_ id: String, _ index: UInt32) -> Data {
        magic + Data(id.utf8) + Data([UInt8(index >> 24), UInt8((index >> 16) & 0xFF), UInt8((index >> 8) & 0xFF), UInt8(index & 0xFF)])
    }

    static func seal(_ data: Data, secret: String, id: String, index: UInt32) -> Data? {
        try? AES.GCM.seal(data, using: ClipCodec.key(secret), authenticating: aad(id, index)).combined
    }

    static func open(_ combined: Data, secret: String, id: String, index: UInt32) -> Data? {
        guard let box = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(box, using: ClipCodec.key(secret), authenticating: aad(id, index))
    }

    static func be32(_ n: Int) -> Data { Data([UInt8((n >> 24) & 0xFF), UInt8((n >> 16) & 0xFF), UInt8((n >> 8) & 0xFF), UInt8(n & 0xFF)]) }
    static func int(_ d: Data) -> Int { d.reduce(0) { $0 << 8 | Int($1) } }

    /// A file name safe to save: no folders, no hidden names, at most 120 characters.
    static func safeName(_ n: String) -> String {
        var s = (n as NSString).lastPathComponent.replacingOccurrences(of: ":", with: "-")
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { s = "file" }
        return String(s.prefix(120))
    }

    /// A free path in `dir` for `name` ("photo.jpg", then "photo 2.jpg", ...).
    static func freePath(_ dir: URL, _ name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = dir.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }
}

enum FileDestination { case save(URL), discard }

extension ClipTcp {
    func sendFile(_ url: URL, header: Data, id: String, secret: String, to host: String,
                  progress: @escaping (Int64) -> Void, done: @escaping (Bool) -> Void) -> () -> Void {
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let q = DispatchQueue(label: "earhop.file.send")
        q.async {
            guard let fh = try? FileHandle(forReadingFrom: url) else { done(false); return }
            var finished = false
            var connected = false
            var lastWrite = DispatchTime.now()
            var lastProgress = DispatchTime.now()
            var bytes: Int64 = 0
            var index: UInt32 = 0
            func finish(_ ok: Bool) {
                guard !finished else { return }
                finished = true
                c.stateUpdateHandler = nil
                try? fh.close()
                c.cancel()
                done(ok)
            }
            func watchWrite() {
                q.asyncAfter(deadline: lastWrite + 30) {
                    guard !finished else { return }
                    if DispatchTime.now() >= lastWrite + 30 { finish(false) } else { watchWrite() }
                }
            }
            func next() {
                guard !finished else { return }
                do {
                    guard let data = try fh.read(upToCount: FileStream.chunk), !data.isEmpty else {
                        c.send(content: FileStream.be32(0), completion: .contentProcessed { finish($0 == nil) })
                        return
                    }
                    guard let sealed = FileStream.seal(data, secret: secret, id: id, index: index) else { finish(false); return }
                    index &+= 1
                    c.send(content: FileStream.be32(sealed.count) + sealed, completion: .contentProcessed { error in
                        guard !finished else { return }
                        guard error == nil else { finish(false); return }
                        lastWrite = .now()
                        bytes += Int64(data.count)
                        if lastWrite >= lastProgress + .milliseconds(500) {
                            lastProgress = lastWrite
                            progress(bytes)
                        }
                        next()
                    })
                } catch { finish(false) }
            }
            c.stateUpdateHandler = { state in
                switch state {
                case .ready where !connected:
                    connected = true
                    lastWrite = .now()
                    watchWrite()
                    c.send(content: FileStream.magic + FileStream.be32(header.count) + header, completion: .contentProcessed {
                        if $0 == nil { lastWrite = .now(); next() } else { finish(false) }
                    })
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + 5) { if !connected { finish(false) } }
        }
        return { q.async { c.cancel() } }
    }

    func serveFile(_ c: NWConnection, secret: String, accept: @escaping (ClipItem, String, Int64) -> FileDestination?,
                   progress: @escaping (ClipItem, Int64) -> Void, done: @escaping (ClipItem, String, FileDestination, Bool) -> Void) {
        var lastRead = DispatchTime.now()
        var lastProgress = lastRead
        func watch() {
            queue.asyncAfter(deadline: lastRead + 30) {
                if c.state == .cancelled { return }
                if DispatchTime.now() >= lastRead + 30 { c.cancel() } else { watch() }
            }
        }
        watch()
        func exactly(_ n: Int, _ then: @escaping (Data?) -> Void) {
            var buf = Data()
            func read() {
                c.receive(minimumIncompleteLength: 1, maximumLength: min(n - buf.count, 65536)) { data, _, eof, error in
                    if let data, !data.isEmpty { buf.append(data); lastRead = .now() }
                    if error == nil, buf.count == n { then(buf) }
                    else if error != nil || eof { then(nil) }
                    else { read() }
                }
            }
            read()
        }
        exactly(4) { lenData in
            guard let lenData else { c.cancel(); return }
            let hl = FileStream.int(lenData)
            guard hl > 0, hl < 65536 else { c.cancel(); return }
            exactly(hl) { h in
                guard let h, let item = ClipCodec.decode(h, secret: secret), ["file", "clip-file"].contains(item.kind),
                      let meta = (try? JSONSerialization.jsonObject(with: item.data)) as? [String: Any] else { c.cancel(); return }
                let name = FileStream.safeName(meta["name"] as? String ?? "file")
                guard let size = (meta["size"] as? NSNumber)?.int64Value, size >= 0,
                      let dest = accept(item, name, size) else { c.cancel(); return }
                let out: FileHandle?
                switch dest {
                case .discard: out = nil
                case .save(let url):
                    guard FileManager.default.createFile(atPath: url.path, contents: nil),
                          let handle = try? FileHandle(forWritingTo: url) else {
                        c.cancel(); done(item, name, dest, false); return
                    }
                    out = handle
                }
                var index: UInt32 = 0
                var bytes: Int64 = 0
                func finish(_ valid: Bool) {
                    var saved = valid
                    do { try out?.close() } catch { saved = false }
                    c.cancel()
                    done(item, name, dest, saved)
                }
                func record() {
                    exactly(4) { l in
                        guard let l else { finish(false); return }
                        let n = FileStream.int(l)
                        if n == 0 { finish(bytes == size); return }
                        guard n >= 28, n <= FileStream.chunk + 64 else { finish(false); return }
                        exactly(n) { r in
                            guard let r, let plain = FileStream.open(r, secret: secret, id: item.id, index: index) else { finish(false); return }
                            index &+= 1
                            bytes += Int64(plain.count)
                            guard bytes <= size else { finish(false); return }
                            do { try out?.write(contentsOf: plain) } catch { finish(false); return }
                            if out != nil, lastRead >= lastProgress + .milliseconds(500) {
                                lastProgress = lastRead
                                progress(item, bytes)
                            }
                            record()
                        }
                    }
                }
                record()
            }
        }
    }
}
