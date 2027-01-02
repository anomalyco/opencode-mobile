import Foundation

/// Result of a successful `opencode-pair-token/1` enrollment with a remote OpenCode server.
public struct EnrolledServer: Sendable, Equatable {
    public let serverPub: [UInt8]
    public let serverPubHex: String
    public let deviceID: String
    public let assignedName: String
    public let relayURLs: [String]
    public let serverName: String?
    public let ext: [UInt8]?

    public init(
        serverPub: [UInt8],
        serverPubHex: String,
        deviceID: String,
        assignedName: String,
        relayURLs: [String],
        serverName: String? = nil,
        ext: [UInt8]? = nil
    ) {
        self.serverPub = serverPub
        self.serverPubHex = serverPubHex
        self.deviceID = deviceID
        self.assignedName = assignedName
        self.relayURLs = relayURLs
        self.serverName = serverName
        self.ext = ext
    }
}

/// Derived rendezvous lookup keypair, storage hash, and independent 256-bit PSK for a pairing
/// token. Secret fields (`lookupSeed`, `psk`) are zeroed on `deinit`.
public final class TokenKeys: @unchecked Sendable {
    public private(set) var lookupSeed: [UInt8]
    public let lookupPub: [UInt8]
    public let lookupHash: [UInt8]
    public private(set) var psk: [UInt8]

    init(lookupSeed: [UInt8], lookupPub: [UInt8], lookupHash: [UInt8], psk: [UInt8]) {
        self.lookupSeed = lookupSeed
        self.lookupPub = lookupPub
        self.lookupHash = lookupHash
        self.psk = psk
    }

    public func wipe() {
        P2pCrypto.wipeBytes(&lookupSeed)
        P2pCrypto.wipeBytes(&psk)
    }

    deinit {
        wipe()
    }
}

/// 128-bit 1-RTT device token pairing (`opencode-pair-token/1`).
public enum P2pPairing {
    static let lookupTimeout: TimeInterval = 10
    static let connectTimeout: TimeInterval = 15
    static let stepTimeout: TimeInterval = 10

    static let wireVersion: UInt8 = 1
    static let msgReq: UInt8 = 1
    static let msgResp: UInt8 = 2
    public static let tokenLen = 22
    static let reqAADLen = 98
    static let respAADLen = 66
    static let tagLen = 16
    static let sigLen = 64
    public static let respMinLen = respAADLen + P2pCodec.minEnrollRespBodyLen + sigLen + tagLen // 185
    public static let respMaxLen = respAADLen + P2pCodec.maxEnrollRespBodyLen + sigLen + tagLen // 9820

    private static let salt = Array("opencode-pair-token.v1.salt".utf8)
    private static let lookupInfo = Array("opencode-pair-token.v1.lookup".utf8)
    private static let lookupHashDomain = Array("opencode-pair-token.v1.lookup-hash".utf8)
    private static let pskInfo = Array("opencode-pair-token.v1.psk".utf8)
    static let reqInfo = Array("opencode-pair-token.v1.req".utf8)
    static let respInfo = Array("opencode-pair-token.v1.resp".utf8)
    static let transcriptDomain = Array("opencode-pair-token.v1.transcript".utf8)
    static let joinerSigDomain = Array("opencode-pair-token.v1.joiner-sig".utf8)
    static let hostSigDomain = Array("opencode-pair-token.v1.host-sig".utf8)

    private static let b64urlAlpha = Array(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_".utf8
    )

    @inline(__always)
    private static func b64urlVal(_ b: UInt8) -> UInt8? {
        switch b {
        case 0x41...0x5a: return b - 0x41
        case 0x61...0x7a: return b - 0x61 + 26
        case 0x30...0x39: return b - 0x30 + 52
        case 0x2d: return 62 // '-'
        case 0x5f: return 63 // '_'
        default: return nil
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0d || b == 0x0a
    }

    /// Encodes a 16-byte (128-bit) pairing token as a canonical 22-character unpadded base64url string.
    public static func encodePairToken(_ bytes: [UInt8]) throws -> String {
        guard bytes.count == 16 else {
            throw P2pError.invalidArgument("pairing token must be 16 bytes")
        }
        var out = [UInt8]()
        out.reserveCapacity(tokenLen)
        for g in 0..<5 {
            let off = g * 3
            let v = (UInt32(bytes[off]) << 16)
                | (UInt32(bytes[off + 1]) << 8)
                | UInt32(bytes[off + 2])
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

    /// Extracts the candidate token slice from a trimmed ASCII byte slice (exact parity with `pair.rs`).
    private static func extractTokenSpan(_ trimmed: ArraySlice<UInt8>) throws -> ArraySlice<UInt8> {
        let base = trimmed.startIndex
        let len = trimmed.count
        var hasSlash = false
        var schemeEnd: Int?
        var hashPos: Int?
        for i in 0..<len {
            let b = trimmed[base + i]
            if b == 0x2f { hasSlash = true } // '/'
            if b == 0x23 && hashPos == nil { hashPos = i } // '#'
            if schemeEnd == nil,
               i + 2 < len,
               b == 0x3a, // ':'
               trimmed[base + i + 1] == 0x2f,
               trimmed[base + i + 2] == 0x2f
            {
                schemeEnd = i + 3
            }
        }
        if !hasSlash {
            return trimmed
        }
        if let hp = hashPos, hp + 1 < len {
            return trimmed[(base + hp + 1)..<(base + len)]
        }
        var end = len
        for i in 0..<len {
            let b = trimmed[base + i]
            if b == 0x3f || b == 0x23 { // '?' or '#'
                end = i
                break
            }
        }
        let minEnd = schemeEnd.flatMap { $0 <= end ? $0 : nil } ?? 0
        while end > minEnd && trimmed[base + end - 1] == 0x2f {
            end -= 1
        }
        var lastSlash: Int?
        if end > 0 {
            for i in stride(from: end - 1, through: 0, by: -1) {
                if trimmed[base + i] == 0x2f {
                    lastSlash = i
                    break
                }
            }
        }
        guard let slash = lastSlash else {
            throw P2pError.invalidCode("missing token path segment")
        }
        if let se = schemeEnd, slash < se {
            throw P2pError.invalidCode("scheme-only URL has no token path")
        }
        return trimmed[(base + slash + 1)..<(base + end)]
    }

    /// Parses and strictly validates a case-sensitive 22-character canonical unpadded base64url
    /// pairing token (or a URL containing it in `#fragment` or the final path segment).
    public static func parsePairToken(_ input: String) throws -> [UInt8] {
        let raw = Array(input.utf8)
        if raw.contains(where: { $0 >= 0x80 }) {
            throw P2pError.invalidCode("non-ASCII character in pairing token")
        }
        var lo = 0
        while lo < raw.count && isASCIIWhitespace(raw[lo]) { lo += 1 }
        var hi = raw.count
        while hi > lo && isASCIIWhitespace(raw[hi - 1]) { hi -= 1 }
        guard lo < hi else {
            throw P2pError.invalidCode("empty pairing token")
        }

        let seg = try extractTokenSpan(raw[lo..<hi])
        guard seg.count == tokenLen else {
            throw P2pError.invalidCode("expected \(tokenLen)-character pairing token, got \(seg.count)")
        }

        var vals = [UInt8](repeating: 0, count: tokenLen)
        for (i, b) in seg.enumerated() {
            guard let v = b64urlVal(b) else {
                P2pCrypto.wipeBytes(&vals)
                throw P2pError.invalidCode("invalid base64url character in pairing token")
            }
            vals[i] = v
        }
        if (vals[21] & 0x0f) != 0 {
            P2pCrypto.wipeBytes(&vals)
            throw P2pError.invalidCode("non-canonical trailing bits in pairing token")
        }

        var out = [UInt8](repeating: 0, count: 16)
        for g in 0..<5 {
            let ci = g * 4
            let bi = g * 3
            let v = (UInt32(vals[ci]) << 18)
                | (UInt32(vals[ci + 1]) << 12)
                | (UInt32(vals[ci + 2]) << 6)
                | UInt32(vals[ci + 3])
            out[bi] = UInt8((v >> 16) & 0xff)
            out[bi + 1] = UInt8((v >> 8) & 0xff)
            out[bi + 2] = UInt8(v & 0xff)
        }
        out[15] = (vals[20] << 2) | (vals[21] >> 4)
        P2pCrypto.wipeBytes(&vals)
        return out
    }

    /// True iff `raw` is itself a bare canonical 22-character base64url token `[A-Za-z0-9_-]{21}[AQgw]`.
    public static func isCanonicalPairToken(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard bytes.count == tokenLen else { return false }
        for i in 0..<21 where b64urlVal(bytes[i]) == nil { return false }
        guard let last = b64urlVal(bytes[21]) else { return false }
        return (last & 0x0f) == 0
    }

    /// Derives `TokenKeys` from raw 16-byte token entropy using RFC 5869 HKDF-SHA256.
    public static func deriveTokenKeys(_ token: [UInt8]) throws -> TokenKeys {
        guard token.count == 16 else {
            throw P2pError.invalidArgument("pairing token must be 16 bytes")
        }
        var prk = P2pCrypto.hmacSHA256(key: salt, data: token)
        var lookupSeed = P2pCrypto.hkdfExpand32(prk: prk, info: lookupInfo)
        let lookupPub: [UInt8]
        do {
            lookupPub = try P2pCrypto.ed25519PublicKey(seed: lookupSeed)
        } catch {
            P2pCrypto.wipeBytes(&lookupSeed)
            P2pCrypto.wipeBytes(&prk)
            throw error
        }
        let lookupHash = P2pCrypto.sha256Parts([lookupHashDomain, [0x00], lookupPub])
        let psk = P2pCrypto.hkdfExpand32(prk: prk, info: pskInfo)
        P2pCrypto.wipeBytes(&prk)
        return TokenKeys(lookupSeed: lookupSeed, lookupPub: lookupPub, lookupHash: lookupHash, psk: psk)
    }

    static func deriveReqKey(psk: [UInt8], nonceJ: [UInt8], ephJ: [UInt8]) -> [UInt8] {
        var info = [UInt8]()
        info.reserveCapacity(reqInfo.count + 64)
        info.append(contentsOf: reqInfo)
        info.append(contentsOf: nonceJ)
        info.append(contentsOf: ephJ)
        let key = P2pCrypto.hkdfExpand16(prk: psk, info: info)
        P2pCrypto.wipeBytes(&info)
        return key
    }

    static func deriveRespKey(psk: [UInt8], dh: [UInt8], th: [UInt8]) -> [UInt8] {
        var prk = P2pCrypto.hmacSHA256(key: psk, data: dh)
        var info = [UInt8]()
        info.reserveCapacity(respInfo.count + 32)
        info.append(contentsOf: respInfo)
        info.append(contentsOf: th)
        let key = P2pCrypto.hkdfExpand16(prk: prk, info: info)
        P2pCrypto.wipeBytes(&info)
        P2pCrypto.wipeBytes(&prk)
        return key
    }

    /// Executes a single `pair_lookup` + `opencode-pair-token/1` 1-RTT enrollment on an existing
    /// shared `P2pEndpoint`, cleanly aborting only the pairing connection (never shutting down `endpoint`).
    public static func pairOnEndpoint(
        _ endpoint: P2pEndpoint,
        code: String,
        relayList: [String],
        clientSeed: [UInt8],
        role: String,
        name: String,
        platform: String
    ) throws -> EnrolledServer {
        var rawToken = try parsePairToken(code)
        let keys: TokenKeys
        do {
            keys = try deriveTokenKeys(rawToken)
            P2pCrypto.wipeBytes(&rawToken)
        } catch {
            P2pCrypto.wipeBytes(&rawToken)
            throw error
        }
        defer { keys.wipe() }

        do {
            try endpoint.waitSignalReady(timeout: connectTimeout)
        } catch {
            throw P2pError.relayUnavailable(String(describing: error))
        }

        let lookup: PairFound?
        do {
            lookup = try endpoint.pairLookup(lookupPub: keys.lookupPub, timeout: lookupTimeout)
        } catch let err as P2pError {
            if case let .signal(sigCode, _) = err,
               sigCode == "invalid_signature" || sigCode == "invalid_format"
            {
                throw err
            }
            throw P2pError.relayUnavailable(err.description)
        } catch {
            throw P2pError.relayUnavailable(String(describing: error))
        }

        guard let hit = lookup else {
            throw P2pError.notFound
        }
        guard hit.status == .open else {
            throw P2pError.codeUnavailable(hit.status)
        }

        let conn = try endpoint.connect(
            serverPub: hit.hostPub,
            protocolName: P2pConstants.pairALPN,
            timeout: connectTimeout
        )
        defer {
            conn.abortAndWait(reason: .localClose, timeout: 0.25)
        }

        let stream = try conn.openStream()
        var nonceJ = try P2pCrypto.randomBytes(count: 32)
        var ephJSk: [UInt8]
        do {
            ephJSk = try P2pCrypto.randomBytes(count: 32)
        } catch {
            P2pCrypto.wipeBytes(&nonceJ)
            throw error
        }
        let (joiner, reqFrame): (TokenJoiner, [UInt8])
        do {
            let started = try TokenJoiner.start(
                keys: keys,
                clientSeed: clientSeed,
                role: role,
                name: name,
                platform: platform,
                nonceJ: nonceJ,
                ephJSk: ephJSk
            )
            P2pCrypto.wipeBytes(&nonceJ)
            P2pCrypto.wipeBytes(&ephJSk)
            joiner = started.joiner
            reqFrame = started.reqFrame
        } catch {
            P2pCrypto.wipeBytes(&nonceJ)
            P2pCrypto.wipeBytes(&ephJSk)
            throw error
        }

        try stream.writeFrame(reqFrame)
        guard let respFrame = try stream.readFrame(timeout: stepTimeout) else {
            throw P2pError.pairFailed("host closed stream before TokenResp")
        }
        let raw = try joiner.finish(respFrame)
        guard P2pCrypto.ctEq(raw.serverPub, hit.hostPub) else {
            throw P2pError.pairFailed("enrolled server key does not match rendezvous host key")
        }
        stream.halfClose()

        let serverPubHex = P2pCrypto.hexEncode(raw.serverPub)
        let finalRelays: [String]
        if raw.relayURLs.isEmpty {
            finalRelays = relayList.isEmpty ? [P2pConstants.defaultRelayURL] : relayList
        } else {
            finalRelays = raw.relayURLs
        }
        return EnrolledServer(
            serverPub: raw.serverPub,
            serverPubHex: serverPubHex,
            deviceID: raw.deviceID,
            assignedName: raw.assignedName,
            relayURLs: finalRelays,
            serverName: raw.serverName,
            ext: raw.ext
        )
    }
}

/// Joiner-side single-use `opencode-pair-token/1` handshake session.
/// Wipes all session secrets on success, failure, and `deinit`, and rejects a second `finish`.
public final class TokenJoiner: @unchecked Sendable {
    private enum State {
        case awaitingResp(psk: [UInt8], ephJSk: [UInt8], reqFrame: [UInt8])
        case completed
        case failed
    }

    private let lock = NSLock()
    private var state: State

    init(psk: [UInt8], ephJSk: [UInt8], reqFrame: [UInt8]) {
        self.state = .awaitingResp(psk: psk, ephJSk: ephJSk, reqFrame: reqFrame)
    }

    deinit {
        if case var .awaitingResp(psk, ephJSk, reqFrame) = state {
            // Release the enum's buffer references before wiping so we don't wipe a CoW copy.
            state = .failed
            P2pCrypto.wipeBytes(&psk)
            P2pCrypto.wipeBytes(&ephJSk)
            P2pCrypto.wipeBytes(&reqFrame)
        }
    }

    public static func start(
        keys: TokenKeys,
        clientSeed: [UInt8],
        role: String,
        name: String,
        platform: String,
        nonceJ: [UInt8],
        ephJSk: [UInt8]
    ) throws -> (joiner: TokenJoiner, reqFrame: [UInt8]) {
        guard nonceJ.count == 32, ephJSk.count == 32 else {
            throw P2pError.invalidArgument("nonceJ and ephJSk must be 32 bytes")
        }
        let identity = try P2pIdentity(seed: clientSeed)
        let ephJ = try P2pCrypto.x25519Public(secret: ephJSk)

        var reqAAD = [UInt8]()
        reqAAD.reserveCapacity(P2pPairing.reqAADLen)
        reqAAD.append(P2pPairing.wireVersion)
        reqAAD.append(P2pPairing.msgReq)
        reqAAD.append(contentsOf: keys.lookupHash)
        reqAAD.append(contentsOf: nonceJ)
        reqAAD.append(contentsOf: ephJ)

        var body = try P2pCodec.encodeEnrollReq(
            ed25519Pub: identity.publicKey,
            role: role,
            name: name,
            platform: platform
        )
        let innerDigest = P2pCrypto.sha256Parts([reqAAD, body])
        var sigMsg = [UInt8]()
        sigMsg.reserveCapacity(P2pPairing.joinerSigDomain.count + 33)
        sigMsg.append(contentsOf: P2pPairing.joinerSigDomain)
        sigMsg.append(0x00)
        sigMsg.append(contentsOf: innerDigest)
        let joinerSig: [UInt8]
        do {
            joinerSig = try identity.sign(sigMsg)
            P2pCrypto.wipeBytes(&sigMsg)
        } catch {
            P2pCrypto.wipeBytes(&sigMsg)
            P2pCrypto.wipeBytes(&body)
            throw error
        }

        var pt = [UInt8]()
        pt.reserveCapacity(body.count + P2pPairing.sigLen)
        pt.append(contentsOf: body)
        pt.append(contentsOf: joinerSig)
        P2pCrypto.wipeBytes(&body)

        var kReq = P2pPairing.deriveReqKey(psk: keys.psk, nonceJ: nonceJ, ephJ: ephJ)
        let ct: [UInt8]
        do {
            ct = try P2pCrypto.aeadSeal(key: kReq, aad: reqAAD, plaintext: pt)
            P2pCrypto.wipeBytes(&kReq)
            P2pCrypto.wipeBytes(&pt)
        } catch {
            P2pCrypto.wipeBytes(&kReq)
            P2pCrypto.wipeBytes(&pt)
            throw error
        }

        var frame = [UInt8]()
        frame.reserveCapacity(P2pPairing.reqAADLen + ct.count)
        frame.append(contentsOf: reqAAD)
        frame.append(contentsOf: ct)

        let joiner = TokenJoiner(psk: keys.psk, ephJSk: ephJSk, reqFrame: frame)
        return (joiner, frame)
    }

    public func finish(_ respFrame: [UInt8]) throws -> EnrollResp {
        lock.lock()
        guard case var .awaitingResp(psk, ephJSk, reqFrame) = state else {
            lock.unlock()
            throw P2pError.pairFailed("TokenJoiner already finished")
        }
        state = .failed
        lock.unlock()

        defer {
            P2pCrypto.wipeBytes(&psk)
            P2pCrypto.wipeBytes(&ephJSk)
            P2pCrypto.wipeBytes(&reqFrame)
        }

        let resp = try Self.finishInner(psk: psk, ephJSk: ephJSk, reqFrame: reqFrame, respFrame: respFrame)
        lock.lock()
        state = .completed
        lock.unlock()
        return resp
    }

    private static func finishInner(
        psk: [UInt8],
        ephJSk: [UInt8],
        reqFrame: [UInt8],
        respFrame: [UInt8]
    ) throws -> EnrollResp {
        guard (P2pPairing.respMinLen...P2pPairing.respMaxLen).contains(respFrame.count) else {
            throw P2pError.pairFailed("invalid TokenResp length: \(respFrame.count)")
        }
        guard respFrame[0] == P2pPairing.wireVersion, respFrame[1] == P2pPairing.msgResp else {
            throw P2pError.pairFailed("invalid TokenResp header")
        }
        let respAAD = Array(respFrame[0..<P2pPairing.respAADLen])
        let respCT = Array(respFrame[P2pPairing.respAADLen..<respFrame.count])
        let ephH = Array(respAAD[34..<66])

        var dh = try P2pCrypto.x25519Shared(secret: ephJSk, peer: ephH)
        let th = P2pCrypto.sha256Parts([P2pPairing.transcriptDomain, [0x00], reqFrame, respAAD])
        var kResp = P2pPairing.deriveRespKey(psk: psk, dh: dh, th: th)
        P2pCrypto.wipeBytes(&dh)

        var pt: [UInt8]
        do {
            pt = try P2pCrypto.aeadOpen(key: kResp, aad: respAAD, sealed: respCT)
            P2pCrypto.wipeBytes(&kResp)
        } catch {
            P2pCrypto.wipeBytes(&kResp)
            throw error
        }

        guard pt.count >= P2pCodec.minEnrollRespBodyLen + P2pPairing.sigLen else {
            P2pCrypto.wipeBytes(&pt)
            throw P2pError.pairFailed("truncated TokenResp plaintext")
        }
        let bodyEnd = pt.count - P2pPairing.sigLen
        let body = Array(pt[0..<bodyEnd])
        let sig = Array(pt[bodyEnd..<pt.count])
        P2pCrypto.wipeBytes(&pt)

        let resp = try P2pCodec.decodeEnrollResp(body)
        let bodyDigest = P2pCrypto.sha256Parts([body])

        var sigMsg = [UInt8]()
        sigMsg.reserveCapacity(P2pPairing.hostSigDomain.count + 65)
        sigMsg.append(contentsOf: P2pPairing.hostSigDomain)
        sigMsg.append(0x00)
        sigMsg.append(contentsOf: th)
        sigMsg.append(contentsOf: bodyDigest)
        let valid = P2pCrypto.verifyEd25519Strict(publicKey: resp.serverPub, message: sigMsg, signature: sig)
        P2pCrypto.wipeBytes(&sigMsg)
        guard valid else {
            throw P2pError.pairFailed("invalid host signature in TokenResp")
        }
        return resp
    }
}
