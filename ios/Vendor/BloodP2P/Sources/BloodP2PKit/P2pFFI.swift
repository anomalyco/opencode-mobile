import BloodP2P
import Darwin
import Foundation

/// Thin wrapper around the statically linked `libblood_p2p` C ABI (`BP_VERSION = 0x0003_0100`).
public enum P2pFFI {
    public static let noDeadline: UInt64 = UInt64.max
    public static let ok: Int32 = 0
    /// Returned by `bp_pair_record_verify` when valid (never `0`, so a trap cannot look valid).
    public static let valid: Int32 = 1
    /// Returned by `bp_ep_connect` when an existing connected session is reused.
    public static let alreadyConnected: Int32 = 1

    public static let errInvalid: Int32 = -1
    public static let errBufTooSmall: Int32 = -2
    public static let errBusy: Int32 = -3
    public static let errFull: Int32 = -4
    public static let errWouldBlock: Int32 = -5
    public static let errClosed: Int32 = -6
    public static let errBadState: Int32 = -7
    public static let errInvalidFormat: Int32 = -8
    public static let errOverflow: Int32 = -9
    public static let errInternal: Int32 = -10
    public static let errNotFound: Int32 = -11
    public static let errAuth: Int32 = -12
    public static let errIdentity: Int32 = -13

    public static let identityLen = 64
    public static let pairTokenLen = 16
    public static let pairKeysLen = 96
    public static let pairJoinerStartMaxLen = 16_809
    public static let pairEnrollRespMaxLen = 13_741

    private static let threadKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { _ in
            blood_p2p_thread_leave()
        }
        return key
    }()

    private static let monoStartNs: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC)

    /// Registers the calling OS thread with the Blood runtime once; automatically calls
    /// `blood_p2p_thread_leave()` when the thread exits. Returns `false` if registration failed.
    @inline(__always)
    @discardableResult
    public static func ensureThreadEntered() -> Bool {
        if pthread_getspecific(threadKey) != nil { return true }
        guard blood_p2p_thread_enter() == 0 else { return false }
        let marker = UnsafeMutableRawPointer(bitPattern: 1)
        pthread_setspecific(threadKey, marker)
        return true
    }

    /// Returns the calling thread's last Blood runtime trap code (`0` when no trap occurred).
    @inline(__always)
    public static func lastTrapCode() -> Int32 {
        blood_p2p_last_trap_code()
    }

    /// Native Blood exports return `0` on a runtime trap, which collides with `BP_OK` (`0`).
    @inline(__always)
    private static func guardTrap(_ rc: Int32) -> Int32 {
        if blood_p2p_last_trap_code() != 0 { return errInternal }
        return rc
    }

    /// Monotonic nanoseconds starting at `1_000_000_000` (matching `opencode-p2p`).
    public static func nowMonoNs() -> UInt64 {
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        let elapsed = now >= monoStartNs ? (now - monoStartNs) : 0
        let (sum, overflow) = UInt64(1_000_000_000).addingReportingOverflow(elapsed)
        return overflow ? UInt64.max : sum
    }

    public static func nowUnixSecs() -> UInt64 {
        let t = Date().timeIntervalSince1970
        return t > 0 ? UInt64(t) : 0
    }

    public static func version() -> UInt32 {
        guard ensureThreadEntered() else { return 0 }
        let v = bp_version()
        return blood_p2p_last_trap_code() == 0 ? v : 0
    }

    public static func verifyABI() throws {
        guard ensureThreadEntered() else {
            throw P2pError.libraryUnavailable("blood_p2p_thread_enter failed")
        }
        let got = version()
        guard got == P2pConstants.bpVersion else {
            throw P2pError.abiMismatch(expected: P2pConstants.bpVersion, got: got)
        }
    }

    public static func isAvailable() -> Bool {
        version() == P2pConstants.bpVersion
    }

    /// Derives `(publicKey, peerID)` (each 32 bytes) from a 32-byte Ed25519 seed via `bp_ep_identity`.
    public static func deriveIdentity(seed: [UInt8]) throws -> (publicKey: [UInt8], peerID: [UInt8]) {
        guard seed.count == 32 else {
            throw P2pError.invalidArgument("invalid Ed25519 seed length")
        }
        try verifyABI()
        var randSeed = try P2pCrypto.randomBytes(count: 32)
        defer { P2pCrypto.wipeBytes(&randSeed) }
        let ep = epNew(ed25519Seed: seed, randSeed: randSeed, cfgTLV: [], nowSecs: nowUnixSecs(), nowNs: nowMonoNs())
        guard ep != 0 else {
            throw P2pError.invalidArgument("bp_ep_new failed for identity seed")
        }
        defer { _ = epFree(ep) }
        var out = [UInt8](repeating: 0, count: identityLen)
        let rc = epIdentity(ep, out: &out)
        guard rc == Int32(identityLen) else {
            throw P2pError.connectFailed("bp_ep_identity failed (\(rc))")
        }
        return (Array(out[0..<32]), Array(out[32..<64]))
    }

    @inline(__always)
    private static func withInBytes<R>(
        _ bytes: [UInt8],
        _ body: (UnsafePointer<UInt8>?, Int) -> R
    ) -> R {
        if bytes.isEmpty { return body(nil, 0) }
        return bytes.withUnsafeBufferPointer { body($0.baseAddress, $0.count) }
    }

    @inline(__always)
    private static func withInSlice<R>(
        _ bytes: ArraySlice<UInt8>,
        _ body: (UnsafePointer<UInt8>?, Int) -> R
    ) -> R {
        if bytes.isEmpty { return body(nil, 0) }
        return bytes.withUnsafeBufferPointer { body($0.baseAddress, $0.count) }
    }

    @inline(__always)
    private static func withOutBytes<R>(
        _ bytes: inout [UInt8],
        _ body: (UnsafeMutablePointer<UInt8>?, Int) -> R
    ) -> R {
        if bytes.isEmpty { return body(nil, 0) }
        return bytes.withUnsafeMutableBufferPointer { body($0.baseAddress, $0.count) }
    }

    // MARK: - bp_ep_* (sans-I/O endpoint)

    public static func epNew(
        ed25519Seed: [UInt8],
        randSeed: [UInt8],
        cfgTLV: [UInt8],
        nowSecs: UInt64,
        nowNs: UInt64
    ) -> UInt64 {
        guard ensureThreadEntered() else { return 0 }
        let h = withInBytes(ed25519Seed) { sp, sl in
            withInBytes(randSeed) { rp, rl in
                withInBytes(cfgTLV) { cp, cl in
                    bp_ep_new(sp, sl, rp, rl, cp, cl, nowSecs, nowNs)
                }
            }
        }
        return blood_p2p_last_trap_code() == 0 ? h : 0
    }

    @discardableResult
    public static func epFree(_ ep: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_free(ep))
    }

    public static func epIdentity(_ ep: UInt64, out: inout [UInt8]) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withOutBytes(&out) { op, ol in bp_ep_identity(ep, op, ol) })
    }

    @discardableResult
    public static func epReseed(_ ep: UInt64, entropy: [UInt8]) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(entropy) { p, l in bp_ep_reseed(ep, p, l) })
    }

    @discardableResult
    public static func epSetRelays(_ ep: UInt64, packedURLs: [UInt8], nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(packedURLs) { p, l in bp_ep_set_relays(ep, p, l, nowNs) })
    }

    @discardableResult
    public static func epSetLocalAddrs(_ ep: UInt64, addrs: [UInt8], stunAddr: [UInt8], nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(addrs) { ap, al in
            withInBytes(stunAddr) { sp, sl in
                bp_ep_set_local_addrs(ep, ap, al, sp, sl, nowNs)
            }
        })
    }

    @discardableResult
    public static func epRefreshNetwork(_ ep: UInt64, reconnectRelay: Bool, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_refresh_network(ep, reconnectRelay ? 1 : 0, nowNs))
    }

    @discardableResult
    public static func epOnUdp(_ ep: UInt64, fromAddr: [UInt8], data: ArraySlice<UInt8>, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(fromAddr) { fp, fl in
            withInSlice(data) { dp, dl in
                bp_ep_on_udp(ep, fp, fl, dp, dl, nowNs)
            }
        })
    }

    @discardableResult
    public static func epOnWsOpen(_ ep: UInt64, relayIdx: UInt32, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_on_ws_open(ep, relayIdx, nowNs))
    }

    @discardableResult
    public static func epOnWsText(_ ep: UInt64, relayIdx: UInt32, text: [UInt8], nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(text) { p, l in bp_ep_on_ws_text(ep, relayIdx, p, l, nowNs) })
    }

    @discardableResult
    public static func epOnWsBin(_ ep: UInt64, relayIdx: UInt32, data: [UInt8], nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(data) { p, l in bp_ep_on_ws_bin(ep, relayIdx, p, l, nowNs) })
    }

    @discardableResult
    public static func epOnWsClosed(
        _ ep: UInt64,
        relayIdx: UInt32,
        code: UInt16,
        reason: [UInt8],
        nowNs: UInt64
    ) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(reason) { p, l in bp_ep_on_ws_closed(ep, relayIdx, code, p, l, nowNs) })
    }

    public static func epConnect(
        _ ep: UInt64,
        peerID: [UInt8],
        protocolName: [UInt8],
        expectedPeerID: [UInt8] = [],
        cfgTLV: [UInt8] = [],
        timeoutMs: UInt64,
        nowSecs: UInt64,
        nowNs: UInt64
    ) -> (rc: Int32, connID: UInt64) {
        guard ensureThreadEntered() else { return (errInternal, 0) }
        var out = [UInt8](repeating: 0, count: 8)
        let rc = guardTrap(withInBytes(peerID) { pp, pl in
            withInBytes(protocolName) { prp, prl in
                withInBytes(expectedPeerID) { epPtr, epLen in
                    withInBytes(cfgTLV) { cp, cl in
                        withOutBytes(&out) { op, ol in
                            bp_ep_connect(ep, pp, pl, prp, prl, epPtr, epLen, cp, cl, timeoutMs, nowSecs, nowNs, op, ol)
                        }
                    }
                }
            }
        })
        guard rc == ok || rc == alreadyConnected else { return (rc, 0) }
        return (rc, P2pCodec.readU64LE(out, at: 0))
    }

    @discardableResult
    public static func epDisconnect(_ ep: UInt64, connID: UInt64, reasonCode: UInt8, abort: Bool, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_disconnect(ep, connID, reasonCode, abort ? 1 : 0, nowNs))
    }

    public static func epConnDescribe(_ ep: UInt64, connID: UInt64, out: inout [UInt8]) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withOutBytes(&out) { op, ol in bp_ep_conn_describe(ep, connID, op, ol) })
    }

    public static func epStreamOpen(_ ep: UInt64, connID: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_stream_open(ep, connID))
    }

    public static func epStreamSend(
        _ ep: UInt64,
        connID: UInt64,
        streamID: UInt16,
        data: [UInt8],
        nowNs: UInt64
    ) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(data) { p, l in bp_ep_stream_send(ep, connID, streamID, p, l, nowNs) })
    }

    @discardableResult
    public static func epStreamClose(_ ep: UInt64, connID: UInt64, streamID: UInt16, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_stream_close(ep, connID, streamID, nowNs))
    }

    @discardableResult
    public static func epStreamReset(_ ep: UInt64, connID: UInt64, streamID: UInt16, code: UInt16, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_stream_reset(ep, connID, streamID, code, nowNs))
    }

    @discardableResult
    public static func epStreamCredit(_ ep: UInt64, connID: UInt64, streamID: UInt16, bytes: UInt64, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_stream_credit(ep, connID, streamID, bytes, nowNs))
    }

    public static func epPairLookup(
        _ ep: UInt64,
        lookupID: [UInt8],
        timeoutMs: UInt64,
        nowNs: UInt64
    ) -> (rc: Int32, opID: UInt64) {
        guard ensureThreadEntered() else { return (errInternal, 0) }
        var out = [UInt8](repeating: 0, count: 8)
        let rc = guardTrap(withInBytes(lookupID) { lp, ll in
            withOutBytes(&out) { op, ol in
                bp_ep_pair_lookup(ep, lp, ll, timeoutMs, nowNs, op, ol)
            }
        })
        guard rc == ok else { return (rc, 0) }
        return (rc, P2pCodec.readU64LE(out, at: 0))
    }

    public static func epPairStart(
        _ ep: UInt64,
        token: [UInt8],
        role: [UInt8],
        name: [UInt8],
        platform: [UInt8],
        timeoutMs: UInt64,
        nowSecs: UInt64,
        nowNs: UInt64
    ) -> (rc: Int32, opID: UInt64) {
        guard ensureThreadEntered() else { return (errInternal, 0) }
        var out = [UInt8](repeating: 0, count: 8)
        let rc = guardTrap(withInBytes(token) { tp, tl in
            withInBytes(role) { rp, rl in
                withInBytes(name) { np, nl in
                    withInBytes(platform) { pp, pl in
                        withOutBytes(&out) { op, ol in
                            bp_ep_pair_start(ep, tp, tl, rp, rl, np, nl, pp, pl, timeoutMs, nowSecs, nowNs, op, ol)
                        }
                    }
                }
            }
        })
        guard rc == ok else { return (rc, 0) }
        return (rc, P2pCodec.readU64LE(out, at: 0))
    }

    @discardableResult
    public static func epPairCancel(_ ep: UInt64, opID: UInt64, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_pair_cancel(ep, opID, nowNs))
    }

    @discardableResult
    public static func epTick(_ ep: UInt64, nowNs: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_ep_tick(ep, nowNs))
    }

    public static func epPoll(_ ep: UInt64, out: inout [UInt8]) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withOutBytes(&out) { op, ol in bp_ep_poll(ep, op, ol) })
    }

    public static func epNextDeadlineNs(_ ep: UInt64) -> UInt64 {
        guard ensureThreadEntered() else { return noDeadline }
        let dl = bp_ep_next_deadline_ns(ep)
        return blood_p2p_last_trap_code() == 0 ? dl : noDeadline
    }

    // MARK: - bp_pair_* (opencode-pair-token/2)

    public static func pairTokenParse(_ input: [UInt8], out: inout [UInt8]) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(input) { ip, il in
            withOutBytes(&out) { op, ol in
                bp_pair_token_parse(ip, il, op, ol)
            }
        })
    }

    public static func pairTokenDerive(_ token: [UInt8], out: inout [UInt8]) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(token) { tp, tl in
            withOutBytes(&out) { op, ol in
                bp_pair_token_derive(tp, tl, op, ol)
            }
        })
    }

    /// Returns `true` strictly when `bp_pair_record_verify` returns `BP_VALID` (`1`) with no trap.
    public static func pairRecordVerify(
        sigAlg: UInt8,
        lookupPub: [UInt8],
        seq: UInt64,
        status: UInt8,
        hostPeerID: [UInt8],
        sig: [UInt8]
    ) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        let rc = withInBytes(lookupPub) { lp, ll in
            withInBytes(hostPeerID) { hp, hl in
                withInBytes(sig) { sp, sl in
                    bp_pair_record_verify(sigAlg, lp, ll, seq, status, hp, hl, sp, sl)
                }
            }
        }
        if blood_p2p_last_trap_code() != 0 || rc == 0 { return errInternal }
        return rc
    }

    public static func pairJoinerStart(
        keys: [UInt8],
        clientSeed: [UInt8],
        role: [UInt8],
        name: [UInt8],
        platform: [UInt8],
        rand64: [UInt8],
        out: inout [UInt8]
    ) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(keys) { kp, kl in
            withInBytes(clientSeed) { sp, sl in
                withInBytes(role) { rp, rl in
                    withInBytes(name) { np, nl in
                        withInBytes(platform) { pp, pl in
                            withInBytes(rand64) { r64p, r64l in
                                withOutBytes(&out) { op, ol in
                                    bp_pair_joiner_start(kp, kl, sp, sl, rp, rl, np, nl, pp, pl, r64p, r64l, op, ol)
                                }
                            }
                        }
                    }
                }
            }
        })
    }

    public static func pairJoinerFinish(
        joiner: UInt64,
        respFrame: [UInt8],
        expectedHostPeerID: [UInt8],
        out: inout [UInt8]
    ) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(withInBytes(respFrame) { rp, rl in
            withInBytes(expectedHostPeerID) { hp, hl in
                withOutBytes(&out) { op, ol in
                    bp_pair_joiner_finish(joiner, rp, rl, hp, hl, op, ol)
                }
            }
        })
    }

    @discardableResult
    public static func pairJoinerFree(_ joiner: UInt64) -> Int32 {
        guard ensureThreadEntered() else { return errInternal }
        return guardTrap(bp_pair_joiner_free(joiner))
    }
}
