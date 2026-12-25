package com.branchdam.mobile

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import androidx.security.crypto.EncryptedSharedPreferences
import androidx.security.crypto.MasterKey
import java.io.File
import java.security.KeyStore
import javax.crypto.AEADBadTagException
import javax.crypto.Cipher
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Helper that produces the SharedPreferences instance used to hold
 * the API key and other secrets. The values are encrypted at rest
 * with a key derived from the Android Keystore, so an `adb backup`
 * (when allowBackup="false" — see AndroidManifest) or a rooted-device
 * file pull reveals only ciphertext.
 *
 * T2-5 hardening: the production code paths use this helper rather
 * than `Context.getSharedPreferences(...)` for any field that holds a
 * secret. Non-sensitive fields (sync-on-mobile-data, auto-import
 * toggle) keep using plain SharedPreferences.
 *
 * The Keystore initialization can fail on devices with broken or
 * missing Keystore support (rare, mostly emulators). In that case
 * the helper logs an error and returns null. The app still starts,
 * but the API key is then neither stored nor read: there is no
 * plaintext fallback for it (see [ConnectionSettingsStore]); the
 * connection screen tells the user why. Only the non-secret server
 * URL and agent ID are kept in plain SharedPreferences.
 */
object EncryptedPrefs {

    private const val TAG = "EncryptedPrefs"
    private const val MAX_CAUSE_DEPTH = 10

    /**
     * Keystore master-key alias. Pinned in source so multiple
     * processes / reinstalls reach the same key on devices that
     * persist the alias across the Keystore.
     */
    const val MASTER_KEY_ALIAS = "branchdam_master_key"

    /**
     * The encrypted prefs file that holds apiKey, serverUrl, and
     * agentId. Non-sensitive fields (sync_on_mobile_data,
     * auto_import_camera_roll) live in a separate plain
     * SharedPreferences file via [com.branchdam.mobile.BranchDamKeys.PREFS_NAME].
     */
    const val SECURE_PREFS_NAME = "branchdam_secure_prefs"

    private var cachedPrefs: SharedPreferences? = null

    /**
     * Test seam: builds a [MasterKey] instance. Tests override this lambda
     * to simulate Keystore failures deterministically without an Android runtime.
     */
    @androidx.annotation.VisibleForTesting
    internal var masterKeyBuilder: (context: Context, alias: String) -> MasterKey = { ctx, alias ->
        MasterKey.Builder(ctx, alias)
            .setKeyScheme(MasterKey.KeyScheme.AES256_GCM)
            .build()
    }

    /**
     * Test seam: creates [EncryptedSharedPreferences]. Tests override this lambda
     * to simulate successful encrypted storage creation without an Android runtime.
     */
    @androidx.annotation.VisibleForTesting
    internal var encryptedPrefsFactory: (context: Context, name: String, masterKey: MasterKey) -> SharedPreferences? = { ctx, name, masterKey ->
        EncryptedSharedPreferences.create(
            ctx,
            name,
            masterKey,
            EncryptedSharedPreferences.PrefKeyEncryptionScheme.AES256_SIV,
            EncryptedSharedPreferences.PrefValueEncryptionScheme.AES256_GCM
        )
    }

    /**
     * Test seam: reports whether the Keystore master key under [alias] can
     * encrypt and decrypt right now.
     */
    @androidx.annotation.VisibleForTesting
    internal var masterKeyProbe: (alias: String) -> Boolean = ::roundTripsWithKeystore

    /**
     * Returns an EncryptedSharedPreferences for [name], or null if
     * Keystore initialization fails. A file that was written under a
     * different master key (copied from another phone) can never be read
     * again, so it is deleted and replaced by an empty one, and the device
     * is marked as unpaired. Any other failure leaves the file alone. The returned object is cached
     * for the lifetime of the process because MasterKey construction
     * involves a Keystore round-trip that we don't want to pay per
     * read.
     */
    @Synchronized
    fun get(context: Context, name: String = SECURE_PREFS_NAME): SharedPreferences? {
        if (cachedPrefs != null && name == SECURE_PREFS_NAME) {
            return cachedPrefs
        }

        val prefs = try {
            open(context, name)
        } catch (t: Throwable) {
            Log.e(TAG, "Failed to initialize encrypted prefs '$name': $t")
            if (name == SECURE_PREFS_NAME) recoverUndecryptable(context, t) else null
        }
        if (name == SECURE_PREFS_NAME) cachedPrefs = prefs
        return prefs
    }

    private fun open(context: Context, name: String): SharedPreferences? =
        encryptedPrefsFactory(context, name, masterKeyBuilder(context, MASTER_KEY_ALIAS))

    /** True when the encrypted prefs file is on disk, readable or not. */
    internal fun secureFileExists(context: Context): Boolean =
        File(context.dataDir, "shared_prefs/$SECURE_PREFS_NAME.xml").exists()

    /**
     * Deletes the secure prefs only if they are provably unreadable for
     * good: decryption fails authentication twice while the master key
     * itself works. A Keystore that is busy, locked or broken fails the
     * probe or throws something else, and the file is kept.
     */
    private fun recoverUndecryptable(context: Context, failure: Throwable): SharedPreferences? = try {
        if (!isAuthenticationFailure(failure) || !secureFileExists(context)) {
            null
        } else {
            val second = runCatching { open(context, SECURE_PREFS_NAME) }
            val again = second.exceptionOrNull()
            when {
                again == null -> second.getOrNull()
                !isAuthenticationFailure(again) || !masterKeyProbe(MASTER_KEY_ALIAS) -> null
                !markUnpaired(context) -> null
                else -> {
                    Log.w(TAG, "Encrypted prefs were written with another key; deleting them. Pair this device again.")
                    context.deleteSharedPreferences(SECURE_PREFS_NAME)
                    open(context, SECURE_PREFS_NAME)
                }
            }
        }
    } catch (t: Throwable) {
        Log.e(TAG, "Could not replace the unreadable encrypted prefs: $t")
        null
    }

    private fun isAuthenticationFailure(failure: Throwable): Boolean =
        generateSequence(failure) { it.cause }.take(MAX_CAUSE_DEPTH).any { it is AEADBadTagException }

    /**
     * Records, before the file is deleted, that the stored pairing is gone:
     * the Sync and Lineage tabs then ask the user to pair, and
     * [InstallationGuard] learns that older data may be from another phone.
     */
    private fun markUnpaired(context: Context): Boolean =
        context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .remove(BranchDamKeys.PAIRED_SERVER_URL)
            .putBoolean(BranchDamKeys.PAIRED_CONFIRMED_MIGRATED, true)
            .putBoolean(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN, true)
            .commit()

    private fun roundTripsWithKeystore(alias: String): Boolean = runCatching {
        val keyStore = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        val key = keyStore.getKey(alias, null) as SecretKey
        val plain = byteArrayOf(1, 2, 3, 4)
        val encrypt = Cipher.getInstance("AES/GCM/NoPadding").apply { init(Cipher.ENCRYPT_MODE, key) }
        val sealed = encrypt.doFinal(plain)
        val decrypt = Cipher.getInstance("AES/GCM/NoPadding")
            .apply { init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, encrypt.iv)) }
        decrypt.doFinal(sealed).contentEquals(plain)
    }.getOrDefault(false)

    /**
     * Resets the cached SharedPreferences instance between test runs.
     */
    @androidx.annotation.VisibleForTesting
    internal fun resetCacheForTesting() {
        cachedPrefs = null
    }

    /**
     * Reports whether [EncryptedSharedPreferences] is functional on this device.
     */
    fun isEncryptedStorageAvailable(context: Context, name: String = SECURE_PREFS_NAME): Boolean {
        return get(context, name) != null
    }
}
