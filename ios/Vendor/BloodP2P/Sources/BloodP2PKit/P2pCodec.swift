import Foundation

/// Optional connection configuration encoded into `bp_ep_connect` / `bp_ep_new` TLV bytes.
public struct ConnConfig: Sendable, Equatable {
    public var protocolName: String?
    public var maxStreamRxBytes: UInt64?
    public var manualRxCredit: Bool?
    public var idleTimeoutMs: UInt64?

    public init(
        protocolName: String? = nil,
        maxStreamRxBytes: UInt64? = nil,
        manualRxCredit: Bool? = nil,
        idleTimeoutMs: UInt64? = nil
    ) {
        self.protocolName = protocolName
        self.maxStreamRxBytes = maxStreamRxBytes
        self.manualRxCredit = manualRxCredit
        self.idleTimeoutMs = idleTimeoutMs
    }
}

/// Optional endpoint-level configuration encoded into `bp_ep_new`'s `cfg_tlv`.
public struct EndpointConfig: Sendable, Equatable {
    public var maxConns: UInt32?
    public var connectTimeoutMs: UInt64?
    public var reconnect: Bool?
    public var defaultConn: ConnConfig

    public init(
        maxConns: UInt32? = nil,
        connectTimeoutMs: UInt64? = nil,
        reconnect: Bool? = nil,
        defaultConn: ConnConfig = ConnConfig()
    ) {
        self.maxConns = maxConns
        self.connectTimeoutMs = connectTimeoutMs
        self.reconnect = reconnect
        self.defaultConn = defaultConn
    }
}

/// Relay signaling state reported by `BP_EP_ACT_RELAY_STATUS`.
public enum RelayState: UInt8, Sendable, Equatable {
    case offline = 0
    case connecting = 1
    case authed = 2
    case backoff = 3
    case fatal = 4
}

/// One decoded action or event record emitted by `bp_ep_poll`.
public enum EpAction: Sendable, Equatable {
    case wsConnect(relayIdx: UInt32, url: String)
    case wsSendText(relayIdx: UInt32, json: String)
    case wsSendBin(relayIdx: UInt32, bytes: [UInt8])
    case wsClose(relayIdx: UInt32, code: UInt16)
    case udpSend(to: P2pSocketAddr, from: P2pSocketAddr?, bytes: [UInt8])
    case nextWake(deadlineNs: UInt64)
    case connected(connID: UInt64, peerID: [UInt8], mode: PathMode, isInitiator: Bool, protocolName: String)
    case disconnected(connID: UInt64, peerID: [UInt8], reason: CloseReason, retryable: Bool, timedOut: Bool)
    case pathChanged(connID: UInt64, mode: PathMode, rttMs: UInt64)
    case streamOpened(connID: UInt64, streamID: UInt16)
    case streamData(connID: UInt64, streamID: UInt16, bytes: [UInt8])
    case streamEOF(connID: UInt64, streamID: UInt16)
    case streamReset(connID: UInt64, streamID: UInt16, code: UInt16)
    case pairFound(opID: UInt64, lookupID: [UInt8], hostPeerID: [UInt8], seq: UInt64, status: UInt8)
    case pairDone(opID: UInt64, hostPeerID: [UInt8], enrollRespBody: [UInt8])
    case pairFailed(opID: UInt64, errCode: UInt8, closeReason: UInt8)
    case relayStatus(relayIdx: UInt32, state: RelayState, errCode: UInt8, url: String)
    case srflxChanged(addr: P2pSocketAddr)
}

/// Decoded canonical `opencode-pair-token/2` `EnrollResp` body.
public struct EnrollResp: Sendable, Equatable {
    public let serverSigAlg: UInt8
    public let serverPub: [UInt8]
    public let deviceID: String
    public let assignedName: String
    public let relayURLs: [String]
    public let serverName: String?
    public let ext: [UInt8]?

    public init(
        serverSigAlg: UInt8 = 1,
        serverPub: [UInt8],
        deviceID: String,
        assignedName: String,
        relayURLs: [String],
        serverName: String?,
        ext: [UInt8]?
    ) {
        self.serverSigAlg = serverSigAlg
        self.serverPub = serverPub
        self.deviceID = deviceID
        self.assignedName = assignedName
        self.relayURLs = relayURLs
        self.serverName = serverName
        self.ext = ext
    }
}

/// Snapshot of a connection's active path and RTT decoded from `bp_ep_conn_describe`.
public struct PathInfo: Sendable, Equatable {
    public let mode: PathMode
    public let phase: ConnPhase
    public let rttMs: UInt64

    public init(mode: PathMode, phase: ConnPhase, rttMs: UInt64) {
        self.mode = mode
        self.phase = phase
        self.rttMs = rttMs
    }
}

/// Binary wire codecs for `bp_ep_*` TLV config, packed inputs, poll records, and v2 `EnrollResp`.
public enum P2pCodec {
    private static let cfgMaxStreamRxBytes: UInt8 = 4
    private static let cfgIdleTimeoutMs: UInt8 = 7
    private static let cfgProtocol: UInt8 = 17
    private static let cfgManualRxCredit: UInt8 = 18

    private static let epCfgMaxConns: UInt8 = 100
    private static let epCfgConnectTimeoutMs: UInt8 = 101
    private static let epCfgReconnect: UInt8 = 115

    public static let pollHdrLen = 5
    public static let sigAlgEd25519: UInt8 = 1

    public static let maxPubKeyLen = 4096
    public static let maxRoleLen = 64
    public static let maxNameLen = 128
    public static let maxPlatformLen = 128
    public static let maxDeviceIDLen = 128
    public static let maxRelayURLs = 16
    public static let maxRelayURLLen = 512
    public static let maxServerNameLen = 128
    public static let maxExtLen = 1024

    public static let minEnrollRespBodyLen = 15
    public static let maxEnrollRespBodyLen = 13_741

    public static func isValidProtocol(_ proto: String) -> Bool {
        let bytes = proto.utf8
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { (0x21...0x7e).contains($0) }
    }

    @inline(__always)
    static func appendU16LE(_ out: inout [UInt8], _ v: UInt16) {
        out.append(UInt8(truncatingIfNeeded: v))
        out.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    @inline(__always)
    static func appendU32LE(_ out: inout [UInt8], _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    @inline(__always)
    static func appendU64LE(_ out: inout [UInt8], _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
    }

    @inline(__always)
    static func readU16LE(_ buf: UnsafeBufferPointer<UInt8>, at: Int) -> UInt16 {
        UInt16(buf[at]) | (UInt16(buf[at + 1]) << 8)
    }

    @inline(__always)
    static func readU32LE(_ buf: UnsafeBufferPointer<UInt8>, at: Int) -> UInt32 {
        UInt32(buf[at])
            | (UInt32(buf[at + 1]) << 8)
            | (UInt32(buf[at + 2]) << 16)
            | (UInt32(buf[at + 3]) << 24)
    }

    @inline(__always)
    static func readU64LE(_ buf: UnsafeBufferPointer<UInt8>, at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(buf[at + i]) << UInt64(i * 8) }
        return v
    }

    @inline(__always)
    public static func readU64LE(_ buf: [UInt8], at: Int) -> UInt64 {
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(buf[at + i]) << UInt64(i * 8) }
        return v
    }

    /// Encodes `ConnConfig` into `[tag: u8][len: u16_le][val]*` TLV bytes.
    public static func encodeConnConfig(_ cfg: ConnConfig) throws -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(64)
        if let v = cfg.maxStreamRxBytes {
            out.append(cfgMaxStreamRxBytes)
            appendU16LE(&out, 8)
            appendU64LE(&out, v)
        }
        if let v = cfg.idleTimeoutMs {
            out.append(cfgIdleTimeoutMs)
            appendU16LE(&out, 8)
            appendU64LE(&out, v)
        }
        if let proto = cfg.protocolName {
            guard isValidProtocol(proto) else {
                throw P2pError.invalidArgument("invalid protocol name")
            }
            let bytes = Array(proto.utf8)
            out.append(cfgProtocol)
            appendU16LE(&out, UInt16(bytes.count))
            out.append(contentsOf: bytes)
        }
        if let manual = cfg.manualRxCredit {
            out.append(cfgManualRxCredit)
            appendU16LE(&out, 1)
            out.append(manual ? 1 : 0)
        }
        return out
    }

    /// Encodes `EndpointConfig` into `bp_ep_new`'s `cfg_tlv`.
    public static func encodeEndpointConfig(_ cfg: EndpointConfig) throws -> [UInt8] {
        var out = try encodeConnConfig(cfg.defaultConn)
        if let v = cfg.maxConns {
            out.append(epCfgMaxConns)
            appendU16LE(&out, 4)
            appendU32LE(&out, v)
        }
        if let v = cfg.connectTimeoutMs {
            out.append(epCfgConnectTimeoutMs)
            appendU16LE(&out, 8)
            appendU64LE(&out, v)
        }
        if let v = cfg.reconnect {
            out.append(epCfgReconnect)
            appendU16LE(&out, 1)
            out.append(v ? 1 : 0)
        }
        return out
    }

    /// Packs relay URLs as `[len: u16_le][utf8_url]*` for `bp_ep_set_relays`.
    public static func encodeRelayURLs(_ urls: [String]) throws -> [UInt8] {
        var out = [UInt8]()
        for url in urls.prefix(maxRelayURLs) {
            let bytes = Array(url.utf8)
            guard !bytes.isEmpty, bytes.count <= maxRelayURLLen else {
                throw P2pError.invalidArgument("invalid relay URL length")
            }
            appendU16LE(&out, UInt16(bytes.count))
            out.append(contentsOf: bytes)
        }
        return out
    }

    /// Encodes one `sockaddr` as `[4][ip:4][port:u16_be]` or `[6][ip:16][port:u16_be]`.
    public static func encodeSockAddr(_ addr: P2pSocketAddr) -> [UInt8] {
        var out = [UInt8]()
        appendSockAddr(&out, addr)
        return out
    }

    public static func encodeSockAddrs(_ addrs: [P2pSocketAddr]) -> [UInt8] {
        var out = [UInt8]()
        for addr in addrs { appendSockAddr(&out, addr) }
        return out
    }

    private static func appendSockAddr(_ out: inout [UInt8], _ addr: P2pSocketAddr) {
        switch addr {
        case let .v4(ip, port) where ip.count == 4:
            out.append(4)
            out.append(contentsOf: ip)
            out.append(UInt8(port >> 8))
            out.append(UInt8(port & 0xff))
        case let .v6(ip, port) where ip.count == 16:
            out.append(6)
            out.append(contentsOf: ip)
            out.append(UInt8(port >> 8))
            out.append(UInt8(port & 0xff))
        default:
            break
        }
    }

    private static func readSockAddr(_ buf: UnsafeBufferPointer<UInt8>, at: Int, end: Int) -> (P2pSocketAddr, Int)? {
        guard at < end else { return nil }
        switch buf[at] {
        case 4:
            guard end - at >= 7 else { return nil }
            let ip = Array(buf[(at + 1)..<(at + 5)])
            let port = (UInt16(buf[at + 5]) << 8) | UInt16(buf[at + 6])
            return (.v4(ip: ip, port: port), 7)
        case 6:
            guard end - at >= 19 else { return nil }
            let ip = Array(buf[(at + 1)..<(at + 17)])
            let port = (UInt16(buf[at + 17]) << 8) | UInt16(buf[at + 18])
            return (.v6(ip: ip, port: port), 19)
        default:
            return nil
        }
    }

    private static func readOptSockAddr(_ buf: UnsafeBufferPointer<UInt8>, at: Int, end: Int) -> (P2pSocketAddr?, Int)? {
        guard at < end else { return nil }
        if buf[at] == 0 { return (nil, 1) }
        guard let (sa, used) = readSockAddr(buf, at: at, end: end) else { return nil }
        return (sa, used)
    }

    /// Decodes concatenated `[kind: u8][len: u32_le][payload]*` records produced by `bp_ep_poll`.
    @discardableResult
    public static func decodeEpPoll(
        _ buf: UnsafeBufferPointer<UInt8>,
        onAction: (EpAction) -> Void
    ) throws -> Int {
        var pos = 0
        var count = 0
        while pos < buf.count {
            guard buf.count - pos >= pollHdrLen else {
                throw P2pError.invalidArgument("truncated bp_ep_poll header")
            }
            let kind = buf[pos]
            let plen = Int(readU32LE(buf, at: pos + 1))
            let p = pos + pollHdrLen
            guard plen <= buf.count - p else {
                throw P2pError.invalidArgument("truncated bp_ep_poll payload")
            }
            let end = p + plen
            if let action = try decodeOne(kind: kind, buf: buf, p: p, end: end) {
                onAction(action)
                count += 1
            }
            pos = end
        }
        return count
    }

    @discardableResult
    public static func decodeEpPoll(_ bytes: [UInt8], onAction: (EpAction) -> Void) throws -> Int {
        try bytes.withUnsafeBufferPointer { try decodeEpPoll($0, onAction: onAction) }
    }

    private static func decodeOne(
        kind: UInt8,
        buf: UnsafeBufferPointer<UInt8>,
        p: Int,
        end: Int
    ) throws -> EpAction? {
        let len = end - p
        switch kind {
        case 1: // WS_CONNECT
            guard len >= 4 else { throw P2pError.invalidArgument("short WS_CONNECT") }
            return .wsConnect(relayIdx: readU32LE(buf, at: p), url: String(decoding: buf[(p + 4)..<end], as: UTF8.self))
        case 2: // WS_SEND_TEXT
            guard len >= 4 else { throw P2pError.invalidArgument("short WS_SEND_TEXT") }
            return .wsSendText(relayIdx: readU32LE(buf, at: p), json: String(decoding: buf[(p + 4)..<end], as: UTF8.self))
        case 3: // WS_SEND_BIN
            guard len >= 4 else { throw P2pError.invalidArgument("short WS_SEND_BIN") }
            return .wsSendBin(relayIdx: readU32LE(buf, at: p), bytes: Array(buf[(p + 4)..<end]))
        case 4: // WS_CLOSE
            guard len >= 6 else { throw P2pError.invalidArgument("short WS_CLOSE") }
            return .wsClose(relayIdx: readU32LE(buf, at: p), code: readU16LE(buf, at: p + 4))
        case 5: // UDP_SEND
            guard let (to, tl) = readSockAddr(buf, at: p, end: end),
                  let (from, fl) = readOptSockAddr(buf, at: p + tl, end: end)
            else { throw P2pError.invalidArgument("invalid UDP_SEND sockaddr") }
            return .udpSend(to: to, from: from, bytes: Array(buf[(p + tl + fl)..<end]))
        case 6: // NEXT_WAKE
            guard len == 8 else { throw P2pError.invalidArgument("invalid NEXT_WAKE") }
            return .nextWake(deadlineNs: readU64LE(buf, at: p))
        case 7: // CONNECTED
            guard len >= 44 else { throw P2pError.invalidArgument("short CONNECTED") }
            let protoLen = Int(readU16LE(buf, at: p + 42))
            guard len >= 44 + protoLen else { throw P2pError.invalidArgument("truncated CONNECTED proto") }
            return .connected(
                connID: readU64LE(buf, at: p),
                peerID: Array(buf[(p + 8)..<(p + 40)]),
                mode: PathMode.fromByte(buf[p + 40]),
                isInitiator: buf[p + 41] != 0,
                protocolName: String(decoding: buf[(p + 44)..<(p + 44 + protoLen)], as: UTF8.self)
            )
        case 8: // DISCONNECTED
            guard len >= 43 else { throw P2pError.invalidArgument("short DISCONNECTED") }
            return .disconnected(
                connID: readU64LE(buf, at: p),
                peerID: Array(buf[(p + 8)..<(p + 40)]),
                reason: CloseReason.fromCode(buf[p + 40]),
                retryable: buf[p + 41] != 0,
                timedOut: buf[p + 42] != 0
            )
        case 9: // PATH_CHANGED
            guard len >= 17 else { throw P2pError.invalidArgument("short PATH_CHANGED") }
            return .pathChanged(
                connID: readU64LE(buf, at: p),
                mode: PathMode.fromByte(buf[p + 8]),
                rttMs: readU64LE(buf, at: p + 9)
            )
        case 10: // STREAM_OPENED
            guard len >= 10 else { throw P2pError.invalidArgument("short STREAM_OPENED") }
            return .streamOpened(connID: readU64LE(buf, at: p), streamID: readU16LE(buf, at: p + 8))
        case 11: // STREAM_DATA
            guard len >= 10 else { throw P2pError.invalidArgument("short STREAM_DATA") }
            return .streamData(
                connID: readU64LE(buf, at: p),
                streamID: readU16LE(buf, at: p + 8),
                bytes: Array(buf[(p + 10)..<end])
            )
        case 12: // STREAM_EOF
            guard len >= 10 else { throw P2pError.invalidArgument("short STREAM_EOF") }
            return .streamEOF(connID: readU64LE(buf, at: p), streamID: readU16LE(buf, at: p + 8))
        case 13: // STREAM_RESET
            guard len >= 12 else { throw P2pError.invalidArgument("short STREAM_RESET") }
            return .streamReset(
                connID: readU64LE(buf, at: p),
                streamID: readU16LE(buf, at: p + 8),
                code: readU16LE(buf, at: p + 10)
            )
        case 14: // PAIR_FOUND
            guard len >= 81 else { throw P2pError.invalidArgument("short PAIR_FOUND") }
            return .pairFound(
                opID: readU64LE(buf, at: p),
                lookupID: Array(buf[(p + 8)..<(p + 40)]),
                hostPeerID: Array(buf[(p + 40)..<(p + 72)]),
                seq: readU64LE(buf, at: p + 72),
                status: buf[p + 80]
            )
        case 15: // PAIR_DONE
            guard len >= 40 else { throw P2pError.invalidArgument("short PAIR_DONE") }
            return .pairDone(
                opID: readU64LE(buf, at: p),
                hostPeerID: Array(buf[(p + 8)..<(p + 40)]),
                enrollRespBody: Array(buf[(p + 40)..<end])
            )
        case 16: // PAIR_FAILED
            guard len >= 10 else { throw P2pError.invalidArgument("short PAIR_FAILED") }
            return .pairFailed(opID: readU64LE(buf, at: p), errCode: buf[p + 8], closeReason: buf[p + 9])
        case 17: // RELAY_STATUS
            guard len >= 6 else { throw P2pError.invalidArgument("short RELAY_STATUS") }
            return .relayStatus(
                relayIdx: readU32LE(buf, at: p),
                state: RelayState(rawValue: buf[p + 4]) ?? .offline,
                errCode: buf[p + 5],
                url: String(decoding: buf[(p + 6)..<end], as: UTF8.self)
            )
        case 18: // SRFLX_CHANGED
            guard let (addr, used) = readSockAddr(buf, at: p, end: end), used == len else {
                throw P2pError.invalidArgument("invalid SRFLX_CHANGED")
            }
            return .srflxChanged(addr: addr)
        default:
            return nil
        }
    }

    private static func decodeStrictUTF8(_ slice: ArraySlice<UInt8>) -> String? {
        var utf8 = UTF8()
        var iter = slice.makeIterator()
        var scalars = String.UnicodeScalarView()
        while true {
            switch utf8.decode(&iter) {
            case let .scalarValue(s): scalars.append(s)
            case .emptyInput: return String(scalars)
            case .error: return nil
            }
        }
    }

    private static func readU16BEBytes(_ buf: [UInt8], pos: inout Int, minLen: Int, maxLen: Int) throws -> [UInt8] {
        guard buf.count - pos >= 2 else {
            throw P2pError.pairFailed("truncated enrollment field length")
        }
        let len = Int((UInt16(buf[pos]) << 8) | UInt16(buf[pos + 1]))
        pos += 2
        guard len >= minLen, len <= maxLen else {
            throw P2pError.pairFailed("enrollment field length out of bounds")
        }
        guard buf.count - pos >= len else {
            throw P2pError.pairFailed("truncated enrollment field")
        }
        let out = Array(buf[pos..<(pos + len)])
        pos += len
        return out
    }

    private static func readU16BEStr(_ buf: [UInt8], pos: inout Int, minLen: Int, maxLen: Int) throws -> String {
        guard buf.count - pos >= 2 else {
            throw P2pError.pairFailed("truncated enrollment string length")
        }
        let len = Int((UInt16(buf[pos]) << 8) | UInt16(buf[pos + 1]))
        pos += 2
        guard len >= minLen, len <= maxLen else {
            throw P2pError.pairFailed("enrollment string length out of bounds")
        }
        guard buf.count - pos >= len else {
            throw P2pError.pairFailed("truncated enrollment string")
        }
        guard let str = decodeStrictUTF8(buf[pos..<(pos + len)]) else {
            throw P2pError.pairFailed("invalid UTF-8 in enrollment response")
        }
        pos += len
        return str
    }

    /// Decodes a canonical unframed `opencode-pair-token/2` `EnrollResp` body:
    /// `server_sig_alg(1) || u16_be_bytes(server_pub) || u16_be_str(device_id) || u16_be_str(assigned_name)
    ///  || u16_be(n) || u16_be_str(url)*n || u16_be_str(server_name) || u16_be_bytes(ext)`.
    public static func decodeEnrollResp(_ buf: [UInt8]) throws -> EnrollResp {
        guard (minEnrollRespBodyLen...maxEnrollRespBodyLen).contains(buf.count) else {
            throw P2pError.pairFailed("enrollment response length out of bounds")
        }
        let sigAlg = buf[0]
        var pos = 1
        let serverPub = try readU16BEBytes(buf, pos: &pos, minLen: 1, maxLen: maxPubKeyLen)
        if sigAlg == sigAlgEd25519, serverPub.count != 32 {
            throw P2pError.pairFailed("invalid Ed25519 server_pub length")
        }
        let deviceID = try readU16BEStr(buf, pos: &pos, minLen: 1, maxLen: maxDeviceIDLen)
        let assignedName = try readU16BEStr(buf, pos: &pos, minLen: 0, maxLen: maxNameLen)
        guard buf.count - pos >= 2 else {
            throw P2pError.pairFailed("truncated relay URL count")
        }
        let urlCount = Int((UInt16(buf[pos]) << 8) | UInt16(buf[pos + 1]))
        pos += 2
        guard urlCount <= maxRelayURLs else {
            throw P2pError.pairFailed("too many relay URLs in enrollment response")
        }
        var relayURLs = [String]()
        relayURLs.reserveCapacity(urlCount)
        for _ in 0..<urlCount {
            relayURLs.append(try readU16BEStr(buf, pos: &pos, minLen: 1, maxLen: maxRelayURLLen))
        }
        let rawServerName = try readU16BEStr(buf, pos: &pos, minLen: 0, maxLen: maxServerNameLen)
        let rawExt = try readU16BEBytes(buf, pos: &pos, minLen: 0, maxLen: maxExtLen)
        guard pos == buf.count else {
            throw P2pError.pairFailed("trailing bytes in enrollment response")
        }
        return EnrollResp(
            serverSigAlg: sigAlg,
            serverPub: serverPub,
            deviceID: deviceID,
            assignedName: assignedName,
            relayURLs: relayURLs,
            serverName: rawServerName.isEmpty ? nil : rawServerName,
            ext: rawExt.isEmpty ? nil : rawExt
        )
    }

    /// Decodes the leading header fields of `bp_ep_conn_describe` (`29...97` bytes).
    public static func decodePathInfo(_ buf: [UInt8]) -> PathInfo? {
        guard buf.count >= 29 else { return nil }
        return PathInfo(
            mode: PathMode.fromByte(buf[0]),
            phase: ConnPhase.fromCode(Int32(buf[1])),
            rttMs: readU64LE(buf, at: 2)
        )
    }
}
