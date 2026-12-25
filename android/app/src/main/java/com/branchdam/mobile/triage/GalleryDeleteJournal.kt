package com.branchdam.mobile.triage

import android.Manifest
import android.content.Context
import android.content.SharedPreferences
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.MediaStore
import android.util.Log
import com.branchdam.mobile.BranchDamKeys

private const val TAG = "GalleryDeleteJournal"

/**
 * The MediaStore a delete was recorded against: its [version] (changes when
 * the database is rebuilt, which renumbers every row) and the mounted
 * [volumes]. A missing row only proves a deletion against the same library.
 */
data class MediaStoreStamp(val version: String, val volumes: Set<String>)

/** A gallery delete whose event is not recorded yet. */
data class JournaledDelete(val contentUri: String, val scope: String, val stamp: MediaStoreStamp)

/**
 * The gallery deletes that still owe the server an event, written before the
 * system confirmation is shown: on API 30+ the file is removed for good, so a
 * process killed behind the dialog would otherwise lose the delete.
 *
 * URIs of an operation this process is still running are "in flight" and
 * [interrupted] leaves them out; after a process death none are.
 */
class GalleryDeleteJournal(private val prefs: SharedPreferences) {

    /** Persists (synchronously) [uris] with their event [scope] and marks them in flight. */
    fun record(uris: Collection<String>, scope: String, stamp: MediaStoreStamp?) = synchronized(LOCK) {
        inFlight += uris
        val map = load()
        // An unreadable stamp matches nothing later, which keeps the master.
        val recorded = stamp ?: MediaStoreStamp("", emptySet())
        for (uri in uris) map[uri] = JournaledDelete(uri, scope, recorded)
        save(map)
    }

    /** Entries no running operation of this process owns. */
    fun interrupted(): List<JournaledDelete> = synchronized(LOCK) {
        load().values.filter { it.contentUri !in inFlight }
    }

    /** Drops [uri]: its event is recorded, or it owes none. */
    fun remove(uri: String) = synchronized(LOCK) {
        val map = load()
        if (map.remove(uri) != null) save(map)
    }

    /** [remove], unless a new delete of [uri] started meanwhile. */
    fun removeInterrupted(uri: String) = synchronized(LOCK) {
        if (uri !in inFlight) remove(uri)
    }

    /** The operation on [uris] is over; whatever is still recorded is for recovery. */
    fun release(uris: Collection<String>) = synchronized(LOCK) {
        inFlight -= uris.toSet()
    }

    private fun load(): LinkedHashMap<String, JournaledDelete> {
        val map = LinkedHashMap<String, JournaledDelete>()
        for (line in prefs.getString(BranchDamKeys.GALLERY_DELETE_JOURNAL, null).orEmpty().split('\n')) {
            val fields = line.split('\t')
            if (fields.size != 4) continue
            val (uri, scope, version, volumes) = fields
            val stamp = MediaStoreStamp(version, volumes.split(',').filterTo(HashSet()) { it.isNotEmpty() })
            map[uri] = JournaledDelete(uri, scope, stamp)
        }
        return map
    }

    private fun save(map: Map<String, JournaledDelete>) {
        val text = map.values.joinToString("\n") {
            listOf(it.contentUri, it.scope, it.stamp.version, it.stamp.volumes.joinToString(",")).joinToString("\t")
        }
        // commit(), not apply(): the process may die as soon as the dialog opens.
        if (!prefs.edit().putString(BranchDamKeys.GALLERY_DELETE_JOURNAL, text).commit()) {
            Log.w(TAG, "writing the delete journal failed")
        }
    }

    companion object {
        private val LOCK = Any()
        private val inFlight = HashSet<String>()

        /** What a process death does to the in-memory state. */
        @androidx.annotation.VisibleForTesting
        internal fun forgetInFlightForTesting() = synchronized(LOCK) { inFlight.clear() }
    }
}

/**
 * Reports the deletion of [uri]'s file, whether the delete just finished or is
 * being recovered. A copy saved from the server is not the server master, so
 * it only loses its local row. Returns false while the report is still owed: a
 * saved-copy check that cannot answer (which keeps the master) or an event the
 * engine did not record.
 */
internal fun reportDeletedMedia(
    uri: String,
    scope: String,
    isDownloadedCopy: (String) -> Boolean,
    forgetDownloadedMedia: (String) -> Unit,
    enqueueDeleteEvent: (String, String) -> String,
): Boolean {
    val downloaded = try {
        isDownloadedCopy(uri)
    } catch (e: Exception) {
        Log.w(TAG, "downloaded-copy check failed, keeping the server master: $uri", e)
        return false
    }
    if (downloaded) {
        // The file is gone, so its saved-copy row would keep reporting a
        // dead local ID as backed up. Best effort.
        try {
            forgetDownloadedMedia(uri)
        } catch (e: Exception) {
            Log.w(TAG, "forgetting the deleted saved copy failed: $uri", e)
        }
        return true
    }
    if (enqueueDeleteEvent(uri, scope).isEmpty()) {
        Log.w(TAG, "delete event not recorded, retrying later: $uri")
        return false
    }
    return true
}

/**
 * Settles the deletes an earlier run left in [journal]: each URI that is gone
 * is [report]ed, one that still exists is dropped (nothing was deleted). A URI
 * that only looks gone, because access is partial ([hasFullAccess]) or its
 * volume is not mounted, stays for a later pass; so does an unreported one.
 * A rebuilt MediaStore drops the entry: its URI no longer says anything.
 * Returns how many were reported.
 */
internal fun recoverDeletes(
    journal: GalleryDeleteJournal,
    current: MediaStoreStamp?,
    hasFullAccess: Boolean,
    mayExist: (String) -> Boolean,
    report: (uri: String, scope: String) -> Boolean,
): Int {
    if (current == null) return 0
    var reported = 0
    for (entry in journal.interrupted()) {
        val uri = entry.contentUri
        when {
            entry.stamp.version != current.version || mayExist(uri) -> journal.removeInterrupted(uri)
            !hasFullAccess || !current.volumes.containsAll(entry.stamp.volumes) -> Unit
            report(uri, entry.scope) -> {
                journal.removeInterrupted(uri)
                reported++
            }
        }
    }
    return reported
}

/** The current [MediaStoreStamp], or null when MediaStore cannot say. */
internal fun mediaStoreStamp(context: Context): MediaStoreStamp? = try {
    val volumes: Set<String> = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        MediaStore.getExternalVolumeNames(context)
    } else {
        emptySet()
    }
    MediaStoreStamp(MediaStore.getVersion(context), volumes)
} catch (e: Exception) {
    Log.w(TAG, "reading the MediaStore version failed", e)
    null
}

/**
 * Whether a missing row can mean "deleted": the app sees every photo AND
 * video. Stricter than the gallery's access level, where either one of the two
 * permissions counts as full.
 */
internal fun canProveDeletion(sdkInt: Int, hasPermission: (String) -> Boolean): Boolean =
    if (sdkInt >= Build.VERSION_CODES.TIRAMISU) {
        hasPermission(Manifest.permission.READ_MEDIA_IMAGES) &&
            hasPermission(Manifest.permission.READ_MEDIA_VIDEO)
    } else {
        hasPermission(Manifest.permission.READ_EXTERNAL_STORAGE)
    }

/**
 * False only when MediaStore answered that [uri] has no row. Trashed and
 * pending rows count as existing; so does a query that failed.
 */
internal fun mediaMayExist(context: Context, uri: String): Boolean = try {
    val projection = arrayOf(MediaStore.MediaColumns._ID)
    val cursor = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
        val args = Bundle().apply {
            putInt(MediaStore.QUERY_ARG_MATCH_TRASHED, MediaStore.MATCH_INCLUDE)
            putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
        }
        context.contentResolver.query(Uri.parse(uri), projection, args, null)
    } else {
        context.contentResolver.query(Uri.parse(uri), projection, null, null, null)
    }
    cursor?.use { it.moveToFirst() } ?: true
} catch (e: Exception) {
    Log.w(TAG, "existence check failed for $uri", e)
    true
}
