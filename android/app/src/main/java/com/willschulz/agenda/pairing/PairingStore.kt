package com.willschulz.agenda.pairing

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Base64
import java.security.KeyStore
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/** The Mac this phone is paired with. */
data class Pairing(val url: String, val token: String, val mac: String, val pairedAtMillis: Long) {
    override fun toString() = "Pairing(url=$url, mac=$mac, token=…)"
}

interface PairingStore {
    fun load(): Pairing?
    fun save(pairing: Pairing)
    fun clear()
}

/**
 * Keeps the pairing in app-private preferences, with the token encrypted by
 * an AES-GCM key that lives in the Android Keystore and never leaves it.
 * (Jetpack's EncryptedSharedPreferences is deprecated; this is the same idea
 * without the dependency.) Backups are off for the whole app, and the key
 * can't be exported, so a copied preferences file can't reveal the token.
 */
class KeystorePairingStore(context: Context) : PairingStore {
    private val prefs = context.getSharedPreferences("pairing", Context.MODE_PRIVATE)

    override fun load(): Pairing? {
        val url = prefs.getString("url", null) ?: return null
        val sealed = prefs.getString("token", null) ?: return null
        val token = runCatching { decrypt(sealed) }.getOrNull() ?: return null
        return Pairing(url, token, prefs.getString("mac", null) ?: "your Mac", prefs.getLong("paired_at", 0))
    }

    override fun save(pairing: Pairing) {
        prefs.edit()
            .putString("url", pairing.url)
            .putString("mac", pairing.mac)
            .putLong("paired_at", pairing.pairedAtMillis)
            .putString("token", encrypt(pairing.token))
            .commit()
    }

    override fun clear() {
        prefs.edit().clear().commit()
        runCatching { keyStore().deleteEntry(KEY_ALIAS) }
    }

    private fun keyStore() = KeyStore.getInstance(ANDROID_KEYSTORE).apply { load(null) }

    private fun key(): SecretKey {
        (keyStore().getKey(KEY_ALIAS, null) as? SecretKey)?.let { return it }
        val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE)
        generator.init(
            KeyGenParameterSpec.Builder(KEY_ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return generator.generateKey()
    }

    private fun encrypt(plain: String): String {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.ENCRYPT_MODE, key())
        val sealed = cipher.iv + cipher.doFinal(plain.toByteArray(Charsets.UTF_8))
        return Base64.encodeToString(sealed, Base64.NO_WRAP)
    }

    private fun decrypt(encoded: String): String {
        val sealed = Base64.decode(encoded, Base64.NO_WRAP)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, key(), GCMParameterSpec(128, sealed, 0, IV_BYTES))
        return String(cipher.doFinal(sealed, IV_BYTES, sealed.size - IV_BYTES), Charsets.UTF_8)
    }

    private companion object {
        const val ANDROID_KEYSTORE = "AndroidKeyStore"
        const val KEY_ALIAS = "agenda-pairing-token"
        const val TRANSFORMATION = "AES/GCM/NoPadding"
        const val IV_BYTES = 12
    }
}

class InMemoryPairingStore(private var pairing: Pairing? = null) : PairingStore {
    override fun load() = pairing
    override fun save(pairing: Pairing) { this.pairing = pairing }
    override fun clear() { pairing = null }
}
