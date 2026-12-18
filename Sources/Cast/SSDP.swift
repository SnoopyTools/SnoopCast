import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Finds DLNA TVs (UPnP media renderers) on the Wi-Fi.
///
/// Sends the usual multicast M-SEARCH, and because iOS only lets apps with a
/// special Apple entitlement send multicast, also asks every address on the
/// local subnet directly (unicast M-SEARCH), which TVs answer the same way.
enum SSDP {
    static let targets = ["urn:schemas-upnp-org:device:MediaRenderer:1", "urn:schemas-upnp-org:service:AVTransport:1"]

    /// What happened during a search, to explain an empty result.
    struct Report {
        var localIP: String?
        var sent = 0
        var blocked = 0          // refused by iOS: Local Network access is off
        var replies = 0
        var noWiFi: Bool { localIP == nil }
        var localNetworkBlocked: Bool { blocked > 0 && blocked >= sent / 2 && replies == 0 }
    }

    /// Calls `found` with each description URL (LOCATION) as it arrives.
    @discardableResult
    static func search(timeout: TimeInterval = 4, only host: String? = nil, found: @escaping (URL) -> Void) -> Report {
        var report = Report()
        report.localIP = Net.localInterface()?.ip
        let fd = socket(AF_INET, Net.udp, 0)
        guard fd >= 0 else { return report }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var ttl: UInt8 = 2
        setsockopt(fd, Int32(IPPROTO_IP), IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var any = Net.sockaddr(ip: in_addr_t(0), port: 0)
        _ = withUnsafePointer(to: &any) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }

        func send(to ip: in_addr_t, hostHeader: String, st: String) {
            let msg = "M-SEARCH * HTTP/1.1\r\nHOST: \(hostHeader)\r\nMAN: \"ssdp:discover\"\r\nMX: 2\r\nST: \(st)\r\nUSER-AGENT: iOS UPnP/1.1 SnoopCast/1.0\r\n\r\n"
            var dest = Net.sockaddr(ip: ip, port: 1900)
            let n = msg.withCString { p in
                withUnsafePointer(to: &dest) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, p, strlen(p), 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            }
            report.sent += 1
            // iOS answers "no route to host" straight away when Local Network access is denied.
            if n < 0 && (errno == EHOSTUNREACH || errno == EPERM || errno == EACCES) { report.blocked += 1 }
        }

        if let host, let ip = Net.address(host) {
            // Ask one TV directly, in every form TVs answer to.
            for st in targets + ["upnp:rootdevice", "ssdp:all"] {
                send(to: ip, hostHeader: "\(host):1900", st: st)
                send(to: ip, hostHeader: "239.255.255.250:1900", st: st)
            }
        } else {
            if let group = Net.address("239.255.255.250") {
                for st in targets { send(to: group, hostHeader: "239.255.255.250:1900", st: st) }
            }
            if let iface = Net.localInterface() {
                for h in Net.subnetHosts(of: iface) {
                    send(to: h, hostHeader: "\(Net.string(h)):1900", st: targets[0])
                }
            }
        }

        var seen = Set<String>()
        let deadline = Date().addingTimeInterval(timeout)
        var buf = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(1, deadline.timeIntervalSinceNow * 1000))
            guard poll(&pfd, 1, wait) > 0 else { continue }
            let n = recv(fd, &buf, buf.count, 0)
            guard n > 0 else { continue }
            report.replies += 1
            let text = String(decoding: buf[0..<n], as: UTF8.self)
            guard let loc = header("LOCATION", in: text), !seen.contains(loc), let url = URL(string: loc) else { continue }
            seen.insert(loc)
            found(url)
        }
        return report
    }

    static func header(_ name: String, in text: String) -> String? {
        for line in text.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            if line[..<colon].trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame {
                return line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }
}
