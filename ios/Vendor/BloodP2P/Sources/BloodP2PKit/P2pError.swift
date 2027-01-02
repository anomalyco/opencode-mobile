import Foundation

/// Protocol constants for `blood-p2p` `v0.8.0` (`opencode-pair-token/2`, `opencode-http/1`).
public enum P2pConstants {
    /// Expected `libblood_p2p` C ABI version (`0x0003_0100` = 3.1.0, `blood-p2p` 0.8.0).
    public static let bpVersion: UInt32 = 0x0003_0100
    /// Default signaling and relay WebSocket endpoint.
    public static let defaultRelayURL = "wss://p2p.anoma.ly/ws"
    /// Default STUN server (`host:port`) for reflexive UDP candidate discovery.
    public static let defaultStunAddr = "p2p.anoma.ly:3478"
    /// Maximum application payload bytes per `blood-p2p` carrier frame.
    public static let maxFrameBytes = 65_497
    /// ALPN protocol identifier for 128-bit token device pairing.
    public static let pairALPN = "opencode-pair-token/2"
    /// ALPN protocol identifier for authenticated HTTP/SSE/WS tunneling.
    public static let httpALPN = "opencode-http/1"
}

/// Close reason codes matching `p2p_conn.CloseReason` / `bp_conn_abort`.
public enum CloseReason: UInt8, Sendable, Equatable, Hashable, CustomStringConvertible {
    case localClose = 0
    case remoteClose = 1
    case drainTimeout = 2
    case idleTimeout = 3
    case iceFailed = 4
    case dtlsFailed = 5
    case sctpFailed = 6
    case identityMismatch = 7
    case aborted = 8
    case revoked = 9
    case policyDenied = 10
    case transient = 11
    case wrongRole = 12
    case busy = 13
    case shutdown = 14

    public static func fromCode(_ code: UInt8) -> CloseReason {
        CloseReason(rawValue: code) ?? .aborted
    }

    public var isRetryable: Bool {
        switch self {
        case .drainTimeout, .idleTimeout, .iceFailed, .dtlsFailed, .sctpFailed,
             .aborted, .transient, .busy, .shutdown:
            return true
        case .localClose, .remoteClose, .identityMismatch, .revoked, .policyDenied, .wrongRole:
            return false
        }
    }

    public var description: String {
        switch self {
        case .localClose: return "local_close"
        case .remoteClose: return "remote_close"
        case .drainTimeout: return "drain_timeout"
        case .idleTimeout: return "idle_timeout"
        case .iceFailed: return "ice_failed"
        case .dtlsFailed: return "dtls_failed"
        case .sctpFailed: return "sctp_failed"
        case .identityMismatch: return "identity_mismatch"
        case .aborted: return "aborted"
        case .revoked: return "revoked"
        case .policyDenied: return "policy_denied"
        case .transient: return "transient"
        case .wrongRole: return "wrong_role"
        case .busy: return "busy"
        case .shutdown: return "shutdown"
        }
    }
}

/// Active transport path selected by `blood-p2p`.
public enum PathMode: UInt8, Sendable, Equatable, Hashable, CustomStringConvertible {
    case none = 0
    case relay = 1
    case directV4 = 2
    case directV6 = 3
    case directLan = 4

    public static func fromByte(_ byte: UInt8) -> PathMode {
        PathMode(rawValue: byte) ?? .none
    }

    public var isDirect: Bool {
        switch self {
        case .directV4, .directV6, .directLan: return true
        case .none, .relay: return false
        }
    }

    public var description: String {
        switch self {
        case .none: return "none"
        case .relay: return "relay"
        case .directV4: return "direct-v4"
        case .directV6: return "direct-v6"
        case .directLan: return "direct-lan"
        }
    }
}

/// Lifecycle phase of a `blood-p2p` connection.
public enum ConnPhase: Int32, Sendable, Equatable, Hashable {
    case initial = 0
    case connecting = 1
    case relayOnly = 2
    case connected = 3
    case draining = 4
    case closed = 5

    public static func fromCode(_ code: Int32) -> ConnPhase {
        ConnPhase(rawValue: code) ?? .closed
    }
}

/// Pairing rendezvous record status on the signaling relay.
public enum PairStatus: UInt8, Sendable, Equatable, Hashable {
    case open = 0x01
    case used = 0x02
    case closed = 0x03

    public var wireByte: UInt8 { rawValue }

    public static func parse(_ raw: String) -> PairStatus? {
        switch raw {
        case "open": return .open
        case "used": return .used
        case "closed": return .closed
        default: return nil
        }
    }
}

/// Error returned by `BloodP2PKit` pairing, connection, and stream operations.
public enum P2pError: Error, Sendable, Equatable, LocalizedError, CustomStringConvertible {
    case libraryUnavailable(String)
    case abiMismatch(expected: UInt32, got: UInt32)
    case invalidCode(String)
    case notFound
    case relayUnavailable(String)
    case codeUnavailable(PairStatus)
    case pairFailed(String)
    case signal(code: String, message: String)
    case connectFailed(String)
    case closed(reason: CloseReason, retryable: Bool)
    case streamReset(streamID: UInt16, code: UInt16)
    case timeout(String)
    case invalidArgument(String)

    /// True ONLY when a pairing attempt failed before resolving an active rendezvous record,
    /// allowing fallback to legacy HTTP `/auth/connect/<code>`.
    /// Never true for `codeUnavailable`, `signal("invalid_signature"|"invalid_format")`,
    /// `pairFailed`, or any post-lookup connection/handshake error.
    public var allowsHTTPFallback: Bool {
        switch self {
        case .notFound, .relayUnavailable, .libraryUnavailable:
            return true
        case let .signal(code, _):
            return code == "rate_limited" || code == "unavailable" || code == "overloaded" || code == "internal_error"
        case .abiMismatch, .invalidCode, .codeUnavailable, .pairFailed,
             .connectFailed, .closed, .streamReset, .timeout, .invalidArgument:
            return false
        }
    }

    public var description: String {
        switch self {
        case let .libraryUnavailable(msg):
            return "blood-p2p native library unavailable: \(msg)"
        case let .abiMismatch(expected, got):
            return String(format: "blood-p2p ABI mismatch: expected 0x%08x, got 0x%08x", expected, got)
        case let .invalidCode(msg):
            return "invalid pairing code: \(msg)"
        case .notFound:
            return "pairing code not found or expired"
        case let .relayUnavailable(msg):
            return msg
        case .codeUnavailable(.used):
            return "pairing code was already used"
        case .codeUnavailable(.closed):
            return "pairing code was cancelled or closed"
        case .codeUnavailable(.open):
            return "pairing code unavailable"
        case let .pairFailed(msg):
            return "pairing failed: \(msg)"
        case let .signal(code, message):
            return message.isEmpty ? "signal error: \(code)" : "signal error (\(code)): \(message)"
        case let .connectFailed(msg):
            return "p2p connect failed: \(msg)"
        case let .closed(reason, _):
            return "p2p connection closed (\(reason))"
        case let .streamReset(streamID, code):
            return "p2p stream \(streamID) reset (code \(code))"
        case let .timeout(op):
            return "p2p operation timed out: \(op)"
        case let .invalidArgument(msg):
            return "invalid argument: \(msg)"
        }
    }

    public var errorDescription: String? { description }
}

/// IPv4 or IPv6 socket endpoint used by UDP and STUN helpers.
public enum P2pSocketAddr: Sendable, Equatable, Hashable {
    case v4(ip: [UInt8], port: UInt16) // 4 bytes
    case v6(ip: [UInt8], port: UInt16) // 16 bytes
}

/// Parses a `p2p://<64-hex>` URL (ignoring trailing slash, path, query, or fragment)
/// into its 32-byte hashed v2 `peer_id` and normalized lowercase 64-char hex string.
public func parseP2pURL(_ raw: String) -> (key: [UInt8], hex: String)? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let sep = trimmed.range(of: "://") else { return nil }
    let scheme = trimmed[..<sep.lowerBound]
    guard scheme.caseInsensitiveCompare("p2p") == .orderedSame else { return nil }
    let rest = trimmed[sep.upperBound...]
    let hostEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
    var host = String(rest[..<hostEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
    if host.lowercased().hasSuffix(".p2p") {
        host = String(host.dropLast(4))
    }
    guard let key = try? P2pCrypto.hexDecodeExact(host, count: 32) else { return nil }
    return (key, P2pCrypto.hexEncode(key))
}

/// Parses a `<64-hex>.p2p` virtual HTTP host into its raw 32-byte key and lowercase hex string.
public func parseP2pVirtualHost(_ host: String) -> (key: [UInt8], hex: String)? {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()
    guard lower.hasSuffix(".p2p") else { return nil }
    let stem = String(lower.dropLast(4))
    guard stem.utf8.count == 64, let key = try? P2pCrypto.hexDecodeExact(stem, count: 32) else {
        return nil
    }
    return (key, P2pCrypto.hexEncode(key))
}
