package com.branchdam.mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.File

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34], application = android.app.Application::class)
class InstallationGuardTest {

    private val context: Context = ApplicationProvider.getApplicationContext()
    private val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
    private val db = File(context.filesDir, InstallationGuard.DB_NAME)
    private val installFile = File(context.noBackupFilesDir, InstallationGuard.INSTALL_FILE)
    private val secureFile = File(context.dataDir, "shared_prefs/${EncryptedPrefs.SECURE_PREFS_NAME}.xml")
    private val originalVersion = InstallationGuard.mediaStoreVersion
    private var version: String? = "1:aaa"

    @Before
    fun setUp() {
        InstallationGuard.mediaStoreVersion = { version }
        context.filesDir.mkdirs()
    }

    @After
    fun tearDown() {
        InstallationGuard.mediaStoreVersion = originalVersion
        InstallationGuard.resetForTesting()
    }

    private fun seed() {
        db.writeText("rows")
        prefs.edit().putLong(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR, 42L).commit()
    }

    private fun assertKept() {
        assertTrue(db.exists())
        assertTrue(prefs.contains(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR))
    }

    private fun assertDiscarded() {
        assertFalse(db.exists())
        assertFalse(prefs.contains(BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR))
    }

    @Test
    fun sameInstallationKeepsTheQueue() {
        assertTrue(InstallationGuard.check(context, true))
        seed()
        assertTrue(InstallationGuard.check(context, true))
        assertKept()
    }

    @Test
    fun queueFromAnotherInstallationIsDiscarded() {
        InstallationGuard.check(context, true)
        seed()
        installFile.delete() // noBackupFilesDir does not travel
        assertTrue(InstallationGuard.check(context, true))
        assertDiscarded()
    }

    @Test
    fun rebuiltMediaStoreDiscardsTheQueue() {
        InstallationGuard.check(context, true)
        seed()
        version = "1:bbb"
        assertTrue(InstallationGuard.check(context, true))
        assertDiscarded()
    }

    @Test
    fun unreadableMediaStoreVersionKeepsTheQueueAndTheStoredVersion() {
        InstallationGuard.check(context, true)
        seed()
        version = null
        assertTrue(InstallationGuard.check(context, true))
        assertKept()
        assertEquals("1:aaa", installFile.readLines()[1])
    }

    private fun writeSecureFile() {
        secureFile.parentFile?.mkdirs()
        secureFile.writeText("<map />")
    }

    /** Stands in for [EncryptedPrefs.get], which creates a missing file. */
    private fun openSecurePrefs() {
        InstallationGuard.openSecurePrefs(context) {
            writeSecureFile()
            null
        }
    }

    @Test
    fun upgradeFromABuildWithoutTheCheckKeepsTheQueue() {
        seed()
        writeSecureFile()
        openSecurePrefs()
        assertTrue(InstallationGuard.check(context, true))
        assertKept()
    }

    @Test
    fun unmarkedQueueWithoutSecurePrefsIsDiscarded() {
        seed()
        openSecurePrefs()
        assertTrue(InstallationGuard.check(context, true))
        assertDiscarded()
    }

    @Test
    fun unmarkedQueueWithoutSecurePrefsStaysForeignAfterAnInterruptedStart() {
        seed()
        openSecurePrefs() // the process dies before check()
        openSecurePrefs() // the file now exists
        assertTrue(InstallationGuard.check(context, true))
        assertDiscarded()
    }

    @Test
    fun unmarkedQueueIsDiscardedWhenItsPrefsWereUndecryptable() {
        seed()
        prefs.edit().putBoolean(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN, true).commit()
        assertTrue(InstallationGuard.check(context, true))
        assertDiscarded()
        assertFalse(prefs.contains(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN))
    }

    @Test
    fun unmarkedQueueIsNotOpenedOrDeletedWhileItsPrefsCannotBeRead() {
        seed()
        writeSecureFile()
        assertFalse(InstallationGuard.check(context, false))
        assertKept()
        assertFalse(installFile.exists())
    }
}
