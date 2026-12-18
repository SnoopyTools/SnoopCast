import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A small HTTP server on the phone that the TV pulls media from:
///  • files on the phone, with byte ranges so the TV can seek,
///  • web videos, passed through with the browser's headers,
///  • live streams made by SnoopStream (video copied, audio mixed to stereo).
final class MediaServer {
    static let shared = MediaServer()

    enum Item {
        case file(URL, mime: String)
        case remote(URL, headers: [String: String], mime: String)
        case live(input: String, headers: String?, audioNumber: Int, stereo: Bool)
    }

    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private var items: [String: Item] = [:]
    private let lock = NSLock()
    private var liveCancels: [UnsafeMutablePointer<Int32>] = []
    private(set) var activeConnections = 0

    /// Called (on a background thread) when a live stream starts: (token, real start in seconds).
    var onLiveStart: ((String, Double) -> Void)?
    var onLiveError: ((String) -> Void)?

    var isRunning: Bool { listenFD >= 0 }

    // MARK: Lifecycle

    func start() throws {
        guard listenFD < 0 else { return }
        let fd = socket(AF_INET, Net.tcp, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var bound = false
        for p in [UInt16(8642), 8643, 8644, 0] {
            var sa = Net.sockaddr(ip: in_addr_t(0), port: p)
            let r = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if r == 0 { bound = true; break }
        }
        guard bound, listen(fd, 16) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var sa = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        port = UInt16(bigEndian: sa.sin_port)
        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "SnoopCast server"
        thread.start()
    }

    func stop() {
        cancelLive()
        if listenFD >= 0 {
            shutdown(listenFD, Int32(SHUT_RDWR))
            close(listenFD)
            listenFD = -1
        }
        lock.lock(); items.removeAll(); lock.unlock()
    }

    /// Stops running live streams (when switching videos or seeking).
    func cancelLive() {
        lock.lock()
        for c in liveCancels { c.pointee = 1 }
        lock.unlock()
    }

    /// Adds an item and returns the address the TV should fetch.
    func publish(_ item: Item, ext: String, query: String? = nil) throws -> URL {
        try start()
        guard let ip = Net.localInterface()?.ip else { throw URLError(.notConnectedToInternet) }
        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16)
        lock.lock(); items[String(token)] = item; lock.unlock()
        var s = "http://\(ip):\(port)/m/\(token).\(ext)"
        if let query { s += "?" + query }
        return URL(string: s)!
    }

    // MARK: Connections

    private func acceptLoop(_ fd: Int32) {
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 {
                if errno == EINTR { continue }
                return
            }
            Net.noSigPipe(c)
            let t = Thread { [weak self] in
                self?.handle(c)
                close(c)
            }
            t.stackSize = 1 << 20
            t.start()
        }
    }

    private struct Request {
        var method = ""
        var path = ""
        var query: [String: String] = [:]
        var headers: [String: String] = [:]
    }

    private func readRequest(_ fd: Int32) -> Request? {
        var buf = [UInt8](repeating: 0, count: 16384)
        var used = 0
        while used < buf.count {
            let room = buf.count - used
            let n = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + used, room, 0) }
            if n <= 0 { return nil }
            used += n
            if let r = String(bytes: buf[0..<used], encoding: .utf8), r.contains("\r\n\r\n") {
                let head = r.components(separatedBy: "\r\n\r\n")[0]
                var lines = head.components(separatedBy: "\r\n")
                let first = lines.removeFirst().split(separator: " ")
                guard first.count >= 2 else { return nil }
                var req = Request()
                req.method = String(first[0])
                let target = String(first[1])
                let parts = target.split(separator: "?", maxSplits: 1)
                req.path = String(parts[0])
                if parts.count > 1 {
                    for pair in parts[1].split(separator: "&") {
                        let kv = pair.split(separator: "=", maxSplits: 1)
                        req.query[String(kv[0])] = kv.count > 1 ? String(kv[1]).removingPercentEncoding : ""
                    }
                }
                for line in lines {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    req.headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                }
                return req
            }
        }
        return nil
    }

    private func handle(_ fd: Int32) {
        guard let req = readRequest(fd) else { return }
        lock.lock(); activeConnections += 1; lock.unlock()
        defer { lock.lock(); activeConnections -= 1; lock.unlock() }
        let name = req.path.split(separator: "/").last.map(String.init) ?? ""
        let token = name.split(separator: ".").first.map(String.init) ?? ""
        lock.lock(); let item = items[token]; lock.unlock()
        guard let item, req.path.hasPrefix("/m/") else {
            Net.sendAll(fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let head = req.method == "HEAD"
        switch item {
        case .file(let url, let mime): serveFile(fd, url: url, mime: mime, range: req.headers["range"], head: head)
        case .remote(let url, let headers, let mime): proxy(fd, url: url, headers: headers, mime: mime, range: req.headers["range"], head: head)
        case .live(let input, let headers, let audio, let stereo):
            serveLive(fd, token: token, input: input, headers: headers, audio: audio, stereo: stereo,
                      start: Double(req.query["t"] ?? "") ?? 0, head: head)
        }
    }

    private static func dlnaHeaders(mime: String, seekable: Bool) -> String {
        let flags = seekable ? Renderer.dlnaFlags : Renderer.liveFlags
        return "Content-Type: \(mime)\r\ntransferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: \(flags)\r\n"
            + "Server: iOS UPnP/1.1 SnoopCast/1.0\r\nConnection: close\r\n"
    }

    // MARK: Files

    private func serveFile(_ fd: Int32, url: URL, mime: String, range: String?, head: Bool) {
        guard let handle = try? FileHandle(forReadingFrom: url),
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value else {
            Net.sendAll(fd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        defer { try? handle.close() }
        var start: Int64 = 0, end = size - 1
        var partial = false
        if let range, range.hasPrefix("bytes=") {
            let spec = range.dropFirst(6).split(separator: ",").first ?? ""
            let bits = spec.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
            if bits.count == 2 {
                if bits[0].isEmpty, let suffix = Int64(bits[1]) { start = max(0, size - suffix) }
                else { start = Int64(bits[0]) ?? 0; if let e = Int64(bits[1]) { end = min(e, size - 1) } }
                partial = true
            }
        }
        guard start <= end || size == 0 else {
            Net.sendAll(fd, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(size)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let length = size == 0 ? 0 : end - start + 1
        var h = partial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        h += Self.dlnaHeaders(mime: mime, seekable: true)
        h += "Accept-Ranges: bytes\r\nContent-Length: \(length)\r\n"
        if partial { h += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        h += "\r\n"
        guard Net.sendAll(fd, h), !head, length > 0 else { return }
        try? handle.seek(toOffset: UInt64(start))
        var left = length
        while left > 0 {
            let chunk = Int(min(left, 256 * 1024))
            guard let data = try? handle.read(upToCount: chunk), !data.isEmpty else { return }
            guard Net.sendAll(fd, data) else { return }
            left -= Int64(data.count)
        }
    }

    // MARK: Web videos

    private func proxy(_ fd: Int32, url: URL, headers: [String: String], mime: String, range: String?, head: Bool) {
        var req = URLRequest(url: url)
        req.httpMethod = head ? "HEAD" : "GET"
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let range { req.setValue(range, forHTTPHeaderField: "Range") }
        let relay = Relay(fd: fd, mime: mime)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: .default, delegate: relay, delegateQueue: queue)
        session.dataTask(with: req).resume()
        relay.done.wait()
        session.invalidateAndCancel()
    }

    private final class Relay: NSObject, URLSessionDataDelegate {
        let fd: Int32
        let mime: String
        let done = DispatchSemaphore(value: 0)
        private var finished = false

        init(fd: Int32, mime: String) { self.fd = fd; self.mime = mime }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            var h = "HTTP/1.1 \(code) \(code == 206 ? "Partial Content" : code == 200 ? "OK" : "Error")\r\n"
            let type = (http?.value(forHTTPHeaderField: "Content-Type")).flatMap { $0.hasPrefix("video") || $0.hasPrefix("audio") ? $0 : nil } ?? mime
            h += MediaServer.dlnaHeaders(mime: type, seekable: true)
            for key in ["Content-Length", "Content-Range", "Accept-Ranges"] {
                if let v = http?.value(forHTTPHeaderField: key) { h += "\(key): \(v)\r\n" }
            }
            h += "\r\n"
            if Net.sendAll(fd, h) { completionHandler(.allow) } else { completionHandler(.cancel); finish() }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            if !Net.sendAll(fd, data) { dataTask.cancel(); finish() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { finish() }

        private func finish() {
            guard !finished else { return }
            finished = true
            done.signal()
        }
    }

    // MARK: Live

    private final class LiveSink {
        let fd: Int32
        let actual: UnsafeMutablePointer<Double>
        var reported = false
        let report: (Double) -> Void
        init(fd: Int32, report: @escaping (Double) -> Void) {
            self.fd = fd
            self.report = report
            actual = .allocate(capacity: 1)
            actual.pointee = -1
        }
        deinit { actual.deallocate() }
    }

    private func serveLive(_ fd: Int32, token: String, input: String, headers: String?, audio: Int, stereo: Bool,
                           start: Double, head: Bool) {
        let h = "HTTP/1.1 200 OK\r\n" + Self.dlnaHeaders(mime: "video/mp2t", seekable: false) + "\r\n"
        guard Net.sendAll(fd, h), !head else { return }
        let cancel = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        cancel.pointee = 0
        lock.lock(); liveCancels.append(cancel); lock.unlock()
        defer {
            lock.lock(); liveCancels.removeAll { $0 == cancel }; lock.unlock()
            cancel.deallocate()
        }
        let sink = LiveSink(fd: fd) { [weak self] actual in self?.onLiveStart?(token, actual) }
        let ctx = Unmanaged.passUnretained(sink).toOpaque()
        var error = [CChar](repeating: 0, count: 256)
        let result: Int32 = input.withCString { inp in
            func run(_ hdr: UnsafePointer<CChar>?) -> Int32 {
                var o = SnoopStreamOptions(input: inp, headers: hdr, start: start, audio_number: Int32(audio),
                                           audio_mode: stereo ? 1 : 0, audio_bitrate: 0, actual_start: sink.actual)
                return snoop_stream(&o, { ctx, data, size in
                    guard let ctx, let data else { return -1 }
                    let s = Unmanaged<LiveSink>.fromOpaque(ctx).takeUnretainedValue()
                    if !s.reported && s.actual.pointee >= 0 { s.reported = true; s.report(s.actual.pointee) }
                    return Net.sendAll(s.fd, UnsafeRawBufferPointer(start: data, count: Int(size))) ? size : -1
                }, ctx, cancel, &error, Int32(error.count))
            }
            if let headers { return headers.withCString { run($0) } }
            return run(nil)
        }
        withExtendedLifetime(sink) {}
        if result < 0 { onLiveError?(String(cString: error)) }
    }
}
