import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Serves the live screen stream (MPEG-TS) to the TV over HTTP. Every viewer
/// starts at the next keyframe; a viewer that falls far behind is dropped.
final class MirrorServer {
    private(set) var port: UInt16 = 0
    private var listenFD: Int32 = -1
    private let lock = NSLock()
    private var clients: [Client] = []
    var onClientCount: ((Int) -> Void)?

    private final class Client {
        let fd: Int32
        let queue: DispatchQueue
        var started = false          // has been sent a keyframe
        var pending = 0              // bytes queued but not yet sent
        var dead = false
        init(fd: Int32, n: Int) { self.fd = fd; queue = DispatchQueue(label: "snoopcast.client.\(n)") }
    }

    func start() throws {
        let fd = socket(AF_INET, Net.tcp, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var bound = false
        for p in [UInt16(8650), 8651, 8652, 0] {
            var sa = Net.sockaddr(ip: in_addr_t(0), port: p)
            if withUnsafePointer(to: &sa, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }) == 0 { bound = true; break }
        }
        guard bound, listen(fd, 8) == 0 else { close(fd); throw POSIXError(.EADDRINUSE) }
        var sa = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        port = UInt16(bigEndian: sa.sin_port)
        listenFD = fd
        Thread { [weak self] in self?.acceptLoop(fd) }.start()
    }

    func stop() {
        if listenFD >= 0 { shutdown(listenFD, Int32(SHUT_RDWR)); close(listenFD); listenFD = -1 }
        lock.lock()
        for c in clients { c.dead = true; shutdown(c.fd, Int32(SHUT_RDWR)); close(c.fd) }
        clients.removeAll()
        lock.unlock()
    }

    var url: URL? {
        guard let ip = Net.localInterface()?.ip else { return nil }
        return URL(string: "http://\(ip):\(port)/screen.ts")
    }

    private func acceptLoop(_ fd: Int32) {
        var n = 0
        while true {
            let c = accept(fd, nil, nil)
            if c < 0 { if errno == EINTR { continue }; return }
            Net.noSigPipe(c)
            n += 1
            let number = n
            Thread { [weak self] in self?.greet(c, number) }.start()
        }
    }

    /// Reads the request and answers with live-stream headers; data follows from `send`.
    private func greet(_ fd: Int32, _ n: Int) {
        var buf = [UInt8](repeating: 0, count: 4096)
        var used = 0
        while used < buf.count {
            let room = buf.count - used
            let r = buf.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + used, room, 0) }
            if r <= 0 { close(fd); return }
            used += r
            if String(decoding: buf[0..<used], as: UTF8.self).contains("\r\n\r\n") { break }
        }
        let request = String(decoding: buf[0..<used], as: UTF8.self)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\ntransferMode.dlna.org: Streaming\r\n"
            + "contentFeatures.dlna.org: \(Renderer.liveFlags)\r\nCache-Control: no-cache\r\n"
            + "Server: iOS UPnP/1.1 SnoopCast/1.0\r\nConnection: close\r\n\r\n"
        guard Net.sendAll(fd, head), !request.hasPrefix("HEAD") else { close(fd); return }
        var timeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        lock.lock()
        clients.append(Client(fd: fd, n: n))
        let count = clients.count
        lock.unlock()
        onClientCount?(count)
    }

    var hasViewers: Bool { lock.lock(); defer { lock.unlock() }; return !clients.isEmpty }

    /// Sends stream bytes to every viewer. `keyframe` marks data that starts with PAT/PMT + a keyframe.
    func send(_ data: Data, keyframe: Bool) {
        lock.lock()
        let current = clients
        lock.unlock()
        for c in current where !c.dead {
            if !c.started {
                guard keyframe else { continue }
                c.started = true
            }
            if c.pending > 8 << 20 { drop(c); continue }     // TV stopped reading
            c.pending += data.count
            c.queue.async { [weak self] in
                guard !c.dead else { return }
                if Net.sendAll(c.fd, data) { c.pending -= data.count } else { self?.drop(c) }
            }
        }
    }

    private func drop(_ c: Client) {
        lock.lock()
        guard !c.dead else { lock.unlock(); return }
        c.dead = true
        clients.removeAll { $0 === c }
        let count = clients.count
        lock.unlock()
        shutdown(c.fd, Int32(SHUT_RDWR))
        close(c.fd)
        onClientCount?(count)
    }
}
