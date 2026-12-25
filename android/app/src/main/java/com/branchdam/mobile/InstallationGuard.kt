package com.branchdam.mobile

import android.content.Context
import android.content.SharedPreferences
import android.database.sqlite.SQLiteDatabaseCorruptException
import android.provider.MediaStore
import android.util.Log
import com.branchdam.mobile.lineage.MotionPhotoIndex
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.otg.OtgStaging
import java.io.File
import java.util.UUID

/**
 * Ties queue.db to this installation and to the current MediaStore.
 *
 * The queue is keyed by MediaStore URIs, which are plain row numbers: on
 * another phone, or after MediaStore was rebuilt, the same number names a
 * different photo, which would then read as already uploaded.
 *
 * A random ID is written both to `noBackupFilesDir`, which never leaves the
 * phone, and next to queue.db in `filesDir`, which travels with it. The
 * MediaStore version is kept with the first. A queue from another
 * installation is dropped whole, as on a new device. After a MediaStore
 * rebuild only what is keyed by MediaStore URIs is dropped, so card imports
 * still upload (see [MediaStoreQueuePruner]). Preferences holding MediaStore
 * IDs are dropped in both cases.
 */
object InstallationGuard {
    private const val TAG = "InstallationGuard"

    const val DB_NAME = "branchdam_queue.db"

    /** In `noBackupFilesDir`: the installation ID, then the MediaStore version. */
    internal const val INSTALL_FILE = "installation_id"

    /** In `filesDir`: the ID of the installation that owns queue.db. */
    internal const val OWNER_FILE = "branchdam_queue.owner"

    private val MEDIA_KEYED_PREFS = listOf(
        BranchDamKeys.OBSERVER_LAST_SCANNED_TIMESTAMP,
        BranchDamKeys.OBSERVER_LAST_ADDED_CURSOR,
        BranchDamKeys.OBSERVER_IMAGES_ADDED_CURSOR,
        BranchDamKeys.OBSERVER_VIDEOS_ADDED_CURSOR,
        BranchDamKeys.BACKFILL_STATE,
        BranchDamKeys.BACKFILL_WAIT_REASON,
        BranchDamKeys.BACKFILL_FROM_DATE_UNIX,
        BranchDamKeys.BACKFILL_IMAGE_LAST_ID,
        BranchDamKeys.BACKFILL_IMAGE_MAX_ID,
        BranchDamKeys.BACKFILL_VIDEO_LAST_ID,
        BranchDamKeys.BACKFILL_VIDEO_MAX_ID,
        BranchDamKeys.BACKFILL_PROCESSED_COUNT,
        BranchDamKeys.BACKFILL_TOTAL_COUNT,
        BranchDamKeys.BACKFILL_FAILED_COUNT,
        BranchDamKeys.BACKFILL_WAIT_ATTEMPTS,
        BranchDamKeys.TRASH_PROCESSED_URIS,
        BranchDamKeys.TRASH_PENDING_SERVER,
        BranchDamKeys.IMPORT_ANNOUNCED_IDS,
        BranchDamKeys.LAST_SYNC_TIME,
    )

    /** Test seam: the MediaStore version, or null when it can't be read. */
    @androidx.annotation.VisibleForTesting
    internal var mediaStoreVersion: (Context) -> String? = { context ->
        runCatching { MediaStore.getVersion(context) }.getOrNull()?.takeIf { it.isNotBlank() }
    }

    /** True while the last [check] said queue.db must not be opened. */
    @Volatile
    private var blocked = false

    /**
     * Opens the encrypted prefs through [open] at app start, before [check].
     *
     * A queue.db from before this check is only known to be this phone's if
     * the encrypted prefs were already beside it. [open] creates them when
     * they are missing, so that is recorded first, and survives a start that
     * ends before [check] has discarded the queue.
     */
    fun openSecurePrefs(
        context: Context,
        open: (Context) -> SharedPreferences? = { EncryptedPrefs.get(it) },
    ): SharedPreferences? {
        val unproven = !File(context.filesDir, OWNER_FILE).exists() &&
            File(context.filesDir, DB_NAME).exists() &&
            !EncryptedPrefs.secureFileExists(context)
        if (unproven) {
            context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN, true)
                .commit()
        }
        return open(context)
    }

    /**
     * For a later engine open: runs [check] again only if it failed before,
     * so nothing is discarded under an engine that is already open.
     */
    fun recheckIfBlocked(context: Context, secureStorageReadable: Boolean): Boolean =
        !blocked || check(context, secureStorageReadable)

    /**
     * Call once at app start, after [openSecurePrefs] and before the engine
     * opens. [secureStorageReadable] says whether the encrypted prefs could be
     * opened.
     *
     * Returns false when queue.db must not be opened in this process: its
     * origin can't be told yet, or a foreign one could not be removed. The
     * check then runs again at the next start.
     */
    @Synchronized
    fun check(context: Context, secureStorageReadable: Boolean): Boolean {
        val trusted = try {
            checkOrThrow(context, secureStorageReadable)
        } catch (t: Exception) {
            Log.e(TAG, "installation check failed: $t")
            false
        }
        blocked = !trusted
        return trusted
    }

    @androidx.annotation.VisibleForTesting
    internal fun resetForTesting() {
        blocked = false
    }

    private fun checkOrThrow(context: Context, secureStorageReadable: Boolean): Boolean {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        val installFile = File(context.noBackupFilesDir, INSTALL_FILE)
        val ownerFile = File(context.filesDir, OWNER_FILE)
        val stored = if (installFile.exists()) installFile.readLines() else emptyList()
        val installId = stored.getOrNull(0)?.takeIf { it.isNotBlank() }
        val storedVersion = stored.getOrNull(1)?.takeIf { it.isNotBlank() }
        val owner = if (ownerFile.exists()) ownerFile.readText().takeIf { it.isNotBlank() } else null
        val version = mediaStoreVersion(context)

        val foreign = if (owner == null) {
            // A database from before this check. It came from another phone
            // if the prefs beside it were missing or can't be decrypted.
            val exists = File(context.filesDir, DB_NAME).exists()
            if (exists && !secureStorageReadable && EncryptedPrefs.secureFileExists(context)) return false
            exists && prefs.getBoolean(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN, false)
        } else {
            owner != installId
        }
        val renumbered = storedVersion != null && version != null && storedVersion != version

        if (foreign || renumbered) {
            Log.w(TAG, "discarding local state (foreign=$foreign, MediaStore rebuilt=$renumbered)")
            if (!discard(context, wholeQueue = foreign)) return false
        }

        // Written last, so an interrupted discard runs again.
        val id = installId ?: UUID.randomUUID().toString()
        installFile.writeText("$id\n${version ?: storedVersion.orEmpty()}")
        ownerFile.writeText(id)
        prefs.edit().remove(BranchDamKeys.UNOWNED_QUEUE_IS_FOREIGN).commit()
        return true
    }

    private fun discard(context: Context, wholeQueue: Boolean): Boolean {
        val dbFile = File(context.filesDir, DB_NAME)
        var keptUploads = emptySet<String>()
        var deleteDatabase = wholeQueue
        if (!wholeQueue && dbFile.exists()) {
            try {
                val cardRoots = listOf(OtgStaging.root(context), OtgStaging.legacyRoot(context))
                keptUploads = MediaStoreQueuePruner.prune(dbFile, cardRoots)
            } catch (e: SQLiteDatabaseCorruptException) {
                // Nothing in it can be uploaded, and keeping it would block
                // the engine for good.
                Log.e(TAG, "queue.db is unreadable: $e")
                deleteDatabase = true
            }
        }
        if (deleteDatabase) {
            val databaseGone = listOf("", "-wal", "-shm", "-journal")
                .map { File(context.filesDir, DB_NAME + it) }
                .all { !it.exists() || it.delete() }
            if (!databaseGone) return false
        }
        // Both are named after MediaStore rows, but a kept upload may still
        // read a staged copy. OTG staging is left to its own orphan sweep.
        UploadStaging.stagingDir(context).walkBottomUp()
            .filter { it.absolutePath !in keptUploads }
            .forEach { it.delete() } // a directory that is not empty stays
        File(context.noBackupFilesDir, MotionPhotoIndex.FILE_NAME).delete()
        val editor = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE).edit()
        MEDIA_KEYED_PREFS.forEach { editor.remove(it) }
        return editor.commit()
    }
}
