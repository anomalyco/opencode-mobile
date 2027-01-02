import Darwin
import Foundation
import Testing
@testable import BloodP2PKit

private struct Vectors: Decodable {
    struct Encoding: Decodable { let bytes_hex: String; let token: String }
    struct ValidURL: Decodable { let input: String; let bytes_hex: String }
    struct InvalidURL: Decodable { let input: String; let reason: String }
    struct EnrollReqV: Decodable { let role: String; let name: String; let platform: String }
    struct EnrollRespV: Decodable {
        let device_id: String
        let assigned_name: String
        let relay_urls: [String]
        let server_name: String?
        let ext_hex: String?
    }
    struct Session: Decodable {
        let token_hex: String
        let token: String
        let lookup_seed_hex: String
        let lookup_pub_hex: String
        let lookup_hash_hex: String
        let psk_hex: String
        let joiner_sk_hex: String
        let joiner_pub_hex: String
        let server_pub_hex: String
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

    let token_encodings: [Encoding]
    let url_parse_valid: [ValidURL]
    let url_parse_invalid: [InvalidURL]
    let session: Session
    let minimal_session: MinimalSession
    let negative_frames: NegativeFrames
}

private func loadVectors() throws -> Vectors {
    let url = try #require(Bundle.module.url(forResource: "token-pair-v1", withExtension: "json"))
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

@Suite("BloodP2PKit")
struct BloodP2PKitTests {
    @Test("FFI version, engine, conn_new_ex, add_candidate_ex, create_offer, free")
    func ffiSmoke() throws {
        #expect(P2pFFI.version() == 0x0002_0100)
        try P2pFFI.verifyABI()

        let engine = P2pFFI.engineNew(maxConns: 4)
        #expect(engine != 0)
        defer { #expect(P2pFFI.engineFree(engine) == 0) }

        let clientSeed = [UInt8](repeating: 0x11, count: 32)
        let peerPub = try P2pCrypto.ed25519PublicKey(seed: [UInt8](repeating: 0x22, count: 32))
        var seed64 = clientSeed + (try P2pCrypto.randomBytes(count: 32))
        let tlv = try P2pCodec.encodeConnConfig(ConnConfig(
            protocolName: P2pConstants.httpALPN,
            maxStreamRxBytes: 4 * 1024 * 1024,
            manualRxCredit: true
        ))
        let nowNs = P2pFFI.nowMonoNs()
        let conn = P2pFFI.connNewEx(
            engine: engine,
            isInitiator: true,
            rawDC: false,
            seed64: seed64,
            expectedPeerKey: peerPub,
            cfgTLV: tlv,
            nowSecs: P2pFFI.nowUnixSecs(),
            nowNs: nowNs
        )
        P2pCrypto.wipeBytes(&seed64)
        #expect(seed64.allSatisfy { $0 == 0 })
        #expect(conn != 0)
        defer { #expect(P2pFFI.connFree(engine: engine, conn: conn) == 0) }

        // Also exercises empty relIP slice across the C ABI boundary.
        let candRC = P2pFFI.connAddCandidateEx(
            engine: engine, conn: conn,
            ip: [127, 0, 0, 1], port: 54321,
            kind: P2pFFI.candHost, relIP: [], relPort: 0, nowNs: nowNs
        )
        #expect(candRC == 0)

        var sdp = [UInt8](repeating: 0, count: 8192)
        let offerRC = P2pFFI.connCreateOffer(engine: engine, conn: conn, nowNs: nowNs, out: &sdp)
        #expect(offerRC >= 0)
    }

    @Test("Token encodings and URL parsing vectors")
    func tokenVectors() throws {
        let v = try loadVectors()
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
        let sampleBytes = try P2pCrypto.hexDecodeExact("00112233445566778899aabbccddeeff", count: 16)
        for extra in [
            "opencode://link#\(sample)",
            "https://opencode.ai/link#\(sample)",
            "opencode://pair#\(sample)",
        ] {
            #expect(try P2pPairing.parsePairToken(extra) == sampleBytes)
        }
        // Case sensitivity: lowercasing changes the decoded bytes.
        let lowered = try P2pPairing.parsePairToken(sample.lowercased())
        #expect(lowered != sampleBytes)

        for item in v.url_parse_invalid {
            #expect(throws: P2pError.self) {
                _ = try P2pPairing.parsePairToken(item.input)
            }
        }
    }

    @Test("Full session and minimal session vectors + single-use finish")
    func sessionVectors() throws {
        let v = try loadVectors()
        let s = v.session
        let token = try P2pPairing.parsePairToken(s.token)
        #expect(P2pCrypto.hexEncode(token) == s.token_hex)

        let keys = try P2pPairing.deriveTokenKeys(token)
        #expect(P2pCrypto.hexEncode(keys.lookupSeed) == s.lookup_seed_hex)
        #expect(P2pCrypto.hexEncode(keys.lookupPub) == s.lookup_pub_hex)
        #expect(P2pCrypto.hexEncode(keys.lookupHash) == s.lookup_hash_hex)
        #expect(P2pCrypto.hexEncode(keys.psk) == s.psk_hex)

        let joinerSk = try P2pCrypto.hexDecodeExact(s.joiner_sk_hex, count: 32)
        let nonceJ = try P2pCrypto.hexDecodeExact(s.nonce_j_hex, count: 32)
        let ephJSk = try P2pCrypto.hexDecodeExact(s.eph_j_sk_hex, count: 32)

        let joinerPub = try P2pCrypto.hexDecodeExact(s.joiner_pub_hex, count: 32)
        let (_, reqFrame) = try TokenJoiner.start(
            keys: keys,
            clientSeed: joinerSk,
            role: s.enroll_req.role,
            name: s.enroll_req.name,
            platform: s.enroll_req.platform,
            nonceJ: nonceJ,
            ephJSk: ephJSk
        )
        // Apple CryptoKit produces hedged (randomized) RFC 8032-valid Ed25519 signatures,
        // so req_aad and the encrypted EnrollReq body match the vector byte-for-byte while
        // the 64-byte joiner_sig (and GCM tag) are verified by decrypting and checking strictly.
        let vectorReq = try P2pCrypto.hexDecode(s.token_req_hex)
        #expect(reqFrame.count == vectorReq.count)
        let expectedBody = try P2pCodec.encodeEnrollReq(
            ed25519Pub: joinerPub,
            role: s.enroll_req.role,
            name: s.enroll_req.name,
            platform: s.enroll_req.platform
        )
        let prefixLen = P2pPairing.reqAADLen + expectedBody.count
        #expect(Array(reqFrame[0..<prefixLen]) == Array(vectorReq[0..<prefixLen]))
        let reqAAD = Array(reqFrame[0..<P2pPairing.reqAADLen])
        let ephJ = Array(reqAAD[66..<98])
        let kReq = P2pPairing.deriveReqKey(psk: keys.psk, nonceJ: nonceJ, ephJ: ephJ)
        let reqPT = try P2pCrypto.aeadOpen(key: kReq, aad: reqAAD, sealed: Array(reqFrame[P2pPairing.reqAADLen...]))
        #expect(Array(reqPT[0..<expectedBody.count]) == expectedBody)
        let joinerSig = Array(reqPT[expectedBody.count...])
        let sigMsg = P2pPairing.joinerSigDomain + [0x00] + P2pCrypto.sha256Parts([reqAAD, expectedBody])
        #expect(P2pCrypto.verifyEd25519Strict(publicKey: joinerPub, message: sigMsg, signature: joinerSig))

        // Verify TokenJoiner.finish against the vector's exact deterministic TokenReq/TokenResp.
        let joiner = TokenJoiner(psk: keys.psk, ephJSk: ephJSk, reqFrame: vectorReq)
        let respFrame = try P2pCrypto.hexDecode(s.token_resp_hex)
        let resp = try joiner.finish(respFrame)
        #expect(P2pCrypto.hexEncode(resp.serverPub) == s.server_pub_hex)
        #expect(resp.deviceID == s.enroll_resp.device_id)
        #expect(resp.assignedName == s.enroll_resp.assigned_name)
        #expect(resp.relayURLs == s.enroll_resp.relay_urls)
        #expect(resp.serverName == s.enroll_resp.server_name)
        #expect(resp.ext.map(P2pCrypto.hexEncode) == s.enroll_resp.ext_hex)

        // Second finish must be rejected.
        #expect(throws: P2pError.self) {
            _ = try joiner.finish(respFrame)
        }

        // Minimal session (0 trailing fields).
        let m = v.minimal_session
        let mKeys = try P2pPairing.deriveTokenKeys(try P2pPairing.parsePairToken(m.token))
        let (_, mReq) = try TokenJoiner.start(
            keys: mKeys,
            clientSeed: joinerSk,
            role: "worker",
            name: "",
            platform: "",
            nonceJ: nonceJ,
            ephJSk: ephJSk
        )
        let mVectorReq = try P2pCrypto.hexDecode(m.token_req_hex)
        #expect(mReq.count == mVectorReq.count)
        let mBody = try P2pCodec.encodeEnrollReq(ed25519Pub: joinerPub, role: "worker", name: "", platform: "")
        let mPrefix = P2pPairing.reqAADLen + mBody.count
        #expect(Array(mReq[0..<mPrefix]) == Array(mVectorReq[0..<mPrefix]))
        let mJoiner = TokenJoiner(psk: mKeys.psk, ephJSk: ephJSk, reqFrame: mVectorReq)
        let mResp = try mJoiner.finish(try P2pCrypto.hexDecode(m.token_resp_hex))
        #expect(mResp.deviceID == "w1")
        #expect(mResp.assignedName == "")
        #expect(mResp.relayURLs.isEmpty)
        #expect(mResp.serverName == nil)
        #expect(mResp.ext == nil)
    }

    @Test("Negative TokenResp frames and tampered ciphertext/AAD")
    func negativeFrames() throws {
        let v = try loadVectors()
        let s = v.session
        let keys = try P2pPairing.deriveTokenKeys(try P2pPairing.parsePairToken(s.token))
        let ephJSk = try P2pCrypto.hexDecodeExact(s.eph_j_sk_hex, count: 32)
        let vectorReq = try P2pCrypto.hexDecode(s.token_req_hex)
        let makeJoiner = {
            TokenJoiner(psk: keys.psk, ephJSk: ephJSk, reqFrame: vectorReq)
        }

        let badSig = try P2pCrypto.hexDecode(v.negative_frames.bad_host_sig_resp_hex)
        let j1 = makeJoiner()
        do {
            _ = try j1.finish(badSig)
            Issue.record("expected bad host signature error")
        } catch let err as P2pError {
            #expect(err.description.contains("invalid host signature"))
        }
        // Even after failure, a valid second finish is rejected.
        let validResp = try P2pCrypto.hexDecode(s.token_resp_hex)
        #expect(throws: P2pError.self) { _ = try j1.finish(validResp) }

        let lowOrder = try P2pCrypto.hexDecode(v.negative_frames.low_order_eph_h_resp_hex)
        let j2 = makeJoiner()
        do {
            _ = try j2.finish(lowOrder)
            Issue.record("expected low-order X25519 error")
        } catch let err as P2pError {
            #expect(err.description.contains("low-order") || err.description.contains("all-zero"))
        }

        var tamperedCT = validResp
        tamperedCT[tamperedCT.count - 1] ^= 0x01
        let j3 = makeJoiner()
        do {
            _ = try j3.finish(tamperedCT)
            Issue.record("expected bad MAC error")
        } catch let err as P2pError {
            #expect(err.description.contains("bad MAC"))
        }

        var tamperedAAD = validResp
        tamperedAAD[10] ^= 0x01
        let j4 = makeJoiner()
        do {
            _ = try j4.finish(tamperedAAD)
            Issue.record("expected bad MAC error")
        } catch let err as P2pError {
            #expect(err.description.contains("bad MAC"))
        }
    }

    @Test("Strict Ed25519 rejects torsion points, -0, y >= p, y = p - 1, and S >= L")
    func strictEd25519() throws {
        let msg = Array("hello".utf8)
        let id = try P2pIdentity(seed: [UInt8](repeating: 0x42, count: 32))
        let goodSig = try id.sign(msg)
        #expect(P2pCrypto.verifyEd25519Strict(publicKey: id.publicKey, message: msg, signature: goodSig))

        func fromLimbs(_ l0: UInt64, _ l1: UInt64, _ l2: UInt64, _ l3: UInt64, signBit: Bool = false) -> [UInt8] {
            var out = [UInt8]()
            for var w in [l0.littleEndian, l1.littleEndian, l2.littleEndian, l3.littleEndian] {
                withUnsafeBytes(of: &w) { out.append(contentsOf: $0) }
            }
            if signBit { out[31] |= 0x80 }
            return out
        }

        let identityPt = fromLimbs(1, 0, 0, 0)
        let identityNegZero = fromLimbs(1, 0, 0, 0, signBit: true)
        let order4A = fromLimbs(0, 0, 0, 0)
        let order4B = fromLimbs(0, 0, 0, 0, signBit: true)
        let pMinus1 = fromLimbs(0xffff_ffff_ffff_ffec, .max, .max, 0x7fff_ffff_ffff_ffff)
        let pMinus1NegZero = fromLimbs(0xffff_ffff_ffff_ffec, .max, .max, 0x7fff_ffff_ffff_ffff, signBit: true)
        let pExact = fromLimbs(0xffff_ffff_ffff_ffed, .max, .max, 0x7fff_ffff_ffff_ffff)
        let pPlus1 = fromLimbs(0xffff_ffff_ffff_ffee, .max, .max, 0x7fff_ffff_ffff_ffff)
        let order8_1a = fromLimbs(0xb027_b2c2_8f95_e826, 0xf098_eff2_89f4_c345, 0x3933_c6d3_05ac_dfd5, 0x05fc_536d_8802_38b1)
        let order8_1b = fromLimbs(0xb027_b2c2_8f95_e826, 0xf098_eff2_89f4_c345, 0x3933_c6d3_05ac_dfd5, 0x05fc_536d_8802_38b1, signBit: true)
        let order8_2a = fromLimbs(0x4fd8_4d3d_706a_17c7, 0x0f67_100d_760b_3cba, 0xc6cc_392c_fa53_202a, 0x7a03_ac92_77fd_c74e)
        let order8_2b = fromLimbs(0x4fd8_4d3d_706a_17c7, 0x0f67_100d_760b_3cba, 0xc6cc_392c_fa53_202a, 0x7a03_ac92_77fd_c74e, signBit: true)

        // (A = I, R = I, S = 0)
        let zeroSig = identityPt + [UInt8](repeating: 0, count: 32)
        #expect(!P2pCrypto.verifyEd25519Strict(publicKey: identityPt, message: msg, signature: zeroSig))

        let badPoints = [
            identityPt, identityNegZero, order4A, order4B,
            pMinus1, pMinus1NegZero, pExact, pPlus1,
            order8_1a, order8_1b, order8_2a, order8_2b,
        ]
        for pt in badPoints {
            #expect(!P2pCrypto.isStrictEd25519Point(pt[0..<32]))
            #expect(!P2pCrypto.verifyEd25519Strict(publicKey: pt, message: msg, signature: goodSig))
            let sigWithBadR = pt + Array(goodSig[32..<64])
            #expect(!P2pCrypto.verifyEd25519Strict(publicKey: id.publicKey, message: msg, signature: sigWithBadR))
        }

        // S = L and S = L + 1
        let scalarL = fromLimbs(0x5812_631a_5cf5_d3ed, 0x14de_f9de_a2f7_9cd6, 0, 0x1000_0000_0000_0000)
        let scalarLPlus1 = fromLimbs(0x5812_631a_5cf5_d3ee, 0x14de_f9de_a2f7_9cd6, 0, 0x1000_0000_0000_0000)
        #expect(!P2pCrypto.verifyEd25519Strict(publicKey: id.publicKey, message: msg, signature: Array(goodSig[0..<32]) + scalarL))
        #expect(!P2pCrypto.verifyEd25519Strict(publicKey: id.publicKey, message: msg, signature: Array(goodSig[0..<32]) + scalarLPlus1))

        // Auth & pair_publish preimage lengths
        #expect(try P2pCrypto.buildAuthMessage(nonce: [UInt8](repeating: 1, count: 32)).count == 53)
        #expect(try P2pCrypto.buildPairPublishMessage(seq: 7, status: .open, hostPub: id.publicKey).count == 63)
    }

    @Test("Codec: TLV, poll batch, EnrollReq/EnrollResp bounds, and PathInfo")
    func codecTests() throws {
        let tlv = try P2pCodec.encodeConnConfig(ConnConfig(
            protocolName: "opencode-http/1",
            maxStreamRxBytes: 1024,
            manualRxCredit: true,
            idleTimeoutMs: 5000
        ))
        #expect(tlv.first == 4)
        #expect(throws: P2pError.self) {
            _ = try P2pCodec.encodeConnConfig(ConnConfig(protocolName: "bad proto"))
        }

        // Poll batch: sendUdp v4 + frame + closed
        var batch = [UInt8]()
        func pushRecord(kind: UInt8, sid: UInt16, payload: [UInt8]) {
            batch.append(kind)
            batch.append(UInt8(sid & 0xff)); batch.append(UInt8(sid >> 8))
            let len = UInt32(payload.count)
            batch.append(UInt8(len & 0xff)); batch.append(UInt8((len >> 8) & 0xff))
            batch.append(UInt8((len >> 16) & 0xff)); batch.append(UInt8((len >> 24) & 0xff))
            batch.append(contentsOf: payload)
        }
        pushRecord(kind: 1, sid: 0, payload: [4, 10, 0, 0, 1, 0x1f, 0x90, 0, 0xaa, 0xbb])
        pushRecord(kind: 5, sid: 3, payload: [1, 2, 3])
        pushRecord(kind: 7, sid: 0, payload: [9, 0]) // revoked, not retryable
        let actions = try P2pCodec.decodePollBatch(batch)
        #expect(actions == [
            .sendUdp(to: .v4(ip: [10, 0, 0, 1], port: 8080), data: [0xaa, 0xbb]),
            .frame(streamID: 3, data: [1, 2, 3]),
            .closed(reason: .revoked, retryable: false),
        ])

        // EnrollResp trailing bytes & invalid UTF-8 rejected
        var resp = [UInt8](repeating: 0x33, count: 32)
        resp += [0, 2, 0x64, 0x31] // device_id "d1"
        resp += [0, 0] // assigned_name ""
        resp += [0, 0] // 0 relays
        let r0 = try P2pCodec.decodeEnrollResp(resp)
        #expect(r0.serverName == nil && r0.ext == nil)

        var withOne = resp + [0, 3, 0x62, 0x6f, 0x78] // server_name "box"
        let r1 = try P2pCodec.decodeEnrollResp(withOne)
        #expect(r1.serverName == "box" && r1.ext == nil)

        withOne += [0, 1, 0xff] // ext [0xff]
        let r2 = try P2pCodec.decodeEnrollResp(withOne)
        #expect(r2.ext == [0xff])

        #expect(throws: P2pError.self) {
            _ = try P2pCodec.decodeEnrollResp(withOne + [0x00])
        }

        var badUTF8 = [UInt8](repeating: 0x33, count: 32)
        badUTF8 += [0, 2, 0xc0, 0xaf, 0, 0, 0, 0] // overlong UTF-8
        #expect(throws: P2pError.self) {
            _ = try P2pCodec.decodeEnrollResp(badUTF8)
        }

        // EnrollReq empty role rejected
        #expect(throws: P2pError.self) {
            _ = try P2pCodec.encodeEnrollReq(ed25519Pub: [UInt8](repeating: 0, count: 32), role: "", name: "", platform: "")
        }

        // PathInfo
        var desc = [UInt8](repeating: 0, count: 29)
        desc[0] = 2 // directV4
        desc[1] = 3 // connected
        desc[2] = 42
        #expect(P2pCodec.decodePathInfo(desc) == PathInfo(mode: .directV4, phase: .connected, rttMs: 42))
    }

    @Test("STUN binding request/response and local matching")
    func stunTests() {
        let tx: [UInt8] = Array(0..<12)
        let req = P2pStun.buildBindingRequest(txID: tx)
        #expect(req.count == 20)
        #expect(Array(req[0..<2]) == [0x00, 0x01])
        #expect(Array(req[4..<8]) == [0x21, 0x12, 0xa4, 0x42])

        // XOR-MAPPED-ADDRESS for 203.0.113.5:12345
        let port: UInt16 = 12345 ^ 0x2112
        let ip: UInt32 = 0xcb00_7105 ^ 0x2112_a442
        var resp: [UInt8] = [0x01, 0x01, 0x00, 0x0c, 0x21, 0x12, 0xa4, 0x42] + tx
        resp += [0x00, 0x20, 0x00, 0x08, 0x00, 0x01, UInt8(port >> 8), UInt8(port & 0xff)]
        resp += [UInt8((ip >> 24) & 0xff), UInt8((ip >> 16) & 0xff), UInt8((ip >> 8) & 0xff), UInt8(ip & 0xff)]
        #expect(P2pStun.parseBindingResponse(resp, expectedTxID: tx) == StunMappedV4(ip: [203, 0, 113, 5], port: 12345))
        #expect(P2pStun.parseBindingResponse(resp, expectedTxID: [UInt8](repeating: 9, count: 12)) == nil)

        let ifaces = [[192, 168, 1, 10], [127, 0, 0, 1]] as [[UInt8]]
        #expect(P2pStun.matchLocalV4(ifaces: ifaces, remote: [127, 0, 0, 1]) == [127, 0, 0, 1])
        #expect(P2pStun.matchLocalV4(ifaces: ifaces, remote: [8, 8, 8, 8]) == [192, 168, 1, 10])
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
        var body = Data()
        try P2pHTTP1.perform(
            request: req, virtualHost: vhost, over: s1, readTimeout: 2,
            onResponse: { status = $0.statusCode },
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
        #expect(String(data: body, encoding: .utf8) == "hello")

        // Incremental chunked SSE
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

        // 204 & HEAD return immediately without reading body
        let s3 = MemoryStream()
        s3.pushInbound(Array("HTTP/1.1 204 No Content\r\n\r\n".utf8))
        var got204 = 0
        try P2pHTTP1.readResponse(method: "DELETE", from: s3, readTimeout: 2, onResponse: { got204 = $0.statusCode }, onData: { _ in Issue.record("unexpected body") })
        #expect(got204 == 204)

        let s4 = MemoryStream()
        s4.pushInbound(Array("HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n".utf8))
        try P2pHTTP1.readResponse(method: "HEAD", from: s4, readTimeout: 2, onResponse: { #expect($0.statusCode == 200) }, onData: { _ in Issue.record("unexpected HEAD body") })

        // EOF-delimited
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

        // Wrong token rejected with 403 and stream never opened.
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
        let peerPub = try P2pCrypto.ed25519PublicKey(seed: [UInt8](repeating: 0x22, count: 32))
        let peerHex = P2pCrypto.hexEncode(peerPub)

        #expect(pool.relays(forServerPubHex: peerHex) == nil)
        let target = P2pTarget(serverPub: peerPub, relays: [P2pConstants.defaultRelayURL], clientSeed: seed)
        #expect(throws: P2pError.connectFailed("unregistered p2p peer")) {
            _ = try pool.openHTTPStream(target: target, timeout: 0.2)
        }

        // Invalid hex is ignored.
        pool.registerRelays(serverPubHex: "not-hex", relays: ["wss://relay.example/ws"])
        #expect(pool.relays(forServerPubHex: "not-hex") == nil)

        // Explicitly registering with empty relays allows the default relay without clobbering custom ones.
        pool.registerRelays(serverPubHex: peerHex, relays: ["wss://custom.example/ws"])
        pool.registerRelays(serverPubHex: peerHex, relays: [])
        #expect(pool.relays(forServerPubHex: peerHex) == ["wss://custom.example/ws"])

        let otherPub = try P2pCrypto.ed25519PublicKey(seed: [UInt8](repeating: 0x33, count: 32))
        let otherHex = P2pCrypto.hexEncode(otherPub)
        pool.registerRelays(serverPubHex: otherHex, relays: [])
        #expect(pool.relays(forServerPubHex: otherHex) == [P2pConstants.defaultRelayURL])
    }

    @Test("P2pStream.writeAll flushes per frame so uploads > 4 MB do not deadlock")
    func streamWriteAllFlushesPerFrame() throws {
        let shared = StreamShared()
        let cmdQueue = try CommandQueue()
        defer { cmdQueue.close() }
        let stopped = AtomicFlag(false)
        let unusable = AtomicFlag(false)
        let inner = EndpointInner(queue: cmdQueue, publicKey: [UInt8](repeating: 0, count: 32), stopped: stopped, unusable: unusable)
        let closed = AtomicFlag(false)
        let life = ConnLifetime(connID: 1, closed: closed, queue: cmdQueue, endpoint: inner)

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
        // Test the sanitizers directly since Foundation's URLRequest may drop CRLF values on setValue.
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

    @Test("P2pSignalClient validates ws/wss URLs and does not escape slashes in JSON")
    func signalURLValidationAndJSON() {
        #expect(P2pSignalClient.validatedWebSocketURL("wss://p2p.anoma.ly/ws") != nil)
        #expect(P2pSignalClient.validatedWebSocketURL("ws://127.0.0.1:8080/ws") != nil)
        #expect(P2pSignalClient.validatedWebSocketURL("https://p2p.anoma.ly/ws") == nil)
        #expect(P2pSignalClient.validatedWebSocketURL("http://127.0.0.1:8080/ws") == nil)
        #expect(P2pSignalClient.validatedWebSocketURL("file:///etc/passwd") == nil)
        #expect(P2pSignalClient.validatedWebSocketURL("wss://") == nil)
        #expect(P2pSignalClient.validatedWebSocketURL("not a url") == nil)

        let encoded = P2pSignalClient.encodeJSON(["protocol": "opencode-http/1"])
        #expect(encoded == #"{"protocol":"opencode-http/1"}"#)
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
