package ai.opencode.server.p2p

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Dns
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.net.Inet4Address
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI

class P2pTokenPairTests {
    private val vectors by lazy {
        val stream = checkNotNull(javaClass.classLoader?.getResourceAsStream("token-pair-v1.json")) {
            "missing token-pair-v1.json"
        }
        Json.parseToJsonElement(stream.bufferedReader().use { it.readText() }).jsonObject
    }

    private fun hex(s: String): ByteArray = P2pCrypto.hexDecodeExact(s, s.length / 2)

    private inline fun <reified T : Throwable> assertThrows(block: () -> Unit): T {
        try {
            block()
        } catch (t: Throwable) {
            if (t is T) return t
            throw AssertionError("Expected ${T::class.java.simpleName}, got ${t::class.java.simpleName}: ${t.message}", t)
        }
        fail("Expected ${T::class.java.simpleName} to be thrown")
        throw AssertionError()
    }

    @Test
    fun tokenEncodingsMatchVectors() {
        for (item in vectors.getValue("token_encodings").jsonArray) {
            val obj = item.jsonObject
            val bytesHex = obj.getValue("bytes_hex").jsonPrimitive.content
            val token = obj.getValue("token").jsonPrimitive.content
            val raw = hex(bytesHex)
            assertEquals(token, P2pPairing.encodePairToken(raw))
            assertArrayEquals(raw, P2pPairing.parsePairToken(token))
            assertTrue(P2pPairing.isCanonicalPairToken(token))
        }
    }

    @Test
    fun urlParseValidAndInvalidMatchVectors() {
        for (item in vectors.getValue("url_parse_valid").jsonArray) {
            val obj = item.jsonObject
            val input = obj.getValue("input").jsonPrimitive.content
            val expected = obj.getValue("bytes_hex").jsonPrimitive.content
            assertEquals(input, expected, P2pCrypto.hexEncode(P2pPairing.parsePairToken(input)))
        }
        val extra = listOf(
            "opencode://link#ABEiM0RVZneImaq7zN3u_w",
            "https://opencode.ai/link#ABEiM0RVZneImaq7zN3u_w",
            "opencode://pair#ABEiM0RVZneImaq7zN3u_w",
        )
        for (input in extra) {
            assertEquals(input, "00112233445566778899aabbccddeeff", P2pCrypto.hexEncode(P2pPairing.parsePairToken(input)))
        }
        // Case sensitivity: lowercasing changes the decoded bytes.
        val lower = P2pPairing.parsePairToken("abeim0rvzneimaq7zn3u_w")
        assertFalse(lower.contentEquals(hex("00112233445566778899aabbccddeeff")))

        for (item in vectors.getValue("url_parse_invalid").jsonArray) {
            val input = item.jsonObject.getValue("input").jsonPrimitive.content
            assertThrows<P2pError.InvalidCode> { P2pPairing.parsePairToken(input) }
        }
    }

    @Test
    fun fullSessionMatchesVectorsAndRejectsReplay() {
        val s = vectors.getValue("session").jsonObject
        val token = P2pPairing.parsePairToken(s.getValue("token").jsonPrimitive.content)
        val keys = P2pPairing.deriveTokenKeys(token)
        keys.use {
            assertEquals(s.getValue("lookup_seed_hex").jsonPrimitive.content, P2pCrypto.hexEncode(it.lookupSeed))
            assertEquals(s.getValue("lookup_pub_hex").jsonPrimitive.content, P2pCrypto.hexEncode(it.lookupPub))
            assertEquals(s.getValue("lookup_hash_hex").jsonPrimitive.content, P2pCrypto.hexEncode(it.lookupHash))
            assertEquals(s.getValue("psk_hex").jsonPrimitive.content, P2pCrypto.hexEncode(it.psk))

            val reqObj = s.getValue("enroll_req").jsonObject
            val (joiner, reqFrame) = TokenJoiner.start(
                keys = it,
                clientSeed = hex(s.getValue("joiner_sk_hex").jsonPrimitive.content),
                role = reqObj.getValue("role").jsonPrimitive.content,
                name = reqObj.getValue("name").jsonPrimitive.content,
                platform = reqObj.getValue("platform").jsonPrimitive.content,
                nonceJ = hex(s.getValue("nonce_j_hex").jsonPrimitive.content),
                ephJSk = hex(s.getValue("eph_j_sk_hex").jsonPrimitive.content),
            )
            assertEquals(s.getValue("token_req_hex").jsonPrimitive.content, P2pCrypto.hexEncode(reqFrame))

            val respFrame = hex(s.getValue("token_resp_hex").jsonPrimitive.content)
            val resp = joiner.finish(respFrame)
            val expectedResp = s.getValue("enroll_resp").jsonObject
            assertEquals(s.getValue("server_pub_hex").jsonPrimitive.content, P2pCrypto.hexEncode(resp.serverPub))
            assertEquals(expectedResp.getValue("device_id").jsonPrimitive.content, resp.deviceId)
            assertEquals(expectedResp.getValue("assigned_name").jsonPrimitive.content, resp.assignedName)
            assertEquals(
                expectedResp.getValue("relay_urls").jsonArray.map { u -> u.jsonPrimitive.content },
                resp.relayUrls,
            )
            assertEquals(expectedResp.getValue("server_name").jsonPrimitive.content, resp.serverName)
            assertEquals(expectedResp.getValue("ext_hex").jsonPrimitive.content, P2pCrypto.hexEncode(resp.ext!!))

            assertThrows<P2pError.PairFailed> { joiner.finish(respFrame) }
        }
        assertArrayEquals(ByteArray(32), keys.lookupSeed)
        assertArrayEquals(ByteArray(32), keys.psk)
    }

    @Test
    fun minimalSessionMatchesVectors() {
        val s = vectors.getValue("session").jsonObject
        val m = vectors.getValue("minimal_session").jsonObject
        val keys = P2pPairing.deriveTokenKeys(P2pPairing.parsePairToken(m.getValue("token").jsonPrimitive.content))
        keys.use {
            val (joiner, reqFrame) = TokenJoiner.start(
                keys = it,
                clientSeed = hex(s.getValue("joiner_sk_hex").jsonPrimitive.content),
                role = "worker",
                name = "",
                platform = "",
                nonceJ = hex(s.getValue("nonce_j_hex").jsonPrimitive.content),
                ephJSk = hex(s.getValue("eph_j_sk_hex").jsonPrimitive.content),
            )
            assertEquals(m.getValue("token_req_hex").jsonPrimitive.content, P2pCrypto.hexEncode(reqFrame))
            val resp = joiner.finish(hex(m.getValue("token_resp_hex").jsonPrimitive.content))
            assertEquals(s.getValue("server_pub_hex").jsonPrimitive.content, P2pCrypto.hexEncode(resp.serverPub))
            assertNull(resp.serverName)
            assertNull(resp.ext)
            assertTrue(resp.relayUrls.isEmpty())
        }
    }

    @Test
    fun negativeFramesAndTamperingRejected() {
        val s = vectors.getValue("session").jsonObject
        val neg = vectors.getValue("negative_frames").jsonObject
        val reqObj = s.getValue("enroll_req").jsonObject
        val validResp = hex(s.getValue("token_resp_hex").jsonPrimitive.content)

        fun newJoiner(): TokenJoiner {
            val keys = P2pPairing.deriveTokenKeys(P2pPairing.parsePairToken(s.getValue("token").jsonPrimitive.content))
            return keys.use {
                TokenJoiner.start(
                    keys = it,
                    clientSeed = hex(s.getValue("joiner_sk_hex").jsonPrimitive.content),
                    role = reqObj.getValue("role").jsonPrimitive.content,
                    name = reqObj.getValue("name").jsonPrimitive.content,
                    platform = reqObj.getValue("platform").jsonPrimitive.content,
                    nonceJ = hex(s.getValue("nonce_j_hex").jsonPrimitive.content),
                    ephJSk = hex(s.getValue("eph_j_sk_hex").jsonPrimitive.content),
                ).first
            }
        }

        val badSig = newJoiner()
        assertThrows<P2pError.PairFailed> { badSig.finish(hex(neg.getValue("bad_host_sig_resp_hex").jsonPrimitive.content)) }
        assertThrows<P2pError.PairFailed> { badSig.finish(validResp) }

        assertThrows<P2pError.PairFailed> {
            newJoiner().finish(hex(neg.getValue("low_order_eph_h_resp_hex").jsonPrimitive.content))
        }

        val tamperedCt = validResp.copyOf().also { it[it.lastIndex] = (it.last().toInt() xor 1).toByte() }
        assertThrows<P2pError.PairFailed> { newJoiner().finish(tamperedCt) }

        val tamperedAad = validResp.copyOf().also { it[10] = (it[10].toInt() xor 1).toByte() }
        assertThrows<P2pError.PairFailed> { newJoiner().finish(tamperedAad) }

        val badHeader = validResp.copyOf().also { it[1] = 0x01 }
        assertThrows<P2pError.PairFailed> { newJoiner().finish(badHeader) }

        assertThrows<P2pError.PairFailed> { newJoiner().finish(ByteArray(184)) }
        assertThrows<P2pError.PairFailed> { newJoiner().finish(ByteArray(9821)) }
    }

    @Test
    fun strictEd25519RejectsNonCanonicalAndSmallOrderPoints() {
        val msg = "hello".toByteArray()
        val id = P2pIdentity.fromSeed(ByteArray(32) { 0x42 })
        val validSig = id.sign(msg)
        assertTrue(P2pCrypto.verifyEd25519Strict(id.publicKey, msg, validSig))

        val identityPt = ByteArray(32).also { it[0] = 1 }
        val zeroSig = ByteArray(64).also { System.arraycopy(identityPt, 0, it, 0, 32) }
        assertFalse(P2pCrypto.verifyEd25519Strict(identityPt, msg, zeroSig))

        // All 8 small-order torsion points + -0 encodings + y >= p + y = p - 1.
        val badPoints = listOf(
            "0000000000000000000000000000000000000000000000000000000000000000", // y=0, +
            "0000000000000000000000000000000000000000000000000000000000000080", // y=0, -
            "0100000000000000000000000000000000000000000000000000000000000000", // y=1 (I)
            "0100000000000000000000000000000000000000000000000000000000000080", // y=1, -0
            "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", // y=p-1
            "ecffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff", // y=p-1, -0
            "edffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", // y=p
            "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff7f", // y>p
            "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc05", // order 8 (+)
            "26e8958fc2b227b045c3f489f2ef98f0d5dfac05d3c63339b13802886d53fc85", // order 8 (-)
            "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac037a", // order 8 (+)
            "c7176a703d4dd84fba3c0b760d10670f2a2053fa2c39ccc64ec7fd7792ac03fa", // order 8 (-)
        )
        for (ptHex in badPoints) {
            val pt = hex(ptHex)
            assertFalse("A=$ptHex", P2pCrypto.verifyEd25519Strict(pt, msg, validSig))
            val sigWithBadR = validSig.copyOf().also { System.arraycopy(pt, 0, it, 0, 32) }
            assertFalse("R=$ptHex", P2pCrypto.verifyEd25519Strict(id.publicKey, msg, sigWithBadR))
        }

        // S == L and S > L
        val lBytes = hex("edd3f55c1a631258d69cf7a2def9de1400000000000000000000000000000010")
        val sigEqL = validSig.copyOf().also { System.arraycopy(lBytes, 0, it, 32, 32) }
        assertFalse(P2pCrypto.verifyEd25519Strict(id.publicKey, msg, sigEqL))
        val sigGtL = sigEqL.copyOf().also { it[32] = (it[32].toInt() + 1).toByte() }
        assertFalse(P2pCrypto.verifyEd25519Strict(id.publicKey, msg, sigGtL))
    }

    @Test
    fun codecTlvPollBatchAndEnrollResp() {
        val tlv = P2pCodec.encodeConnConfig(
            ConnConfig(protocol = HTTP_ALPN, maxStreamRxBytes = 1024, manualRxCredit = true, idleTimeoutMs = 5000),
        )
        assertEquals(4, tlv[0].toInt() and 0xff)
        assertEquals(8, tlv[1].toInt() and 0xff)
        assertEquals(7, tlv[11].toInt() and 0xff)
        assertEquals(17, tlv[22].toInt() and 0xff)
        assertEquals(18, tlv[25 + HTTP_ALPN.length].toInt() and 0xff)
        assertEquals(1, tlv.last().toInt() and 0xff)

        val batch = ByteArrayOutputStream()
        fun addRec(kind: Int, sid: Int, payload: ByteArray) {
            batch.write(kind)
            batch.write(sid and 0xff)
            batch.write((sid ushr 8) and 0xff)
            val l = payload.size
            batch.write(l and 0xff)
            batch.write((l ushr 8) and 0xff)
            batch.write((l ushr 16) and 0xff)
            batch.write((l ushr 24) and 0xff)
            batch.write(payload)
        }
        addRec(1, 0, byteArrayOf(4, 127, 0, 0, 1, 0x10, 0x00, 0, 0xaa.toByte(), 0xbb.toByte()))
        addRec(5, 7, "hi".toByteArray())
        addRec(7, 0, byteArrayOf(9, 0))
        val actions = ArrayList<PollAction>()
        assertEquals(3, P2pCodec.decodePollBatch(batch.toByteArray()) { actions += it })
        val udp = actions[0] as PollAction.SendUdp
        assertEquals(InetSocketAddress("127.0.0.1", 4096), udp.to)
        assertArrayEquals(byteArrayOf(0xaa.toByte(), 0xbb.toByte()), udp.data)
        assertEquals(7, (actions[1] as PollAction.Frame).streamId)
        assertEquals(CloseReason.Revoked, (actions[2] as PollAction.Closed).reason)
        assertFalse((actions[2] as PollAction.Closed).retryable)

        // EnrollResp rejects invalid UTF-8 and trailing bytes.
        val badUtf8 = ByteArrayOutputStream().apply {
            write(ByteArray(32))
            write(byteArrayOf(0, 1, 0xff.toByte()))
            write(byteArrayOf(0, 0, 0, 0))
        }.toByteArray()
        assertThrows<P2pError.PairFailed> { P2pCodec.decodeEnrollResp(badUtf8) }

        val trailing = ByteArrayOutputStream().apply {
            write(ByteArray(32))
            write(byteArrayOf(0, 1, 'a'.code.toByte()))
            write(byteArrayOf(0, 0, 0, 0))
            write(byteArrayOf(0, 0)) // server_name
            write(byteArrayOf(0, 0)) // ext
            write(byteArrayOf(0x42)) // trailing
        }.toByteArray()
        assertThrows<P2pError.PairFailed> { P2pCodec.decodeEnrollResp(trailing) }
    }

    @Test
    fun stunAndOkHttpVirtualHost() {
        val tx = ByteArray(12) { it.toByte() }
        val req = P2pStun.buildBindingRequest(tx)
        assertEquals(20, req.size)
        // XOR-MAPPED-ADDRESS for 203.0.113.5:54321
        val portXor = 54321 xor 0x2112
        val ipXor = ((203 shl 24) or (0 shl 16) or (113 shl 8) or 5) xor 0x2112_a442
        val resp = ByteArray(32)
        resp[0] = 0x01; resp[1] = 0x01
        resp[2] = 0x00; resp[3] = 12
        resp[4] = 0x21; resp[5] = 0x12; resp[6] = 0xa4.toByte(); resp[7] = 0x42
        System.arraycopy(tx, 0, resp, 8, 12)
        resp[20] = 0x00; resp[21] = 0x20; resp[22] = 0x00; resp[23] = 8
        resp[24] = 0x00; resp[25] = 0x01
        resp[26] = (portXor ushr 8).toByte(); resp[27] = portXor.toByte()
        resp[28] = (ipXor ushr 24).toByte(); resp[29] = (ipXor ushr 16).toByte()
        resp[30] = (ipXor ushr 8).toByte(); resp[31] = ipXor.toByte()
        val mapped = P2pStun.parseBindingResponse(resp, resp.size, tx)
        assertNotNull(mapped)
        assertEquals(InetAddress.getByName("203.0.113.5") as Inet4Address, mapped!!.ip)
        assertEquals(54321, mapped.port)

        val pub = "a09aa5f47a6759802ff955f8dc2d2a14a5c99d23be97f864127ff9383455a4f0"
        val host = formatP2pVirtualHost(pub)
        assertEquals(pub, parseP2pVirtualHost(host))
        assertEquals(pub, parseP2pVirtualHost("$pub.p2p"))
        assertEquals(pub, parseP2pVirtualHost("${pub.uppercase()}.P2P"))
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
