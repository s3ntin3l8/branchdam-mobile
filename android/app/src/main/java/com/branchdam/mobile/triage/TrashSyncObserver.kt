package com.branchdam.mobile.triage

import android.content.ContentUris
import android.content.Context
import android.content.SharedPreferences
import android.database.Cursor
import android.net.Uri
import android.os.Build
import android.provider.MediaStore
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.EngineHolder

data class TrashedMediaItem(
    val id: Long,
    val contentUri: String,
    val displayName: String,
    val isTrashed: Boolean
)

object TrashSyncObserver {

    /**
     * The MediaStore collections whose recycle bin is synced. Media is
     * enqueued for upload under `ContentUris.withAppendedId(<collection>,
     * id)` (MediaScanner), so each trashed row's local ID must be built
     * from the collection it was queried from. Videos used to be missed
     * entirely: only the Images collection was queried.
     */
    val TRASH_COLLECTIONS: List<Uri>
        get() = listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
        )

    /**
     * Inspects MediaStore for trashed items (IS_TRASHED = 1 on Android 11+).
     * Items already recorded in [processed] are skipped to avoid
     * re-enqueueing delete events for items lingering in the recycle bin
     * (up to 30 days). Newly handled URIs are added to [processed], which
     * is persisted, and entries that have left the bin are dropped from it.
     * A delete event the engine refuses (it is not open yet) leaves the URI
     * unrecorded, so the next pass retries it.
     *
     * If the item was an intentional offload (Free Up Space), suppression
     * is applied. Otherwise, enqueues EVENT_NODE_DELETED to remove the
     * derivative export from Immich.
     *
     * An item that left the bin but is still in the library was restored:
     * the engine is told, and queues a restore for the server if the delete
     * sent for it hid it there (see [pruneLeftBin]). The return value counts
     * those restores too.
     *
     * The delete event is keyed by the item's content URI: that is the
     * local ID media is enqueued for upload under (MediaScanner builds it
     * with ContentUris.withAppendedId on the same collection URI), and the
     * core resolves it to the server node UUID at sync time. Items that
     * were never uploaded are dropped by the core, not sent.
     *
     * The event's scope follows the pairing's `deleteDefault` (a delete in
     * another app is not asked about at that moment): `trash` sends
     * `everywhere`, `ignore` sends `here` (the server audits it),
     * `hide_and_review` sends `review`, `ask`
     * queues the item in [pending] for the gallery banner, and an unknown
     * value (an older server) sends no scope, as before.
     */
    fun processTrashedItems(
        context: Context,
        processed: ProcessedTrashStore,
        pending: PendingServerTrashStore,
    ): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return 0
        }

        val bin = queryTrashedBin(context)
        val eventsEnqueued = processNewlyTrashed(
            items = bin.items,
            processed = processed,
            isOffloaded = EngineHolder::isMediaOffloaded,
            isDownloadedCopy = EngineHolder::isDownloadedCopy,
            isRemovedByServer = EngineHolder::isRemovedByServer,
            deleteDefault = rememberDeleteDefault(
                context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE),
                EngineHolder.deleteDefault(),
            ),
            hasServerCopy = EngineHolder::hasServerCopy,
            pending = pending,
            enqueueDelete = { uri, scope -> EngineHolder.enqueueDeleteEvent(uri, scope).isNotEmpty() },
        )
        // Prune entries that left the bin, but only from a complete view of
        // it: a collection that failed to read would otherwise look empty.
        // A photo restored from the bin needs no "Also trash on server?"
        // answer any more, so it leaves the pending list too, and the engine
        // is told it is on the phone again.
        val restoresEnqueued = pruneLeftBin(
            bin, processed, pending,
            existsInLibrary = { existsInLibrary(context, it) },
            enqueueRestore = EngineHolder::enqueueRestoreEvent,
        )
        return eventsEnqueued + restoresEnqueued
    }

    /**
     * Drops entries that left the bin from [processed] and [pending], only
     * from a complete view of it. One that left because it was restored
     * (still in the library, unlike a purged one) is reported with
     * [enqueueRestore], which answers as
     * [EngineHolder.enqueueRestoreEvent] does: the engine decides from the
     * scope it sent whether the server has to hear of it. The item stays in
     * [processed] when that returns null, or when [existsInLibrary] can't
     * tell (null), so the next pass tries again. Returns how many restore
     * events were enqueued.
     */
    internal fun pruneLeftBin(
        bin: TrashedBin,
        processed: ProcessedTrashStore,
        pending: PendingServerTrashStore,
        existsInLibrary: (String) -> Boolean?,
        enqueueRestore: (String) -> String?,
    ): Int {
        if (!bin.complete) return 0
        val inBin = bin.items.mapTo(HashSet()) { it.contentUri }
        var restoresEnqueued = 0
        val retry = (processed.snapshot() - inBin).filter { uri ->
            when (existsInLibrary(uri)) {
                true -> {
                    val event = enqueueRestore(uri)
                    if (!event.isNullOrEmpty()) restoresEnqueued++
                    event == null
                }
                false -> false
                null -> true
            }
        }
        processed.retainOnly(inBin + retry)
        pending.retainOnly(inBin)
        return restoresEnqueued
    }

    /** Whether MediaStore still has the item; null when it can't be asked. */
    internal fun existsInLibrary(context: Context, contentUri: String): Boolean? = try {
        context.contentResolver.query(
            Uri.parse(contentUri), arrayOf(MediaStore.MediaColumns._ID), null, null, null,
        )?.use { it.count > 0 }
    } catch (_: Exception) {
        null
    }

    /**
     * The engine only learns `deleteDefault` from a handshake, in memory, so
     * right after a process start (or offline) it reports "". Keep the last
     * known non-empty value so a delete made in that window still follows
     * it rather than falling back to a scope-less event.
     * Returns the live value when there is one, else the remembered one.
     */
    internal fun rememberDeleteDefault(prefs: SharedPreferences, live: String): String {
        if (live in KNOWN_DELETE_DEFAULTS) {
            if (prefs.getString(BranchDamKeys.DELETE_DEFAULT_LAST, null) != live) {
                prefs.edit().putString(BranchDamKeys.DELETE_DEFAULT_LAST, live).apply()
            }
            return live
        }
        return prefs.getString(BranchDamKeys.DELETE_DEFAULT_LAST, null).orEmpty()
    }

    /**
     * The per-item decision of [processTrashedItems], with the engine
     * calls injected for unit tests. Returns the number of delete events
     * enqueued (items put on the [pending] list are not counted).
     *
     * An item whose delete event could not be enqueued (the engine is not
     * open yet) is NOT recorded in [processed]: it stays in the recycle
     * bin, so the next pass tries again instead of dropping the event for
     * good.
     *
     * The URIs handled in this pass are recorded in [processed] with one
     * write after the loop (in a finally, so items handled before an
     * exception are still recorded), not one write per item.
     */
    internal fun processNewlyTrashed(
        items: List<TrashedMediaItem>,
        processed: ProcessedTrashStore,
        isOffloaded: (String) -> Boolean,
        isDownloadedCopy: (String) -> Boolean = { false },
        isRemovedByServer: (String) -> Boolean = { false },
        hasServerCopy: (String) -> Boolean = { true },
        deleteDefault: String = "",
        pending: PendingServerTrashStore? = null,
        enqueueDelete: (uri: String, scope: String) -> Boolean,
    ): Int {
        var eventsEnqueued = 0
        val handled = LinkedHashSet<String>()
        val toAsk = ArrayList<PendingServerTrash>()
        val asking = deleteDefault == DELETE_DEFAULT_ASK && pending != null
        try {
            for (item in items) {
                // Skip items already handled in a previous pass (or
                // earlier in this one).
                if (item.contentUri in processed || item.contentUri in handled) {
                    continue
                }

                // Check if this deletion was an intentional offload.
                // EngineHolder's isMediaOffloaded is the B.2.3 fail-closed
                // path: a DB error returns false so the deletion is
                // suppressed (the audit's "verified required" invariant).
                if (isOffloaded(item.contentUri)) {
                    // Suppress EVENT_NODE_DELETED - retain remote master and Immich export
                    handled.add(item.contentUri)
                    continue
                }

                // A copy saved from the server is not the server master:
                // deleting it must not trash the master. A check that errors
                // fails toward keeping the master; the item is left
                // unrecorded so the next pass asks again.
                val downloaded = try {
                    isDownloadedCopy(item.contentUri)
                } catch (_: Exception) {
                    continue
                }
                if (downloaded) {
                    handled.add(item.contentUri)
                    continue
                }

                // Removed because the server trashed it everywhere and the
                // user agreed: reporting the delete back would echo the
                // server's own trash.
                if (isRemovedByServer(item.contentUri)) {
                    handled.add(item.contentUri)
                    continue
                }

                if (asking) {
                    // Never uploaded, failed or backed-up-excluded: there is no
                    // server node to trash, so there is nothing to ask.
                    // A query that errors leaves the item unrecorded so the
                    // next pass asks again, never a silent "nothing to ask".
                    val serverCopy = try {
                        hasServerCopy(item.contentUri)
                    } catch (_: Exception) {
                        continue
                    }
                    if (!serverCopy) {
                        handled.add(item.contentUri)
                        continue
                    }
                    // Recorded as handled in the same pass (below), after the
                    // pending list is saved, so the question is never lost.
                    toAsk.add(PendingServerTrash(item.contentUri, item.displayName))
                    handled.add(item.contentUri)
                    continue
                }

                if (enqueueDelete(item.contentUri, scopeFor(deleteDefault))) {
                    eventsEnqueued++
                    handled.add(item.contentUri)
                }
                // A delete event that could not be enqueued (the engine is
                // not open yet) leaves the item unrecorded on purpose: the
                // next pass retries it. Recording it would mark the event
                // as sent although it never reached the queue.
            }
        } finally {
            // The pending list is written before the processed set: if the
            // process dies in between, the next pass finds the item
            // unprocessed and re-adds it (a no-op), never loses the question.
            if (toAsk.isNotEmpty()) pending?.addAll(toAsk)
            processed.addAll(handled)
        }
        return eventsEnqueued
    }

    /** The scope a system-gallery delete is sent with under [deleteDefault]. */
    internal fun scopeFor(deleteDefault: String): String = when (deleteDefault) {
        DELETE_DEFAULT_TRASH -> SCOPE_EVERYWHERE
        DELETE_DEFAULT_IGNORE -> SCOPE_HERE
        DELETE_DEFAULT_HIDE_AND_REVIEW -> SCOPE_REVIEW
        else -> "" // an older server: no scope, the server decides as before
    }

    const val DELETE_DEFAULT_IGNORE = "ignore"
    const val DELETE_DEFAULT_TRASH = "trash"
    const val DELETE_DEFAULT_ASK = "ask"
    const val DELETE_DEFAULT_HIDE_AND_REVIEW = "hide_and_review"
    private val KNOWN_DELETE_DEFAULTS =
        setOf(DELETE_DEFAULT_IGNORE, DELETE_DEFAULT_TRASH, DELETE_DEFAULT_ASK, DELETE_DEFAULT_HIDE_AND_REVIEW)
    const val SCOPE_HERE = "here"
    const val SCOPE_EVERYWHERE = "everywhere"
    const val SCOPE_REVIEW = "review"

    /**
     * Queries MediaStore for all currently trashed images and videos
     * (Android 11+). A collection that can't be read contributes nothing.
     */
    fun queryTrashedMedia(context: Context): List<TrashedMediaItem> {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return emptyList()
        }
        return queryTrashedBin(context).items
    }

    /** The recycle bin's contents, and whether every collection was read. */
    internal data class TrashedBin(val items: List<TrashedMediaItem>, val complete: Boolean)

    internal fun queryTrashedBin(context: Context): TrashedBin {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            return TrashedBin(emptyList(), complete = true)
        }
        val items = mutableListOf<TrashedMediaItem>()
        var complete = true
        for (collection in TRASH_COLLECTIONS) {
            val rows = queryTrashedCollection(context, collection)
            if (rows == null) complete = false else items += rows
        }
        return TrashedBin(items, complete)
    }

    /**
     * Trashed rows of one collection, keyed by the content URI the media
     * was enqueued under, or null if the query failed.
     */
    private fun queryTrashedCollection(context: Context, collection: Uri): List<TrashedMediaItem>? {
        val projection = arrayOf(
            MediaStore.MediaColumns._ID,
            MediaStore.MediaColumns.DISPLAY_NAME,
            MediaStore.MediaColumns.IS_TRASHED
        )

        val bundle = android.os.Bundle().apply {
            putInt(MediaStore.QUERY_ARG_MATCH_TRASHED, MediaStore.MATCH_ONLY)
        }

        return try {
            val cursor: Cursor = context.contentResolver.query(
                collection,
                projection,
                bundle,
                null
            ) ?: return null

            val items = mutableListOf<TrashedMediaItem>()
            cursor.use {
                val idCol = it.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                val nameCol = it.getColumnIndexOrThrow(MediaStore.MediaColumns.DISPLAY_NAME)
                val trashedCol = it.getColumnIndexOrThrow(MediaStore.MediaColumns.IS_TRASHED)

                while (it.moveToNext()) {
                    val id = it.getLong(idCol)
                    val name = it.getString(nameCol) ?: "unknown"
                    val isTrashed = it.getInt(trashedCol) == 1
                    val uri = ContentUris.withAppendedId(collection, id).toString()

                    items.add(TrashedMediaItem(id, uri, name, isTrashed))
                }
            }
            items
        } catch (_: Exception) {
            // Mock environments or restricted permissions.
            null
        }
    }
}
