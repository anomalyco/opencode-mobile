import Foundation

/// Optional connection configuration encoded into `bp_conn_new_ex`'s TLV buffer.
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

/// One decoded action record emitted by `bp_conn_poll_batch`.
public enum PollAction: Sendable, Equatable {
    case sendUdp(to: P2pSocketAddr, data: [UInt8])
    case sendRelay([UInt8])
    case sendSignal(kind: String, value: String)
    case connected(peerKey: [UInt8]?)
    case pathChanged
    case frame(streamID: UInt16, data: [UInt8])
    case streamOpened
    case streamHalfClosed(streamID: UInt16)
    case streamReset(streamID: UInt16, code: UInt16)
    case halfClosed
    case closed(reason: CloseReason, retryable: Bool)
    case needIceRestart
}

/// Decoded `opencode-pair-token/1` `EnrollResp` body.
public struct EnrollResp: Sendable, Equatable {
    public let serverPub: [UInt8]
    public let deviceID: String
    public let assignedName: String
    public let relayURLs: [String]
    public let serverName: String?
    public let ext: [UInt8]?

    public init(
        serverPub: [UInt8],
        deviceID: String,
        assignedName: String,
        relayURLs: [String],
        serverName: String?,
        ext: [UInt8]?
    ) {
        self.serverPub = serverPub
        self.deviceID = deviceID
        self.assignedName = assignedName
        self.relayURLs = relayURLs
        self.serverName = serverName
        self.ext = ext
    }
}

/// Snapshot of a connection's active path and RTT decoded from `bp_conn_describe`.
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

/// Binary wire codecs for `blood-p2p` TLV config, poll-batch actions, and enrollment payloads.
public enum P2pCodec {
    private static let cfgMaxStreamRxBytes: UInt8 = 4
    private static let cfgIdleTimeoutMs: UInt8 = 7
    private static let cfgProtocol: UInt8 = 17
    private static let cfgManualRxCredit: UInt8 = 18

    private static let actSendUdp: UInt8 = 1
    private static let actSendRelay: UInt8 = 2
    private static let actEventConnected: UInt8 = 3
    private static let actEventPathChanged: UInt8 = 4
    private static let actEventFrame: UInt8 = 5
    private static let actEventHalfClosed: UInt8 = 6
    private static let actEventClosed: UInt8 = 7
    private static let actEventNeedIceRestart: UInt8 = 8
    private static let actSendSignal: UInt8 = 9
    private static let actEventStreamOpened: UInt8 = 10
    private static let actEventStreamHalfClosed: UInt8 = 11
    private static let actEventStreamReset: UInt8 = 12

    private static let pollHdrLen = 7

    public static let maxRoleLen = 64
    public static let maxNameLen = 128
    public static let maxPlatformLen = 128
    public static let maxDeviceIDLen = 128
    public static let maxRelayURLs = 16
    public static let maxRelayURLLen = 512
    public static let maxServerNameLen = 128
    public static let maxExtLen = 1024

    public static let minEnrollRespBodyLen = 32 + 6 + 1
    public static let maxEnrollRespBodyLen = 32
        + 6
        + maxDeviceIDLen
        + maxNameLen
        + maxRelayURLs * (2 + maxRelayURLLen)
        + (2 + maxServerNameLen)
        + (2 + maxExtLen)

    public static func isValidProtocol(_ proto: String) -> Bool {
        let bytes = proto.utf8
        return !bytes.isEmpty && bytes.count <= 64 && bytes.allSatisfy { (0x21...0x7e).contains($0) }
    }

    private static func appendU16LE(_ out: inout [UInt8], _ v: UInt16) {
        out.append(UInt8(truncatingIfNeeded: v))
        out.append(UInt8(truncatingIfNeeded: v >> 8))
    }

    private static func appendU64LE(_ out: inout [UInt8], _ v: UInt64) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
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
        if let proto = cfg.protocolName, !proto.isEmpty {
            guard isValidProtocol(proto) else {
                throw P2pError.invalidArgument("invalid p2p protocol: \(proto)")
            }
            let raw = Array(proto.utf8)
            out.append(cfgProtocol)
            appendU16LE(&out, UInt16(raw.count))
            out.append(contentsOf: raw)
        }
        if let manual = cfg.manualRxCredit {
            out.append(cfgManualRxCredit)
            appendU16LE(&out, 1)
            out.append(manual ? 1 : 0)
        }
        return out
    }

    /// Decodes `[kind: u8][stream_id: u16_le][len: u32_le][payload]*` from `buf[0..<length]`.
    @discardableResult
    public static func decodePollBatch(
        _ buf: UnsafeBufferPointer<UInt8>,
        visit: (PollAction) -> Void
    ) throws -> Int {
        let total = buf.count
        var pos = 0
        var count = 0
        while pos < total {
            guard total - pos >= pollHdrLen else {
                throw P2pError.invalidArgument("truncated poll batch header")
            }
            let kind = buf[pos]
            let streamID = UInt16(buf[pos + 1]) | (UInt16(buf[pos + 2]) << 8)
            let len = Int(
                UInt32(buf[pos + 3])
                    | (UInt32(buf[pos + 4]) << 8)
                    | (UInt32(buf[pos + 5]) << 16)
                    | (UInt32(buf[pos + 6]) << 24)
            )
            let start = pos + pollHdrLen
            guard len >= 0, total - start >= len else {
                throw P2pError.invalidArgument("truncated poll batch payload")
            }
            let end = start + len
            let payload = UnsafeBufferPointer(rebasing: buf[start..<end])
            pos = end
            count += 1

            switch kind {
            case actSendUdp:
                if let (to, data) = decodeSendUdp(payload) {
                    visit(.sendUdp(to: to, data: data))
                }
            case actSendRelay:
                visit(.sendRelay(Array(payload)))
            case actEventFrame:
                visit(.frame(streamID: streamID, data: Array(payload)))
            case actEventConnected:
                if !payload.isEmpty {
                    let peerKey: [UInt8]? = (payload.count >= 34 && payload[1] == 1)
                        ? Array(payload[2..<34])
                        : nil
                    visit(.connected(peerKey: peerKey))
                }
            case actEventPathChanged:
                if payload.count >= 9 {
                    visit(.pathChanged)
                }
            case actEventStreamOpened:
                visit(.streamOpened)
            case actEventStreamHalfClosed:
                visit(.streamHalfClosed(streamID: streamID))
            case actEventStreamReset:
                let code: UInt16 = payload.count >= 2
                    ? (UInt16(payload[0]) | (UInt16(payload[1]) << 8))
                    : 0
                visit(.streamReset(streamID: streamID, code: code))
            case actEventHalfClosed:
                visit(.halfClosed)
            case actEventClosed:
                let reason = CloseReason.fromCode(payload.first ?? 8)
                let retryable = payload.count >= 2 && payload[1] == 1
                visit(.closed(reason: reason, retryable: retryable))
            case actEventNeedIceRestart:
                visit(.needIceRestart)
            case actSendSignal:
                if payload.count >= 2 {
                    let klen = Int(UInt16(payload[0]) | (UInt16(payload[1]) << 8))
                    if 2 + klen <= payload.count,
                       let sigKind = decodeStrictUTF8(Array(payload[2..<(2 + klen)])),
                       let sigVal = decodeStrictUTF8(Array(payload[(2 + klen)..<payload.count]))
                    {
                        visit(.sendSignal(kind: sigKind, value: sigVal))
                    }
                }
            default:
                break
            }
        }
        return count
    }

    public static func decodePollBatch(_ bytes: [UInt8]) throws -> [PollAction] {
        var actions = [PollAction]()
        try bytes.withUnsafeBufferPointer { ptr in
            _ = try decodePollBatch(ptr) { actions.append($0) }
        }
        return actions
    }

    private static func decodeSendUdp(_ payload: UnsafeBufferPointer<UInt8>) -> (P2pSocketAddr, [UInt8])? {
        guard payload.count >= 8 else { return nil }
        switch payload[0] {
        case 4:
            let ip = [payload[1], payload[2], payload[3], payload[4]]
            let port = (UInt16(payload[5]) << 8) | UInt16(payload[6])
            let f = 7
            let dataOff: Int
            switch payload[f] {
            case 0: dataOff = f + 1
            case 4: dataOff = f + 7
            case 6: dataOff = f + 19
            default: return nil
            }
            guard dataOff <= payload.count else { return nil }
            return (.v4(ip: ip, port: port), Array(payload[dataOff..<payload.count]))
        case 6:
            guard payload.count >= 20 else { return nil }
            let ip = Array(payload[1..<17])
            let port = (UInt16(payload[17]) << 8) | UInt16(payload[18])
            let f = 19
            let dataOff: Int
            switch payload[f] {
            case 0: dataOff = f + 1
            case 6: dataOff = f + 19
            case 4: dataOff = f + 7
            default: return nil
            }
            guard dataOff <= payload.count else { return nil }
            return (.v6(ip: ip, port: port), Array(payload[dataOff..<payload.count]))
        default:
            return nil
        }
    }

    /// Strict RFC 3629 UTF-8 decoding (rejects overlong, surrogates, truncated, and > U+10FFFF).
    public static func decodeStrictUTF8(_ bytes: some Collection<UInt8>) -> String? {
        var utf8 = UTF8()
        var iter = bytes.makeIterator()
        var scalars = String.UnicodeScalarView()
        while true {
            switch utf8.decode(&iter) {
            case let .scalarValue(scalar):
                scalars.append(scalar)
            case .emptyInput:
                return String(scalars)
            case .error:
                return nil
            }
        }
    }

    private static func pushU16BEStr(
        _ out: inout [UInt8],
        _ s: String,
        minLen: Int,
        maxLen: Int,
        label: String
    ) throws {
        let raw = Array(s.utf8)
        guard raw.count >= minLen && raw.count <= maxLen else {
            throw P2pError.invalidArgument(
                "enrollment \(label) length \(raw.count) out of bounds (\(minLen)...\(maxLen))"
            )
        }
        let len = UInt16(raw.count)
        out.append(UInt8(len >> 8))
        out.append(UInt8(len & 0xff))
        out.append(contentsOf: raw)
    }

    /// Encodes an unframed `opencode-pair-token/1` `EnrollReq` body:
    /// `ed25519_pub(32) || u16_be_str(role) || u16_be_str(name) || u16_be_str(platform)`.
    public static func encodeEnrollReq(
        ed25519Pub: [UInt8],
        role: String,
        name: String,
        platform: String
    ) throws -> [UInt8] {
        guard ed25519Pub.count == 32 else {
            throw P2pError.invalidArgument("ed25519Pub must be 32 bytes")
        }
        var out = [UInt8]()
        out.reserveCapacity(32 + 6 + role.utf8.count + name.utf8.count + platform.utf8.count)
        out.append(contentsOf: ed25519Pub)
        try pushU16BEStr(&out, role, minLen: 1, maxLen: maxRoleLen, label: "role")
        try pushU16BEStr(&out, name, minLen: 0, maxLen: maxNameLen, label: "name")
        try pushU16BEStr(&out, platform, minLen: 0, maxLen: maxPlatformLen, label: "platform")
        return out
    }

    private static func readU16BEStr(
        _ buf: [UInt8],
        pos: inout Int,
        minLen: Int,
        maxLen: Int
    ) throws -> String {
        guard buf.count - pos >= 2 else {
            throw P2pError.pairFailed("truncated enrollment response")
        }
        let len = Int((UInt16(buf[pos]) << 8) | UInt16(buf[pos + 1]))
        pos += 2
        guard len >= minLen && len <= maxLen else {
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

    /// Decodes an unframed `opencode-pair-token/1` `EnrollResp` body, accepting 0, 1, or 2
    /// trailing fields (`server_name`, `ext`) and rejecting trailing bytes.
    public static func decodeEnrollResp(_ buf: [UInt8]) throws -> EnrollResp {
        guard (minEnrollRespBodyLen...maxEnrollRespBodyLen).contains(buf.count) else {
            throw P2pError.pairFailed("enrollment response length out of bounds")
        }
        let serverPub = Array(buf[0..<32])
        var pos = 32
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
        var serverName: String?
        var ext: [UInt8]?
        if pos < buf.count {
            let sn = try readU16BEStr(buf, pos: &pos, minLen: 0, maxLen: maxServerNameLen)
            if !sn.isEmpty {
                serverName = sn
            }
        }
        if pos < buf.count {
            guard buf.count - pos >= 2 else {
                throw P2pError.pairFailed("truncated enrollment ext length")
            }
            let elen = Int((UInt16(buf[pos]) << 8) | UInt16(buf[pos + 1]))
            pos += 2
            guard elen <= maxExtLen else {
                throw P2pError.pairFailed("enrollment ext exceeds maximum length")
            }
            guard buf.count - pos >= elen else {
                throw P2pError.pairFailed("truncated enrollment ext body")
            }
            if elen > 0 {
                ext = Array(buf[pos..<(pos + elen)])
            }
            pos += elen
        }
        guard pos == buf.count else {
            throw P2pError.pairFailed("trailing bytes in enrollment response")
        }
        return EnrollResp(
            serverPub: serverPub,
            deviceID: deviceID,
            assignedName: assignedName,
            relayURLs: relayURLs,
            serverName: serverName,
            ext: ext
        )
    }

    /// Decodes the leading header fields of `bp_conn_describe` (`29...97` bytes).
    public static func decodePathInfo(_ buf: [UInt8]) -> PathInfo? {
        guard buf.count >= 29 else { return nil }
        let mode = PathMode.fromByte(buf[0])
        let phase = ConnPhase.fromCode(Int32(buf[1]))
        var rtt: UInt64 = 0
        for i in 0..<8 {
            rtt |= UInt64(buf[2 + i]) << UInt64(i * 8)
        }
        return PathInfo(mode: mode, phase: phase, rttMs: rtt)
    }
}
