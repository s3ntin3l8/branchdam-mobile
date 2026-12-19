package com.branchdam.mobile.observer

import android.content.Context
import android.database.ContentObserver
import android.net.Uri
import android.os.Handler
import android.os.HandlerThread
import android.provider.MediaStore
import android.util.Log
import androidx.annotation.VisibleForTesting
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.service.SyncScheduler
import com.branchdam.mobile.triage.ProcessedTrashStore
import com.branchdam.mobile.triage.TrashSyncObserver
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineName
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch

class MediaStoreObserver(
    private val context: Context,
    handler: Handler = Handler(HandlerThread("MediaStoreObserver").apply { start() }.looper),
) : ContentObserver(handler) {

    private val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)

    /**
     * Content URIs of trashed items whose delete event was already
     * handled. Prevents re-enqueueing EVENT_NODE_DELETED for items
     * lingering in the Android 11+ recycle bin (up to 30 days) across
     * successive onChange callbacks and across process restarts: the
     * set is persisted in SharedPreferences (it used to live in memory,
     * so every app start re-sent a delete for everything in the bin).
     * Only touched from the single-in-flight debounced scan.
     */
    private val processedTrash = ProcessedTrashStore(prefs)
    private val pendingServerTrash = com.branchdam.mobile.triage.PendingServerTrashStore(prefs)

    /**
     * Bounded to [Dispatchers.IO] so the ContentProvider queries and
     * file I/O in [scanAndEnqueueNewMedia] do not block the
     * HandlerThread that [onChange] runs on, and never the main
     * thread. T2-3 lifts the blocking calls out of the observer
     * callback so the app stays responsive during burst photo
     * capture and iCloud sync.
     */
    private val scope = CoroutineScope(
        SupervisorJob() + Dispatchers.IO + CoroutineName("MediaStoreObserver")
    )

    /**
     * Reads the debounce window from SharedPreferences so the user can
     * tune it from the Advanced settings screen. Falls back to
     * [DEFAULT_DEBOUNCE_WINDOW_MS] if the key is absent.
     */
    private fun readDebounceWindowMs(): Long {
        val prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getLong(BranchDamKeys.OBSERVER_DEBOUNCE_MS, BranchDamKeys.DEFAULT_OBSERVER_DEBOUNCE_MS)
    }

    /**
     * Coalesces rapid-fire onChange callbacks into a single scan +
     * trash-sync + lineage pipeline run after a quiet window.
     * Burst capture that emits 50 events in 1 second collapses to one
     * scan after the window, satisfying the T2-3 acceptance criterion
     * of at most 2 scans per burst. Folding [scanAndSyncTrash] (which
     * runs the trash sync too) into the same debounced coroutine ensures
     * the burst-coalescing goal holds end-to-end: a 50-event burst
     * produces one recycle-bin query and one MediaStore rescan, not 50
     * of each.
     */
    private val debouncer = Debouncer(
        scope = scope,
        windowMs = ::readDebounceWindowMs,
        onFire = ::scanAndSyncTrash,
    )

    fun register() {
        val resolver = context.contentResolver
        resolver.registerContentObserver(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, true, this)
        resolver.registerContentObserver(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, true, this)
        startupCatchUp()
    }

    /**
     * At startup, re-announces items an earlier process staged and runs
     * catch-up scans for media added while no observer was active.
     */
    private fun startupCatchUp() {
        scope.launch {
            try {
                EngineHolder.awaitInitialized(STARTUP_ENGINE_WAIT_MS)
                MediaIntakeScanner.refreshPendingAnnouncements(context)
                MediaIntakeScanner.scanCatchUp(context, triggerSync = true)
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                Log.w(TAG, "startup catch-up scan failed", e)
            }
        }
    }

    fun unregister() {
        context.contentResolver.unregisterContentObserver(this)
        debouncer.close()
        scope.cancel()
    }

    override fun onChange(selfChange: Boolean, uri: Uri?) {
        super.onChange(selfChange, uri)
        // Schedule a debounced scan + trash sync + lineage run.
        // Non-blocking: the [debouncer] coalesces bursts of onChange
        // into one scan after a quiet window so a 50-event burst
        // produces at most one ContentProvider rescan and one
        // recycle-bin query, not 50 of each. The trash sync was
        // previously run inline here and bypassed the debouncer, so
        // a 50-event burst still triggered 50 recycle-bin queries --
        // see Hermes PR-84 review thread on
        // MediaStoreObserver.kt:80.
        debouncer.trigger()
    }

    /**
     * Runs the new-media scan and the trash sync on [Dispatchers.IO].
     * Both are folded into a single debounced coroutine so a burst of
     * onChange callbacks collapses to one ContentProvider rescan plus
     * one recycle-bin query (Hermes PR-84 warning #2: only the main
     * scan was debounced). [scanAndEnqueueNewMedia] runs first so
     * newly-enqueued items get a fresh `lastScannedTimestamp` before
     * the trash sync reads it; the order is otherwise immaterial.
     */
    private suspend fun scanAndSyncTrash() {
        MediaIntakeScanner.scanCatchUp(context, triggerSync = true)

        // D.4: Trash sync -- MATCH_ONLY returns all items in the 30-day
        // recycle bin (images and videos). The persisted processedTrash
        // set prevents re-enqueueing delete events across onChange calls
        // and app restarts.
        val deletedCount = TrashSyncObserver.processTrashedItems(context, processedTrash, pendingServerTrash)
        if (deletedCount > 0) {
            SyncScheduler.triggerImmediateSync(context)
        }
    }

    @VisibleForTesting
    internal suspend fun scanAndEnqueueNewMedia(
        enqueue: (MediaItem) -> Long = { UploadStaging.enqueue(context, it) },
    ) {
        MediaIntakeScanner.scanOnePass(context, triggerSync = true, enqueue = enqueue)
    }

    private companion object {
        const val TAG = "MediaStoreObserver"

        /** How long the startup announcement waits for the engine to open. */
        const val STARTUP_ENGINE_WAIT_MS = 30_000L
    }
}
