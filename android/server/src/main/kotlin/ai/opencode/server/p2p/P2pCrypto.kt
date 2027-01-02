package ai.opencode.server.p2p

import com.google.crypto.tink.subtle.Ed25519Sign
import com.google.crypto.tink.subtle.Ed25519Verify
import com.google.crypto.tink.subtle.X25519
import java.security.GeneralSecurityException
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.Arrays
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

internal class P2pIdentity private constructor(
    private val seedBytes: ByteArray,
    private val signer: Ed25519Sign,
    val publicKey: ByteArray,
    val idHex: String,
) {
    fun seedCopy(): ByteArray = seedBytes.copyOf()

    fun sign(message: ByteArray): ByteArray = signer.sign(message)

    fun wipe() {
        P2pCrypto.wipeBytes(seedBytes)
    }

    companion object {
        fun fromSeed(seed: ByteArray): P2pIdentity {
            if (seed.size != 32) throw P2pError.InvalidArgument("invalid Ed25519 seed length")
            return try {
                val copy = seed.copyOf()
                val pair = Ed25519Sign.KeyPair.newKeyPairFromSeed(copy)
                val pub = pair.publicKey
                if (pub.size != 32) throw P2pError.InvalidArgument("unexpected Ed25519 public key length")
                val signer = Ed25519Sign(copy)
                P2pIdentity(copy, signer, pub, P2pCrypto.hexEncode(pub))
            } catch (e: GeneralSecurityException) {
                throw P2pError.InvalidArgument("invalid Ed25519 seed")
            } catch (e: IllegalArgumentException) {
                throw P2pError.InvalidArgument("invalid Ed25519 seed")
            }
        }
    }
}

internal object P2pCrypto {
    private val SIG_AUTH_DOMAIN = "blood-p2p.v1.sig-auth".toByteArray(Charsets.US_ASCII)
    private val PAIR_PUB_DOMAIN = "blood-p2p.v1.pair-pub".toByteArray(Charsets.US_ASCII)
    private val ZERO_NONCE_12 = ByteArray(12)
    private val ZERO_32 = ByteArray(32)
    private const val HEX_LUT = "0123456789abcdef"
    private val secureRandom = SecureRandom()

    fun ed25519PublicKey(seed: ByteArray): ByteArray {
        if (seed.size != 32) throw P2pError.InvalidArgument("invalid Ed25519 seed length")
        return try {
            val pub = Ed25519Sign.KeyPair.newKeyPairFromSeed(seed).publicKey
            if (pub.size != 32) throw P2pError.InvalidArgument("unexpected Ed25519 public key length")
            pub
        } catch (_: GeneralSecurityException) {
            throw P2pError.InvalidArgument("invalid Ed25519 seed")
        } catch (_: IllegalArgumentException) {
            throw P2pError.InvalidArgument("invalid Ed25519 seed")
        }
    }

    private fun readU64Le(buf: ByteArray, off: Int): ULong =
        (buf[off].toULong() and 0xffuL) or
            ((buf[off + 1].toULong() and 0xffuL) shl 8) or
            ((buf[off + 2].toULong() and 0xffuL) shl 16) or
            ((buf[off + 3].toULong() and 0xffuL) shl 24) or
            ((buf[off + 4].toULong() and 0xffuL) shl 32) or
            ((buf[off + 5].toULong() and 0xffuL) shl 40) or
            ((buf[off + 6].toULong() and 0xffuL) shl 48) or
            ((buf[off + 7].toULong() and 0xffuL) shl 56)

    fun edPointStrict(pt: ByteArray, off: Int = 0): Boolean {
        if (pt.size - off < 32) return false
        val y0 = readU64Le(pt, off)
        val y1 = readU64Le(pt, off + 8)
        val y2 = readU64Le(pt, off + 16)
        val y3 = readU64Le(pt, off + 24) and 0x7fff_ffff_ffff_ffffuL
        if (y3 == 0x7fff_ffff_ffff_ffffuL && (y1 and y2) == ULong.MAX_VALUE && y0 >= 0xffff_ffff_ffff_ffecuL) {
            return false
        }
        if ((y1 or y2 or y3) == 0uL && y0 <= 1uL) {
            return false
        }
        if (y0 == 0xb027_b2c2_8f95_e826uL &&
            y1 == 0xf098_eff2_89f4_c345uL &&
            y2 == 0x3933_c6d3_05ac_dfd5uL &&
            y3 == 0x05fc_536d_8802_38b1uL
        ) {
            return false
        }
        if (y0 == 0x4fd8_4d3d_706a_17c7uL &&
            y1 == 0x0f67_100d_760b_3cbauL &&
            y2 == 0xc6cc_392c_fa53_202auL &&
            y3 == 0x7a03_ac92_77fd_c74euL
        ) {
            return false
        }
        return true
    }

    fun edScalarCanonical(sig: ByteArray): Boolean {
        if (sig.size != 64) return false
        val s0 = readU64Le(sig, 32)
        val s1 = readU64Le(sig, 40)
        val s2 = readU64Le(sig, 48)
        val s3 = readU64Le(sig, 56)
        if (s3 != 0x1000_0000_0000_0000uL) return s3 < 0x1000_0000_0000_0000uL
        if (s2 != 0uL) return false
        if (s1 != 0x14de_f9de_a2f7_9cd6uL) return s1 < 0x14de_f9de_a2f7_9cd6uL
        return s0 < 0x5812_631a_5cf5_d3eduL
    }

    fun verifyEd25519Strict(publicKey: ByteArray, message: ByteArray, signature: ByteArray): Boolean {
        if (publicKey.size != 32 || signature.size != 64) return false
        if (!edScalarCanonical(signature)) return false
        if (!edPointStrict(publicKey, 0) || !edPointStrict(signature, 0)) return false
        return try {
            Ed25519Verify(publicKey).verify(signature, message)
            true
        } catch (_: GeneralSecurityException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        }
    }

    fun x25519Public(secret: ByteArray): ByteArray {
        if (secret.size != 32) throw P2pError.PairFailed("invalid X25519 private key")
        return try {
            val pub = X25519.publicFromPrivate(secret)
            if (pub.size != 32) throw P2pError.PairFailed("unexpected X25519 public key length")
            pub
        } catch (_: GeneralSecurityException) {
            throw P2pError.PairFailed("failed to compute X25519 public key")
        }
    }

    fun x25519Shared(secret: ByteArray, peer: ByteArray): ByteArray {
        if (secret.size != 32 || peer.size != 32) throw P2pError.PairFailed("invalid X25519 key length")
        val shared = try {
            X25519.computeSharedSecret(secret, peer)
        } catch (_: GeneralSecurityException) {
            throw P2pError.PairFailed("rejected low-order X25519 peer key")
        }
        if (shared.size != 32) {
            wipeBytes(shared)
            throw P2pError.PairFailed("unexpected X25519 shared secret length")
        }
        if (ctEq(shared, ZERO_32)) {
            wipeBytes(shared)
            throw P2pError.PairFailed("rejected all-zero X25519 shared secret")
        }
        return shared
    }

    fun hmacSha256(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    fun sha256Parts(vararg parts: ByteArray): ByteArray {
        val digest = MessageDigest.getInstance("SHA-256")
        for (part in parts) digest.update(part)
        return digest.digest()
    }

    fun sha256Slice(data: ByteArray, offset: Int, length: Int): ByteArray {
        val digest = MessageDigest.getInstance("SHA-256")
        digest.update(data, offset, length)
        return digest.digest()
    }

    fun aeadSeal(key: ByteArray, aad: ByteArray, plain: ByteArray): ByteArray {
        if (key.size != 16) throw P2pError.PairFailed("invalid AES-128-GCM key")
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, ZERO_NONCE_12))
            cipher.updateAAD(aad)
            cipher.doFinal(plain)
        } catch (_: GeneralSecurityException) {
            throw P2pError.PairFailed("AES-128-GCM seal failed")
        }
    }

    fun aeadOpen(key: ByteArray, aad: ByteArray, sealed: ByteArray): ByteArray {
        if (key.size != 16) throw P2pError.PairFailed("invalid AES-128-GCM key")
        return try {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, ZERO_NONCE_12))
            cipher.updateAAD(aad)
            cipher.doFinal(sealed)
        } catch (_: GeneralSecurityException) {
            throw P2pError.PairFailed("TokenResp authentication failed (bad MAC)")
        }
    }

    fun randomBytes(size: Int): ByteArray = ByteArray(size).also(secureRandom::nextBytes)

    fun wipeBytes(buf: ByteArray) {
        Arrays.fill(buf, 0.toByte())
    }

    fun ctEq(a: ByteArray, b: ByteArray): Boolean {
        if (a.size != b.size) return false
        var diff = 0
        for (i in a.indices) {
            diff = diff or (a[i].toInt() xor b[i].toInt())
        }
        return diff == 0
    }

    fun buildAuthMessage(nonce: ByteArray): ByteArray {
        if (nonce.size != 32) throw P2pError.InvalidArgument("auth nonce must be 32 bytes")
        val out = ByteArray(53)
        System.arraycopy(SIG_AUTH_DOMAIN, 0, out, 0, 21)
        System.arraycopy(nonce, 0, out, 21, 32)
        return out
    }

    fun buildPairPublishMessage(seq: ULong, status: PairStatus, hostPub: ByteArray): ByteArray {
        if (hostPub.size != 32) throw P2pError.InvalidArgument("host_pub must be 32 bytes")
        val out = ByteArray(63)
        System.arraycopy(PAIR_PUB_DOMAIN, 0, out, 0, 21)
        out[21] = 0x00
        for (i in 0 until 8) {
            out[22 + i] = ((seq shr ((7 - i) * 8)) and 0xffuL).toByte()
        }
        out[30] = status.wireByte
        System.arraycopy(hostPub, 0, out, 31, 32)
        return out
    }

    fun hexEncode(bytes: ByteArray): String {
        val chars = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xff
            chars[i * 2] = HEX_LUT[v ushr 4]
            chars[i * 2 + 1] = HEX_LUT[v and 0x0f]
        }
        return String(chars)
    }

    private fun hexNibble(c: Char): Int = when (c) {
        in '0'..'9' -> c - '0'
        in 'a'..'f' -> c - 'a' + 10
        in 'A'..'F' -> c - 'A' + 10
        else -> -1
    }

    fun hexDecodeExact(text: String, byteLen: Int): ByteArray {
        if (text.length != byteLen * 2) {
            throw P2pError.InvalidArgument("expected ${byteLen * 2} hex chars, got ${text.length}")
        }
        val out = ByteArray(byteLen)
        for (i in 0 until byteLen) {
            val hi = hexNibble(text[i * 2])
            val lo = hexNibble(text[i * 2 + 1])
            if (hi < 0 || lo < 0) throw P2pError.InvalidArgument("invalid hex character")
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }

    fun isHex64(text: String): Boolean = text.length == 64 && text.all { hexNibble(it) >= 0 }
}
