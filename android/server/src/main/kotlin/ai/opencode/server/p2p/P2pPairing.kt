package ai.opencode.server.p2p

import kotlin.time.Duration
import kotlin.time.Duration.Companion.seconds

data class EnrolledServer(
    /** Hashed v2 `peer_id` (32 bytes) used in `p2p://<64-hex>`. */
    val serverPeerId: ByteArray,
    /** 64-char lowercase hex of `serverPeerId`. */
    val serverPeerIdHex: String,
    /** Raw server public key from `EnrollResp` (32 bytes for Ed25519). */
    val serverPub: ByteArray,
    /** Lowercase hex of `serverPub`. */
    val serverPubHex: String,
    val deviceID: String,
    val assignedName: String,
    val relayURLs: List<String>,
    val serverName: String?,
    val ext: ByteArray? = null,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EnrolledServer) return false
        return serverPeerId.contentEquals(other.serverPeerId) &&
            serverPeerIdHex == other.serverPeerIdHex &&
            serverPub.contentEquals(other.serverPub) &&
            serverPubHex == other.serverPubHex &&
            deviceID == other.deviceID &&
            assignedName == other.assignedName &&
            relayURLs == other.relayURLs &&
            serverName == other.serverName &&
            ((ext == null && other.ext == null) || (ext != null && other.ext != null && ext.contentEquals(other.ext)))
    }

    override fun hashCode(): Int {
        var result = serverPeerId.contentHashCode()
        result = 31 * result + serverPeerIdHex.hashCode()
        result = 31 * result + serverPub.contentHashCode()
        result = 31 * result + serverPubHex.hashCode()
        result = 31 * result + deviceID.hashCode()
        result = 31 * result + assignedName.hashCode()
        result = 31 * result + relayURLs.hashCode()
        result = 31 * result + (serverName?.hashCode() ?: 0)
        result = 31 * result + (ext?.contentHashCode() ?: 0)
        return result
    }
}

/**
 * Pairing token syntax helpers (pure Kotlin so `OpenCodePairingLink` works on non-arm64 ABIs and
 * JVM unit tests) plus thin orchestration over `libblood_p2p`'s `bp_ep_pair_start` / `bp_pair_*`.
 */
object P2pPairing {
    const val TOKEN_LEN: Int = 22
    internal val DEFAULT_TIMEOUT: Duration = 35.seconds
    private const val B64URL_ALPHA = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

    private fun b64urlVal(b: Int): Int = when (b) {
        in 'A'.code..'Z'.code -> b - 'A'.code
        in 'a'.code..'z'.code -> b - 'a'.code + 26
        in '0'.code..'9'.code -> b - '0'.code + 52
        '-'.code -> 62
        '_'.code -> 63
        else -> -1
    }

    private fun isAsciiWs(b: Int): Boolean = b == ' '.code || b == '\t'.code || b == '\r'.code || b == '\n'.code

    fun isCanonicalPairToken(text: String): Boolean {
        if (text.length != TOKEN_LEN) return false
        for (i in 0 until TOKEN_LEN) {
            val v = b64urlVal(text[i].code)
            if (v < 0) return false
            if (i == 21 && (v and 0x0f) != 0) return false
        }
        return true
    }

    fun encodePairToken(bytes: ByteArray): String {
        if (bytes.size != 16) throw P2pError.InvalidArgument("pairing token must be 16 bytes")
        val out = CharArray(TOKEN_LEN)
        var oi = 0
        for (g in 0 until 5) {
            val off = g * 3
            val v = ((bytes[off].toInt() and 0xff) shl 16) or
                ((bytes[off + 1].toInt() and 0xff) shl 8) or
                (bytes[off + 2].toInt() and 0xff)
            out[oi++] = B64URL_ALPHA[(v ushr 18) and 0x3f]
            out[oi++] = B64URL_ALPHA[(v ushr 12) and 0x3f]
            out[oi++] = B64URL_ALPHA[(v ushr 6) and 0x3f]
            out[oi++] = B64URL_ALPHA[v and 0x3f]
        }
        val last = bytes[15].toInt() and 0xff
        out[oi++] = B64URL_ALPHA[(last ushr 2) and 0x3f]
        out[oi] = B64URL_ALPHA[(last and 0x03) shl 4]
        return String(out)
    }

    private fun extractTokenSpan(trimmed: ByteArray): IntRange {
        var hasSlash = false
        var schemeEnd = -1
        var hashPos = -1
        for (i in trimmed.indices) {
            val b = trimmed[i].toInt() and 0xff
            if (b == '/'.code) hasSlash = true
            if (b == '#'.code && hashPos < 0) hashPos = i
            if (schemeEnd < 0 && i + 2 < trimmed.size &&
                b == ':'.code &&
                (trimmed[i + 1].toInt() and 0xff) == '/'.code &&
                (trimmed[i + 2].toInt() and 0xff) == '/'.code
            ) {
                schemeEnd = i + 3
            }
        }
        if (!hasSlash) return 0 until trimmed.size
        if (hashPos >= 0 && hashPos + 1 < trimmed.size) return (hashPos + 1) until trimmed.size
        var end = trimmed.indexOfFirst {
            val b = it.toInt() and 0xff
            b == '?'.code || b == '#'.code
        }.let { if (it < 0) trimmed.size else it }
        val minEnd = if (schemeEnd in 0..end) schemeEnd else 0
        while (end > minEnd && (trimmed[end - 1].toInt() and 0xff) == '/'.code) end -= 1
        var lastSlash = -1
        for (i in end - 1 downTo 0) {
            if ((trimmed[i].toInt() and 0xff) == '/'.code) {
                lastSlash = i
                break
            }
        }
        if (lastSlash < 0) throw P2pError.InvalidCode("missing token path segment")
        if (schemeEnd >= 0 && lastSlash < schemeEnd) throw P2pError.InvalidCode("scheme-only URL has no token path")
        return (lastSlash + 1) until end
    }

    fun parsePairToken(input: String): ByteArray {
        for (ch in input) {
            if (ch.code >= 0x80) throw P2pError.InvalidCode("non-ASCII character in pairing token")
        }
        val raw = input.toByteArray(Charsets.US_ASCII)
        var lo = 0
        while (lo < raw.size && isAsciiWs(raw[lo].toInt() and 0xff)) lo += 1
        var hi = raw.size
        while (hi > lo && isAsciiWs(raw[hi - 1].toInt() and 0xff)) hi -= 1
        if (lo >= hi) throw P2pError.InvalidCode("empty pairing token")

        val trimmed = raw.copyOfRange(lo, hi)
        val span = extractTokenSpan(trimmed)
        val segLen = span.last - span.first + 1
        if (segLen != TOKEN_LEN) {
            throw P2pError.InvalidCode("expected $TOKEN_LEN-character pairing token, got $segLen")
        }
        val vals = ByteArray(TOKEN_LEN)
        try {
            for (i in 0 until TOKEN_LEN) {
                val v = b64urlVal(trimmed[span.first + i].toInt() and 0xff)
                if (v < 0) throw P2pError.InvalidCode("invalid base64url character in pairing token")
                vals[i] = v.toByte()
            }
            if ((vals[21].toInt() and 0x0f) != 0) {
                throw P2pError.InvalidCode("non-canonical trailing bits in pairing token")
            }
            val out = ByteArray(16)
            for (g in 0 until 5) {
                val vi = g * 4
                val v = ((vals[vi].toInt() and 0x3f) shl 18) or
                    ((vals[vi + 1].toInt() and 0x3f) shl 12) or
                    ((vals[vi + 2].toInt() and 0x3f) shl 6) or
                    (vals[vi + 3].toInt() and 0x3f)
                val oi = g * 3
                out[oi] = (v ushr 16).toByte()
                out[oi + 1] = (v ushr 8).toByte()
                out[oi + 2] = v.toByte()
            }
            out[15] = (((vals[20].toInt() and 0x3f) shl 2) or ((vals[21].toInt() and 0x30) ushr 4)).toByte()
            return out
        } finally {
            P2pCrypto.wipeBytes(vals)
        }
    }

    /** Strictly verifies a v2 rendezvous record via `bp_pair_record_verify` (`BP_VALID == 1`). */
    internal fun verifyRecord(
        sigAlg: Int = P2pCodec.SIG_ALG_ED25519,
        lookupPub: ByteArray,
        seq: Long,
        status: PairStatus,
        hostPeerId: ByteArray,
        sig: ByteArray,
    ): Boolean {
        BloodP2pNative.ensureLoaded()
        return BloodP2pNative.pairRecordVerify(
            sigAlg, lookupPub, seq, status.wireByte.toInt() and 0xff, hostPeerId, sig,
        ) == BloodP2pNative.BP_VALID
    }

    internal fun mapFailure(errCode: Int, closeReason: Int, sawRelayAuthed: Boolean): P2pError = when (errCode) {
        1 -> P2pError.NotFound
        2 -> P2pError.CodeUnavailable(PairStatus.Used)
        3 -> P2pError.CodeUnavailable(PairStatus.Closed)
        4 -> P2pError.PairFailed("authentication failed")
        5 -> P2pError.PairFailed("server identity mismatch")
        6 -> if (sawRelayAuthed) P2pError.Timeout("pairing") else P2pError.RelayUnavailable("relay unreachable (timed out)")
        7 -> P2pError.PairFailed("pairing cancelled")
        8 -> if (closeReason != 0) {
            val reason = CloseReason.fromCode(closeReason)
            P2pError.Closed(reason, reason.isRetryable)
        } else {
            P2pError.ConnectFailed("pairing connection failed")
        }
        9 -> P2pError.PairFailed("protocol error")
        10 -> P2pError.RelayUnavailable("relay unavailable")
        else -> P2pError.PairFailed("unknown error ($errCode)")
    }

    internal fun pairOnEndpoint(
        endpoint: P2pEndpoint,
        code: String,
        relayList: List<String>,
        role: String,
        name: String,
        platform: String,
        timeout: Duration = DEFAULT_TIMEOUT,
    ): EnrolledServer {
        val (hostPeerId, body) = endpoint.pairWithToken(code, role, name, platform, timeout)
        val resp = P2pCodec.decodeEnrollResp(body)
        val relays = resp.relayURLs.ifEmpty { relayList }
        return EnrolledServer(
            serverPeerId = hostPeerId,
            serverPeerIdHex = P2pCrypto.hexEncode(hostPeerId),
            serverPub = resp.serverPub,
            serverPubHex = P2pCrypto.hexEncode(resp.serverPub),
            deviceID = resp.deviceID,
            assignedName = resp.assignedName,
            relayURLs = relays,
            serverName = resp.serverName,
            ext = resp.ext,
        )
    }
}
