package com.branchdam.mobile.lineage

import android.util.Log
import java.io.File

/**
 * Persistent cache of "is this still a Motion Photo?", so the Gallery does
 * not parse XMP for every grid item on each load
 * ([MotionPhotoExtractor.detectMotionPhoto] reads the file head).
 *
 * An entry is keyed by content URI and valid only while the item's
 * `DATE_MODIFIED` and `SIZE` still match what was recorded; a mismatch
 * recomputes. Stored as a private text file (one `uri \t modified \t size \t 0|1`
 * line per entry), meant to live under `noBackupFilesDir`, not in queue.db.
 *
 * [detector] receives the content URI and does the file read. Only JPEG and
 * HEIC/HEIF stills are ever passed to it ([isCandidate]); anything else, a
 * video included, is answered `false` without a read.
 */
class MotionPhotoIndex(
    private val file: File,
    private val detector: (String) -> Boolean,
) {
    private data class Entry(val modified: Long, val size: Long, val isMotion: Boolean)

    private val lock = Any()
    private val flushLock = Any()
    private var entries: MutableMap<String, Entry>? = null
    private var dirty = false

    /** The cached answer when the entry still matches [modified]/[size], else null. */
    fun cached(uri: String, modified: Long, size: Long): Boolean? = synchronized(lock) {
        val e = load()[uri] ?: return null
        if (e.modified == modified && e.size == size) e.isMotion else null
    }

    /**
     * The answer for one item: from the cache on a hit, otherwise computed by
     * [detector] and stored. Non-candidate MIME types return false unread.
     */
    fun resolve(uri: String, mimeType: String, modified: Long, size: Long): Boolean {
        if (!isCandidate(mimeType)) return false
        cached(uri, modified, size)?.let { return it }
        val result = detector(uri)
        synchronized(lock) {
            load()[uri] = Entry(modified, size, result)
            dirty = true
        }
        return result
    }

    /** Writes pending entries to disk. Safe to call repeatedly. */
    fun flush(): Unit = synchronized(flushLock) {
        // flushLock serializes whole write+rename cycles, so two scans (an old
        // job's finally and a new job's first batch) never share the tmp file.
        val snapshot = synchronized(lock) {
            if (!dirty) return
            dirty = false
            load().toMap()
        }
        try {
            file.parentFile?.mkdirs()
            val tmp = File(file.path + ".tmp")
            tmp.bufferedWriter().use { w ->
                snapshot.forEach { (uri, e) ->
                    w.write("$uri\t${e.modified}\t${e.size}\t${if (e.isMotion) 1 else 0}\n")
                }
            }
            if (!tmp.renameTo(file)) {
                file.delete()
                tmp.renameTo(file)
            }
        } catch (e: Exception) {
            Log.w(TAG, "flush failed", e)
            synchronized(lock) { dirty = true }
        }
    }

    private fun load(): MutableMap<String, Entry> {
        entries?.let { return it }
        val map = HashMap<String, Entry>()
        try {
            if (file.exists()) {
                file.forEachLine { line ->
                    val p = line.split('\t')
                    if (p.size == 4) {
                        val m = p[1].toLongOrNull()
                        val s = p[2].toLongOrNull()
                        if (m != null && s != null) map[p[0]] = Entry(m, s, p[3] == "1")
                    }
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "load failed; starting empty", e)
        }
        entries = map
        return map
    }

    companion object {
        private const val TAG = "MotionPhotoIndex"
        const val FILE_NAME = "motion_photo_index.tsv"

        /** Motion photos are JPEG or HEIC/HEIF stills; videos and RAW are never read. */
        fun isCandidate(mimeType: String): Boolean {
            val m = mimeType.lowercase()
            return m == "image/jpeg" || m == "image/jpg" || m == "image/heic" || m == "image/heif"
        }
    }
}
