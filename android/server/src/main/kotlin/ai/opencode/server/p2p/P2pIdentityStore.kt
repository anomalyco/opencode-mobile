package ai.opencode.server.p2p

import ai.opencode.core.dependencies.AppContext
import ai.opencode.core.dependencies.dependency
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import java.io.File
import java.io.IOException
import java.security.KeyStore
import java.security.UnrecoverableKeyException
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class P2pIdentityStore private constructor(
    private val loadOrCreate: () -> ByteArray,
) {
    fun getOrCreateSeed(): ByteArray = loadOrCreate().copyOf()

    companion object {
        private const val KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val KEY_ALIAS = "ai.opencode.p2p.identity.v1"
        private const val FILE_NAME = "p2p-identity.bin"
        private const val IV_LEN = 12
        private const val TAG_BITS = 128

        internal fun live(): P2pIdentityStore {
            val lock = Any()
            var cached: ByteArray? = null
            return P2pIdentityStore {
                synchronized(lock) {
                    cached?.let { return@P2pIdentityStore it }
                    val dir = dependency(AppContext).applicationContext.noBackupFilesDir
                    val file = File(dir, FILE_NAME)
                    val existing = if (file.exists()) {
                        try {
                            unseal(file.readBytes())
                        } catch (e: Exception) {
                            when (e) {
                                is AEADBadTagException,
                                is KeyPermanentlyInvalidatedException,
                                is UnrecoverableKeyException,
                                -> {
                                    if (e is KeyPermanentlyInvalidatedException || e is UnrecoverableKeyException) {
                                        deleteSecretKey()
                                    }
                                    file.delete()
                                    null
                                }
                                else -> throw e
                            }
                        }
                    } else {
                        null
                    }
                    val seed = existing ?: run {
                        val fresh = P2pCrypto.randomBytes(32)
                        val sealed = try {
                            seal(fresh)
                        } catch (_: KeyPermanentlyInvalidatedException) {
                            deleteSecretKey()
                            seal(fresh)
                        }
                        dir.mkdirs()
                        val tmp = File(dir, "$FILE_NAME.tmp")
                        tmp.writeBytes(sealed)
                        if (!tmp.renameTo(file)) {
                            tmp.delete()
                            throw IOException("failed to persist p2p identity")
                        }
                        fresh
                    }
                    if (seed.size != 32) throw IOException("invalid p2p identity length")
                    cached = seed
                    seed
                }
            }
        }

        fun inMemory(initialSeed: ByteArray? = null): P2pIdentityStore {
            val lock = Any()
            var seed: ByteArray? = initialSeed?.copyOf()
            return P2pIdentityStore {
                synchronized(lock) {
                    seed ?: P2pCrypto.randomBytes(32).also { seed = it }
                }
            }
        }

        private fun deleteSecretKey() {
            runCatching {
                val store = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
                if (store.containsAlias(KEY_ALIAS)) store.deleteEntry(KEY_ALIAS)
            }
        }

        private fun secretKey(): SecretKey {
            val store = KeyStore.getInstance(KEYSTORE_PROVIDER).apply { load(null) }
            (store.getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
            val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE_PROVIDER)
            generator.init(
                KeyGenParameterSpec.Builder(
                    KEY_ALIAS,
                    KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                )
                    .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                    .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                    .setKeySize(256)
                    .build(),
            )
            return generator.generateKey()
        }

        private fun seal(plain: ByteArray): ByteArray {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.ENCRYPT_MODE, secretKey())
            val iv = cipher.iv
            if (iv.size != IV_LEN) throw IOException("unexpected GCM IV length")
            val ct = cipher.doFinal(plain)
            return ByteArray(IV_LEN + ct.size).also {
                System.arraycopy(iv, 0, it, 0, IV_LEN)
                System.arraycopy(ct, 0, it, IV_LEN, ct.size)
            }
        }

        private fun unseal(sealed: ByteArray): ByteArray {
            if (sealed.size <= IV_LEN) throw IOException("truncated p2p identity")
            val iv = sealed.copyOfRange(0, IV_LEN)
            val ct = sealed.copyOfRange(IV_LEN, sealed.size)
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, secretKey(), GCMParameterSpec(TAG_BITS, iv))
            return cipher.doFinal(ct)
        }
    }
}
