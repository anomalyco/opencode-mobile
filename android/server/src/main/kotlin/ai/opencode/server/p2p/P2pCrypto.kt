package ai.opencode.server.p2p

import java.security.SecureRandom
import java.util.Arrays

/** Byte-level hygiene, OS entropy, and hex helpers. All P2P cryptography runs in `libblood_p2p`. */
internal object P2pCrypto {
    private val rng = SecureRandom()
    private const val HEX_LUT = "0123456789abcdef"

    fun wipeBytes(bytes: ByteArray) {
        Arrays.fill(bytes, 0.toByte())
    }

    fun ctEq(a: ByteArray, b: ByteArray): Boolean {
        if (a.size != b.size) return false
        var diff = 0
        for (i in a.indices) diff = diff or ((a[i].toInt() xor b[i].toInt()) and 0xff)
        return diff == 0
    }

    fun randomBytes(count: Int): ByteArray {
        if (count < 0) throw P2pError.InvalidArgument("negative random byte count")
        return ByteArray(count).also { if (count > 0) rng.nextBytes(it) }
    }

    /** Derives the 32-byte raw Ed25519 public key from a 32-byte seed via `bp_ep_identity`. */
    fun ed25519PublicKey(seed: ByteArray): ByteArray = BloodP2pNative.deriveIdentity(seed).first

    fun hexEncode(bytes: ByteArray): String {
        val out = CharArray(bytes.size * 2)
        for (i in bytes.indices) {
            val v = bytes[i].toInt() and 0xff
            out[i * 2] = HEX_LUT[v ushr 4]
            out[i * 2 + 1] = HEX_LUT[v and 0x0f]
        }
        return String(out)
    }

    private fun hexNibble(ch: Char): Int = when (ch) {
        in '0'..'9' -> ch.code - '0'.code
        in 'a'..'f' -> ch.code - 'a'.code + 10
        in 'A'..'F' -> ch.code - 'A'.code + 10
        else -> -1
    }

    fun isHex64(value: String): Boolean {
        if (value.length != 64) return false
        for (ch in value) if (hexNibble(ch) < 0) return false
        return true
    }

    fun hexDecodeExact(hex: String, count: Int): ByteArray {
        if (hex.length != count * 2) throw P2pError.InvalidArgument("expected ${count * 2} hex chars")
        val out = ByteArray(count)
        for (i in 0 until count) {
            val hi = hexNibble(hex[i * 2])
            val lo = hexNibble(hex[i * 2 + 1])
            if (hi < 0 || lo < 0) throw P2pError.InvalidArgument("invalid hex character")
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }
}
