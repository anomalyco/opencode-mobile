import Darwin
import Foundation

/// Reflexive IPv4 address reported by a STUN Binding Success response.
public struct StunMappedV4: Sendable, Equatable {
    public let ip: [UInt8] // 4 bytes
    public let port: UInt16

    public init(ip: [UInt8], port: UInt16) {
        self.ip = ip
        self.port = port
    }
}

/// RFC 5389 STUN Binding Request/Response codec and local interface discovery.
public enum P2pStun {
    private static let bindingRequest: UInt16 = 0x0001
    private static let bindingSuccess: UInt16 = 0x0101
    private static let magicCookie: UInt32 = 0x2112_a442
    private static let attrMappedAddr: UInt16 = 0x0001
    private static let attrXorMappedAddr: UInt16 = 0x0020

    public static let localhostV4: [UInt8] = [127, 0, 0, 1]
    public static let localhostV6: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1]

    public static func parseHostPort(_ addr: String) -> (host: String, port: UInt16)? {
        let trimmed = addr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let tail = trimmed[trimmed.index(after: close)...]
            guard tail.hasPrefix(":"), let port = UInt16(tail.dropFirst()), port > 0, !host.isEmpty else {
                return nil
            }
            return (host, port)
        }
        guard let colon = trimmed.lastIndex(of: ":") else { return nil }
        let host = String(trimmed[..<colon])
        let portStr = trimmed[trimmed.index(after: colon)...]
        guard let port = UInt16(portStr), port > 0, !host.isEmpty else { return nil }
        return (host, port)
    }

    public static func resolveStunV4(_ addr: String) -> (ip: [UInt8], port: UInt16)? {
        guard let (host, port) = parseHostPort(addr) else { return nil }
        var in4 = in_addr()
        if host.withCString({ inet_pton(AF_INET, $0, &in4) }) == 1 {
            return (withUnsafeBytes(of: &in4.s_addr) { Array($0) }, port)
        }
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        let rc = host.withCString { h in
            String(port).withCString { p in
                getaddrinfo(h, p, &hints, &res)
            }
        }
        guard rc == 0, let head = res else { return nil }
        defer { freeaddrinfo(head) }
        var cur: UnsafeMutablePointer<addrinfo>? = head
        while let node = cur {
            if node.pointee.ai_family == AF_INET, let sa = node.pointee.ai_addr {
                let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var raw = sin.sin_addr.s_addr
                return (withUnsafeBytes(of: &raw) { Array($0) }, port)
            }
            cur = node.pointee.ai_next
        }
        return nil
    }

    /// Builds a 20-byte RFC 5389 STUN Binding Request with the given 12-byte transaction ID.
    public static func buildBindingRequest(txID: [UInt8]) -> [UInt8] {
        precondition(txID.count == 12)
        var pkt = [UInt8](repeating: 0, count: 20)
        pkt[0] = UInt8(bindingRequest >> 8)
        pkt[1] = UInt8(bindingRequest & 0xff)
        pkt[4] = UInt8((magicCookie >> 24) & 0xff)
        pkt[5] = UInt8((magicCookie >> 16) & 0xff)
        pkt[6] = UInt8((magicCookie >> 8) & 0xff)
        pkt[7] = UInt8(magicCookie & 0xff)
        pkt.replaceSubrange(8..<20, with: txID)
        return pkt
    }

    /// Parses an RFC 5389 STUN Binding Success Response matching `expectedTxID`.
    public static func parseBindingResponse(_ pkt: ArraySlice<UInt8>, expectedTxID: [UInt8]) -> StunMappedV4? {
        guard expectedTxID.count == 12, pkt.count >= 20 else { return nil }
        let b = pkt.startIndex
        let msgType = (UInt16(pkt[b]) << 8) | UInt16(pkt[b + 1])
        guard msgType == bindingSuccess else { return nil }
        let msgLen = Int((UInt16(pkt[b + 2]) << 8) | UInt16(pkt[b + 3]))
        guard 20 + msgLen <= pkt.count else { return nil }
        let cookie = (UInt32(pkt[b + 4]) << 24)
            | (UInt32(pkt[b + 5]) << 16)
            | (UInt32(pkt[b + 6]) << 8)
            | UInt32(pkt[b + 7])
        guard cookie == magicCookie else { return nil }
        for i in 0..<12 where pkt[b + 8 + i] != expectedTxID[i] {
            return nil
        }

        var fallback: StunMappedV4?
        var pos = 20
        let end = 20 + msgLen
        while pos + 4 <= end {
            let attrType = (UInt16(pkt[b + pos]) << 8) | UInt16(pkt[b + pos + 1])
            let attrLen = Int((UInt16(pkt[b + pos + 2]) << 8) | UInt16(pkt[b + pos + 3]))
            let val = pos + 4
            guard val + attrLen <= end else { break }
            if (attrType == attrXorMappedAddr || attrType == attrMappedAddr),
               attrLen >= 8,
               pkt[b + val + 1] == 0x01
            {
                let isXor = attrType == attrXorMappedAddr
                let rawPort = (UInt16(pkt[b + val + 2]) << 8) | UInt16(pkt[b + val + 3])
                let rawIP = (UInt32(pkt[b + val + 4]) << 24)
                    | (UInt32(pkt[b + val + 5]) << 16)
                    | (UInt32(pkt[b + val + 6]) << 8)
                    | UInt32(pkt[b + val + 7])
                let port = isXor ? (rawPort ^ UInt16(magicCookie >> 16)) : rawPort
                let ipBE = isXor ? (rawIP ^ magicCookie) : rawIP
                if port > 0 {
                    let ip = [
                        UInt8((ipBE >> 24) & 0xff),
                        UInt8((ipBE >> 16) & 0xff),
                        UInt8((ipBE >> 8) & 0xff),
                        UInt8(ipBE & 0xff),
                    ]
                    let mapped = StunMappedV4(ip: ip, port: port)
                    if isXor { return mapped }
                    fallback = mapped
                }
            }
            let padded = (attrLen + 3) & ~3
            pos = val + padded
        }
        return fallback
    }

    public static func parseBindingResponse(_ pkt: [UInt8], expectedTxID: [UInt8]) -> StunMappedV4? {
        parseBindingResponse(pkt[pkt.startIndex..<pkt.endIndex], expectedTxID: expectedTxID)
    }

    public static func isLoopbackV4(_ ip: [UInt8]) -> Bool {
        ip.count == 4 && ip[0] == 127
    }

    public static func isLoopbackV6(_ ip: [UInt8]) -> Bool {
        ip == localhostV6
    }

    /// Discovers usable local IPv4 addresses via UDP route lookup (no packets sent) + `127.0.0.1`.
    public static func discoverLocalV4() -> [[UInt8]] {
        var out = [[UInt8]]()
        for probe in ["1.1.1.1", "10.255.255.254", "192.168.0.1"] {
            let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var dst = sockaddr_in()
            dst.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            dst.sin_family = sa_family_t(AF_INET)
            dst.sin_port = UInt16(80).bigEndian
            guard probe.withCString({ inet_pton(AF_INET, $0, &dst.sin_addr) }) == 1 else { continue }
            let connected = withUnsafePointer(to: &dst) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { continue }
            var local = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &len)
                }
            }
            guard ok == 0 else { continue }
            var raw = local.sin_addr.s_addr
            let ip = withUnsafeBytes(of: &raw) { Array($0) }
            if ip != [0, 0, 0, 0] && !out.contains(ip) {
                out.append(ip)
            }
        }
        if !out.contains(localhostV4) {
            out.append(localhostV4)
        }
        return out
    }

    /// Discovers usable local IPv6 addresses via UDP route lookup (no packets sent) + `::1`.
    public static func discoverLocalV6() -> [[UInt8]] {
        var out = [[UInt8]]()
        let fd = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        if fd >= 0 {
            defer { close(fd) }
            var dst = sockaddr_in6()
            dst.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            dst.sin6_family = sa_family_t(AF_INET6)
            dst.sin6_port = UInt16(80).bigEndian
            if "2606:4700:4700::1111".withCString({ inet_pton(AF_INET6, $0, &dst.sin6_addr) }) == 1 {
                let connected = withUnsafePointer(to: &dst) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                    }
                }
                if connected == 0 {
                    var local = sockaddr_in6()
                    var len = socklen_t(MemoryLayout<sockaddr_in6>.size)
                    let ok = withUnsafeMutablePointer(to: &local) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            getsockname(fd, $0, &len)
                        }
                    }
                    if ok == 0 {
                        var raw = local.sin6_addr
                        let ip = withUnsafeBytes(of: &raw) { Array($0) }
                        let isUnspecified = ip.allSatisfy { $0 == 0 }
                        let isLinkLocal = ip.count == 16 && ip[0] == 0xfe && (ip[1] & 0xc0) == 0x80
                        if !isUnspecified && !isLinkLocal && !out.contains(ip) {
                            out.append(ip)
                        }
                    }
                }
            }
        }
        if !out.contains(localhostV6) {
            out.append(localhostV6)
        }
        return out
    }

    public static func matchLocalV4(ifaces: [[UInt8]], remote: [UInt8]) -> [UInt8] {
        if isLoopbackV4(remote), ifaces.contains(localhostV4) {
            return localhostV4
        }
        return ifaces.first(where: { !isLoopbackV4($0) }) ?? ifaces.first ?? localhostV4
    }

    public static func matchLocalV6(ifaces: [[UInt8]], remote: [UInt8]) -> [UInt8] {
        if isLoopbackV6(remote), ifaces.contains(localhostV6) {
            return localhostV6
        }
        return ifaces.first(where: { !isLoopbackV6($0) }) ?? ifaces.first ?? localhostV6
    }
}
