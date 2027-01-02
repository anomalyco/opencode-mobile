import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BloodP2PKit

private struct Vectors: Decodable {
    struct Encoding: Decodable { let bytes_hex: String; let token: String }
    struct ValidURL: Decodable { let input: String; let bytes_hex: String }
    struct InvalidURL: Decodable { let input: String; let reason: String }
    struct EnrollReqV: Decodable { let device_sig_alg: UInt8; let role: String; let name: String; let platform: String }
    struct EnrollRespV: Decodable {
        let server_sig_alg: UInt8
        let device_id: String
        let assigned_name: String
        let relay_urls: [String]
        let server_name: String
        let ext_hex: String
    }
    struct Session: Decodable {
        let token_hex: String
        let token: String
        let lookup_pub_hex: String
        let lookup_id_hex: String
        let psk_hex: String
        let joiner_sk_hex: String
        let joiner_pub_hex: String
        let joiner_peer_id_hex: String
        let server_sk_hex: String
        let server_pub_hex: String
        let server_peer_id_hex: String
        let nonce_j_hex: String
        let eph_j_sk_hex: String
        let enroll_req: EnrollReqV
        let token_req_hex: String
        let enroll_resp: EnrollRespV
        let token_resp_hex: String
    }
    struct MinimalSession: Decodable {
        let token: String
        let token_req_hex: String
        let token_resp_hex: String
    }
    struct NegativeFrames: Decodable {
        let bad_host_sig_resp_hex: String
        let low_order_eph_h_resp_hex: String
    }

    let `protocol`: String
    let version: Int
    let token_encodings: [Encoding]
    let url_parse_valid: [ValidURL]
    let url_parse_invalid: [InvalidURL]
    let session: Session
    let minimal_session: MinimalSession
    let negative_frames: NegativeFrames
}

private func loadVectors() throws -> Vectors {
    let url = try #require(Bundle.module.url(forResource: "token-pair-v2", withExtension: "json"))
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(Vectors.self, from: data)
}

/// In-memory duplex stream for testing `P2pHTTP1` and `P2pWebSocketTunnel`.
private final class MemoryStream: P2pByteStream, @unchecked Sendable {
    private let cond = NSCondition()
    private var inbound: [[UInt8]] = []
    private var inboundEOF = false
    private(set) var outbound: [UInt8] = []
    private(set) var halfClosed = false
    private(set) var wasReset = false

    func pushInbound(_ data: [UInt8]) {
        cond.lock()
        inbound.append(data)
        cond.broadcast()
        cond.unlock()
    }

    func finishInbound() {
        cond.lock()
        inboundEOF = true
        cond.broadcast()
        cond.unlock()
    }

    func waitForOutbound(containing needle: String, timeout: TimeInterval = 3) -> String? {
        let deadline = Date(timeIntervalSinceNow: timeout)
        cond.lock()
        defer { cond.unlock() }
        while true {
            let s = String(decoding: outbound, as: UTF8.self)
            if s.contains(needle) { return s }
            if Date() >= deadline { return nil }
            _ = cond.wait(until: deadline)
        }
    }

    func writeAll(_ bytes: [UInt8]) throws {
        cond.lock()
        outbound.append(contentsOf: bytes)
        cond.broadcast()
        cond.unlock()
    }

    func read(maxBytes: Int, timeout: TimeInterval?) throws -> [UInt8] {
        let deadline = timeout.map { Date(timeIntervalSinceNow: $0) }
        cond.lock()
        defer { cond.unlock() }
        while true {
            if !inbound.isEmpty {
                let first = inbound.removeFirst()
                if first.count <= maxBytes { return first }
                inbound.insert(Array(first[maxBytes..<first.count]), at: 0)
                return Array(first[0..<maxBytes])
            }
            if inboundEOF { return [] }
            if wasReset { throw P2pError.closed(reason: .localClose, retryable: false) }
            if let deadline {
                if Date() >= deadline { throw P2pError.timeout("memory read") }
                _ = cond.wait(until: deadline)
            } else {
                cond.wait()
            }
        }
    }

    func halfClose() {
        cond.lock()
        halfClosed = true
        cond.broadcast()
        cond.unlock()
    }

    func reset(code: UInt16) {
        cond.lock()
        wasReset = true
        cond.broadcast()
        cond.unlock()
    }
}

private func pollAll(_ ep: UInt64) throws -> [EpAction] {
    var buf = [UInt8](repeating: 0, count: 64 * 1024)
    var out = [EpAction]()
    while true {
        let n = P2pFFI.epPoll(ep, out: &buf)
        if n == 0 { break }
        #expect(n > 0)
        if n < 0 { break }
        try P2pCodec.decodeEpPoll(Array(buf[0..<Int(n)])) { out.append($0) }
    }
    return out
}

@Suite("BloodP2PKit")
struct BloodP2PKitTests {
    @Test("FFI ABI 3.1.0, bp_ep_identity, and sans-I/O bp_ep_* smoke test")
    func ffiEndpointSmoke() throws {
        let v = try loadVectors()
        #expect(P2pFFI.ensureThreadEntered())
        #expect(P2pFFI.version() == 0x0003_0100)
        #expect(P2pFFI.lastTrapCode() == 0)
        #expect(P2pFFI.isAvailable())
        try P2pFFI.verifyABI()

        let joinerSeed = try P2pCrypto.hexDecodeExact(v.session.joiner_sk_hex, count: 32)
        let joinerID = try P2pIdentity(seed: joinerSeed)
        #expect(joinerID.publicKeyHex == v.session.joiner_pub_hex)
        #expect(joinerID.peerIDHex == v.session.joiner_peer_id_hex)

        let serverSeed = try P2pCrypto.hexDecodeExact(v.session.server_sk_hex, count: 32)
        let serverID = try P2pIdentity(seed: serverSeed)
        #expect(serverID.publicKeyHex == v.session.server_pub_hex)
        #expect(serverID.peerIDHex == v.session.server_peer_id_hex)

        // Sans-I/O endpoint lifecycle (zero real network traffic).
        let cfg = try P2pCodec.encodeEndpointConfig(EndpointConfig(maxConns: 16))
        let nowNs = P2pFFI.nowMonoNs()
        let ep = P2pFFI.epNew(
            ed25519Seed: joinerSeed,
            randSeed: try P2pCrypto.randomBytes(count: 32),
            cfgTLV: cfg,
            nowSecs: P2pFFI.nowUnixSecs(),
            nowNs: nowNs
        )
        #expect(ep != 0)
        defer { #expect(P2pFFI.epFree(ep) == P2pFFI.ok) }

        // Rejects non-ws/wss relay URL.
        let badRelays = try P2pCodec.encodeRelayURLs(["https://relay.invalid/ws"])
        #expect(P2pFFI.epSetRelays(ep, packedURLs: badRelays, nowNs: nowNs) == P2pFFI.errInvalidFormat)

        // Accepts ws:// relay URL and emits WS_CONNECT.
        let goodRelays = try P2pCodec.encodeRelayURLs(["ws://127.0.0.1:1/ws"])
        #expect(P2pFFI.epSetRelays(ep, packedURLs: goodRelays, nowNs: nowNs) == P2pFFI.ok)

        // Configuring local addr + STUN target emits a UDP_SEND STUN binding probe.
        let local = P2pCodec.encodeSockAddrs([.v4(ip: [127, 0, 0, 1], port: 40_000)])
        let stun = P2pCodec.encodeSockAddr(.v4(ip: [127, 0, 0, 1], port: 3478))
        #expect(P2pFFI.epSetLocalAddrs(ep, addrs: local, stunAddr: stun, nowNs: nowNs) == P2pFFI.ok)

        let acts1 = try pollAll(ep)
        var relayIdx: UInt32?
        var sawStun = false
        for a in acts1 {
            if case let .wsConnect(idx, url) = a {
                relayIdx = idx
                #expect(url == "ws://127.0.0.1:1/ws")
            }
            if case let .udpSend(to, _, bytes) = a, to == .v4(ip: [127, 0, 0, 1], port: 3478) {
                sawStun = bytes.count == 20
            }
        }
        let idx = try #require(relayIdx)
        #expect(sawStun)

        // Opening WS and feeding a v2 challenge yields a signed auth text frame with sig_alg 1.
        #expect(P2pFFI.epOnWsOpen(ep, relayIdx: idx, nowNs: nowNs + 1_000) == P2pFFI.ok)
        let nonceHex = String(repeating: "01", count: 32)
        let challenge = #"{"type":"challenge","nonce_hex":"\#(nonceHex)"}"#
        #expect(P2pFFI.epOnWsText(ep, relayIdx: idx, text: Array(challenge.utf8), nowNs: nowNs + 2_000) == P2pFFI.ok)
        let acts2 = try pollAll(ep)
        let authText = acts2.compactMap { a -> String? in
            if case let .wsSendText(r, json) = a, r == idx { return json }
            return nil
        }.first
        let auth = try #require(authText)
        #expect(auth.contains(#""type":"auth""#))
        #expect(auth.contains(#""sig_alg":1"#))
        #expect(auth.contains(v.session.joiner_pub_hex))

        // Pair start + cancel works while relay is connecting.
        let (prc, opID) = P2pFFI.epPairStart(
            ep,
            token: Array(v.session.token.utf8),
            role: Array("client".utf8),
            name: Array("iPhone".utf8),
            platform: Array("ios".utf8),
            timeoutMs: 5_000,
            nowSecs: P2pFFI.nowUnixSecs(),
            nowNs: nowNs + 3_000
        )
        #expect(prc == P2pFFI.ok)
        #expect(opID != 0)
        #expect(P2pFFI.epPairCancel(ep, opID: opID, nowNs: nowNs + 4_000) == P2pFFI.ok)

        // refresh_network(reconnectRelay: true) closes the old WS and opens a new one.
        #expect(P2pFFI.epRefreshNetwork(ep, reconnectRelay: true, nowNs: nowNs + 5_000) == P2pFFI.ok)
        let acts3 = try pollAll(ep)
        #expect(acts3.contains { if case .wsClose(idx, _) = $0 { return true }; return false })
        #expect(acts3.contains { if case let .wsConnect(newIdx, _) = $0 { return newIdx != idx }; return false })
        #expect(P2pFFI.lastTrapCode() == 0)

        // Offline P2pEndpoint bind/refresh/shutdown lifecycle (no sockets dialed).
        let live = try P2pEndpoint.bind(clientSeed: joinerSeed, relays: [], stunAddr: nil)
        #expect(P2pCrypto.hexEncode(live.publicKey) == v.session.joiner_pub_hex)
        #expect(P2pCrypto.hexEncode(live.peerID) == v.session.joiner_peer_id_hex)
        #expect(live.isUsable)
        live.refreshNetwork()
        live.shutdownWait(timeout: 2)
    }

    @Test("token-pair-v2 encodings and URL parsing via bp_pair_token_parse")
    func tokenParsing() throws {
        let v = try loadVectors()
        #expect(v.protocol == P2pConstants.pairALPN)
        #expect(v.version == 2)

        for enc in v.token_encodings {
            let bytes = try P2pCrypto.hexDecodeExact(enc.bytes_hex, count: 16)
            #expect(try P2pPairing.encodePairToken(bytes) == enc.token)
            #expect(try P2pPairing.parsePairToken(enc.token) == bytes)
            #expect(P2pPairing.isCanonicalPairToken(enc.token))
        }
        for item in v.url_parse_valid {
            let expected = try P2pCrypto.hexDecodeExact(item.bytes_hex, count: 16)
            #expect(try P2pPairing.parsePairToken(item.input) == expected)
        }
        let sample = "ABEiM0RVZneImaq7zN3u_w"
        let lowered = try P2pPairing.parsePairToken(sample.lowercased())
        #expect(lowered != (try P2pPairing.parsePairToken(sample)))

        for item in v.url_parse_invalid {
            #expect(throws: P2pError.self) {
                _ = try P2pPairing.parsePairToken(item.input)
            }
        }
    }

    @Test("token-pair-v2 key derivation, joiner session, minimal session, and negative frames")
    func tokenPairVectors() throws {
        let v = try loadVectors()
        let s = v.session
        let token = try P2pPairing.parsePairToken(s.token)
        #expect(P2pCrypto.hexEncode(token) == s.token_hex)

        let keys = try P2pPairing.deriveTokenKeys(token)
        #expect(P2pCrypto.hexEncode(keys.lookupPub) == s.lookup_pub_hex)
        #expect(P2pCrypto.hexEncode(keys.lookupID) == s.lookup_id_hex)
        #expect(P2pCrypto.hexEncode(keys.psk) == s.psk_hex)

        let joinerSk = try P2pCrypto.hexDecodeExact(s.joiner_sk_hex, count: 32)
        let nonceJ = try P2pCrypto.hexDecodeExact(s.nonce_j_hex, count: 32)
        let ephJSk = try P2pCrypto.hexDecodeExact(s.eph_j_sk_hex, count: 32)
        let rand64 = nonceJ + ephJSk
        let serverPeerID = try P2pCrypto.hexDecodeExact(s.server_peer_id_hex, count: 32)
        let respFrame = try P2pCrypto.hexDecode(s.token_resp_hex)

        let (joiner, reqFrame) = try TokenJoiner.start(
            keys: keys,
            clientSeed: joinerSk,
            role: s.enroll_req.role,
            name: s.enroll_req.name,
            platform: s.enroll_req.platform,
            rand64: rand64
        )
        #expect(P2pCrypto.hexEncode(reqFrame) == s.token_req_hex)

        let resp = try joiner.finish(respFrame, expectedHostPeerID: serverPeerID)
        #expect(resp.serverSigAlg == s.enroll_resp.server_sig_alg)
        #expect(P2pCrypto.hexEncode(resp.serverPub) == s.server_pub_hex)
        #expect(resp.deviceID == s.enroll_resp.device_id)
        #expect(resp.assignedName == s.enroll_resp.assigned_name)
        #expect(resp.relayURLs == s.enroll_resp.relay_urls)
        #expect(resp.serverName == s.enroll_resp.server_name)
        #expect(resp.ext.map(P2pCrypto.hexEncode) == s.enroll_resp.ext_hex)

        // Single-use: second finish is rejected.
        #expect(throws: P2pError.self) {
            _ = try joiner.finish(respFrame, expectedHostPeerID: serverPeerID)
        }

        // Wrong expectedHostPeerID is rejected.
        let (wrongPeerJoiner, _) = try TokenJoiner.start(
            keys: keys, clientSeed: joinerSk,
            role: s.enroll_req.role, name: s.enroll_req.name, platform: s.enroll_req.platform,
            rand64: rand64
        )
        #expect(throws: P2pError.self) {
            _ = try wrongPeerJoiner.finish(respFrame, expectedHostPeerID: [UInt8](repeating: 0x99, count: 32))
        }

        // Minimal session.
        let m = v.minimal_session
        let mKeys = try P2pPairing.deriveTokenKeys(try P2pPairing.parsePairToken(m.token))
        let (mJoiner, mReq) = try TokenJoiner.start(
            keys: mKeys, clientSeed: joinerSk, role: "worker", name: "", platform: "", rand64: rand64
        )
        #expect(P2pCrypto.hexEncode(mReq) == m.token_req_hex)
        let mResp = try mJoiner.finish(try P2pCrypto.hexDecode(m.token_resp_hex), expectedHostPeerID: serverPeerID)
        #expect(mResp.deviceID == "w1")
        #expect(mResp.assignedName == "")
        #expect(mResp.relayURLs.isEmpty)
        #expect(mResp.serverName == nil)
        #expect(mResp.ext == nil)

        // Negative frames.
        func freshJoiner() throws -> TokenJoiner {
            try TokenJoiner.start(
                keys: keys, clientSeed: joinerSk,
                role: s.enroll_req.role, name: s.enroll_req.name, platform: s.enroll_req.platform,
                rand64: rand64
            ).joiner
        }
        let badSig = try freshJoiner()
        #expect(throws: P2pError.self) {
            _ = try badSig.finish(try P2pCrypto.hexDecode(v.negative_frames.bad_host_sig_resp_hex), expectedHostPeerID: serverPeerID)
        }
        #expect(throws: P2pError.self) {
            _ = try badSig.finish(respFrame, expectedHostPeerID: serverPeerID)
        }
        #expect(throws: P2pError.self) {
            _ = try freshJoiner().finish(try P2pCrypto.hexDecode(v.negative_frames.low_order_eph_h_resp_hex), expectedHostPeerID: serverPeerID)
        }
        var tampered = respFrame
        tampered[tampered.count - 1] ^= 0x01
        #expect(throws: P2pError.self) {
            _ = try freshJoiner().finish(tampered, expectedHostPeerID: serverPeerID)
        }
    }

    @Test("bp_pair_record_verify returns BP_VALID (1) and rejects invalid/torsion signatures")
    func pairRecordVerify() throws {
        let sk = Curve25519.Signing.PrivateKey()
        let lookupPub = Array(sk.publicKey.rawRepresentation)
        let hostPeerID = [UInt8](repeating: 0x77, count: 32)
        let seq: UInt64 = 42
        var msg = Array("blood-p2p.v2.pair-pub".utf8)
        msg.append(0x00)
        msg.append(1) // sig_alg = Ed25519
        var seqBE = seq.bigEndian
        withUnsafeBytes(of: &seqBE) { msg.append(contentsOf: $0) }
        msg.append(PairStatus.open.wireByte)
        msg.append(contentsOf: hostPeerID)
        #expect(msg.count == 64)
        let sig = Array(try sk.signature(for: msg))

        #expect(P2pFFI.pairRecordVerify(sigAlg: 1, lookupPub: lookupPub, seq: seq, status: 1, hostPeerID: hostPeerID, sig: sig) == P2pFFI.valid)
        #expect(P2pPairing.verifyRecord(lookupPub: lookupPub, seq: seq, status: .open, hostPeerID: hostPeerID, sig: sig))
        #expect(!P2pPairing.verifyRecord(lookupPub: lookupPub, seq: seq + 1, status: .open, hostPeerID: hostPeerID, sig: sig))
        #expect(!P2pPairing.verifyRecord(lookupPub: lookupPub, seq: seq, status: .used, hostPeerID: hostPeerID, sig: sig))
        #expect(P2pFFI.pairRecordVerify(sigAlg: 1, lookupPub: lookupPub, seq: seq, status: 99, hostPeerID: hostPeerID, sig: sig) == P2pFFI.errInvalid)

        // Small-order identity point (A = I, R = I, S = 0) rejected.
        var identityPt = [UInt8](repeating: 0, count: 32)
        identityPt[0] = 1
        let zeroSig = identityPt + [UInt8](repeating: 0, count: 32)
        #expect(!P2pPairing.verifyRecord(lookupPub: identityPt, seq: seq, status: .open, hostPeerID: hostPeerID, sig: zeroSig))
    }

    @Test("Codec: TLV, bp_ep_poll records, v2 EnrollResp bounds, and pair failure mapping")
    func codecAndPairFailure() throws {
        let tlv = try P2pCodec.encodeEndpointConfig(EndpointConfig(
            maxConns: 64,
            defaultConn: ConnConfig(protocolName: P2pConstants.httpALPN, maxStreamRxBytes: 1024, manualRxCredit: true, idleTimeoutMs: 5000)
        ))
        #expect(tlv[0] == 4)
        #expect(tlv.contains(100))

        // v2 EnrollResp with empty server_name & ext.
        var base: [UInt8] = [1, 0, 32] + [UInt8](repeating: 0xaa, count: 32)
        base += [0, 2, 0x64, 0x31] // device_id = "d1"
        base += [0, 0]             // assigned_name = ""
        base += [0, 0]             // 0 relays
        base += [0, 0]             // server_name = ""
        base += [0, 0]             // ext = ""
        let decoded = try P2pCodec.decodeEnrollResp(base)
        #expect(decoded.deviceID == "d1")
        #expect(decoded.serverName == nil)
        #expect(decoded.ext == nil)

        // Missing ext length and trailing byte rejected.
        #expect(throws: P2pError.self) { _ = try P2pCodec.decodeEnrollResp(Array(base.dropLast(2))) }
        #expect(throws: P2pError.self) { _ = try P2pCodec.decodeEnrollResp(base + [0x00]) }

        // Invalid UTF-8 rejected.
        var badUTF8 = base
        badUTF8[37] = 0xff
        #expect(throws: P2pError.self) { _ = try P2pCodec.decodeEnrollResp(badUTF8) }

        // Wrong Ed25519 pubkey length rejected.
        let badPub: [UInt8] = [1, 0, 4, 1, 2, 3, 4, 0, 1, 0x61, 0, 0, 0, 0, 0, 0, 0, 0]
        #expect(throws: P2pError.self) { _ = try P2pCodec.decodeEnrollResp(badPub) }

        // Pair failure mapping preserves HTTP fallback semantics.
        #expect(P2pPairing.mapFailure(errCode: 1, closeReason: 0, sawRelayAuthed: true).allowsHTTPFallback)
        #expect(P2pPairing.mapFailure(errCode: 10, closeReason: 0, sawRelayAuthed: false).allowsHTTPFallback)
        #expect(P2pPairing.mapFailure(errCode: 6, closeReason: 0, sawRelayAuthed: false).allowsHTTPFallback)
        #expect(!P2pPairing.mapFailure(errCode: 6, closeReason: 0, sawRelayAuthed: true).allowsHTTPFallback)
        #expect(P2pPairing.mapFailure(errCode: 2, closeReason: 0, sawRelayAuthed: true) == .codeUnavailable(.used))
        #expect(P2pPairing.mapFailure(errCode: 3, closeReason: 0, sawRelayAuthed: true) == .codeUnavailable(.closed))
        #expect(!P2pPairing.mapFailure(errCode: 4, closeReason: 0, sawRelayAuthed: true).allowsHTTPFallback)
        #expect(!P2pPairing.mapFailure(errCode: 5, closeReason: 0, sawRelayAuthed: true).allowsHTTPFallback)
    }

    @Test("HTTP/1.1 request encoding and response parsing (CL, chunked SSE, 204, HEAD, EOF)")
    func http1Tests() throws {
        let hex = String(repeating: "a", count: 64)
        let vhost = "\(hex).p2p"
        var req = URLRequest(url: URL(string: "http://\(vhost)/api/info?x=1")!)
        req.httpMethod = "POST"
        req.setValue("https://evil.example", forHTTPHeaderField: "Origin")
        req.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)

        let s1 = MemoryStream()
        s1.pushInbound(Array("HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello".utf8))
        var status = 0
        var halfClosedDuringResponse = true
        var body = Data()
        try P2pHTTP1.perform(
            request: req, virtualHost: vhost, over: s1, readTimeout: 2,
            onResponse: {
                status = $0.statusCode
                halfClosedDuringResponse = s1.halfClosed
            },
            onData: { body.append($0) }
        )
        let sent = String(decoding: s1.outbound, as: UTF8.self)
        #expect(sent.hasPrefix("POST /api/info?x=1 HTTP/1.1\r\n"))
        #expect(sent.contains("Host: \(vhost)\r\n"))
        #expect(sent.contains("Connection: close\r\n"))
        #expect(sent.contains("Accept-Encoding: identity\r\n"))
        #expect(!sent.contains("Origin:"))
        #expect(!sent.contains("Sec-Fetch-Mode:"))
        #expect(status == 200)
        #expect(!halfClosedDuringResponse)
        #expect(s1.halfClosed)
        #expect(String(data: body, encoding: .utf8) == "hello")

        let s2 = MemoryStream()
        s2.pushInbound(Array("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n".utf8))
        s2.pushInbound(Array("7\r\ndata: 1\r\n".utf8))
        s2.pushInbound(Array("7\r\ndata: 2\r\n0\r\n\r\n".utf8))
        var chunks = [String]()
        try P2pHTTP1.readResponse(
            method: "GET", from: s2, readTimeout: 2,
            onResponse: { #expect($0.statusCode == 200) },
            onData: { chunks.append(String(data: $0, encoding: .utf8) ?? "") }
        )
        #expect(chunks == ["data: 1", "data: 2"])

        let s3 = MemoryStream()
        s3.pushInbound(Array("HTTP/1.1 204 No Content\r\n\r\n".utf8))
        var got204 = 0
        try P2pHTTP1.readResponse(method: "DELETE", from: s3, readTimeout: 2, onResponse: { got204 = $0.statusCode }, onData: { _ in Issue.record("unexpected body") })
        #expect(got204 == 204)

        let s4 = MemoryStream()
        s4.pushInbound(Array("HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n".utf8))
        try P2pHTTP1.readResponse(method: "HEAD", from: s4, readTimeout: 2, onResponse: { #expect($0.statusCode == 200) }, onData: { _ in Issue.record("unexpected HEAD body") })

        let s5 = MemoryStream()
        s5.pushInbound(Array("HTTP/1.1 200 OK\r\n\r\npart1".utf8))
        s5.pushInbound(Array("part2".utf8))
        s5.finishInbound()
        var eofBody = Data()
        try P2pHTTP1.readResponse(method: "GET", from: s5, readTimeout: 2, onResponse: { _ in }, onData: { eofBody.append($0) })
        #expect(String(data: eofBody, encoding: .utf8) == "part1part2")
    }

    @Test("WebSocket tunnel verifies/strips bridge token, rewrites Host, and rejects wrong token")
    func webSocketTunnelTests() throws {
        let hex = String(repeating: "b", count: 64)
        let mem = MemoryStream()
        let handle = try P2pWebSocketTunnel.start(serverPubHex: hex, pathAndQuery: "/api/ws?a=1") {
            mem
        }
        defer { handle.cancel() }

        let port = try #require(handle.localURL.port)
        let fd = try connectLoopback(port: UInt16(port))
        defer { Darwin.close(fd) }

        let upgrade = "GET /api/ws?a=1 HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n\(handle.tokenHeaderName): \(handle.tokenValue)\r\nUpgrade: websocket\r\n\r\n"
        _ = Array(upgrade.utf8).withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }

        let forwarded = try #require(mem.waitForOutbound(containing: "\r\n\r\n"))
        #expect(forwarded.contains("Host: \(hex).p2p\r\n"))
        #expect(!forwarded.contains(handle.tokenHeaderName))
        #expect(!forwarded.contains(handle.tokenValue))

        mem.pushInbound(Array("HTTP/1.1 101 Switching Protocols\r\n\r\n".utf8))
        var buf = [UInt8](repeating: 0, count: 256)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        #expect(n > 0)
        #expect(String(decoding: buf[0..<max(0, n)], as: UTF8.self).contains("101 Switching Protocols"))

        let opened = AtomicFlag(false)
        let badHandle = try P2pWebSocketTunnel.start(serverPubHex: hex, pathAndQuery: "/api/ws") {
            opened.store(true)
            return MemoryStream()
        }
        defer { badHandle.cancel() }
        let badPort = try #require(badHandle.localURL.port)
        let badFD = try connectLoopback(port: UInt16(badPort))
        defer { Darwin.close(badFD) }
        let badUpgrade = "GET /api/ws HTTP/1.1\r\nHost: 127.0.0.1:\(badPort)\r\n\(badHandle.tokenHeaderName): wrong\r\n\r\n"
        _ = Array(badUpgrade.utf8).withUnsafeBytes { Darwin.send(badFD, $0.baseAddress, $0.count, 0) }
        let bn = Darwin.recv(badFD, &buf, buf.count, 0)
        #expect(bn > 0)
        #expect(String(decoding: buf[0..<max(0, bn)], as: UTF8.self).contains("403 Forbidden"))
        #expect(!opened.load())
    }

    @Test("allowsHTTPFallback matrix and URL/virtual host parsing")
    func fallbackAndURLParsing() {
        #expect(P2pError.notFound.allowsHTTPFallback)
        #expect(P2pError.relayUnavailable("down").allowsHTTPFallback)
        #expect(P2pError.libraryUnavailable("missing").allowsHTTPFallback)
        #expect(P2pError.signal(code: "rate_limited", message: "slow down").allowsHTTPFallback)
        #expect(!P2pError.codeUnavailable(.used).allowsHTTPFallback)
        #expect(!P2pError.codeUnavailable(.closed).allowsHTTPFallback)
        #expect(!P2pError.signal(code: "invalid_signature", message: "").allowsHTTPFallback)
        #expect(!P2pError.signal(code: "invalid_format", message: "").allowsHTTPFallback)
        #expect(!P2pError.pairFailed("bad mac").allowsHTTPFallback)
        #expect(!P2pError.connectFailed("ice").allowsHTTPFallback)
        #expect(!P2pError.closed(reason: .revoked, retryable: false).allowsHTTPFallback)
        #expect(!P2pError.timeout("connect").allowsHTTPFallback)

        let upper = String(repeating: "AB", count: 32)
        let lower = upper.lowercased()
        #expect(parseP2pURL("p2p://\(upper)/api/info")?.hex == lower)
        #expect(parseP2pURL("https://\(lower)") == nil)
        #expect(parseP2pVirtualHost("\(upper).p2p")?.hex == lower)
        #expect(parseP2pVirtualHost("example.com") == nil)
    }

    @Test("P2pPool rejects unregistered peers and does not fall back to default relay")
    func poolRejectsUnregisteredPeer() throws {
        let pool = P2pPool()
        let seed = [UInt8](repeating: 0x11, count: 32)
        let peerID = try P2pIdentity(seed: [UInt8](repeating: 0x22, count: 32)).peerID
        let peerHex = P2pCrypto.hexEncode(peerID)

        #expect(pool.relays(forServerPubHex: peerHex) == nil)
        let target = P2pTarget(serverPub: peerID, relays: [P2pConstants.defaultRelayURL], clientSeed: seed)
        #expect(throws: P2pError.connectFailed("unregistered p2p peer")) {
            _ = try pool.openHTTPStream(target: target, timeout: 0.2)
        }

        pool.registerRelays(serverPubHex: "not-hex", relays: ["wss://relay.example/ws"])
        #expect(pool.relays(forServerPubHex: "not-hex") == nil)

        pool.registerRelays(serverPubHex: peerHex, relays: ["wss://custom.example/ws"])
        pool.registerRelays(serverPubHex: peerHex, relays: [])
        #expect(pool.relays(forServerPubHex: peerHex) == ["wss://custom.example/ws"])

        let otherHex = try P2pIdentity(seed: [UInt8](repeating: 0x33, count: 32)).peerIDHex
        pool.registerRelays(serverPubHex: otherHex, relays: [])
        #expect(pool.relays(forServerPubHex: otherHex) == [P2pConstants.defaultRelayURL])
    }

    @Test("P2pStream.writeAll flushes per frame so uploads > 4 MB do not deadlock")
    func streamWriteAllFlushesPerFrame() throws {
        let shared = StreamShared()
        let cmdQueue = try CommandQueue()
        defer { cmdQueue.close() }
        let inner = EndpointInner(
            queue: cmdQueue,
            publicKey: [UInt8](repeating: 0, count: 32),
            stopped: AtomicFlag(false),
            unusable: AtomicFlag(false)
        )
        let life = ConnLifetime(connID: 1, closed: AtomicFlag(false), queue: cmdQueue, endpoint: inner)

        final class DrainCounter: @unchecked Sendable {
            let lock = NSLock()
            var flushes = 0
            var bytes = 0
        }
        let counter = DrainCounter()
        let drainQueue = DispatchQueue(label: "test.p2p.drain")
        let stream = P2pStream(connID: 1, streamID: 0, shared: shared, sendCmd: { cmd in
            if case .flushTx = cmd {
                drainQueue.async {
                    counter.lock.lock()
                    counter.flushes += 1
                    counter.lock.unlock()
                    while let front = shared.peekTxFront() {
                        _ = shared.popTxFront()
                        counter.lock.lock()
                        counter.bytes += front.count
                        counter.lock.unlock()
                    }
                }
            }
        }, connLife: life)

        let total = 5 * 1024 * 1024
        let payload = [UInt8](repeating: 0x5a, count: total)
        try stream.writeAll(payload)
        drainQueue.sync {}
        let expectedFrames = (total + P2pConstants.maxFrameBytes - 1) / P2pConstants.maxFrameBytes
        #expect(counter.flushes == expectedFrames)
        #expect(counter.bytes == total)
    }

    @Test("P2pHTTP1 strips CRLF grapheme clusters from headers and reads full httpBodyStream")
    func http1HeaderCRLFStripping() throws {
        let hex = String(repeating: "c", count: 64)
        let vhost = "\(hex).p2p"
        var req = URLRequest(url: URL(string: "http://\(vhost)/api/test")!)
        req.httpMethod = "POST"
        req.setValue("ok\r\nX-Injected: 1\r\n", forHTTPHeaderField: "X-Test")
        #expect(P2pHTTP1.sanitizeHeaderValue("ok\r\nX-Injected: 1\r\n") == "okX-Injected: 1")
        #expect(P2pHTTP1.sanitizeHeaderToken("X-Test:\r\nEvil") == "X-TestEvil")
        let head = try P2pHTTP1.encodeRequestHead(req, virtualHost: vhost, bodyLength: 0)
        let text = String(decoding: head, as: UTF8.self)
        #expect(!text.contains("\r\nX-Injected: 1"))

        var streamReq = URLRequest(url: URL(string: "http://\(vhost)/api/upload")!)
        streamReq.httpBodyStream = InputStream(data: Data("hello-stream".utf8))
        let body = try P2pHTTP1.readRequestBody(streamReq)
        #expect(body == Array("hello-stream".utf8))
    }

    @Test("P2pEndpoint validates ws/wss URLs")
    func webSocketURLValidation() {
        #expect(P2pEndpoint.validatedWebSocketURL("wss://p2p.anoma.ly/ws") != nil)
        #expect(P2pEndpoint.validatedWebSocketURL("ws://127.0.0.1:8080/ws") != nil)
        #expect(P2pEndpoint.validatedWebSocketURL("https://p2p.anoma.ly/ws") == nil)
        #expect(P2pEndpoint.validatedWebSocketURL("http://127.0.0.1:8080/ws") == nil)
        #expect(P2pEndpoint.validatedWebSocketURL("file:///etc/passwd") == nil)
        #expect(P2pEndpoint.validatedWebSocketURL("wss://") == nil)
        #expect(P2pEndpoint.validatedWebSocketURL("not a url") == nil)
    }

    private func connectLoopback(port: UInt16) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7f00_0001).bigEndian
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0 else {
            Darwin.close(fd)
            throw P2pError.connectFailed("loopback connect failed")
        }
        return fd
    }
}
