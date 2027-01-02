package ai.opencode.server.p2p

import java.io.Closeable
import kotlin.time.Duration.Companion.milliseconds
import kotlin.time.Duration.Companion.seconds

data class EnrolledServer(
    val serverPub: ByteArray,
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
        return serverPub.contentEquals(other.serverPub) &&
            serverPubHex == other.serverPubHex &&
            deviceID == other.deviceID &&
            assignedName == other.assignedName &&
            relayURLs == other.relayURLs &&
            serverName == other.serverName &&
            ((ext == null && other.ext == null) || (ext != null && other.ext != null && ext.contentEquals(other.ext)))
    }

    override fun hashCode(): Int {
        var result = serverPub.contentHashCode()
        result = 31 * result + serverPubHex.hashCode()
        result = 31 * result + deviceID.hashCode()
        result = 31 * result + assignedName.hashCode()
        result = 31 * result + relayURLs.hashCode()
        result = 31 * result + (serverName?.hashCode() ?: 0)
        result = 31 * result + (ext?.contentHashCode() ?: 0)
        return result
    }
}

class TokenKeys(
    val lookupSeed: ByteArray,
    val lookupPub: ByteArray,
    val lookupHash: ByteArray,
    val psk: ByteArray,
) : Closeable {
    fun wipe() {
        P2pCrypto.wipeBytes(lookupSeed)
        P2pCrypto.wipeBytes(psk)
    }

    override fun close() = wipe()
}

class TokenJoiner private constructor(
    private var psk: ByteArray?,
    private var ephJSk: ByteArray?,
    private var reqFrame: ByteArray?,
) : Closeable {
    private enum class State { AwaitingResp, Completed, Failed }

    private var state = State.AwaitingResp

    fun finish(respFrame: ByteArray): EnrollResp {
        if (state != State.AwaitingResp) {
            throw P2pError.PairFailed("TokenJoiner already finished")
        }
        val currentPsk = psk
        val currentEph = ephJSk
        val currentReq = reqFrame
        psk = null
        ephJSk = null
        reqFrame = null
        state = State.Failed
        if (currentPsk == null || currentEph == null || currentReq == null) {
            throw P2pError.PairFailed("TokenJoiner already finished")
        }
        try {
            val resp = P2pPairing.finishInner(currentPsk, currentEph, currentReq, respFrame)
            state = State.Completed
            return resp
        } finally {
            P2pCrypto.wipeBytes(currentPsk)
            P2pCrypto.wipeBytes(currentEph)
            P2pCrypto.wipeBytes(currentReq)
        }
    }

    override fun close() {
        psk?.let(P2pCrypto::wipeBytes)
        ephJSk?.let(P2pCrypto::wipeBytes)
        reqFrame?.let(P2pCrypto::wipeBytes)
        psk = null
        ephJSk = null
        reqFrame = null
        if (state == State.AwaitingResp) state = State.Failed
    }

    companion object {
        fun start(
            keys: TokenKeys,
            clientSeed: ByteArray,
            role: String,
            name: String,
            platform: String,
            nonceJ: ByteArray,
            ephJSk: ByteArray,
        ): Pair<TokenJoiner, ByteArray> {
            if (nonceJ.size != 32 || ephJSk.size != 32) {
                throw P2pError.InvalidArgument("nonce_j and eph_j_sk must be 32 bytes")
            }
            val identity = P2pIdentity.fromSeed(clientSeed)
            try {
                val ephJ = P2pCrypto.x25519Public(ephJSk)
                val reqAad = ByteArray(P2pPairing.TOKEN_REQ_AAD_LEN)
                reqAad[0] = P2pPairing.TOKEN_WIRE_VERSION
                reqAad[1] = P2pPairing.TOKEN_MSG_REQ
                System.arraycopy(keys.lookupHash, 0, reqAad, 2, 32)
                System.arraycopy(nonceJ, 0, reqAad, 34, 32)
                System.arraycopy(ephJ, 0, reqAad, 66, 32)

                val body = P2pCodec.encodeEnrollReq(identity.publicKey, role, name, platform)
                val innerDigest = P2pCrypto.sha256Parts(reqAad, body)
                val sigMsg = ByteArray(P2pPairing.TOKEN_JOINER_SIG_DOMAIN.size + 33)
                System.arraycopy(P2pPairing.TOKEN_JOINER_SIG_DOMAIN, 0, sigMsg, 0, P2pPairing.TOKEN_JOINER_SIG_DOMAIN.size)
                sigMsg[P2pPairing.TOKEN_JOINER_SIG_DOMAIN.size] = 0x00
                System.arraycopy(innerDigest, 0, sigMsg, P2pPairing.TOKEN_JOINER_SIG_DOMAIN.size + 1, 32)
                val joinerSig = identity.sign(sigMsg)
                P2pCrypto.wipeBytes(sigMsg)

                val pt = ByteArray(body.size + P2pPairing.TOKEN_SIG_LEN)
                System.arraycopy(body, 0, pt, 0, body.size)
                System.arraycopy(joinerSig, 0, pt, body.size, P2pPairing.TOKEN_SIG_LEN)
                P2pCrypto.wipeBytes(body)

                val kReq = P2pPairing.deriveReqKey(keys.psk, nonceJ, ephJ)
                val ct = try {
                    P2pCrypto.aeadSeal(kReq, reqAad, pt)
                } finally {
                    P2pCrypto.wipeBytes(kReq)
                    P2pCrypto.wipeBytes(pt)
                }

                val frame = ByteArray(P2pPairing.TOKEN_REQ_AAD_LEN + ct.size)
                System.arraycopy(reqAad, 0, frame, 0, P2pPairing.TOKEN_REQ_AAD_LEN)
                System.arraycopy(ct, 0, frame, P2pPairing.TOKEN_REQ_AAD_LEN, ct.size)
                val joiner = TokenJoiner(keys.psk.copyOf(), ephJSk.copyOf(), frame.copyOf())
                return joiner to frame
            } finally {
                identity.wipe()
            }
        }
    }
}

object P2pPairing {
    private val LOOKUP_TIMEOUT = 10.seconds
    private val CONNECT_TIMEOUT = 15.seconds
    private val STEP_TIMEOUT = 10.seconds

    internal const val TOKEN_WIRE_VERSION: Byte = 1
    internal const val TOKEN_MSG_REQ: Byte = 1
    internal const val TOKEN_MSG_RESP: Byte = 2
    const val TOKEN_LEN: Int = 22
    internal const val TOKEN_REQ_AAD_LEN: Int = 98
    private const val TOKEN_RESP_AAD_LEN: Int = 66
    private const val TOKEN_TAG_LEN: Int = 16
    internal const val TOKEN_SIG_LEN: Int = 64
    private const val TOKEN_RESP_MIN_LEN: Int =
        TOKEN_RESP_AAD_LEN + P2pCodec.MIN_ENROLL_RESP_BODY_LEN + TOKEN_SIG_LEN + TOKEN_TAG_LEN
    private const val TOKEN_RESP_MAX_LEN: Int =
        TOKEN_RESP_AAD_LEN + P2pCodec.MAX_ENROLL_RESP_BODY_LEN + TOKEN_SIG_LEN + TOKEN_TAG_LEN

    private val TOKEN_SALT = "opencode-pair-token.v1.salt".toByteArray(Charsets.US_ASCII)
    private val TOKEN_LOOKUP_INFO = "opencode-pair-token.v1.lookup".toByteArray(Charsets.US_ASCII)
    private val TOKEN_LOOKUP_HASH_DOMAIN = "opencode-pair-token.v1.lookup-hash".toByteArray(Charsets.US_ASCII)
    private val TOKEN_PSK_INFO = "opencode-pair-token.v1.psk".toByteArray(Charsets.US_ASCII)
    private val TOKEN_REQ_INFO = "opencode-pair-token.v1.req".toByteArray(Charsets.US_ASCII)
    private val TOKEN_RESP_INFO = "opencode-pair-token.v1.resp".toByteArray(Charsets.US_ASCII)
    private val TOKEN_TRANSCRIPT_DOMAIN = "opencode-pair-token.v1.transcript".toByteArray(Charsets.US_ASCII)
    internal val TOKEN_JOINER_SIG_DOMAIN = "opencode-pair-token.v1.joiner-sig".toByteArray(Charsets.US_ASCII)
    private val TOKEN_HOST_SIG_DOMAIN = "opencode-pair-token.v1.host-sig".toByteArray(Charsets.US_ASCII)
    private val ZERO_BYTE = byteArrayOf(0x00)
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
        if (hashPos >= 0 && hashPos + 1 < trimmed.size) {
            return (hashPos + 1) until trimmed.size
        }
        var end = trimmed.indexOfFirst {
            val b = it.toInt() and 0xff
            b == '?'.code || b == '#'.code
        }.let { if (it < 0) trimmed.size else it }
        val minEnd = if (schemeEnd in 0..end) schemeEnd else 0
        while (end > minEnd && (trimmed[end - 1].toInt() and 0xff) == '/'.code) {
            end -= 1
        }
        var lastSlash = -1
        for (i in end - 1 downTo 0) {
            if ((trimmed[i].toInt() and 0xff) == '/'.code) {
                lastSlash = i
                break
            }
        }
        if (lastSlash < 0) throw P2pError.InvalidCode("missing token path segment")
        if (schemeEnd >= 0 && lastSlash < schemeEnd) {
            throw P2pError.InvalidCode("scheme-only URL has no token path")
        }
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
                val ci = g * 4
                val bi = g * 3
                val v = ((vals[ci].toInt() and 0xff) shl 18) or
                    ((vals[ci + 1].toInt() and 0xff) shl 12) or
                    ((vals[ci + 2].toInt() and 0xff) shl 6) or
                    (vals[ci + 3].toInt() and 0xff)
                out[bi] = (v ushr 16).toByte()
                out[bi + 1] = (v ushr 8).toByte()
                out[bi + 2] = v.toByte()
            }
            out[15] = (((vals[20].toInt() and 0xff) shl 2) or ((vals[21].toInt() and 0xff) ushr 4)).toByte()
            return out
        } finally {
            P2pCrypto.wipeBytes(vals)
        }
    }

    private fun hkdfExpand32(prk: ByteArray, info: ByteArray): ByteArray {
        val buf = ByteArray(info.size + 1)
        System.arraycopy(info, 0, buf, 0, info.size)
        buf[info.size] = 0x01
        return try {
            P2pCrypto.hmacSha256(prk, buf)
        } finally {
            P2pCrypto.wipeBytes(buf)
        }
    }

    private fun hkdfExpand16(prk: ByteArray, info: ByteArray): ByteArray {
        val full = hkdfExpand32(prk, info)
        return try {
            full.copyOf(16)
        } finally {
            P2pCrypto.wipeBytes(full)
        }
    }

    fun deriveTokenKeys(token: ByteArray): TokenKeys {
        if (token.size != 16) throw P2pError.InvalidArgument("pairing token must be 16 bytes")
        val prk = P2pCrypto.hmacSha256(TOKEN_SALT, token)
        val lookupSeed = hkdfExpand32(prk, TOKEN_LOOKUP_INFO)
        val lookupPub = try {
            P2pCrypto.ed25519PublicKey(lookupSeed)
        } catch (e: Throwable) {
            P2pCrypto.wipeBytes(lookupSeed)
            P2pCrypto.wipeBytes(prk)
            throw e
        }
        val lookupHash = P2pCrypto.sha256Parts(TOKEN_LOOKUP_HASH_DOMAIN, ZERO_BYTE, lookupPub)
        val psk = hkdfExpand32(prk, TOKEN_PSK_INFO)
        P2pCrypto.wipeBytes(prk)
        return TokenKeys(lookupSeed, lookupPub, lookupHash, psk)
    }

    internal fun deriveReqKey(psk: ByteArray, nonceJ: ByteArray, ephJ: ByteArray): ByteArray {
        val info = ByteArray(TOKEN_REQ_INFO.size + 64)
        System.arraycopy(TOKEN_REQ_INFO, 0, info, 0, TOKEN_REQ_INFO.size)
        System.arraycopy(nonceJ, 0, info, TOKEN_REQ_INFO.size, 32)
        System.arraycopy(ephJ, 0, info, TOKEN_REQ_INFO.size + 32, 32)
        return try {
            hkdfExpand16(psk, info)
        } finally {
            P2pCrypto.wipeBytes(info)
        }
    }

    private fun deriveRespKey(psk: ByteArray, dh: ByteArray, th: ByteArray): ByteArray {
        val prk = P2pCrypto.hmacSha256(psk, dh)
        val info = ByteArray(TOKEN_RESP_INFO.size + 32)
        System.arraycopy(TOKEN_RESP_INFO, 0, info, 0, TOKEN_RESP_INFO.size)
        System.arraycopy(th, 0, info, TOKEN_RESP_INFO.size, 32)
        return try {
            hkdfExpand16(prk, info)
        } finally {
            P2pCrypto.wipeBytes(info)
            P2pCrypto.wipeBytes(prk)
        }
    }

    internal fun finishInner(
        psk: ByteArray,
        ephJSk: ByteArray,
        reqFrame: ByteArray,
        respFrame: ByteArray,
    ): EnrollResp {
        if (respFrame.size !in TOKEN_RESP_MIN_LEN..TOKEN_RESP_MAX_LEN) {
            throw P2pError.PairFailed("invalid TokenResp length: ${respFrame.size}")
        }
        if (respFrame[0] != TOKEN_WIRE_VERSION || respFrame[1] != TOKEN_MSG_RESP) {
            throw P2pError.PairFailed("invalid TokenResp header")
        }
        val respAad = respFrame.copyOfRange(0, TOKEN_RESP_AAD_LEN)
        val respCt = respFrame.copyOfRange(TOKEN_RESP_AAD_LEN, respFrame.size)
        val ephH = respAad.copyOfRange(34, 66)

        val dh = P2pCrypto.x25519Shared(ephJSk, ephH)
        val th = P2pCrypto.sha256Parts(TOKEN_TRANSCRIPT_DOMAIN, ZERO_BYTE, reqFrame, respAad)
        val kResp = try {
            deriveRespKey(psk, dh, th)
        } finally {
            P2pCrypto.wipeBytes(dh)
        }

        val pt = try {
            P2pCrypto.aeadOpen(kResp, respAad, respCt)
        } finally {
            P2pCrypto.wipeBytes(kResp)
        }

        if (pt.size < P2pCodec.MIN_ENROLL_RESP_BODY_LEN + TOKEN_SIG_LEN) {
            P2pCrypto.wipeBytes(pt)
            throw P2pError.PairFailed("truncated TokenResp plaintext")
        }
        val bodyEnd = pt.size - TOKEN_SIG_LEN
        val sig = pt.copyOfRange(bodyEnd, pt.size)
        val resp = try {
            P2pCodec.decodeEnrollResp(pt, 0, bodyEnd)
        } catch (e: Throwable) {
            P2pCrypto.wipeBytes(pt)
            throw e
        }
        val bodyDigest = P2pCrypto.sha256Slice(pt, 0, bodyEnd)
        P2pCrypto.wipeBytes(pt)

        val sigMsg = ByteArray(TOKEN_HOST_SIG_DOMAIN.size + 65)
        System.arraycopy(TOKEN_HOST_SIG_DOMAIN, 0, sigMsg, 0, TOKEN_HOST_SIG_DOMAIN.size)
        sigMsg[TOKEN_HOST_SIG_DOMAIN.size] = 0x00
        System.arraycopy(th, 0, sigMsg, TOKEN_HOST_SIG_DOMAIN.size + 1, 32)
        System.arraycopy(bodyDigest, 0, sigMsg, TOKEN_HOST_SIG_DOMAIN.size + 33, 32)
        val valid = P2pCrypto.verifyEd25519Strict(resp.serverPub, sigMsg, sig)
        P2pCrypto.wipeBytes(sigMsg)
        if (!valid) throw P2pError.PairFailed("invalid host signature in TokenResp")
        return resp
    }

    internal fun pairOnEndpoint(
        endpoint: P2pEndpoint,
        code: String,
        relayList: List<String>,
        clientSeed: ByteArray,
        role: String,
        name: String,
        platform: String,
    ): EnrolledServer {
        val rawToken = parsePairToken(code)
        val keys = try {
            deriveTokenKeys(rawToken)
        } finally {
            P2pCrypto.wipeBytes(rawToken)
        }
        keys.use { k ->
            try {
                endpoint.waitSignalReady(CONNECT_TIMEOUT)
            } catch (e: P2pError) {
                throw P2pError.RelayUnavailable(e.message ?: "relay unavailable")
            }

            val hit = try {
                endpoint.pairLookup(k.lookupPub, LOOKUP_TIMEOUT)
            } catch (e: P2pError) {
                if (e is P2pError.Signal && (e.code == "invalid_signature" || e.code == "invalid_format")) {
                    throw e
                }
                throw P2pError.RelayUnavailable(e.message ?: "relay lookup failed")
            } ?: throw P2pError.NotFound

            if (hit.status != PairStatus.Open) {
                throw P2pError.CodeUnavailable(hit.status)
            }

            val conn = endpoint.connect(hit.hostPub, PAIR_ALPN, CONNECT_TIMEOUT)
            val raw = try {
                conn.openStream().use { stream ->
                    val nonceJ = P2pCrypto.randomBytes(32)
                    val ephJSk = P2pCrypto.randomBytes(32)
                    val (joiner, reqFrame) = try {
                        TokenJoiner.start(k, clientSeed, role, name, platform, nonceJ, ephJSk)
                    } finally {
                        P2pCrypto.wipeBytes(nonceJ)
                        P2pCrypto.wipeBytes(ephJSk)
                    }
                    joiner.use { j ->
                        stream.writeFrame(reqFrame)
                        val respFrame = stream.readFrame(STEP_TIMEOUT)
                            ?: throw P2pError.PairFailed("host closed stream before TokenResp")
                        val decoded = j.finish(respFrame)
                        if (!P2pCrypto.ctEq(decoded.serverPub, hit.hostPub)) {
                            throw P2pError.PairFailed("enrolled server key does not match rendezvous host key")
                        }
                        stream.halfClose()
                        decoded
                    }
                }
            } finally {
                conn.abortAndWait(CloseReason.LocalClose, 250.milliseconds)
            }

            val finalRelays = when {
                raw.relayUrls.isNotEmpty() -> raw.relayUrls
                relayList.isNotEmpty() -> relayList
                else -> listOf(DEFAULT_RELAY_URL)
            }
            return EnrolledServer(
                serverPub = raw.serverPub,
                serverPubHex = P2pCrypto.hexEncode(raw.serverPub),
                deviceID = raw.deviceId,
                assignedName = raw.assignedName,
                relayURLs = finalRelays,
                serverName = raw.serverName,
                ext = raw.ext,
            )
        }
    }
}
