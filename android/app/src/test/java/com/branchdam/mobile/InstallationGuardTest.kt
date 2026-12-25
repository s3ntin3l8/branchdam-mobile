package com.branchdam.mobile

import android.content.Context
import android.database.sqlite.SQLiteDatabase
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.otg.OtgStaging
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
import java.security.MessageDigest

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

    private val cursorKeys = listOf(
        BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR,
        BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR,
        BranchDamKeys.OBSERVER_VIDEOS_ADDED_CURSOR,
    )

    private fun seed() {
        db.writeText("rows")
        prefs.edit().apply { cursorKeys.forEach { putLong(it, 42L) } }.commit()
    }

    private fun assertKept() {
        assertTrue(db.exists())
        cursorKeys.forEach { assertTrue(it, prefs.contains(it)) }
    }

    private fun assertDiscarded() {
        assertFalse(db.exists())
        cursorKeys.forEach { assertFalse(it, prefs.contains(it)) }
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
    fun rebuiltMediaStoreDiscardsAnUnreadableQueue() {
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

    private val cardId = "content://com.android.externalstorage.documents/document/1234#10-20"
    private val mediaId = "content://media/external/images/media/7"

    /** SHA-256 of [cardId], lowercase hex, as Go's `hex.EncodeToString` writes it. */
    private val cardIdHash = "9a5c0a0323d19e630d36ce0862057ddc29f6a77a72d8fe29cc9a7906df4b4bc6" // pragma: allowlist secret

    /** The schema the Go core creates, so these tests follow its changes. */
    private val schema: List<String> by lazy {
        val rel = "core/queue/schema.go"
        listOf(File("../../$rel"), File("../$rel"), File(rel)).first { it.exists() }.readText()
            .substringAfter('`').substringBeforeLast('`')
            .lines().filterNot { it.trim().startsWith("--") }.joinToString("\n")
            .split(';').map { it.trim() }.filter { it.isNotEmpty() }
    }

    private fun <T> withQueue(block: (SQLiteDatabase) -> T): T =
        SQLiteDatabase.openOrCreateDatabase(db, null).use(block)

    private fun sha256(value: String): String =
        MessageDigest.getInstance("SHA-256").digest(value.toByteArray()).joinToString("") { "%02x".format(it) }

    private fun staged(dir: File, name: String): File =
        File(dir, name).also {
            it.parentFile?.mkdirs()
            it.writeText(name)
        }

    private fun SQLiteDatabase.addUpload(file: File, blake3: String, sourceId: String) = execSQL(
        "INSERT INTO upload_queue (local_path, target_filename, blake3_hash, source_path_hash, " +
            "created_at_unix, updated_at_unix) VALUES (?, ?, ?, ?, 1, 1)",
        arrayOf<Any>(file.absolutePath, file.name, blake3, sha256(sourceId)),
    )

    private fun SQLiteDatabase.addMedia(localId: String, blake3: String) = execSQL(
        "INSERT INTO local_media_state (local_id, blake3_hash, created_at_unix, updated_at_unix) " +
            "VALUES (?, ?, 1, 1)",
        arrayOf<Any>(localId, blake3),
    )

    private fun column(sql: String): List<String> = withQueue { queue ->
        queue.rawQuery(sql, null).use { buildList { while (it.moveToNext()) add(it.getString(0)) } }
    }

    private fun rebuildMediaStore() {
        version = "1:bbb"
        assertTrue(InstallationGuard.check(context, true))
    }

    private fun seedCardAndCameraImport(): Pair<File, File> {
        assertTrue(InstallationGuard.check(context, true))
        val card = staged(OtgStaging.root(context), "s1/DCIM/IMG_1.CR3")
        val camera = staged(UploadStaging.stagingDir(context), "a/IMG_2.jpg")
        withQueue { queue ->
            schema.forEach(queue::execSQL)
            queue.addMedia(cardId, "card")
            queue.addUpload(card, "card", cardId)
            queue.addMedia(mediaId, "camera")
            queue.addUpload(camera, "camera", mediaId)
        }
        return card to camera
    }

    @Test
    fun rebuiltMediaStoreKeepsPendingCardImports() {
        val (card, camera) = seedCardAndCameraImport()

        rebuildMediaStore()

        assertEquals(listOf(card.absolutePath), column("SELECT local_path FROM upload_queue WHERE status = 'PENDING'"))
        assertEquals(listOf(cardId), column("SELECT local_id FROM local_media_state"))
        assertTrue(card.exists())
        assertFalse(camera.exists())
    }

    @Test
    fun rebuiltMediaStoreLeavesNothingKeyedByAMediaUri() {
        seedCardAndCameraImport()
        withQueue { queue ->
            listOf(cardId, mediaId).forEachIndexed { i, id ->
                queue.execSQL(
                    "INSERT INTO pending_import (local_id, created_at_unix, updated_at_unix) VALUES (?, 1, 1)",
                    arrayOf<Any>(id),
                )
                queue.execSQL(
                    "INSERT INTO lineage_review (parent_local_id, child_local_id, decision, created_at_unix, " +
                        "updated_at_unix) VALUES (?, ?, 'REJECTED', 1, 1)",
                    arrayOf<Any>(id, "$id/microvideo"),
                )
                queue.execSQL(
                    "INSERT INTO event_queue (event_uuid, event_type, payload_json, created_at_unix, " +
                        "updated_at_unix) VALUES (?, 'EVENT_EDGE_ATTACHED', ?, 1, 1)",
                    arrayOf<Any>("event$i", """{"parentLocalId":"$id"}"""),
                )
                queue.execSQL(
                    "INSERT INTO server_removal (removal_id, local_id, created_at_unix, updated_at_unix) " +
                        "VALUES (?, ?, 1, 1)",
                    arrayOf<Any>(i, id),
                )
            }
        }

        rebuildMediaStore()

        assertEquals(listOf(cardId), column("SELECT local_id FROM pending_import"))
        assertEquals(listOf(cardId), column("SELECT parent_local_id FROM lineage_review"))
        assertEquals(listOf("event0"), column("SELECT event_uuid FROM event_queue"))
        assertEquals(listOf(cardId), column("SELECT local_id FROM server_removal"))
    }

    @Test
    fun rebuiltMediaStoreKeepsTheUploadACardImportShares() {
        assertTrue(InstallationGuard.check(context, true))
        val camera = staged(UploadStaging.stagingDir(context), "a/IMG_1.jpg")
        withQueue { queue ->
            schema.forEach(queue::execSQL)
            queue.addMedia(mediaId, "same")
            queue.addUpload(camera, "same", mediaId)
            queue.addMedia(cardId, "same") // the engine queues the bytes once
        }

        rebuildMediaStore()

        assertTrue(camera.exists())
        assertEquals(listOf(camera.absolutePath), column("SELECT local_path FROM upload_queue"))
        assertEquals(listOf(cardIdHash), column("SELECT source_path_hash FROM upload_queue"))
    }

    @Test
    fun cardImportsFromAnotherInstallationAreDiscardedToo() {
        seedCardAndCameraImport()
        installFile.delete()

        rebuildMediaStore()

        assertFalse(db.exists())
    }

    @Test
    fun everyQueueTableIsAccountedForByThePruner() {
        val tables = schema.mapNotNull { Regex("CREATE TABLE IF NOT EXISTS (\\w+)").find(it)?.groupValues?.get(1) }
        // A new table must be pruned in MediaStoreQueuePruner if it holds local IDs.
        assertEquals(
            setOf(
                "upload_queue", "event_queue", "local_media_state", "pending_import",
                "lineage_review", "server_removal", "device_state", "import_run",
            ),
            tables.toSet(),
        )
    }
}
