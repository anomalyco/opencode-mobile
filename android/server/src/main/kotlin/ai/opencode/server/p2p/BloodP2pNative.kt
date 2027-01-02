package ai.opencode.server.p2p

import ai.opencode.core.log.AppLog

internal object BloodP2pNative {
    const val BP_NO_DEADLINE: ULong = ULong.MAX_VALUE
    const val BP_OK: Int = 0
    const val BP_ERR_BUF_TOO_SMALL: Int = -2
    const val BP_ERR_FULL: Int = -4
    const val BP_ERR_WOULD_BLOCK: Int = -5
    const val BP_ERR_CLOSED: Int = -6

    const val BP_CAND_HOST: Int = 0
    const val BP_CAND_SRFLX: Int = 1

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
        } catch (e: UnsatisfiedLinkError) {
            P2pError.LibraryUnavailable("blood-p2p native library unavailable")
        } catch (e: SecurityException) {
            P2pError.LibraryUnavailable("blood-p2p native library blocked")
        }
    }

    val isAvailable: Boolean get() = loadError == null

    fun ensureLoaded() {
        loadError?.let { throw it }
    }

    @JvmStatic
    private external fun nativeInit(): Int

    @JvmStatic
    external fun engineNew(maxConns: Int): Long

    @JvmStatic
    external fun engineFree(engine: Long): Int

    @JvmStatic
    external fun connNewEx(
        engine: Long,
        isInitiator: Boolean,
        rawDc: Boolean,
        seed: ByteArray,
        expectedPeerKey: ByteArray,
        cfgTlv: ByteArray,
        nowSecs: Long,
        nowNs: Long,
    ): Long

    @JvmStatic
    external fun connFree(engine: Long, conn: Long): Int

    @JvmStatic
    external fun connAddCandidateEx(
        engine: Long,
        conn: Long,
        ip: ByteArray,
        port: Int,
        kind: Int,
        relIp: ByteArray?,
        relPort: Int,
        nowNs: Long,
    ): Int

    @JvmStatic
    external fun connCreateOffer(engine: Long, conn: Long, nowNs: Long, out: ByteArray): Int

    @JvmStatic
    external fun connOnOffer(engine: Long, conn: Long, sdp: ByteArray, nowNs: Long, out: ByteArray): Int

    @JvmStatic
    external fun connOnAnswer(engine: Long, conn: Long, sdp: ByteArray, nowNs: Long): Int

    @JvmStatic
    external fun connOnRemoteCandidate(engine: Long, conn: Long, cand: ByteArray, nowNs: Long): Int

    @JvmStatic
    external fun connOnNetworkChange(
        engine: Long,
        conn: Long,
        ufrag: ByteArray,
        pwd: ByteArray,
        tie: Long,
        nowNs: Long,
        out: ByteArray,
    ): Int

    @JvmStatic
    external fun connSetRelayReady(engine: Long, conn: Long, ready: Boolean, nowNs: Long): Int

    @JvmStatic
    external fun connOnUdpV4(
        engine: Long,
        conn: Long,
        localIpBe: Int,
        localPort: Int,
        remoteIpBe: Int,
        remotePort: Int,
        data: ByteArray,
        dataLen: Int,
        nowNs: Long,
    ): Int

    @JvmStatic
    external fun connOnUdpV6(
        engine: Long,
        conn: Long,
        localIp: ByteArray,
        localPort: Int,
        remoteIp: ByteArray,
        remotePort: Int,
        data: ByteArray,
        dataLen: Int,
        nowNs: Long,
    ): Int

    @JvmStatic
    external fun connOnRelay(engine: Long, conn: Long, data: ByteArray, nowNs: Long): Int

    @JvmStatic
    external fun connOpenStream(engine: Long, conn: Long): Int

    @JvmStatic
    external fun connCloseStream(engine: Long, conn: Long, streamId: Int, nowNs: Long): Int

    @JvmStatic
    external fun connResetStream(engine: Long, conn: Long, streamId: Int, code: Int, nowNs: Long): Int

    @JvmStatic
    external fun connStreamRxConsumed(engine: Long, conn: Long, streamId: Int, bytes: Long, nowNs: Long): Int

    @JvmStatic
    external fun connSend(engine: Long, conn: Long, streamId: Int, data: ByteArray, nowNs: Long): Int

    @JvmStatic
    external fun connPollBatch(engine: Long, conn: Long, out: ByteArray): Int

    @JvmStatic
    external fun connOnTimer(engine: Long, conn: Long, nowNs: Long): Int

    @JvmStatic
    external fun connNextDeadlineNs(engine: Long, conn: Long): Long

    @JvmStatic
    external fun connClose(engine: Long, conn: Long, nowNs: Long): Int

    @JvmStatic
    external fun connAbort(engine: Long, conn: Long, reasonCode: Int): Int

    @JvmStatic
    external fun connDescribe(engine: Long, conn: Long, out: ByteArray): Int
}
