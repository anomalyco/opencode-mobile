import Foundation

/// Result of a successful `opencode-pair-token/2` enrollment with a remote OpenCode server.
public struct EnrolledServer: Sendable, Equatable {
    /// Hashed v2 `peer_id` (32 bytes) used in `p2p://<64-hex>`.
    public let serverPeerID: [UInt8]
    /// 64-char lowercase hex of `serverPeerID`.
    public let serverPeerIDHex: String
    /// Raw server public key from `EnrollResp` (32 bytes for Ed25519).
    public let serverPub: [UInt8]
    /// Lowercase hex of `serverPub`.
    public let serverPubHex: String
    public let deviceID: String
    public let assignedName: String
    public let relayURLs: [String]
    public let serverName: String?
    public let ext: [UInt8]?

    public init(
        serverPeerID: [UInt8],
        serverPeerIDHex: String,
        serverPub: [UInt8],
        serverPubHex: String,
        deviceID: String,
        assignedName: String,
        relayURLs: [String],
        serverName: String? = nil,
        ext: [UInt8]? = nil
    ) {
        self.serverPeerID = serverPeerID
        self.serverPeerIDHex = serverPeerIDHex
        self.serverPub = serverPub
        self.serverPubHex = serverPubHex
        self.deviceID = deviceID
        self.assignedName = assignedName
        self.relayURLs = relayURLs
        self.serverName = serverName
        self.ext = ext
    }
}

/// Derived `opencode-pair-token/2` keys from `bp_pair_token_derive`.
/// `raw` holds `[lookup_pub: 32][lookup_id: 32][psk: 32]` and is zeroed on `deinit`.
public final class TokenKeys: @unchecked Sendable {
    public private(set) var raw: [UInt8]
    public var lookupPub: [UInt8] { Array(raw[0..<32]) }
    public var lookupID: [UInt8] { Array(raw[32..<64]) }
    public var psk: [UInt8] { Array(raw[64..<96]) }

    init(raw: [UInt8]) {
        precondition(raw.count == P2pFFI.pairKeysLen)
        self.raw = raw
    }

    public func wipe() {
        P2pCrypto.wipeBytes(&raw)
    }

    deinit {
        wipe()
    }
}

/// Single-use `opencode-pair-token/2` joiner session backed by `bp_pair_joiner_*`.
public final class TokenJoiner: @unchecked Sendable {
    private var handle: UInt64

    private init(handle: UInt64) {
        self.handle = handle
    }

    deinit {
        if handle != 0 {
            P2pFFI.pairJoinerFree(handle)
            handle = 0
        }
    }

    public static func start(
        keys: TokenKeys,
        clientSeed: [UInt8],
        role: String,
        name: String,
        platform: String,
        rand64: [UInt8]
    ) throws -> (joiner: TokenJoiner, reqFrame: [UInt8]) {
        var out = [UInt8](repeating: 0, count: P2pFFI.pairJoinerStartMaxLen)
        let rc = P2pFFI.pairJoinerStart(
            keys: keys.raw,
            clientSeed: clientSeed,
            role: Array(role.utf8),
            name: Array(name.utf8),
            platform: Array(platform.utf8),
            rand64: rand64,
            out: &out
        )
        guard rc > 8 else {
            throw P2pError.pairFailed("bp_pair_joiner_start failed (\(rc))")
        }
        let handle = P2pCodec.readU64LE(out, at: 0)
        return (TokenJoiner(handle: handle), Array(out[8..<Int(rc)]))
    }

    public func finish(_ respFrame: [UInt8], expectedHostPeerID: [UInt8]) throws -> EnrollResp {
        guard handle != 0 else {
            throw P2pError.pairFailed("TokenJoiner already freed")
        }
        var out = [UInt8](repeating: 0, count: P2pFFI.pairEnrollRespMaxLen)
        let rc = P2pFFI.pairJoinerFinish(
            joiner: handle,
            respFrame: respFrame,
            expectedHostPeerID: expectedHostPeerID,
            out: &out
        )
        guard rc > 0 else {
            throw P2pError.pairFailed("bp_pair_joiner_finish failed (\(rc))")
        }
        return try P2pCodec.decodeEnrollResp(Array(out[0..<Int(rc)]))
    }
}

/// Thin Swift wrapper over `bp_pair_*` and `bp_ep_pair_start` (`opencode-pair-token/2`).
public enum P2pPairing {
    public static let tokenLen = 22
    public static let defaultTimeout: TimeInterval = 35

    private static let b64urlAlpha = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8
    )

    /// Encodes 16 raw token bytes as canonical 22-character unpadded base64url.
    public static func encodePairToken(_ bytes: [UInt8]) throws -> String {
        guard bytes.count == 16 else {
            throw P2pError.invalidArgument("pairing token must be 16 bytes")
        }
        var out = [UInt8]()
        out.reserveCapacity(tokenLen)
        for g in 0..<5 {
            let off = g * 3
            let v = (UInt32(bytes[off]) << 16) | (UInt32(bytes[off + 1]) << 8) | UInt32(bytes[off + 2])
            out.append(b64urlAlpha[Int((v >> 18) & 0x3f)])
            out.append(b64urlAlpha[Int((v >> 12) & 0x3f)])
            out.append(b64urlAlpha[Int((v >> 6) & 0x3f)])
            out.append(b64urlAlpha[Int(v & 0x3f)])
        }
        let last = bytes[15]
        out.append(b64urlAlpha[Int((last >> 2) & 0x3f)])
        out.append(b64urlAlpha[Int((last & 0x03) << 4)])
        return String(decoding: out, as: UTF8.self)
    }

    /// Parses a 22-char canonical pairing token or URL/path via `bp_pair_token_parse`.
    public static func parsePairToken(_ input: String) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: P2pFFI.pairTokenLen)
        let rc = P2pFFI.pairTokenParse(Array(input.utf8), out: &out)
        guard rc == Int32(P2pFFI.pairTokenLen) else {
            throw P2pError.invalidCode("not a canonical 22-character pairing token")
        }
        return out
    }

    /// Returns `true` iff `text` is a bare canonical 22-character unpadded base64url token.
    public static func isCanonicalPairToken(_ text: String) -> Bool {
        guard text.utf8.count == tokenLen else { return false }
        return (try? parsePairToken(text)) != nil
    }

    /// Derives `opencode-pair-token/2` keys from a 16-byte raw token via `bp_pair_token_derive`.
    public static func deriveTokenKeys(_ token: [UInt8]) throws -> TokenKeys {
        var out = [UInt8](repeating: 0, count: P2pFFI.pairKeysLen)
        let rc = P2pFFI.pairTokenDerive(token, out: &out)
        guard rc == Int32(P2pFFI.pairKeysLen) else {
            P2pCrypto.wipeBytes(&out)
            throw P2pError.invalidArgument("bp_pair_token_derive failed (\(rc))")
        }
        return TokenKeys(raw: out)
    }

    /// Strictly verifies a v2 `pair_found` / `pair_publish` record signature via `bp_pair_record_verify`.
    /// Checks `rc == BP_VALID (1)` (never `0`).
    public static func verifyRecord(
        sigAlg: UInt8 = P2pCodec.sigAlgEd25519,
        lookupPub: [UInt8],
        seq: UInt64,
        status: PairStatus,
        hostPeerID: [UInt8],
        sig: [UInt8]
    ) -> Bool {
        P2pFFI.pairRecordVerify(
            sigAlg: sigAlg,
            lookupPub: lookupPub,
            seq: seq,
            status: status.wireByte,
            hostPeerID: hostPeerID,
            sig: sig
        ) == P2pFFI.valid
    }

    /// Maps a `BP_EP_ACT_PAIR_FAILED` `(errCode, closeReason)` pair into a `P2pError`.
    static func mapFailure(errCode: UInt8, closeReason: UInt8, sawRelayAuthed: Bool) -> P2pError {
        switch errCode {
        case 1: return .notFound
        case 2: return .codeUnavailable(.used)
        case 3: return .codeUnavailable(.closed)
        case 4: return .pairFailed("authentication failed")
        case 5: return .pairFailed("server identity mismatch")
        case 6:
            return sawRelayAuthed
                ? .timeout("pairing")
                : .relayUnavailable("relay unreachable (timed out)")
        case 7: return .pairFailed("pairing cancelled")
        case 8:
            if closeReason != 0 {
                let reason = CloseReason.fromCode(closeReason)
                return .closed(reason: reason, retryable: reason.isRetryable)
            }
            return .connectFailed("pairing connection failed")
        case 9: return .pairFailed("protocol error")
        case 10: return .relayUnavailable("relay unavailable")
        default: return .pairFailed("unknown error (\(errCode))")
        }
    }

    /// Runs `opencode-pair-token/2` on an existing `P2pEndpoint` via `bp_ep_pair_start`.
    public static func pairOnEndpoint(
        _ endpoint: P2pEndpoint,
        code: String,
        relayList: [String],
        role: String,
        name: String,
        platform: String,
        timeout: TimeInterval = defaultTimeout
    ) throws -> EnrolledServer {
        let trimmedName = truncateUTF8(name.trimmingCharacters(in: .whitespacesAndNewlines), maxBytes: P2pCodec.maxNameLen)
        let (hostPeerID, body) = try endpoint.pairWithToken(
            code: code,
            role: role,
            name: trimmedName,
            platform: platform,
            timeout: timeout
        )
        let resp = try P2pCodec.decodeEnrollResp(body)
        let relays = resp.relayURLs.isEmpty ? relayList : resp.relayURLs
        return EnrolledServer(
            serverPeerID: hostPeerID,
            serverPeerIDHex: P2pCrypto.hexEncode(hostPeerID),
            serverPub: resp.serverPub,
            serverPubHex: P2pCrypto.hexEncode(resp.serverPub),
            deviceID: resp.deviceID,
            assignedName: resp.assignedName,
            relayURLs: relays,
            serverName: resp.serverName,
            ext: resp.ext
        )
    }

    private static func truncateUTF8(_ s: String, maxBytes: Int) -> String {
        if s.utf8.count <= maxBytes { return s }
        var out = ""
        var used = 0
        for ch in s {
            let n = ch.utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out
    }
}
