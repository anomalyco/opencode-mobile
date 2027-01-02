package ai.opencode.server.p2p

import java.io.ByteArrayOutputStream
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

internal sealed interface PollAction {
    data class SendUdp(val to: InetSocketAddress, val data: ByteArray) : PollAction
    data class SendRelay(val data: ByteArray) : PollAction
    data class SendSignal(val kind: String, val value: String) : PollAction
    data class Connected(val peerKey: ByteArray?) : PollAction
    data object PathChanged : PollAction
    data class Frame(val streamId: Int, val data: ByteArray) : PollAction
    data object StreamOpened : PollAction
    data class StreamHalfClosed(val streamId: Int) : PollAction
    data class StreamReset(val streamId: Int, val code: Int) : PollAction
    data object HalfClosed : PollAction
    data class Closed(val reason: CloseReason, val retryable: Boolean) : PollAction
    data object NeedIceRestart : PollAction
}

data class EnrollResp(
    val serverPub: ByteArray,
    val deviceId: String,
    val assignedName: String,
    val relayUrls: List<String>,
    val serverName: String?,
    val ext: ByteArray?,
) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is EnrollResp) return false
        return serverPub.contentEquals(other.serverPub) &&
            deviceId == other.deviceId &&
            assignedName == other.assignedName &&
            relayUrls == other.relayUrls &&
            serverName == other.serverName &&
            ((ext == null && other.ext == null) || (ext != null && other.ext != null && ext.contentEquals(other.ext)))
    }

    override fun hashCode(): Int {
        var result = serverPub.contentHashCode()
        result = 31 * result + deviceId.hashCode()
        result = 31 * result + assignedName.hashCode()
        result = 31 * result + relayUrls.hashCode()
        result = 31 * result + (serverName?.hashCode() ?: 0)
        result = 31 * result + (ext?.contentHashCode() ?: 0)
        return result
    }
}

data class PathInfo(
    val mode: PathMode,
    val phase: ConnPhase,
    val rttMs: Long,
)

internal object P2pCodec {
    private const val BP_CFG_MAX_STREAM_RX_BYTES = 4
    private const val BP_CFG_IDLE_TIMEOUT_MS = 7
    private const val BP_CFG_PROTOCOL = 17
    private const val BP_CFG_MANUAL_RX_CREDIT = 18

    private const val BP_ACT_SEND_UDP = 1
    private const val BP_ACT_SEND_RELAY = 2
    private const val BP_ACT_EVENT_CONNECTED = 3
    private const val BP_ACT_EVENT_PATH_CHANGED = 4
    private const val BP_ACT_EVENT_FRAME = 5
    private const val BP_ACT_EVENT_HALF_CLOSED = 6
    private const val BP_ACT_EVENT_CLOSED = 7
    private const val BP_ACT_EVENT_NEED_ICE_RESTART = 8
    private const val BP_ACT_SEND_SIGNAL = 9
    private const val BP_ACT_EVENT_STREAM_OPENED = 10
    private const val BP_ACT_EVENT_STREAM_HALF_CLOSED = 11
    private const val BP_ACT_EVENT_STREAM_RESET = 12

    private const val BP_POLL_HDR_LEN = 7

    private const val MAX_ROLE_LEN = 64
    private const val MAX_NAME_LEN = 128
    private const val MAX_PLATFORM_LEN = 128
    private const val MAX_DEVICE_ID_LEN = 128
    private const val MAX_RELAY_URLS = 16
    private const val MAX_RELAY_URL_LEN = 512
    private const val MAX_SERVER_NAME_LEN = 128
    private const val MAX_EXT_LEN = 1024

    const val MIN_ENROLL_RESP_BODY_LEN = 32 + 6 + 1
    const val MAX_ENROLL_RESP_BODY_LEN = 32 + 6 +
        MAX_DEVICE_ID_LEN +
        MAX_NAME_LEN +
        MAX_RELAY_URLS * (2 + MAX_RELAY_URL_LEN) +
        (2 + MAX_SERVER_NAME_LEN) +
        (2 + MAX_EXT_LEN)

    fun isValidProtocol(proto: String): Boolean {
        if (proto.isEmpty() || proto.length > 64) return false
        return proto.all { it.code in 0x21..0x7e }
    }

    fun encodeConnConfig(cfg: ConnConfig): ByteArray {
        val out = ByteArrayOutputStream(64)
        cfg.maxStreamRxBytes?.let { v ->
            out.write(BP_CFG_MAX_STREAM_RX_BYTES)
            out.writeU16Le(8)
            out.writeU64Le(v)
        }
        cfg.idleTimeoutMs?.let { v ->
            out.write(BP_CFG_IDLE_TIMEOUT_MS)
            out.writeU16Le(8)
            out.writeU64Le(v)
        }
        val proto = cfg.protocol
        if (!proto.isNullOrEmpty()) {
            if (!isValidProtocol(proto)) throw P2pError.InvalidArgument("invalid p2p protocol: $proto")
            val raw = proto.toByteArray(Charsets.US_ASCII)
            out.write(BP_CFG_PROTOCOL)
            out.writeU16Le(raw.size)
            out.write(raw)
        }
        cfg.manualRxCredit?.let { manual ->
            out.write(BP_CFG_MANUAL_RX_CREDIT)
            out.writeU16Le(1)
            out.write(if (manual) 1 else 0)
        }
        return out.toByteArray()
    }

    fun decodePollBatch(buf: ByteArray, length: Int = buf.size, visit: (PollAction) -> Unit): Int {
        var pos = 0
        var count = 0
        while (pos < length) {
            if (length - pos < BP_POLL_HDR_LEN) {
                throw P2pError.InvalidArgument("truncated poll batch header")
            }
            val kind = buf[pos].toInt() and 0xff
            val streamId = readU16Le(buf, pos + 1)
            val lenLong = readU32Le(buf, pos + 3)
            val start = pos + BP_POLL_HDR_LEN
            if (lenLong > (length - start).toLong()) {
                throw P2pError.InvalidArgument("truncated poll batch payload")
            }
            val len = lenLong.toInt()
            val end = start + len
            pos = end
            count += 1

            when (kind) {
                BP_ACT_SEND_UDP -> decodeSendUdp(buf, start, len)?.let(visit)
                BP_ACT_SEND_RELAY -> visit(PollAction.SendRelay(buf.copyOfRange(start, end)))
                BP_ACT_EVENT_FRAME -> visit(PollAction.Frame(streamId, buf.copyOfRange(start, end)))
                BP_ACT_EVENT_CONNECTED -> if (len > 0) {
                    val peerKey = if (len >= 34 && (buf[start + 1].toInt() and 0xff) == 1) {
                        buf.copyOfRange(start + 2, start + 34)
                    } else {
                        null
                    }
                    visit(PollAction.Connected(peerKey))
                }
                BP_ACT_EVENT_PATH_CHANGED -> if (len >= 9) visit(PollAction.PathChanged)
                BP_ACT_EVENT_STREAM_OPENED -> visit(PollAction.StreamOpened)
                BP_ACT_EVENT_STREAM_HALF_CLOSED -> visit(PollAction.StreamHalfClosed(streamId))
                BP_ACT_EVENT_STREAM_RESET -> {
                    val code = if (len >= 2) readU16Le(buf, start) else 0
                    visit(PollAction.StreamReset(streamId, code))
                }
                BP_ACT_EVENT_HALF_CLOSED -> visit(PollAction.HalfClosed)
                BP_ACT_EVENT_CLOSED -> {
                    val reason = CloseReason.fromCode(if (len >= 1) buf[start].toInt() and 0xff else 8)
                    val retryable = len >= 2 && (buf[start + 1].toInt() and 0xff) == 1
                    visit(PollAction.Closed(reason, retryable))
                }
                BP_ACT_EVENT_NEED_ICE_RESTART -> visit(PollAction.NeedIceRestart)
                BP_ACT_SEND_SIGNAL -> if (len >= 2) {
                    val klen = readU16Le(buf, start)
                    if (2 + klen <= len) {
                        val sigKind = decodeUtf8StrictOrNull(buf, start + 2, klen)
                        val sigVal = decodeUtf8StrictOrNull(buf, start + 2 + klen, len - 2 - klen)
                        if (sigKind != null && sigVal != null) {
                            visit(PollAction.SendSignal(sigKind, sigVal))
                        }
                    }
                }
            }
        }
        return count
    }

    private fun decodeSendUdp(buf: ByteArray, start: Int, len: Int): PollAction.SendUdp? {
        if (len < 8) return null
        val end = start + len
        return when (buf[start].toInt() and 0xff) {
            4 -> {
                val ip = InetAddress.getByAddress(buf.copyOfRange(start + 1, start + 5))
                val port = readU16Be(buf, start + 5)
                val f = start + 7
                val dataOff = when (buf[f].toInt() and 0xff) {
                    0 -> f + 1
                    4 -> f + 7
                    6 -> f + 19
                    else -> return null
                }
                if (dataOff > end) return null
                PollAction.SendUdp(InetSocketAddress(ip, port), buf.copyOfRange(dataOff, end))
            }
            6 -> {
                if (len < 20) return null
                val ip = InetAddress.getByAddress(buf.copyOfRange(start + 1, start + 17))
                val port = readU16Be(buf, start + 17)
                val f = start + 19
                val dataOff = when (buf[f].toInt() and 0xff) {
                    0 -> f + 1
                    6 -> f + 19
                    4 -> f + 7
                    else -> return null
                }
                if (dataOff > end) return null
                PollAction.SendUdp(InetSocketAddress(ip, port), buf.copyOfRange(dataOff, end))
            }
            else -> null
        }
    }

    fun encodeEnrollReq(ed25519Pub: ByteArray, role: String, name: String, platform: String): ByteArray {
        if (ed25519Pub.size != 32) throw P2pError.InvalidArgument("ed25519_pub must be 32 bytes")
        val out = ByteArrayOutputStream(32 + 6 + role.length + name.length + platform.length)
        out.write(ed25519Pub)
        pushU16BeStr(out, role, 1, MAX_ROLE_LEN, "role")
        pushU16BeStr(out, name, 0, MAX_NAME_LEN, "name")
        pushU16BeStr(out, platform, 0, MAX_PLATFORM_LEN, "platform")
        return out.toByteArray()
    }

    private fun pushU16BeStr(out: ByteArrayOutputStream, value: String, minLen: Int, maxLen: Int, label: String) {
        val raw = value.toByteArray(Charsets.UTF_8)
        if (raw.size !in minLen..maxLen) {
            throw P2pError.InvalidArgument("enrollment $label length ${raw.size} out of bounds ($minLen..$maxLen)")
        }
        out.write((raw.size ushr 8) and 0xff)
        out.write(raw.size and 0xff)
        out.write(raw)
    }

    fun decodeEnrollResp(buf: ByteArray, offset: Int = 0, length: Int = buf.size - offset): EnrollResp {
        if (length !in MIN_ENROLL_RESP_BODY_LEN..MAX_ENROLL_RESP_BODY_LEN) {
            throw P2pError.PairFailed("enrollment response length out of bounds")
        }
        val end = offset + length
        val serverPub = buf.copyOfRange(offset, offset + 32)
        var pos = offset + 32

        fun readStr(minLen: Int, maxLen: Int): String {
            if (end - pos < 2) throw P2pError.PairFailed("truncated enrollment response")
            val len = readU16Be(buf, pos)
            pos += 2
            if (len !in minLen..maxLen) throw P2pError.PairFailed("enrollment string length out of bounds")
            if (end - pos < len) throw P2pError.PairFailed("truncated enrollment string")
            val s = decodeUtf8StrictOrNull(buf, pos, len)
                ?: throw P2pError.PairFailed("invalid UTF-8 in enrollment response")
            pos += len
            return s
        }

        val deviceId = readStr(1, MAX_DEVICE_ID_LEN)
        val assignedName = readStr(0, MAX_NAME_LEN)
        if (end - pos < 2) throw P2pError.PairFailed("truncated relay URL count")
        val urlCount = readU16Be(buf, pos)
        pos += 2
        if (urlCount > MAX_RELAY_URLS) throw P2pError.PairFailed("too many relay URLs in enrollment response")
        val relayUrls = ArrayList<String>(urlCount)
        repeat(urlCount) {
            relayUrls += readStr(1, MAX_RELAY_URL_LEN)
        }
        var serverName: String? = null
        var ext: ByteArray? = null
        if (pos < end) {
            val sn = readStr(0, MAX_SERVER_NAME_LEN)
            if (sn.isNotEmpty()) serverName = sn
        }
        if (pos < end) {
            if (end - pos < 2) throw P2pError.PairFailed("truncated enrollment ext length")
            val elen = readU16Be(buf, pos)
            pos += 2
            if (elen > MAX_EXT_LEN) throw P2pError.PairFailed("enrollment ext exceeds maximum length")
            if (end - pos < elen) throw P2pError.PairFailed("truncated enrollment ext body")
            if (elen > 0) ext = buf.copyOfRange(pos, pos + elen)
            pos += elen
        }
        if (pos != end) throw P2pError.PairFailed("trailing bytes in enrollment response")
        return EnrollResp(serverPub, deviceId, assignedName, relayUrls, serverName, ext)
    }

    fun decodePathInfo(buf: ByteArray, length: Int = buf.size): PathInfo? {
        if (length < 29) return null
        val mode = PathMode.fromByte(buf[0].toInt() and 0xff)
        val phase = ConnPhase.fromCode(buf[1].toInt() and 0xff)
        var rtt = 0L
        for (i in 0 until 8) {
            rtt = rtt or ((buf[2 + i].toLong() and 0xffL) shl (i * 8))
        }
        return PathInfo(mode, phase, rtt)
    }

    private fun decodeUtf8StrictOrNull(buf: ByteArray, offset: Int, length: Int): String? {
        val decoder = Charsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        return try {
            decoder.decode(ByteBuffer.wrap(buf, offset, length)).toString()
        } catch (_: CharacterCodingException) {
            null
        }
    }

    private fun ByteArrayOutputStream.writeU16Le(v: Int) {
        write(v and 0xff)
        write((v ushr 8) and 0xff)
    }

    private fun ByteArrayOutputStream.writeU64Le(v: Long) {
        for (i in 0 until 8) write(((v ushr (i * 8)) and 0xffL).toInt())
    }

    private fun readU16Le(buf: ByteArray, off: Int): Int =
        (buf[off].toInt() and 0xff) or ((buf[off + 1].toInt() and 0xff) shl 8)

    private fun readU16Be(buf: ByteArray, off: Int): Int =
        ((buf[off].toInt() and 0xff) shl 8) or (buf[off + 1].toInt() and 0xff)

    private fun readU32Le(buf: ByteArray, off: Int): Long =
        (buf[off].toLong() and 0xffL) or
            ((buf[off + 1].toLong() and 0xffL) shl 8) or
            ((buf[off + 2].toLong() and 0xffL) shl 16) or
            ((buf[off + 3].toLong() and 0xffL) shl 24)
}
