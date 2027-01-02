import BloodP2P
import Darwin
import Foundation

/// Thin wrapper around the statically linked `libblood_p2p` C ABI (`BP_VERSION = 0x0002_0100`).
public enum P2pFFI {
    public static let noDeadline: UInt64 = UInt64.max
    public static let ok: Int32 = 0
    public static let errBufTooSmall: Int32 = -2
    public static let errFull: Int32 = -4
    public static let errWouldBlock: Int32 = -5
    public static let errClosed: Int32 = -6

    public static let candHost: UInt8 = 0
    public static let candSrflx: UInt8 = 1

    private static let threadKey: pthread_key_t = {
        var key = pthread_key_t()
        pthread_key_create(&key) { _ in
            blood_p2p_thread_leave()
        }
        return key
    }()

    private static let monoStartNs: UInt64 = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)

    /// Registers the calling OS thread with the Blood runtime once; automatically calls
    /// `blood_p2p_thread_leave()` when the thread exits.
    @inline(__always)
    public static func ensureThreadEntered() {
        if pthread_getspecific(threadKey) == nil {
            _ = blood_p2p_thread_enter()
            let marker = UnsafeMutableRawPointer(bitPattern: 1)
            pthread_setspecific(threadKey, marker)
        }
    }

    /// Monotonic nanoseconds starting at `1_000_000_000` (matching `opencode-p2p`).
    public static func nowMonoNs() -> UInt64 {
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        let elapsed = now >= monoStartNs ? (now - monoStartNs) : 0
        let (sum, overflow) = UInt64(1_000_000_000).addingReportingOverflow(elapsed)
        return overflow ? UInt64.max : sum
    }

    public static func nowUnixSecs() -> UInt64 {
        let t = Date().timeIntervalSince1970
        return t > 0 ? UInt64(t) : 0
    }

    public static func version() -> UInt32 {
        ensureThreadEntered()
        return bp_version()
    }

    public static func verifyABI() throws {
        let got = version()
        guard got == P2pConstants.bpVersion else {
            throw P2pError.abiMismatch(expected: P2pConstants.bpVersion, got: got)
        }
    }

    public static func isAvailable() -> Bool {
        version() == P2pConstants.bpVersion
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

    public static func engineNew(maxConns: UInt32) -> UInt64 {
        ensureThreadEntered()
        return bp_engine_new(maxConns)
    }

    @discardableResult
    public static func engineFree(_ engine: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_engine_free(engine)
    }

    /// Creates a new connection using `seed64 = clientSeed[32] || random[32]`.
    /// Callers must wipe `seed64` immediately after this call returns.
    public static func connNewEx(
        engine: UInt64,
        isInitiator: Bool,
        rawDC: Bool,
        seed64: [UInt8],
        expectedPeerKey: [UInt8],
        cfgTLV: [UInt8],
        nowSecs: UInt64,
        nowNs: UInt64
    ) -> UInt64 {
        ensureThreadEntered()
        return withInBytes(seed64) { sp, sl in
            withInBytes(expectedPeerKey) { kp, kl in
                withInBytes(cfgTLV) { cp, cl in
                    bp_conn_new_ex(
                        engine,
                        isInitiator ? 1 : 0,
                        rawDC ? 1 : 0,
                        sp, sl,
                        kp, kl,
                        cp, cl,
                        nowSecs,
                        nowNs
                    )
                }
            }
        }
    }

    @discardableResult
    public static func connFree(engine: UInt64, conn: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_conn_free(engine, conn)
    }

    @discardableResult
    public static func connAddCandidateEx(
        engine: UInt64,
        conn: UInt64,
        ip: [UInt8],
        port: UInt16,
        kind: UInt8,
        relIP: [UInt8],
        relPort: UInt16,
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return withInBytes(ip) { ipp, ipl in
            withInBytes(relIP) { rp, rl in
                bp_conn_add_candidate_ex(engine, conn, ipp, ipl, port, kind, rp, rl, relPort, nowNs)
            }
        }
    }

    public static func connCreateOffer(
        engine: UInt64,
        conn: UInt64,
        nowNs: UInt64,
        out: inout [UInt8]
    ) -> Int32 {
        ensureThreadEntered()
        return withOutBytes(&out) { op, ol in
            bp_conn_create_offer(engine, conn, nowNs, op, ol)
        }
    }

    public static func connOnOffer(
        engine: UInt64,
        conn: UInt64,
        sdp: [UInt8],
        nowNs: UInt64,
        out: inout [UInt8]
    ) -> Int32 {
        ensureThreadEntered()
        return withInBytes(sdp) { sp, sl in
            withOutBytes(&out) { op, ol in
                bp_conn_on_offer(engine, conn, sp, sl, nowNs, op, ol)
            }
        }
    }

    @discardableResult
    public static func connOnAnswer(engine: UInt64, conn: UInt64, sdp: [UInt8], nowNs: UInt64) -> Int32 {
        ensureThreadEntered()
        return withInBytes(sdp) { sp, sl in
            bp_conn_on_answer(engine, conn, sp, sl, nowNs)
        }
    }

    @discardableResult
    public static func connOnRemoteCandidate(
        engine: UInt64,
        conn: UInt64,
        candidate: [UInt8],
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return withInBytes(candidate) { cp, cl in
            bp_conn_on_remote_candidate(engine, conn, cp, cl, nowNs)
        }
    }

    public static func connOnNetworkChange(
        engine: UInt64,
        conn: UInt64,
        ufrag: [UInt8],
        pwd: [UInt8],
        tie: UInt64,
        nowNs: UInt64,
        out: inout [UInt8]
    ) -> Int32 {
        ensureThreadEntered()
        return withInBytes(ufrag) { up, ul in
            withInBytes(pwd) { pp, pl in
                withOutBytes(&out) { op, ol in
                    bp_conn_on_network_change(engine, conn, up, ul, pp, pl, tie, nowNs, op, ol)
                }
            }
        }
    }

    @discardableResult
    public static func connSetRelayReady(engine: UInt64, conn: UInt64, ready: Bool, nowNs: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_conn_set_relay_ready(engine, conn, ready ? 1 : 0, nowNs)
    }

    @discardableResult
    public static func connOnUdpV4(
        engine: UInt64,
        conn: UInt64,
        localIP: UInt32,
        localPort: UInt16,
        remoteIP: UInt32,
        remotePort: UInt16,
        data: ArraySlice<UInt8>,
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return withInSlice(data) { dp, dl in
            bp_conn_on_udp_v4(engine, conn, localIP, localPort, remoteIP, remotePort, dp, dl, nowNs)
        }
    }

    @discardableResult
    public static func connOnUdpV6(
        engine: UInt64,
        conn: UInt64,
        localIP: [UInt8],
        localPort: UInt16,
        remoteIP: [UInt8],
        remotePort: UInt16,
        data: ArraySlice<UInt8>,
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return withInBytes(localIP) { lp, ll in
            withInBytes(remoteIP) { rp, rl in
                withInSlice(data) { dp, dl in
                    bp_conn_on_udp_v6(engine, conn, lp, ll, localPort, rp, rl, remotePort, dp, dl, nowNs)
                }
            }
        }
    }

    @discardableResult
    public static func connOnRelay(engine: UInt64, conn: UInt64, data: [UInt8], nowNs: UInt64) -> Int32 {
        ensureThreadEntered()
        return withInBytes(data) { dp, dl in
            bp_conn_on_relay(engine, conn, dp, dl, nowNs)
        }
    }

    public static func connOpenStream(engine: UInt64, conn: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_conn_open_stream(engine, conn)
    }

    @discardableResult
    public static func connCloseStream(engine: UInt64, conn: UInt64, streamID: UInt16, nowNs: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_conn_close_stream(engine, conn, streamID, nowNs)
    }

    @discardableResult
    public static func connResetStream(
        engine: UInt64,
        conn: UInt64,
        streamID: UInt16,
        code: UInt16,
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return bp_conn_reset_stream(engine, conn, streamID, code, nowNs)
    }

    @discardableResult
    public static func connStreamRxConsumed(
        engine: UInt64,
        conn: UInt64,
        streamID: UInt16,
        bytes: UInt64,
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return bp_conn_stream_rx_consumed(engine, conn, streamID, bytes, nowNs)
    }

    public static func connSend(
        engine: UInt64,
        conn: UInt64,
        streamID: UInt16,
        data: [UInt8],
        nowNs: UInt64
    ) -> Int32 {
        ensureThreadEntered()
        return withInBytes(data) { dp, dl in
            bp_conn_send(engine, conn, streamID, dp, dl, nowNs)
        }
    }

    public static func connPollBatch(engine: UInt64, conn: UInt64, out: inout [UInt8]) -> Int32 {
        ensureThreadEntered()
        return withOutBytes(&out) { op, ol in
            bp_conn_poll_batch(engine, conn, op, ol)
        }
    }

    @discardableResult
    public static func connOnTimer(engine: UInt64, conn: UInt64, nowNs: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_conn_on_timer(engine, conn, nowNs)
    }

    public static func connNextDeadlineNs(engine: UInt64, conn: UInt64) -> UInt64 {
        ensureThreadEntered()
        return bp_conn_next_deadline_ns(engine, conn)
    }

    @discardableResult
    public static func connClose(engine: UInt64, conn: UInt64, nowNs: UInt64) -> Int32 {
        ensureThreadEntered()
        return bp_conn_close(engine, conn, nowNs)
    }

    @discardableResult
    public static func connAbort(engine: UInt64, conn: UInt64, reason: UInt8) -> Int32 {
        ensureThreadEntered()
        return bp_conn_abort(engine, conn, reason)
    }

    public static func connDescribe(engine: UInt64, conn: UInt64, out: inout [UInt8]) -> Int32 {
        ensureThreadEntered()
        return withOutBytes(&out) { op, ol in
            bp_conn_describe(engine, conn, op, ol)
        }
    }
}
