package ai.opencode.server.p2p

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Dns
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI

class P2pTokenPairTests {
    private val vectors by lazy {
        val stream = requireNotNull(javaClass.classLoader?.getResourceAsStream("token-pair-v2.json")) {
            "missing token-pair-v2.json test resource"
        }
        Json.parseToJsonElement(stream.bufferedReader().use { it.readText() }).jsonObject
    }

    private fun hex(s: String): ByteArray = P2pCrypto.hexDecodeExact(s, s.length / 2)

    private inline fun <reified T : Throwable> assertThrows(block: () -> Unit) {
        try {
            block()
        } catch (t: Throwable) {
            if (t is T) return
            fail("Expected ${T::class.simpleName}, got ${t::class.simpleName}: ${t.message}")
        }
        fail("Expected ${T::class.simpleName} to be thrown")
    }

    @Test
    fun tokenEncodingsAndUrlParsingMatchV2Vectors() {
        assertEquals(0x0003_0100, BP_VERSION)
        assertEquals(PAIR_ALPN, vectors.getValue("protocol").jsonPrimitive.content)
        assertEquals(2, vectors.getValue("version").jsonPrimitive.int)

        for (el in vectors.getValue("token_encodings").jsonArray) {
            val obj = el.jsonObject
            val raw = hex(obj.getValue("bytes_hex").jsonPrimitive.content)
            val token = obj.getValue("token").jsonPrimitive.content
            assertEquals(token, P2pPairing.encodePairToken(raw))
            assertArrayEquals(raw, P2pPairing.parsePairToken(token))
            assertTrue(P2pPairing.isCanonicalPairToken(token))
        }

        for (el in vectors.getValue("url_parse_valid").jsonArray) {
            val obj = el.jsonObject
            val input = obj.getValue("input").jsonPrimitive.content
            val expected = obj.getValue("bytes_hex").jsonPrimitive.content
            assertEquals(input, expected, P2pCrypto.hexEncode(P2pPairing.parsePairToken(input)))
        }

        val lower = P2pPairing.parsePairToken("abeim0rvzneimaq7zn3u_w")
        assertNotEquals("00112233445566778899aabbccddeeff", P2pCrypto.hexEncode(lower))

        for (el in vectors.getValue("url_parse_invalid").jsonArray) {
            val input = el.jsonObject.getValue("input").jsonPrimitive.content
            assertThrows<P2pError.InvalidCode> { P2pPairing.parsePairToken(input) }
        }
    }

    @Test
    fun codecTlvEpPollAndV2EnrollResp() {
        val tlv = P2pCodec.encodeEndpointConfig(
            EndpointConfig(
                maxConns = 64,
                defaultConn = ConnConfig(
                    protocol = HTTP_ALPN,
                    maxStreamRxBytes = 1024,
                    manualRxCredit = true,
                    idleTimeoutMs = 5000,
                ),
            ),
        )
        assertEquals(4, tlv[0].toInt() and 0xff)
        assertEquals(8, tlv[1].toInt() and 0xff)
        assertEquals(7, tlv[11].toInt() and 0xff)
        assertEquals(17, tlv[22].toInt() and 0xff)
        assertEquals(18, tlv[25 + HTTP_ALPN.length].toInt() and 0xff)
        assertEquals(100, tlv[29 + HTTP_ALPN.length].toInt() and 0xff)

        val batch = ByteArrayOutputStream()
        fun addRec(kind: Int, payload: ByteArray) {
            batch.write(kind)
            val l = payload.size
            batch.write(l and 0xff)
            batch.write((l ushr 8) and 0xff)
            batch.write((l ushr 16) and 0xff)
            batch.write((l ushr 24) and 0xff)
            batch.write(payload)
        }
        // UDP_SEND (5)
        addRec(5, byteArrayOf(4, 127, 0, 0, 1, 0x10, 0x00, 0, 0xaa.toByte(), 0xbb.toByte()))
        // STREAM_DATA (11): conn_id=3, stream_id=7, "hi"
        addRec(11, byteArrayOf(3, 0, 0, 0, 0, 0, 0, 0, 7, 0, 'h'.code.toByte(), 'i'.code.toByte()))
        // DISCONNECTED (8): conn_id=3, peer_id=32B, reason=9 (Revoked), retryable=0, timed_out=0
        addRec(8, ByteArray(43).also { it[0] = 3; it[40] = 9 })
        // RELAY_STATUS (17): relay_idx=256, state=2 (Authed), err=0, url
        val urlBytes = "wss://relay.example/ws".toByteArray()
        addRec(17, byteArrayOf(0, 1, 0, 0, 2, 0) + urlBytes)
        // PAIR_FAILED (16): op_id=5, err=2 (Used), close_reason=0
        addRec(16, byteArrayOf(5, 0, 0, 0, 0, 0, 0, 0, 2, 0))

        val actions = ArrayList<EpAction>()
        assertEquals(5, P2pCodec.decodeEpPoll(batch.toByteArray()) { actions += it })
        val udp = actions[0] as EpAction.UdpSend
        assertEquals(InetSocketAddress("127.0.0.1", 4096), udp.to)
        assertArrayEquals(byteArrayOf(0xaa.toByte(), 0xbb.toByte()), udp.bytes)
        val sd = actions[1] as EpAction.StreamData
        assertEquals(3L, sd.connId)
        assertEquals(7, sd.streamId)
        assertEquals("hi", String(sd.bytes))
        val disc = actions[2] as EpAction.Disconnected
        assertEquals(CloseReason.Revoked, disc.reason)
        assertFalse(disc.retryable)
        assertFalse(disc.timedOut)
        val rs = actions[3] as EpAction.RelayStatus
        assertEquals(256, rs.relayIdx)
        assertEquals(RelayState.Authed, rs.state)
        assertEquals("wss://relay.example/ws", rs.url)
        val pf = actions[4] as EpAction.PairFailed
        assertEquals(5L, pf.opId)
        assertEquals(2, pf.errCode)

        // Canonical v2 EnrollResp decoding.
        val s = vectors.getValue("session").jsonObject
        val serverPub = hex(s.getValue("server_pub_hex").jsonPrimitive.content)
        val valid = ByteArrayOutputStream().apply {
            write(1) // sig_alg = Ed25519
            write(byteArrayOf(0, 32)); write(serverPub)
            write(byteArrayOf(0, 6)); write("dev_01".toByteArray())
            write(byteArrayOf(0, 5)); write("pixel".toByteArray())
            write(byteArrayOf(0, 1))
            write(byteArrayOf(0, 22)); write("wss://relay.example/ws".toByteArray())
            write(byteArrayOf(0, 8)); write("home-box".toByteArray())
            write(byteArrayOf(0, 2, 0xca.toByte(), 0xfe.toByte()))
        }.toByteArray()
        val decoded = P2pCodec.decodeEnrollResp(valid)
        assertEquals(1, decoded.serverSigAlg)
        assertArrayEquals(serverPub, decoded.serverPub)
        assertEquals("dev_01", decoded.deviceID)
        assertEquals("pixel", decoded.assignedName)
        assertEquals(listOf("wss://relay.example/ws"), decoded.relayURLs)
        assertEquals("home-box", decoded.serverName)
        assertArrayEquals(byteArrayOf(0xca.toByte(), 0xfe.toByte()), decoded.ext)

        // Rejects missing ext, trailing bytes, invalid UTF-8, and wrong Ed25519 pubkey length.
        assertThrows<P2pError.PairFailed> { P2pCodec.decodeEnrollResp(valid.copyOf(valid.size - 4)) }
        assertThrows<P2pError.PairFailed> { P2pCodec.decodeEnrollResp(valid + byteArrayOf(0x42)) }
        val badUtf8 = valid.copyOf().also { it[37] = 0xff.toByte() }
        assertThrows<P2pError.PairFailed> { P2pCodec.decodeEnrollResp(badUtf8) }
        val badPub = byteArrayOf(1, 0, 4, 1, 2, 3, 4, 0, 1, 'a'.code.toByte(), 0, 0, 0, 0, 0, 0, 0, 0)
        assertThrows<P2pError.PairFailed> { P2pCodec.decodeEnrollResp(badPub) }
    }

    @Test
    fun pairFailureMappingWsGuardsAndOkHttpVirtualHost() {
        assertTrue(P2pPairing.mapFailure(1, 0, sawRelayAuthed = true).allowsHttpFallback)
        assertTrue(P2pPairing.mapFailure(10, 0, sawRelayAuthed = false).allowsHttpFallback)
        assertTrue(P2pPairing.mapFailure(6, 0, sawRelayAuthed = false).allowsHttpFallback)
        assertFalse(P2pPairing.mapFailure(6, 0, sawRelayAuthed = true).allowsHttpFallback)
        assertEquals(PairStatus.Used, (P2pPairing.mapFailure(2, 0, true) as P2pError.CodeUnavailable).status)
        assertEquals(PairStatus.Closed, (P2pPairing.mapFailure(3, 0, true) as P2pError.CodeUnavailable).status)
        assertFalse(P2pPairing.mapFailure(4, 0, true).allowsHttpFallback)
        assertFalse(P2pPairing.mapFailure(5, 0, true).allowsHttpFallback)

        // Reserved WebSocket close codes are mapped to 1000.
        assertEquals(1000, safeWsCloseCode(1000))
        assertEquals(1000, safeWsCloseCode(1005))
        assertEquals(1000, safeWsCloseCode(1006))
        assertEquals(1000, safeWsCloseCode(1015))
        assertEquals(1000, safeWsCloseCode(999))
        assertEquals(1001, safeWsCloseCode(1001))
        assertEquals(4000, safeWsCloseCode(4000))

        assertTrue(isValidWebSocketUrl("wss://p2p.anoma.ly/ws"))
        assertTrue(isValidWebSocketUrl("ws://127.0.0.1:8080/ws"))
        assertFalse(isValidWebSocketUrl("https://p2p.anoma.ly/ws"))
        assertFalse(isValidWebSocketUrl("file:///etc/passwd"))
        assertFalse(isValidWebSocketUrl("wss://"))

        val peerId = vectors.getValue("session").jsonObject.getValue("server_peer_id_hex").jsonPrimitive.content
        val host = formatP2pVirtualHost(peerId)
        assertEquals(peerId, parseP2pVirtualHost(host))
        assertEquals(peerId, parseP2pVirtualHost("$peerId.p2p"))
        assertEquals(peerId, parseP2pVirtualHost("${peerId.uppercase()}.P2P"))
        assertNull(parseP2pVirtualHost("short.p2p"))
        assertNull(parseP2pVirtualHost("example.com"))

        var delegatedDns = false
        val dns = P2pDns(Dns { delegatedDns = true; emptyList() })
        val resolved = dns.lookup(host)
        assertFalse(delegatedDns)
        assertEquals(1, resolved.size)
        assertEquals(host, resolved[0].hostName)
        assertEquals("127.0.0.1", resolved[0].hostAddress)
        dns.lookup("example.com")
        assertTrue(delegatedDns)

        val fakeProxy = Proxy(Proxy.Type.HTTP, InetSocketAddress("10.0.0.1", 8080))
        val selector = P2pProxySelector {
            object : ProxySelector() {
                override fun select(uri: URI?): List<Proxy> = listOf(fakeProxy)
                override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: java.io.IOException?) = Unit
            }
        }
        assertEquals(listOf(Proxy.NO_PROXY), selector.select(URI("http://$host/api/info")))
        assertEquals(listOf(fakeProxy), selector.select(URI("http://example.com/api/info")))

        // JVM unit tests do not ship arm64-v8a native libs; must report unavailable cleanly.
        assertFalse(BloodP2pNative.isAvailable)
    }
}
