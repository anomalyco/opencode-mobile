package ai.opencode.server.p2p

import java.io.ByteArrayOutputStream
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction

internal data class ConnConfig(
    val protocol: String? = null,
    val maxStreamRxBytes: Long? = null,
    val manualRxCredit: Boolean? = null,
    val idleTimeoutMs: Long? = null,
)

internal data class EndpointConfig(
    val maxConns: Int? = null,
    val connectTimeoutMs: Long? = null,
    val reconnect: Boolean? = null,
    val defaultConn: ConnConfig = ConnConfig(),
)

internal enum class RelayState(val code: Int) {
    Offline(0),
    Connecting(1),
    Authed(2),
    Backoff(3),
    Fatal(4);

    companion object {
        fun fromByte(b: Int): RelayState = entries.firstOrNull { it.code == b } ?: Offline
    }
}

internal sealed interface EpAction {
    data class WsConnect(val relayIdx: Int, val url: String) : EpAction
    data class WsSendText(val relayIdx: Int, val json: String) : EpAction
    class WsSendBin(val relayIdx: Int, val bytes: ByteArray) : EpAction
    data class WsClose(val relayIdx: Int, val code: Int) : EpAction
    class UdpSend(val to: InetSocketAddress, val from: InetSocketAddress?, val bytes: ByteArray) : EpAction
    data class NextWake(val deadlineNs: ULong) : EpAction
    class Connected(
        val connId: Long,
        val peerId: ByteArray,
        val mode: PathMode,
        val isInitiator: Boolean,
        val protocol: String,
    ) : EpAction
    class Disconnected(
        val connId: Long,
        val peerId: ByteArray,
        val reason: CloseReason,
        val retryable: Boolean,
        val timedOut: Boolean,
    ) : EpAction
    data class PathChanged(val connId: Long, val mode: PathMode, val rttMs: Long) : EpAction
    data class StreamOpened(val connId: Long, val streamId: Int) : EpAction
    class StreamData(val connId: Long, val streamId: Int, val bytes: ByteArray) : EpAction
    data class StreamEof(val connId: Long, val streamId: Int) : EpAction
    data class StreamReset(val connId: Long, val streamId: Int, val code: Int) : EpAction
    class PairFound(
        val opId: Long,
        val lookupId: ByteArray,
        val hostPeerId: ByteArray,
        val seq: Long,
        val status: Int,
    ) : EpAction
    class PairDone(val opId: Long, val hostPeerId: ByteArray, val enrollRespBody: ByteArray) : EpAction
    data class PairFailed(val opId: Long, val errCode: Int, val closeReason: Int) : EpAction
    data class RelayStatus(val relayIdx: Int, val state: RelayState, val errCode: Int, val url: String) : EpAction
    data class SrflxChanged(val addr: InetSocketAddress) : EpAction
}

internal class EnrollResp(
    val serverSigAlg: Int,
    val serverPub: ByteArray,
    val deviceID: String,
    val assignedName: String,
    val relayURLs: List<String>,
    val serverName: String?,
    val ext: ByteArray?,
)

internal object P2pCodec {
    private const val CFG_MAX_STREAM_RX_BYTES = 4
    private const val CFG_IDLE_TIMEOUT_MS = 7
    private const val CFG_PROTOCOL = 17
    private const val CFG_MANUAL_RX_CREDIT = 18

    private const val EP_CFG_MAX_CONNS = 100
    private const val EP_CFG_CONNECT_TIMEOUT_MS = 101
    private const val EP_CFG_RECONNECT = 115

    private const val POLL_HDR_LEN = 5
    const val SIG_ALG_ED25519 = 1

    const val MAX_PUB_KEY_LEN = 4096
    const val MAX_NAME_LEN = 128
    const val MAX_DEVICE_ID_LEN = 128
    const val MAX_RELAY_URLS = 16
    const val MAX_RELAY_URL_LEN = 512
    const val MAX_SERVER_NAME_LEN = 128
    const val MAX_EXT_LEN = 1024

    const val MIN_ENROLL_RESP_BODY_LEN = 15
    const val MAX_ENROLL_RESP_BODY_LEN = 13_741

    private fun isValidProtocol(proto: String): Boolean {
        val bytes = proto.toByteArray(Charsets.UTF_8)
        return bytes.isNotEmpty() && bytes.size <= 64 && bytes.all { (it.toInt() and 0xff) in 0x21..0x7e }
    }

    private fun ByteArrayOutputStream.writeU16Le(v: Int) {
        write(v and 0xff)
        write((v ushr 8) and 0xff)
    }

    private fun ByteArrayOutputStream.writeU32Le(v: Int) {
        for (i in 0 until 4) write((v ushr (i * 8)) and 0xff)
    }

    private fun ByteArrayOutputStream.writeU64Le(v: Long) {
        for (i in 0 until 8) write(((v ushr (i * 8)) and 0xffL).toInt())
    }

    fun readU16Le(buf: ByteArray, at: Int): Int =
        (buf[at].toInt() and 0xff) or ((buf[at + 1].toInt() and 0xff) shl 8)

    fun readU32Le(buf: ByteArray, at: Int): Int =
        (buf[at].toInt() and 0xff) or
            ((buf[at + 1].toInt() and 0xff) shl 8) or
            ((buf[at + 2].toInt() and 0xff) shl 16) or
            ((buf[at + 3].toInt() and 0xff) shl 24)

    fun readU64Le(buf: ByteArray, at: Int): Long {
        var v = 0L
        for (i in 0 until 8) v = v or ((buf[at + i].toLong() and 0xffL) shl (i * 8))
        return v
    }

    fun encodeConnConfig(cfg: ConnConfig): ByteArray {
        val out = ByteArrayOutputStream(64)
        cfg.maxStreamRxBytes?.let {
            out.write(CFG_MAX_STREAM_RX_BYTES)
            out.writeU16Le(8)
            out.writeU64Le(it)
        }
        cfg.idleTimeoutMs?.let {
            out.write(CFG_IDLE_TIMEOUT_MS)
            out.writeU16Le(8)
            out.writeU64Le(it)
        }
        cfg.protocol?.let { proto ->
            if (!isValidProtocol(proto)) throw P2pError.InvalidArgument("invalid protocol name")
            val bytes = proto.toByteArray(Charsets.UTF_8)
            out.write(CFG_PROTOCOL)
            out.writeU16Le(bytes.size)
            out.write(bytes)
        }
        cfg.manualRxCredit?.let {
            out.write(CFG_MANUAL_RX_CREDIT)
            out.writeU16Le(1)
            out.write(if (it) 1 else 0)
        }
        return out.toByteArray()
    }

    fun encodeEndpointConfig(cfg: EndpointConfig): ByteArray {
        val out = ByteArrayOutputStream(64)
        out.write(encodeConnConfig(cfg.defaultConn))
        cfg.maxConns?.let {
            out.write(EP_CFG_MAX_CONNS)
            out.writeU16Le(4)
            out.writeU32Le(it)
        }
        cfg.connectTimeoutMs?.let {
            out.write(EP_CFG_CONNECT_TIMEOUT_MS)
            out.writeU16Le(8)
            out.writeU64Le(it)
        }
        cfg.reconnect?.let {
            out.write(EP_CFG_RECONNECT)
            out.writeU16Le(1)
            out.write(if (it) 1 else 0)
        }
        return out.toByteArray()
    }

    fun encodeRelayUrls(urls: List<String>): ByteArray {
        val out = ByteArrayOutputStream()
        for (url in urls.take(MAX_RELAY_URLS)) {
            val bytes = url.toByteArray(Charsets.UTF_8)
            if (bytes.isEmpty() || bytes.size > MAX_RELAY_URL_LEN) {
                throw P2pError.InvalidArgument("invalid relay URL length")
            }
            out.writeU16Le(bytes.size)
            out.write(bytes)
        }
        return out.toByteArray()
    }

    fun encodeSockAddr(addr: InetSocketAddress): ByteArray {
        val out = ByteArrayOutputStream(19)
        appendSockAddr(out, addr)
        return out.toByteArray()
    }

    fun encodeSockAddrs(addrs: List<InetSocketAddress>): ByteArray {
        val out = ByteArrayOutputStream(addrs.size * 19)
        for (addr in addrs) appendSockAddr(out, addr)
        return out.toByteArray()
    }

    private fun appendSockAddr(out: ByteArrayOutputStream, addr: InetSocketAddress) {
        val ip = addr.address ?: return
        val port = addr.port
        when (ip) {
            is Inet4Address -> {
                out.write(4)
                out.write(ip.address)
            }
            is Inet6Address -> {
                out.write(6)
                out.write(ip.address)
            }
            else -> return
        }
        out.write((port ushr 8) and 0xff)
        out.write(port and 0xff)
    }

    private fun readSockAddr(buf: ByteArray, at: Int, end: Int): Pair<InetSocketAddress, Int>? {
        if (at >= end) return null
        return when (buf[at].toInt() and 0xff) {
            4 -> {
                if (end - at < 7) return null
                val ip = InetAddress.getByAddress(buf.copyOfRange(at + 1, at + 5))
                val port = ((buf[at + 5].toInt() and 0xff) shl 8) or (buf[at + 6].toInt() and 0xff)
                InetSocketAddress(ip, port) to 7
            }
            6 -> {
                if (end - at < 19) return null
                val ip = InetAddress.getByAddress(buf.copyOfRange(at + 1, at + 17))
                val port = ((buf[at + 17].toInt() and 0xff) shl 8) or (buf[at + 18].toInt() and 0xff)
                InetSocketAddress(ip, port) to 19
            }
            else -> null
        }
    }

    private fun readOptSockAddr(buf: ByteArray, at: Int, end: Int): Pair<InetSocketAddress?, Int>? {
        if (at >= end) return null
        if (buf[at].toInt() == 0) return null to 1
        return readSockAddr(buf, at, end)
    }

    fun decodeEpPoll(buf: ByteArray, length: Int = buf.size, onAction: (EpAction) -> Unit): Int {
        var pos = 0
        var count = 0
        while (pos < length) {
            if (length - pos < POLL_HDR_LEN) throw P2pError.InvalidArgument("truncated bp_ep_poll header")
            val kind = buf[pos].toInt() and 0xff
            val plen = readU32Le(buf, pos + 1)
            val p = pos + POLL_HDR_LEN
            if (plen < 0 || plen > length - p) throw P2pError.InvalidArgument("truncated bp_ep_poll payload")
            val end = p + plen
            decodeOne(kind, buf, p, end)?.let {
                onAction(it)
                count += 1
            }
            pos = end
        }
        return count
    }

    private fun decodeOne(kind: Int, buf: ByteArray, p: Int, end: Int): EpAction? {
        val len = end - p
        return when (kind) {
            1 -> {
                if (len < 4) throw P2pError.InvalidArgument("short WS_CONNECT")
                EpAction.WsConnect(readU32Le(buf, p), String(buf, p + 4, len - 4, Charsets.UTF_8))
            }
            2 -> {
                if (len < 4) throw P2pError.InvalidArgument("short WS_SEND_TEXT")
                EpAction.WsSendText(readU32Le(buf, p), String(buf, p + 4, len - 4, Charsets.UTF_8))
            }
            3 -> {
                if (len < 4) throw P2pError.InvalidArgument("short WS_SEND_BIN")
                EpAction.WsSendBin(readU32Le(buf, p), buf.copyOfRange(p + 4, end))
            }
            4 -> {
                if (len < 6) throw P2pError.InvalidArgument("short WS_CLOSE")
                EpAction.WsClose(readU32Le(buf, p), readU16Le(buf, p + 4))
            }
            5 -> {
                val (to, tl) = readSockAddr(buf, p, end) ?: throw P2pError.InvalidArgument("invalid UDP_SEND to")
                val (from, fl) = readOptSockAddr(buf, p + tl, end) ?: throw P2pError.InvalidArgument("invalid UDP_SEND from")
                EpAction.UdpSend(to, from, buf.copyOfRange(p + tl + fl, end))
            }
            6 -> {
                if (len != 8) throw P2pError.InvalidArgument("invalid NEXT_WAKE")
                EpAction.NextWake(readU64Le(buf, p).toULong())
            }
            7 -> {
                if (len < 44) throw P2pError.InvalidArgument("short CONNECTED")
                val protoLen = readU16Le(buf, p + 42)
                if (len < 44 + protoLen) throw P2pError.InvalidArgument("truncated CONNECTED proto")
                EpAction.Connected(
                    connId = readU64Le(buf, p),
                    peerId = buf.copyOfRange(p + 8, p + 40),
                    mode = PathMode.fromByte(buf[p + 40].toInt() and 0xff),
                    isInitiator = buf[p + 41].toInt() != 0,
                    protocol = String(buf, p + 44, protoLen, Charsets.UTF_8),
                )
            }
            8 -> {
                if (len < 43) throw P2pError.InvalidArgument("short DISCONNECTED")
                EpAction.Disconnected(
                    connId = readU64Le(buf, p),
                    peerId = buf.copyOfRange(p + 8, p + 40),
                    reason = CloseReason.fromCode(buf[p + 40].toInt() and 0xff),
                    retryable = buf[p + 41].toInt() != 0,
                    timedOut = buf[p + 42].toInt() != 0,
                )
            }
            9 -> {
                if (len < 17) throw P2pError.InvalidArgument("short PATH_CHANGED")
                EpAction.PathChanged(readU64Le(buf, p), PathMode.fromByte(buf[p + 8].toInt() and 0xff), readU64Le(buf, p + 9))
            }
            10 -> {
                if (len < 10) throw P2pError.InvalidArgument("short STREAM_OPENED")
                EpAction.StreamOpened(readU64Le(buf, p), readU16Le(buf, p + 8))
            }
            11 -> {
                if (len < 10) throw P2pError.InvalidArgument("short STREAM_DATA")
                EpAction.StreamData(readU64Le(buf, p), readU16Le(buf, p + 8), buf.copyOfRange(p + 10, end))
            }
            12 -> {
                if (len < 10) throw P2pError.InvalidArgument("short STREAM_EOF")
                EpAction.StreamEof(readU64Le(buf, p), readU16Le(buf, p + 8))
            }
            13 -> {
                if (len < 12) throw P2pError.InvalidArgument("short STREAM_RESET")
                EpAction.StreamReset(readU64Le(buf, p), readU16Le(buf, p + 8), readU16Le(buf, p + 10))
            }
            14 -> {
                if (len < 81) throw P2pError.InvalidArgument("short PAIR_FOUND")
                EpAction.PairFound(
                    opId = readU64Le(buf, p),
                    lookupId = buf.copyOfRange(p + 8, p + 40),
                    hostPeerId = buf.copyOfRange(p + 40, p + 72),
                    seq = readU64Le(buf, p + 72),
                    status = buf[p + 80].toInt() and 0xff,
                )
            }
            15 -> {
                if (len < 40) throw P2pError.InvalidArgument("short PAIR_DONE")
                EpAction.PairDone(readU64Le(buf, p), buf.copyOfRange(p + 8, p + 40), buf.copyOfRange(p + 40, end))
            }
            16 -> {
                if (len < 10) throw P2pError.InvalidArgument("short PAIR_FAILED")
                EpAction.PairFailed(readU64Le(buf, p), buf[p + 8].toInt() and 0xff, buf[p + 9].toInt() and 0xff)
            }
            17 -> {
                if (len < 6) throw P2pError.InvalidArgument("short RELAY_STATUS")
                EpAction.RelayStatus(
                    relayIdx = readU32Le(buf, p),
                    state = RelayState.fromByte(buf[p + 4].toInt() and 0xff),
                    errCode = buf[p + 5].toInt() and 0xff,
                    url = String(buf, p + 6, len - 6, Charsets.UTF_8),
                )
            }
            18 -> {
                val (addr, used) = readSockAddr(buf, p, end) ?: throw P2pError.InvalidArgument("invalid SRFLX_CHANGED")
                if (used != len) throw P2pError.InvalidArgument("trailing SRFLX_CHANGED bytes")
                EpAction.SrflxChanged(addr)
            }
            else -> null
        }
    }

    private fun decodeStrictUtf8(buf: ByteArray, off: Int, len: Int): String {
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(buf, off, len)).toString()
        } catch (_: CharacterCodingException) {
            throw P2pError.PairFailed("invalid UTF-8 in enrollment response")
        }
    }

    /**
     * Decodes a canonical unframed `opencode-pair-token/2` `EnrollResp` body:
     * `server_sig_alg(1) || u16_be_bytes(server_pub) || u16_be_str(device_id) || u16_be_str(assigned_name)
     *  || u16_be(n) || u16_be_str(url)*n || u16_be_str(server_name) || u16_be_bytes(ext)`.
     */
    fun decodeEnrollResp(buf: ByteArray): EnrollResp {
        if (buf.size !in MIN_ENROLL_RESP_BODY_LEN..MAX_ENROLL_RESP_BODY_LEN) {
            throw P2pError.PairFailed("enrollment response length out of bounds")
        }
        val sigAlg = buf[0].toInt() and 0xff
        var pos = 1

        fun readLen(minLen: Int, maxLen: Int): Int {
            if (buf.size - pos < 2) throw P2pError.PairFailed("truncated enrollment field length")
            val len = ((buf[pos].toInt() and 0xff) shl 8) or (buf[pos + 1].toInt() and 0xff)
            pos += 2
            if (len < minLen || len > maxLen) throw P2pError.PairFailed("enrollment field length out of bounds")
            if (buf.size - pos < len) throw P2pError.PairFailed("truncated enrollment field")
            return len
        }

        fun readBytes(minLen: Int, maxLen: Int): ByteArray {
            val len = readLen(minLen, maxLen)
            return buf.copyOfRange(pos, pos + len).also { pos += len }
        }

        fun readStr(minLen: Int, maxLen: Int): String {
            val len = readLen(minLen, maxLen)
            return decodeStrictUtf8(buf, pos, len).also { pos += len }
        }

        val serverPub = readBytes(1, MAX_PUB_KEY_LEN)
        if (sigAlg == SIG_ALG_ED25519 && serverPub.size != 32) {
            throw P2pError.PairFailed("invalid Ed25519 server_pub length")
        }
        val deviceId = readStr(1, MAX_DEVICE_ID_LEN)
        val assignedName = readStr(0, MAX_NAME_LEN)
        if (buf.size - pos < 2) throw P2pError.PairFailed("truncated relay URL count")
        val urlCount = ((buf[pos].toInt() and 0xff) shl 8) or (buf[pos + 1].toInt() and 0xff)
        pos += 2
        if (urlCount > MAX_RELAY_URLS) throw P2pError.PairFailed("too many relay URLs in enrollment response")
        val relayUrls = ArrayList<String>(urlCount)
        repeat(urlCount) { relayUrls += readStr(1, MAX_RELAY_URL_LEN) }
        val serverName = readStr(0, MAX_SERVER_NAME_LEN).ifEmpty { null }
        val ext = readBytes(0, MAX_EXT_LEN).takeIf { it.isNotEmpty() }
        if (pos != buf.size) throw P2pError.PairFailed("trailing bytes in enrollment response")
        return EnrollResp(sigAlg, serverPub, deviceId, assignedName, relayUrls, serverName, ext)
    }
}
