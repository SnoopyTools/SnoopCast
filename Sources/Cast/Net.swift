import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Small helpers over BSD sockets (portable so the engine can be tested off-device).
enum Net {
    #if canImport(Darwin)
    static let tcp = SOCK_STREAM
    static let udp = SOCK_DGRAM
    #else
    static let tcp = Int32(SOCK_STREAM.rawValue)
    static let udp = Int32(SOCK_DGRAM.rawValue)
    #endif

    struct Interface {
        let address: in_addr_t      // network byte order
        let netmask: in_addr_t
        let name: String
        var ip: String { Net.string(address) }
    }

    /// The Wi-Fi (or first private) IPv4 interface.
    static func localInterface() -> Interface? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var found: [Interface] = []
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            guard let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) || Int32(sa.pointee.sa_family) == AF_INET,
                  let mask = cur.pointee.ifa_netmask else { continue }
            let flags = Int32(cur.pointee.ifa_flags)
            guard flags & Int32(IFF_UP) != 0, flags & Int32(IFF_LOOPBACK) == 0 else { continue }
            let addr = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            found.append(Interface(address: addr, netmask: m, name: String(cString: cur.pointee.ifa_name)))
        }
        // Prefer Wi-Fi (en0), then any private address.
        if let wifi = found.first(where: { $0.name == "en0" }) { return wifi }
        return found.first { isPrivate($0.address) } ?? found.first
    }

    static func isPrivate(_ a: in_addr_t) -> Bool {
        let b = UInt32(bigEndian: a)
        return (b >> 24) == 10 || (b >> 20) == 0xAC1 || (b >> 16) == 0xC0A8
    }

    static func string(_ a: in_addr_t) -> String {
        let b = UInt32(bigEndian: a)
        return "\(b >> 24).\((b >> 16) & 255).\((b >> 8) & 255).\(b & 255)"
    }

    static func address(_ s: String) -> in_addr_t? {
        var a = in_addr()
        return inet_pton(AF_INET, s, &a) == 1 ? a.s_addr : nil
    }

    static func sockaddr(ip: in_addr_t, port: UInt16) -> sockaddr_in {
        var sa = sockaddr_in()
        #if canImport(Darwin)
        sa.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        sa.sin_family = sa_family_t(AF_INET)
        sa.sin_port = port.bigEndian
        sa.sin_addr.s_addr = ip
        return sa
    }

    /// Hosts on the same subnet (capped to the /24 around us for big networks).
    static func subnetHosts(of iface: Interface) -> [in_addr_t] {
        var mask = UInt32(bigEndian: iface.netmask)
        if mask < 0xFFFF_FF00 { mask = 0xFFFF_FF00 }
        let me = UInt32(bigEndian: iface.address)
        let net = me & mask
        let count = ~mask
        guard count > 1 else { return [] }
        return (1..<count).compactMap { i in
            let h = net | i
            return h == me ? nil : h.bigEndian
        }
    }

    static func noSigPipe(_ fd: Int32) {
        #if canImport(Darwin)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        #endif
    }

    /// Sends everything or fails (the TV hung up).
    @discardableResult
    static func sendAll(_ fd: Int32, _ data: UnsafeRawBufferPointer) -> Bool {
        var sent = 0
        while sent < data.count {
            #if canImport(Darwin)
            let n = send(fd, data.baseAddress! + sent, data.count - sent, 0)
            #else
            let n = send(fd, data.baseAddress! + sent, data.count - sent, Int32(MSG_NOSIGNAL))
            #endif
            if n <= 0 {
                if n < 0 && errno == EINTR { continue }
                return false
            }
            sent += n
        }
        return true
    }

    @discardableResult
    static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { sendAll(fd, $0) }
    }

    @discardableResult
    static func sendAll(_ fd: Int32, _ s: String) -> Bool { sendAll(fd, Data(s.utf8)) }
}
