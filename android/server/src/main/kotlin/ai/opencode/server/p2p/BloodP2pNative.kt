package ai.opencode.server.p2p

import ai.opencode.core.log.AppLog

internal object BloodP2pNative {
    const val BP_NO_DEADLINE: ULong = ULong.MAX_VALUE
    const val BP_OK: Int = 0
    /** Returned by `bp_pair_record_verify` when valid (never `0`, so a trap cannot look valid). */
    const val BP_VALID: Int = 1
    /** Returned by `bp_ep_connect` when an existing connected session is reused. */
    const val BP_EP_ALREADY_CONNECTED: Int = 1

    const val BP_ERR_INVALID: Int = -1
    const val BP_ERR_BUF_TOO_SMALL: Int = -2
    const val BP_ERR_FULL: Int = -4
    const val BP_ERR_WOULD_BLOCK: Int = -5
    const val BP_ERR_CLOSED: Int = -6
    const val BP_ERR_BAD_STATE: Int = -7
    const val BP_ERR_INVALID_FORMAT: Int = -8
    const val BP_ERR_INTERNAL: Int = -10
    const val BP_ERR_NOT_FOUND: Int = -11

    const val IDENTITY_LEN: Int = 64
    const val PAIR_TOKEN_LEN: Int = 16
    const val PAIR_KEYS_LEN: Int = 96
    const val PAIR_JOINER_START_MAX_LEN: Int = 16_809
    const val PAIR_ENROLL_RESP_MAX_LEN: Int = 13_741

    private val loadError: P2pError? by lazy {
        try {
            // Load the vendored cdylib first so the JNI shim's dlopen resolves its SONAME.
            System.loadLibrary("blood_p2p-android-arm64")
            System.loadLibrary("blood_p2p_jni")
            val version = nativeInit()
            when {
                version < 0 -> {
                    AppLog.network.notice { "blood-p2p native init failed: code=$version" }
                    P2pError.LibraryUnavailable("blood-p2p native init failed ($version)")
                }
                version != BP_VERSION -> {
                    AppLog.network.notice { "blood-p2p ABI mismatch: got=0x${version.toString(16)}" }
                    P2pError.AbiMismatch(BP_VERSION, version)
                }
                else -> null
            }
        } catch (_: UnsatisfiedLinkError) {
            P2pError.LibraryUnavailable("blood-p2p native library unavailable")
        } catch (_: SecurityException) {
            P2pError.LibraryUnavailable("blood-p2p native library blocked")
        }
    }

    val isAvailable: Boolean get() = loadError == null

    fun ensureLoaded() {
        loadError?.let { throw it }
    }

    /** Derives `(publicKey, peerId)` (32 bytes each) from a 32-byte Ed25519 seed via `bp_ep_identity`. */
    fun deriveIdentity(seed: ByteArray): Pair<ByteArray, ByteArray> {
        if (seed.size != 32) throw P2pError.InvalidArgument("invalid Ed25519 seed length")
        ensureLoaded()
        val randSeed = P2pCrypto.randomBytes(32)
        val ep = try {
            epNew(seed, randSeed, ByteArray(0), System.currentTimeMillis() / 1000L, 1_000_000_000L)
        } finally {
            P2pCrypto.wipeBytes(randSeed)
        }
        if (ep == 0L) throw P2pError.InvalidArgument("bp_ep_new failed for identity seed")
        try {
            val out = ByteArray(IDENTITY_LEN)
            val rc = epIdentity(ep, out)
            if (rc != IDENTITY_LEN) throw P2pError.ConnectFailed("bp_ep_identity failed ($rc)")
            return out.copyOfRange(0, 32) to out.copyOfRange(32, 64)
        } finally {
            epFree(ep)
        }
    }

    @JvmStatic private external fun nativeInit(): Int
    @JvmStatic external fun lastTrapCode(): Int

    @JvmStatic external fun epNew(seed: ByteArray, randSeed: ByteArray, cfgTlv: ByteArray, nowSecs: Long, nowNs: Long): Long
    @JvmStatic external fun epFree(ep: Long): Int
    @JvmStatic external fun epIdentity(ep: Long, out: ByteArray): Int
    @JvmStatic external fun epReseed(ep: Long, entropy: ByteArray): Int
    @JvmStatic external fun epSetRelays(ep: Long, urls: ByteArray, nowNs: Long): Int
    @JvmStatic external fun epSetLocalAddrs(ep: Long, addrs: ByteArray, stunAddr: ByteArray, nowNs: Long): Int
    @JvmStatic external fun epRefreshNetwork(ep: Long, reconnectRelay: Boolean, nowNs: Long): Int
    @JvmStatic external fun epOnUdp(ep: Long, fromAddr: ByteArray, data: ByteArray, dataLen: Int, nowNs: Long): Int
    @JvmStatic external fun epOnWsOpen(ep: Long, relayIdx: Int, nowNs: Long): Int
    @JvmStatic external fun epOnWsText(ep: Long, relayIdx: Int, text: ByteArray, nowNs: Long): Int
    @JvmStatic external fun epOnWsBin(ep: Long, relayIdx: Int, data: ByteArray, nowNs: Long): Int
    @JvmStatic external fun epOnWsClosed(ep: Long, relayIdx: Int, code: Int, reason: ByteArray, nowNs: Long): Int
    @JvmStatic external fun epConnect(
        ep: Long,
        peerId: ByteArray,
        protocol: ByteArray,
        expectedPeerId: ByteArray,
        cfgTlv: ByteArray,
        timeoutMs: Long,
        nowSecs: Long,
        nowNs: Long,
        outConnId: ByteArray,
    ): Int
    @JvmStatic external fun epDisconnect(ep: Long, connId: Long, reasonCode: Int, abort: Boolean, nowNs: Long): Int
    @JvmStatic external fun epConnDescribe(ep: Long, connId: Long, out: ByteArray): Int
    @JvmStatic external fun epStreamOpen(ep: Long, connId: Long): Int
    @JvmStatic external fun epStreamSend(ep: Long, connId: Long, streamId: Int, data: ByteArray, nowNs: Long): Int
    @JvmStatic external fun epStreamClose(ep: Long, connId: Long, streamId: Int, nowNs: Long): Int
    @JvmStatic external fun epStreamReset(ep: Long, connId: Long, streamId: Int, code: Int, nowNs: Long): Int
    @JvmStatic external fun epStreamCredit(ep: Long, connId: Long, streamId: Int, bytes: Long, nowNs: Long): Int
    @JvmStatic external fun epPairLookup(ep: Long, lookupId: ByteArray, timeoutMs: Long, nowNs: Long, outOpId: ByteArray): Int
    @JvmStatic external fun epPairStart(
        ep: Long,
        token: ByteArray,
        role: ByteArray,
        name: ByteArray,
        platform: ByteArray,
        timeoutMs: Long,
        nowSecs: Long,
        nowNs: Long,
        outOpId: ByteArray,
    ): Int
    @JvmStatic external fun epPairCancel(ep: Long, opId: Long, nowNs: Long): Int
    @JvmStatic external fun epTick(ep: Long, nowNs: Long): Int
    @JvmStatic external fun epPoll(ep: Long, out: ByteArray): Int
    @JvmStatic external fun epNextDeadlineNs(ep: Long): Long

    @JvmStatic external fun pairTokenParse(input: ByteArray, out: ByteArray): Int
    @JvmStatic external fun pairTokenDerive(token: ByteArray, out: ByteArray): Int
    @JvmStatic external fun pairRecordVerify(
        sigAlg: Int,
        lookupPub: ByteArray,
        seq: Long,
        status: Int,
        hostPeerId: ByteArray,
        sig: ByteArray,
    ): Int
    @JvmStatic external fun pairJoinerStart(
        keys: ByteArray,
        clientSeed: ByteArray,
        role: ByteArray,
        name: ByteArray,
        platform: ByteArray,
        rand64: ByteArray,
        out: ByteArray,
    ): Int
    @JvmStatic external fun pairJoinerFinish(
        joiner: Long,
        respFrame: ByteArray,
        expectedHostPeerId: ByteArray,
        out: ByteArray,
    ): Int
    @JvmStatic external fun pairJoinerFree(joiner: Long): Int
}
