import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Finds a TV's DLNA description without multicast: checks which TCP ports the
/// TV has open, then asks each one for the usual UPnP description files.
enum PortScan {
    /// Open TCP ports on `host`, checking `ports` `batch` at a time.
    static func openPorts(_ host: String, ports: [UInt16], batch: Int = 192, timeoutMs: Int32 = 250,
                          progress: ((Double) -> Void)? = nil) -> [UInt16] {
        guard let ip = Net.address(host) else { return [] }
        var open: [UInt16] = []
        var index = 0
        while index < ports.count {
            let slice = Array(ports[index..<min(index + batch, ports.count)])
            index += slice.count
            var fds: [(Int32, UInt16)] = []
            for port in slice {
                let fd = socket(AF_INET, Net.tcp, 0)
                guard fd >= 0 else { continue }
                Net.noSigPipe(fd)
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
                var sa = Net.sockaddr(ip: ip, port: port)
                let r = withUnsafePointer(to: &sa) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
                if r == 0 { open.append(port); close(fd); continue }
                if errno != EINPROGRESS { close(fd); continue }
                fds.append((fd, port))
            }
            var pfds = fds.map { pollfd(fd: $0.0, events: Int16(POLLOUT), revents: 0) }
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
            var pending = Set(pfds.indices)
            while !pending.isEmpty, Date() < deadline {
                let wait = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
                if poll(&pfds, nfds_t(pfds.count), wait) <= 0 { break }
                for i in pending where pfds[i].revents != 0 {
                    pending.remove(i)
                    var err: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(pfds[i].fd, SOL_SOCKET, SO_ERROR, &err, &len)
                    if err == 0 && (Int32(pfds[i].revents) & Int32(POLLOUT)) != 0 { open.append(fds[i].1) }
                    pfds[i].fd = -1           // poll ignores negative fds
                }
            }
            for (fd, _) in fds { close(fd) }
            progress?(Double(index) / Double(ports.count))
        }
        return open.sorted()
    }

    /// Ports DLNA TVs commonly use, checked first.
    static let likelyPorts: [UInt16] = [49152, 49153, 49154, 49155, 49156, 49157, 49158, 49159, 49160, 49200, 52235, 55000, 55001,
                                        7676, 9197, 8008, 8060, 8080, 8200, 8895, 8898, 9000, 9080, 9090, 1400, 2869, 5000, 10247,
                                        16508, 38400, 38520, 39500, 49494, 50000, 50001, 50002, 56789, 56790, 60000, 80, 8000, 8888]

    static let descriptionPaths = [
        "/description.xml", "/desc.xml", "/dmr.xml", "/DeviceDescription.xml", "/rootDesc.xml", "/dd.xml",
        "/upnp/desc.xml", "/upnp/description.xml", "/upnp/dev/desc.xml", "/MediaRenderer/desc.xml", "/dmr/desc.xml",
        "/dmr/SamsungMRDesc.xml", "/xml/device_description.xml", "/description/fetch", "/upnp/BasicDevice.xml",
        "/DMR.xml", "/dmrdesc.xml", "/renderer.xml", "/MediaRendererDesc.xml", "/device.xml", "/devicedesc.xml",
        "/upnp/renderer/desc.xml", "/udap/api/data?target=rootservice.xml", "/",
    ]

    /// Tries description files on each open port; returns the first that describes a TV that takes videos.
    static func findDescription(_ host: String, ports: [UInt16]) async -> URL? {
        let session: URLSession = {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 2
            return URLSession(configuration: c)
        }()
        for port in ports where port != 1900 {
            for path in descriptionPaths {
                guard let url = URL(string: "http://\(host):\(port)\(path)"),
                      let (data, response) = try? await session.data(from: url),
                      (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                let text = String(decoding: data.prefix(64 * 1024), as: UTF8.self)
                if text.contains("AVTransport") && text.contains("<device") { return url }
                if path == "/" && !text.contains("<") { break }
            }
        }
        return nil
    }
}
