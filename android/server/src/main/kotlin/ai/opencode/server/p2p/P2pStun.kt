package ai.opencode.server.p2p

import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.Inet6Address
import java.net.InetAddress
import java.net.InetSocketAddress

internal data class StunMappedV4(val ip: Inet4Address, val port: Int)

internal object P2pStun {
    private const val STUN_BINDING_REQUEST = 0x0001
    private const val STUN_BINDING_SUCCESS = 0x0101
    private const val STUN_MAGIC_COOKIE = 0x2112_a442
    private const val STUN_ATTR_MAPPED_ADDR = 0x0001
    private const val STUN_ATTR_XOR_MAPPED_ADDR = 0x0020

    val LOCALHOST_V4: Inet4Address = InetAddress.getByAddress(byteArrayOf(127, 0, 0, 1)) as Inet4Address
    val LOCALHOST_V6: Inet6Address = InetAddress.getByAddress(
        ByteArray(16).also { it[15] = 1 },
    ) as Inet6Address

    fun parseHostPort(addr: String): Pair<String, Int>? {
        val trimmed = addr.trim()
        if (trimmed.startsWith("[")) {
            val close = trimmed.indexOf(']')
            if (close <= 1 || close + 2 > trimmed.length || trimmed[close + 1] != ':') return null
            val host = trimmed.substring(1, close)
            val port = trimmed.substring(close + 2).toIntOrNull() ?: return null
            return if (port in 1..65535) host to port else null
        }
        val colon = trimmed.lastIndexOf(':')
        if (colon <= 0 || colon == trimmed.lastIndex) return null
        val host = trimmed.substring(0, colon)
        val port = trimmed.substring(colon + 1).toIntOrNull() ?: return null
        return if (port in 1..65535) host to port else null
    }

    fun resolveStunV4(addr: String): InetSocketAddress? {
        val (host, port) = parseHostPort(addr) ?: return null
        return try {
            val v4 = InetAddress.getAllByName(host).firstOrNull { it is Inet4Address } ?: return null
            InetSocketAddress(v4, port)
        } catch (_: Exception) {
            null
        }
    }

    fun buildBindingRequest(txId: ByteArray): ByteArray {
        require(txId.size == 12) { "STUN transaction ID must be 12 bytes" }
        val pkt = ByteArray(20)
        pkt[0] = (STUN_BINDING_REQUEST ushr 8).toByte()
        pkt[1] = (STUN_BINDING_REQUEST and 0xff).toByte()
        pkt[4] = (STUN_MAGIC_COOKIE ushr 24).toByte()
        pkt[5] = (STUN_MAGIC_COOKIE ushr 16).toByte()
        pkt[6] = (STUN_MAGIC_COOKIE ushr 8).toByte()
        pkt[7] = (STUN_MAGIC_COOKIE and 0xff).toByte()
        System.arraycopy(txId, 0, pkt, 8, 12)
        return pkt
    }

    fun parseBindingResponse(pkt: ByteArray, length: Int, expectedTxId: ByteArray): StunMappedV4? {
        if (length < 20 || expectedTxId.size != 12) return null
        val msgType = readU16Be(pkt, 0)
        if (msgType != STUN_BINDING_SUCCESS) return null
        val msgLen = readU16Be(pkt, 2)
        if (20 + msgLen > length) return null
        if (readI32Be(pkt, 4) != STUN_MAGIC_COOKIE) return null
        for (i in 0 until 12) {
            if (pkt[8 + i] != expectedTxId[i]) return null
        }

        var fallback: StunMappedV4? = null
        var pos = 20
        val end = 20 + msgLen
        while (pos + 4 <= end) {
            val attrType = readU16Be(pkt, pos)
            val attrLen = readU16Be(pkt, pos + 2)
            val valuePos = pos + 4
            if (valuePos + attrLen > end) break
            if ((attrType == STUN_ATTR_XOR_MAPPED_ADDR || attrType == STUN_ATTR_MAPPED_ADDR) &&
                attrLen >= 8 &&
                (pkt[valuePos + 1].toInt() and 0xff) == 0x01
            ) {
                val xor = attrType == STUN_ATTR_XOR_MAPPED_ADDR
                val rawPort = readU16Be(pkt, valuePos + 2)
                val rawIp = readI32Be(pkt, valuePos + 4)
                val port = if (xor) rawPort xor (STUN_MAGIC_COOKIE ushr 16) else rawPort
                val ipBe = if (xor) rawIp xor STUN_MAGIC_COOKIE else rawIp
                if (port in 1..65535) {
                    val ip = InetAddress.getByAddress(
                        byteArrayOf(
                            (ipBe ushr 24).toByte(),
                            (ipBe ushr 16).toByte(),
                            (ipBe ushr 8).toByte(),
                            ipBe.toByte(),
                        ),
                    ) as Inet4Address
                    val mapped = StunMappedV4(ip, port)
                    if (xor) return mapped
                    fallback = mapped
                }
            }
            val padded = (attrLen + 3) and 3.inv()
            pos = valuePos + padded
        }
        return fallback
    }

    fun discoverLocalV4(): List<Inet4Address> {
        val out = ArrayList<Inet4Address>(4)
        for (probe in listOf("1.1.1.1", "10.255.255.254", "192.168.0.1")) {
            try {
                DatagramSocket().use { sock ->
                    sock.connect(InetAddress.getByName(probe), 80)
                    val local = sock.localAddress
                    if (local is Inet4Address && !local.isAnyLocalAddress && local !in out) {
                        out += local
                    }
                }
            } catch (_: Exception) {
            }
        }
        if (LOCALHOST_V4 !in out) out += LOCALHOST_V4
        return out
    }

    fun discoverLocalV6(): List<Inet6Address> {
        val out = ArrayList<Inet6Address>(2)
        try {
            DatagramSocket().use { sock ->
                sock.connect(InetAddress.getByName("2606:4700:4700::1111"), 80)
                val local = sock.localAddress
                if (local is Inet6Address && !local.isAnyLocalAddress && !local.isLinkLocalAddress && local !in out) {
                    out += local
                }
            }
        } catch (_: Exception) {
        }
        if (LOCALHOST_V6 !in out) out += LOCALHOST_V6
        return out
    }

    fun matchLocalV4(ifaces: List<Inet4Address>, remote: Inet4Address): Inet4Address {
        if (remote.isLoopbackAddress && LOCALHOST_V4 in ifaces) return LOCALHOST_V4
        return ifaces.firstOrNull { !it.isLoopbackAddress } ?: ifaces.firstOrNull() ?: LOCALHOST_V4
    }

    fun matchLocalV6(ifaces: List<Inet6Address>, remote: Inet6Address): Inet6Address {
        if (remote.isLoopbackAddress && LOCALHOST_V6 in ifaces) return LOCALHOST_V6
        return ifaces.firstOrNull { !it.isLoopbackAddress } ?: ifaces.firstOrNull() ?: LOCALHOST_V6
    }

    fun ipv4ToBeInt(addr: Inet4Address): Int = readI32Be(addr.address, 0)

    private fun readU16Be(buf: ByteArray, off: Int): Int =
        ((buf[off].toInt() and 0xff) shl 8) or (buf[off + 1].toInt() and 0xff)

    private fun readI32Be(buf: ByteArray, off: Int): Int =
        ((buf[off].toInt() and 0xff) shl 24) or
            ((buf[off + 1].toInt() and 0xff) shl 16) or
            ((buf[off + 2].toInt() and 0xff) shl 8) or
            (buf[off + 3].toInt() and 0xff)
}
