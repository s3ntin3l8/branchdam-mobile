package com.branchdam.mobile

import android.content.Context
import android.content.SharedPreferences
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.mockito.Answers
import org.mockito.Mockito.mockingDetails
import org.mockito.kotlin.any
import org.mockito.kotlin.doReturn
import org.mockito.kotlin.mock
import org.mockito.kotlin.verify
import org.mockito.kotlin.whenever
import java.io.File
import java.security.GeneralSecurityException
import javax.crypto.AEADBadTagException

/**
 * Tests for [EncryptedPrefs] — the T2-5 hardening wrapper that
 * produces EncryptedSharedPreferences for the API key, server URL,
 * and agent ID.
 *
 * What we verify on the JVM:
 *   - The helper exposes the documented file name and master-key
 *     alias so the QR pairing flow can target them.
 *   - The shared constants don't drift away from the production
 *     strings the field issue (#69) and the F plan call out.
 *   - The masterKeyBuilder and encryptedPrefsFactory test seams pin
 *     both success and failure paths deterministically.
 */
class EncryptedPrefsTest {

    @get:Rule
    val temp = TemporaryFolder()

    @Test
    fun testMasterKeyAliasIsStable() {
        assertEquals("branchdam_master_key", EncryptedPrefs.MASTER_KEY_ALIAS)
    }

    @Test
    fun testSecurePrefsFileNameIsStable() {
        assertEquals("branchdam_secure_prefs", EncryptedPrefs.SECURE_PREFS_NAME)
    }

    @Test
    fun testSecurePrefsFileNameIsDistinctFromPlainPrefsName() {
        assertTrue(EncryptedPrefs.SECURE_PREFS_NAME != BranchDamApplication.PREFS_NAME)
    }

    @Test
    fun testIsEncryptedStorageAvailable_ReturnsFalseWhenMasterKeyFails() {
        val context = mock<Context>()
        val originalBuilder = EncryptedPrefs.masterKeyBuilder
        try {
            EncryptedPrefs.resetCacheForTesting()
            EncryptedPrefs.masterKeyBuilder = { _, _ -> throw RuntimeException("Keystore unavailable") }
            assertFalse(EncryptedPrefs.isEncryptedStorageAvailable(context))
        } finally {
            EncryptedPrefs.masterKeyBuilder = originalBuilder
            EncryptedPrefs.resetCacheForTesting()
        }
    }

    @Test
    fun testIsEncryptedStorageAvailable_ReturnsTrueWhenFactorySucceeds() {
        val context = mock<Context>()
        val mockPrefs = mock<SharedPreferences>()
        val originalBuilder = EncryptedPrefs.masterKeyBuilder
        val originalFactory = EncryptedPrefs.encryptedPrefsFactory
        try {
            EncryptedPrefs.resetCacheForTesting()
            EncryptedPrefs.masterKeyBuilder = { _, _ -> mock() }
            EncryptedPrefs.encryptedPrefsFactory = { _, _, _ -> mockPrefs }
            assertTrue(EncryptedPrefs.isEncryptedStorageAvailable(context))
        } finally {
            EncryptedPrefs.masterKeyBuilder = originalBuilder
            EncryptedPrefs.encryptedPrefsFactory = originalFactory
            EncryptedPrefs.resetCacheForTesting()
        }
    }

    /**
     * Runs [EncryptedPrefs.get] with a factory that throws [failures] in turn
     * and then succeeds, over a secure prefs file that exists on disk.
     * Returns the result and whether the file was deleted.
     */
    private fun openWithFailures(
        failures: List<Throwable>,
        keyWorks: Boolean = true,
    ): Pair<SharedPreferences?, Boolean> {
        val dataDir = temp.newFolder()
        File(dataDir, "shared_prefs").mkdirs()
        File(dataDir, "shared_prefs/${EncryptedPrefs.SECURE_PREFS_NAME}.xml").writeText("<map />")
        val editor = mock<SharedPreferences.Editor>(defaultAnswer = Answers.RETURNS_SELF)
        whenever(editor.commit()).thenReturn(true)
        val plain = mock<SharedPreferences> { on { edit() } doReturn editor }
        val context = mock<Context> {
            on { this.dataDir } doReturn dataDir
            on { getSharedPreferences(any(), any()) } doReturn plain
        }
        val replacement = mock<SharedPreferences>()
        val remaining = failures.toMutableList()
        val originalBuilder = EncryptedPrefs.masterKeyBuilder
        val originalFactory = EncryptedPrefs.encryptedPrefsFactory
        val originalProbe = EncryptedPrefs.masterKeyProbe
        try {
            EncryptedPrefs.resetCacheForTesting()
            EncryptedPrefs.masterKeyBuilder = { _, _ -> mock() }
            EncryptedPrefs.encryptedPrefsFactory = { _, _, _ ->
                remaining.removeFirstOrNull()?.let { throw it }
                replacement
            }
            EncryptedPrefs.masterKeyProbe = { keyWorks }
            val result = EncryptedPrefs.get(context)
            val deleted = mockingDetails(context).invocations.any { it.method.name == "deleteSharedPreferences" }
            if (deleted) {
                verify(editor).remove(BranchDamKeys.PAIRED_SERVER_URL)
                verify(editor).putBoolean(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN, true)
                verify(editor).putBoolean(BranchDamKeys.PAIRED_CONFIRMED_MIGRATED, true)
            }
            return result to deleted
        } finally {
            EncryptedPrefs.masterKeyBuilder = originalBuilder
            EncryptedPrefs.encryptedPrefsFactory = originalFactory
            EncryptedPrefs.masterKeyProbe = originalProbe
            EncryptedPrefs.resetCacheForTesting()
        }
    }

    private fun badTag() = RuntimeException(AEADBadTagException("wrong key"))

    @Test
    fun testUndecryptableFileIsDeletedAndReplaced() {
        val (prefs, deleted) = openWithFailures(listOf(badTag(), badTag()))
        assertTrue(deleted)
        assertNotNull(prefs)
    }

    @Test
    fun testTransientKeystoreErrorKeepsTheFile() {
        val error = GeneralSecurityException("Keystore operation failed")
        val (prefs, deleted) = openWithFailures(listOf(error, error))
        assertFalse(deleted)
        assertNull(prefs)
    }

    @Test
    fun testOneFailedTagFollowedBySuccessKeepsTheFile() {
        val (prefs, deleted) = openWithFailures(listOf(badTag()))
        assertFalse(deleted)
        assertNotNull(prefs)
    }

    @Test
    fun testUnusableMasterKeyKeepsTheFile() {
        val (prefs, deleted) = openWithFailures(listOf(badTag(), badTag()), keyWorks = false)
        assertFalse(deleted)
        assertNull(prefs)
    }
}
