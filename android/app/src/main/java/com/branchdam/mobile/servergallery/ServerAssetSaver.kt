package com.branchdam.mobile.servergallery

import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import android.util.Log
import com.branchdam.mobile.CoreErrorCodes
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.coreErrorCode
import com.branchdam.mobile.triage.LocalFileState
import com.branchdam.mobile.triage.queryLocalFileState
import java.io.File

/** What [ServerAssetSaver] needs from the engine, so tests can fake it. */
interface SaveEngine {
    /** Verified, resumable download to [destPath]; throws (core code in the message). */
    fun download(nodeUuid: String, blake3: String, destPath: String)
    fun cancelDownload()
    fun record(localId: String, nodeUuid: String, blake3: String, sizeBytes: Long, modifiedUnix: Long)
    fun forget(localId: String)
}

object EngineHolderSaveEngine : SaveEngine {
    override fun download(nodeUuid: String, blake3: String, destPath: String) =
        EngineHolder.downloadServerAsset(nodeUuid, blake3, destPath)

    override fun cancelDownload() = EngineHolder.cancelServerDownload()

    override fun record(localId: String, nodeUuid: String, blake3: String, sizeBytes: Long, modifiedUnix: Long) =
        EngineHolder.recordDownloadedMedia(localId, nodeUuid, blake3, sizeBytes, modifiedUnix)

    override fun forget(localId: String) = EngineHolder.forgetDownloadedMedia(localId)
}

/** The MediaStore side of a save, so tests can fake it. */
interface SaveMediaSink {
    /** Inserts a pending (`IS_PENDING = 1`) row and returns its content URI, or null. */
    fun insertPending(request: SaveRequest): Uri?

    /** Copies [source] into the row's file. Returns false on failure. */
    fun copyInto(uri: Uri, source: File): Boolean

    /** Clears `IS_PENDING`. Returns false on failure. */
    fun publish(uri: Uri): Boolean

    /** The row's current `SIZE`/`DATE_MODIFIED`; [LocalFileState.UNKNOWN] if unreadable. */
    fun readState(uri: Uri): LocalFileState

    fun delete(uri: Uri)
}

data class SaveRequest(
    val nodeUuid: String,
    val blake3: String,
    val filename: String,
    val mimeType: String,
    /** Capture time in unix seconds; 0 when unknown. */
    val capturedAtUnix: Long,
)

sealed interface SaveResult {
    /** [baselineRecorded] is false when the final size/mtime record failed: the copy is never reclaimed. */
    data class Saved(val uri: Uri, val baselineRecorded: Boolean) : SaveResult

    /** The user cancelled; the part file is kept so a retry resumes. */
    data object Cancelled : SaveResult

    data class Failed(val code: String?, val reason: Reason) : SaveResult

    enum class Reason { DOWNLOAD, UNSUPPORTED_TYPE, INSERT, COPY, RECORD, PUBLISH }
}

/**
 * Saves a server asset into the phone's MediaStore as a copy that counts as backed up.
 *
 * Order (the engine's record must precede the publish so that the intake, which
 * runs the moment the row becomes visible, already sees the item as known):
 * insert pending -> copy -> record(0, 0) -> publish -> read SIZE/DATE_MODIFIED -> record(baseline).
 * The baseline is read only after the bytes are written and published, and is
 * never invented: when it can't be read or recorded it stays zero and the file
 * is never reclaimed. Nothing here sets `is_offloaded`, and no upload or
 * delete event is queued for the copy.
 */
class ServerAssetSaver(
    private val engine: SaveEngine,
    private val sink: SaveMediaSink,
    private val cacheDir: () -> File,
) {
    fun downloadFile(nodeUuid: String): File = File(File(cacheDir(), "server_downloads"), nodeUuid)

    /** Blocking; call off the main thread. */
    fun save(request: SaveRequest): SaveResult {
        if (!isSavableMime(request.mimeType)) return SaveResult.Failed(null, SaveResult.Reason.UNSUPPORTED_TYPE)
        val file = downloadFile(request.nodeUuid)
        file.parentFile?.mkdirs()
        try {
            engine.download(request.nodeUuid, request.blake3, file.absolutePath)
        } catch (t: Throwable) {
            // The part file stays either way so a retry resumes.
            val code = coreErrorCode(t.message)
            if (code == CoreErrorCodes.CONTEXT_CANCELED) return SaveResult.Cancelled
            Log.w(TAG, "download of ${request.nodeUuid} failed: $t")
            return SaveResult.Failed(code, SaveResult.Reason.DOWNLOAD)
        }

        val uri = try {
            sink.insertPending(request)
        } catch (t: Throwable) {
            Log.w(TAG, "insert failed: $t")
            null
        }
        if (uri == null) {
            file.delete()
            return SaveResult.Failed(null, SaveResult.Reason.INSERT)
        }
        val copied = try {
            sink.copyInto(uri, file)
        } catch (t: Throwable) {
            Log.w(TAG, "copy failed: $t")
            false
        }
        if (!copied) {
            discardPending(uri)
            file.delete()
            return SaveResult.Failed(null, SaveResult.Reason.COPY)
        }

        val localId = uri.toString()
        try {
            engine.record(localId, request.nodeUuid, request.blake3, 0L, 0L)
        } catch (t: Throwable) {
            Log.w(TAG, "record failed: $t")
            discardPending(uri)
            file.delete()
            return SaveResult.Failed(coreErrorCode(t.message), SaveResult.Reason.RECORD)
        }

        val published = try {
            sink.publish(uri)
        } catch (t: Throwable) {
            Log.w(TAG, "publish failed: $t")
            false
        }
        if (!published) {
            discardPending(uri)
            try {
                engine.forget(localId)
            } catch (t: Throwable) {
                Log.w(TAG, "forget after a failed publish failed: $t")
            }
            file.delete()
            return SaveResult.Failed(null, SaveResult.Reason.PUBLISH)
        }

        // The bytes are in and visible: only now is SIZE/DATE_MODIFIED the baseline.
        val state = sink.readState(uri)
        val baselineRecorded = if (state.sizeBytes > 0L && state.modifiedUnix > 0L) {
            try {
                engine.record(localId, request.nodeUuid, request.blake3, state.sizeBytes, state.modifiedUnix)
                true
            } catch (t: Throwable) {
                Log.w(TAG, "baseline record failed, leaving it at zero: $t")
                false
            }
        } else {
            false
        }
        file.delete()
        return SaveResult.Saved(uri, baselineRecorded)
    }

    fun cancel() = engine.cancelDownload()

    private fun discardPending(uri: Uri) {
        try {
            sink.delete(uri)
        } catch (t: Throwable) {
            Log.w(TAG, "deleting the pending row failed: $t")
        }
    }

    companion object {
        private const val TAG = "ServerAssetSaver"

        /** `IS_PENDING` and `RELATIVE_PATH` need API 29; below it the action is hidden. */
        fun isSupported(sdkInt: Int = Build.VERSION.SDK_INT): Boolean = sdkInt >= Build.VERSION_CODES.Q

        fun isSavableMime(mime: String): Boolean = mime.startsWith("image/") || mime.startsWith("video/")

        fun forContext(context: Context): ServerAssetSaver = ServerAssetSaver(
            EngineHolderSaveEngine,
            ResolverSaveMediaSink(context.applicationContext),
        ) { context.applicationContext.cacheDir }
    }
}

const val SAVE_RELATIVE_PATH = "Pictures/branchDAM"

/** The real MediaStore sink. Needs API 29. */
class ResolverSaveMediaSink(private val context: Context) : SaveMediaSink {
    private val resolver: ContentResolver get() = context.contentResolver

    override fun insertPending(request: SaveRequest): Uri? {
        val collection = if (request.mimeType.startsWith("video/")) {
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        } else {
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, request.filename)
            put(MediaStore.MediaColumns.MIME_TYPE, request.mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, SAVE_RELATIVE_PATH)
            if (request.capturedAtUnix > 0L) {
                put(MediaStore.MediaColumns.DATE_TAKEN, request.capturedAtUnix * 1000L)
            }
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        // The returned URI is ContentUris.withAppendedId(collection, id): the local ID shape the core joins on.
        return resolver.insert(collection, values)
    }

    override fun copyInto(uri: Uri, source: File): Boolean {
        val out = resolver.openOutputStream(uri, "w") ?: return false
        out.use { sink -> source.inputStream().use { it.copyTo(sink) } }
        return true
    }

    override fun publish(uri: Uri): Boolean {
        val values = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
        return resolver.update(uri, values, null, null) > 0
    }

    override fun readState(uri: Uri): LocalFileState = queryLocalFileState(context, uri.toString())

    override fun delete(uri: Uri) {
        resolver.delete(uri, null, null)
    }
}
