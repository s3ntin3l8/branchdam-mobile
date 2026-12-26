package com.branchdam.mobile

import android.content.ContentResolver
import android.content.Context
import android.content.SharedPreferences
import android.database.MatrixCursor
import android.net.Uri
import android.os.Bundle
import android.provider.MediaStore
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.triage.PendingServerTrash
import com.branchdam.mobile.triage.PendingServerTrashStore
import com.branchdam.mobile.triage.ProcessedTrashStore
import com.branchdam.mobile.triage.TrashSyncObserver
import com.branchdam.mobile.triage.TrashedMediaItem
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.any
import org.mockito.kotlin.eq
import org.mockito.kotlin.isNull
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class TrashSyncObserverTest {

    private lateinit var prefs: SharedPreferences

    @Before
    fun setUp() {
        prefs = ApplicationProvider.getApplicationContext<Context>()
            .getSharedPreferences("trash_sync_test", Context.MODE_PRIVATE)
        prefs.edit().clear().commit()
    }

    private fun trashed(collection: Uri, id: Long) =
        TrashedMediaItem(id, "$collection/$id", "item_$id", isTrashed = true)

    @Test
    fun testTrashedMediaItemModel() {
        val item = TrashedMediaItem(
            id = 501L,
            contentUri = "content://media/external/images/media/501",
            displayName = "PXL_20260829_TRASH.jpg",
            isTrashed = true
        )

        assertTrue(item.isTrashed)
        assertEquals(501L, item.id)
        assertEquals("PXL_20260829_TRASH.jpg", item.displayName)
    }

    @Test
    fun testOffloadSuppressionLogic() {
        // EngineHolder (without a real engine) returns false by default
        // for unknown IDs — the mock fallback path.
        assertFalse(EngineHolder.isMediaOffloaded("content://media/external/images/media/unknown"))
    }

    @Test
    fun testBothImageAndVideoCollectionsAreSynced() {
        assertEquals(
            listOf(
                MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                MediaStore.Video.Media.EXTERNAL_CONTENT_URI,
            ),
            TrashSyncObserver.TRASH_COLLECTIONS
        )
    }

    @Test
    fun testQueryBuildsEachLocalIdFromItsOwnCollection() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val videos = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(eq(images), any(), any<Bundle>(), isNull())).thenReturn(trashCursor(11L))
        whenever(resolver.query(eq(videos), any(), any<Bundle>(), isNull())).thenReturn(trashCursor(22L))

        val bin = TrashSyncObserver.queryTrashedBin(ctx)

        assertTrue(bin.complete)
        assertEquals(
            listOf("$images/11", "$videos/22"),
            bin.items.map { it.contentUri }
        )
    }

    @Test
    fun testFailedCollectionMarksTheBinIncomplete() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val videos = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val resolver: ContentResolver = mock()
        val ctx: Context = mock()
        whenever(ctx.contentResolver).thenReturn(resolver)
        whenever(resolver.query(eq(images), any(), any<Bundle>(), isNull())).thenReturn(trashCursor(11L))
        whenever(resolver.query(eq(videos), any(), any<Bundle>(), isNull()))
            .thenThrow(SecurityException("READ_MEDIA_VIDEO denied"))

        val bin = TrashSyncObserver.queryTrashedBin(ctx)

        assertFalse(bin.complete)
        assertEquals(listOf("$images/11"), bin.items.map { it.contentUri })
    }

    @Test
    fun testProcessedItemsArePersistedAcrossRestarts() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val videos = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val bin = listOf(trashed(images, 1), trashed(videos, 2))
        val enqueued = mutableListOf<String>()

        val first = TrashSyncObserver.processNewlyTrashed(
            items = bin,
            processed = ProcessedTrashStore(prefs),
            isOffloaded = { false },
            enqueueDelete = { uri, _ -> enqueued += uri; true },
        )
        assertEquals(2, first)

        // A new process: a fresh store over the same preferences.
        val second = TrashSyncObserver.processNewlyTrashed(
            items = bin,
            processed = ProcessedTrashStore(prefs),
            isOffloaded = { false },
            enqueueDelete = { uri, _ -> enqueued += uri; true },
        )
        assertEquals("a restart must not re-send deletes for the same bin", 0, second)
        assertEquals(listOf("$images/1", "$videos/2"), enqueued)
    }

    @Test
    fun testOffloadedItemsAreRecordedWithoutADeleteEvent() {
        val store = ProcessedTrashStore(prefs)
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 5)

        val count = TrashSyncObserver.processNewlyTrashed(
            items = listOf(item),
            processed = store,
            isOffloaded = { true },
            enqueueDelete = { _, _ -> error("offloaded media must not emit a delete") },
        )

        assertEquals(0, count)
        assertTrue(item.contentUri in store)
    }

    @Test
    fun testItemRemovedForAServerRemovalSendsNoDeleteEvent() {
        val store = ProcessedTrashStore(prefs)
        val removed = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 6)
        val other = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 7)
        val enqueued = mutableListOf<String>()

        val count = TrashSyncObserver.processNewlyTrashed(
            items = listOf(removed, other),
            processed = store,
            isOffloaded = { false },
            isRemovedByServer = { it == removed.contentUri },
            enqueueDelete = { uri, _ -> enqueued += uri; true },
        )

        assertEquals(1, count)
        assertEquals(listOf(other.contentUri), enqueued)
        assertTrue("recorded so it is not asked again", removed.contentUri in store)
    }

    @Test
    fun testStoreDropsEntriesThatLeftTheBin() {
        val store = ProcessedTrashStore(prefs)
        store.add("content://a/1")
        store.add("content://a/2")

        store.retainOnly(setOf("content://a/2"))

        val reloaded = ProcessedTrashStore(prefs)
        assertFalse("content://a/1" in reloaded)
        assertTrue("content://a/2" in reloaded)
    }

    @Test
    fun testStoreIsBounded() {
        val store = ProcessedTrashStore(prefs, maxEntries = 3)
        for (i in 1..5) store.add("content://a/$i")

        val reloaded = ProcessedTrashStore(prefs, maxEntries = 3)
        assertEquals(
            "only the newest entries are kept",
            setOf("content://a/3", "content://a/4", "content://a/5"),
            reloaded.snapshot()
        )
    }

    /** Counts the SharedPreferences writes a [ProcessedTrashStore] makes. */
    private class CountingPrefs(private val delegate: SharedPreferences) : SharedPreferences by delegate {
        var edits = 0

        override fun edit(): SharedPreferences.Editor {
            edits++
            return delegate.edit()
        }
    }

    @Test
    fun testAScanPassPersistsTheHandledSetOnce() {
        val counting = CountingPrefs(prefs)
        val store = ProcessedTrashStore(counting)
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val bin = (1L..50L).map { trashed(images, it) }

        val count = TrashSyncObserver.processNewlyTrashed(
            items = bin,
            processed = store,
            isOffloaded = { it == "$images/7" },
            enqueueDelete = { _, _ -> true },
        )

        assertEquals(49, count)
        assertEquals("one write for the whole pass, not one per item", 1, counting.edits)
        assertEquals(
            bin.map { it.contentUri }.toSet(),
            ProcessedTrashStore(prefs).snapshot()
        )
    }

    @Test
    fun testAPassWithNothingNewDoesNotWrite() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val bin = listOf(trashed(images, 1), trashed(images, 2))
        ProcessedTrashStore(prefs).addAll(bin.map { it.contentUri })

        val counting = CountingPrefs(prefs)
        val count = TrashSyncObserver.processNewlyTrashed(
            items = bin,
            processed = ProcessedTrashStore(counting),
            isOffloaded = { false },
            enqueueDelete = { _, _ -> error("already handled: no delete may be sent") },
        )

        assertEquals(0, count)
        assertEquals(0, counting.edits)
    }

    @Test
    fun testItemsHandledBeforeAFailureAreStillRecorded() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val bin = listOf(trashed(images, 1), trashed(images, 2), trashed(images, 3))

        try {
            TrashSyncObserver.processNewlyTrashed(
                items = bin,
                processed = ProcessedTrashStore(prefs),
                isOffloaded = { false },
                enqueueDelete = { uri, _ ->
                    if (uri == "$images/3") throw IllegalStateException("engine gone")
                    true
                },
            )
            org.junit.Assert.fail("the enqueue failure must propagate")
        } catch (_: IllegalStateException) {
            // expected
        }

        assertEquals(
            "deletes already sent must not be re-sent after a restart",
            setOf("$images/1", "$images/2"),
            ProcessedTrashStore(prefs).snapshot()
        )
    }

    @Test
    fun testAnItemIsNotRecordedWhileTheEngineIsNotOpen() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val item = trashed(images, 7)
        val store = ProcessedTrashStore(prefs)

        // The native library is loaded, but the engine is not open yet:
        // the delete event is not recorded, so the item must not be
        // marked as processed.
        EngineHolder.setStateForTest(nativeAvailable = true, initialized = false)
        try {
            val count = TrashSyncObserver.processNewlyTrashed(
                items = listOf(item),
                processed = store,
                isOffloaded = EngineHolder::isMediaOffloaded,
                enqueueDelete = { uri, scope -> EngineHolder.enqueueDeleteEvent(uri, scope).isNotEmpty() },
            )

            assertEquals(0, count)
            assertFalse(
                "an item whose delete event was not recorded must not be marked as processed",
                item.contentUri in store
            )
        } finally {
            EngineHolder.resetStateForTest()
        }
    }

    @Test
    fun testAnItemNotEnqueuedIsRetriedOnTheNextPass() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val item = trashed(images, 8)
        val store = ProcessedTrashStore(prefs)

        EngineHolder.setStateForTest(nativeAvailable = true, initialized = false)
        val first = try {
            TrashSyncObserver.processNewlyTrashed(
                items = listOf(item),
                processed = store,
                isOffloaded = EngineHolder::isMediaOffloaded,
                enqueueDelete = { uri, scope -> EngineHolder.enqueueDeleteEvent(uri, scope).isNotEmpty() },
            )
        } finally {
            // The holder is a process-wide singleton: put it back even
            // when the assertions below fail.
            EngineHolder.resetStateForTest()
        }

        assertEquals(0, first)
        assertFalse(item.contentUri in store)

        // The next pass finds the item unprocessed and sends the delete.
        val second = TrashSyncObserver.processNewlyTrashed(
            items = listOf(item),
            processed = store,
            isOffloaded = EngineHolder::isMediaOffloaded,
            enqueueDelete = { uri, scope -> EngineHolder.enqueueDeleteEvent(uri, scope).isNotEmpty() },
        )

        assertEquals(1, second)
        assertTrue(item.contentUri in store)
    }

    @Test
    fun testAddAllKeepsInsertionOrderAndTheBound() {
        val store = ProcessedTrashStore(prefs, maxEntries = 3)
        store.add("content://a/1")
        store.addAll(listOf("content://a/2", "content://a/3", "content://a/1", "content://a/4"))

        // Re-adding 1 moved it to the newest end; the oldest (2) was dropped.
        assertEquals(
            listOf("content://a/3", "content://a/1", "content://a/4"),
            ProcessedTrashStore(prefs, maxEntries = 3).snapshot().toList()
        )
    }

    @Test
    fun testDownloadedCopyIsSkippedAndAnUploadedItemStillQueuesADelete() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val downloaded = trashed(images, 1)
        val uploaded = trashed(images, 2)
        val enqueued = mutableListOf<String>()

        val count = TrashSyncObserver.processNewlyTrashed(
            items = listOf(downloaded, uploaded),
            processed = ProcessedTrashStore(prefs),
            isOffloaded = { false },
            isDownloadedCopy = { it == downloaded.contentUri },
            enqueueDelete = { uri, _ -> enqueued += uri; true },
        )

        assertEquals(1, count)
        assertEquals(listOf(uploaded.contentUri), enqueued)
        // The downloaded copy is recorded as handled so it is not asked about again.
        assertTrue(downloaded.contentUri in ProcessedTrashStore(prefs))
    }

    @Test
    fun testDownloadedCopyCheckErrorKeepsTheServerMasterAndRetriesLater() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val enqueued = mutableListOf<String>()
        val processed = ProcessedTrashStore(prefs)

        val count = TrashSyncObserver.processNewlyTrashed(
            items = listOf(item),
            processed = processed,
            isOffloaded = { false },
            isDownloadedCopy = { throw IllegalStateException("engine not initialized") },
            enqueueDelete = { uri, _ -> enqueued += uri; true },
        )

        assertEquals(0, count)
        assertTrue(enqueued.isEmpty())
        assertFalse("an unanswered check is retried on the next pass", item.contentUri in processed)
    }

    private fun runPass(
        deleteDefault: String,
        items: List<TrashedMediaItem>,
        pending: PendingServerTrashStore,
        sent: MutableList<Pair<String, String>>,
    ) = TrashSyncObserver.processNewlyTrashed(
        items = items,
        processed = ProcessedTrashStore(prefs),
        isOffloaded = { false },
        deleteDefault = deleteDefault,
        pending = pending,
        enqueueDelete = { uri, scope -> sent += uri to scope; true },
    )

    @Test
    fun testDeleteDefaultTrashEnqueuesEverywhere() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val sent = mutableListOf<Pair<String, String>>()

        assertEquals(1, runPass("trash", listOf(item), pending, sent))

        assertEquals(listOf(item.contentUri to "everywhere"), sent)
        assertTrue(pending.items().isEmpty())
    }

    @Test
    fun testDeleteDefaultIgnoreEnqueuesHere() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val sent = mutableListOf<Pair<String, String>>()

        assertEquals(1, runPass("ignore", listOf(item), pending, sent))

        assertEquals(listOf(item.contentUri to "here"), sent)
        assertTrue(pending.items().isEmpty())
    }

    @Test
    fun testHideAndReviewSendsReviewWithoutAsking() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val sent = mutableListOf<Pair<String, String>>()

        assertEquals(1, runPass("hide_and_review", listOf(item), pending, sent))

        assertEquals(listOf(item.contentUri to "review"), sent)
        assertTrue(pending.items().isEmpty())
    }

    @Test
    fun testHideAndReviewSendsNothingForAnOffload() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)

        val count = TrashSyncObserver.processNewlyTrashed(
            items = listOf(item),
            processed = ProcessedTrashStore(prefs),
            isOffloaded = { true },
            deleteDefault = "hide_and_review",
            pending = PendingServerTrashStore(prefs),
            enqueueDelete = { _, _ -> error("must not enqueue") },
        )

        assertEquals(0, count)
    }

    @Test
    fun testUnknownDeleteDefaultKeepsTodaysBehaviourWithNoScope() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val sent = mutableListOf<Pair<String, String>>()

        assertEquals(1, runPass("", listOf(item), pending, sent))

        assertEquals(listOf(item.contentUri to ""), sent)
        assertTrue(pending.items().isEmpty())
    }

    @Test
    fun testDeleteDefaultAskQueuesThePhotoInsteadOfEnqueueing() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val sent = mutableListOf<Pair<String, String>>()

        assertEquals(0, runPass("ask", listOf(item), PendingServerTrashStore(prefs), sent))

        assertTrue("ask must not enqueue anything", sent.isEmpty())
        // Persisted: a new store over the same prefs (a restart) sees it.
        assertEquals(
            listOf(PendingServerTrash(item.contentUri, "item_1")),
            PendingServerTrashStore(prefs).items(),
        )
        // And it is not asked about again on the next pass.
        runPass("ask", listOf(item), PendingServerTrashStore(prefs), sent)
        assertEquals(1, PendingServerTrashStore(prefs).items().size)
    }

    @Test
    fun testAskStillSkipsOffloadedAndDownloadedItems() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val offloaded = trashed(images, 1)
        val downloaded = trashed(images, 2)
        val pending = PendingServerTrashStore(prefs)

        TrashSyncObserver.processNewlyTrashed(
            items = listOf(offloaded, downloaded),
            processed = ProcessedTrashStore(prefs),
            isOffloaded = { it == offloaded.contentUri },
            isDownloadedCopy = { it == downloaded.contentUri },
            deleteDefault = "ask",
            pending = pending,
            enqueueDelete = { _, _ -> error("must not enqueue") },
        )

        assertTrue(pending.items().isEmpty())
    }

    @Test
    fun testPendingItemRestoredFromTheBinIsDropped() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val a = trashed(images, 1)
        val b = trashed(images, 2)
        val pending = PendingServerTrashStore(prefs)
        runPass("ask", listOf(a, b), pending, mutableListOf())
        assertEquals(2, pending.items().size)

        // b was restored: only a is still in the bin.
        val processed = ProcessedTrashStore(prefs)
        processed.add(b.contentUri)
        val asked = mutableListOf<String>()
        val restores = TrashSyncObserver.pruneLeftBin(
            TrashSyncObserver.TrashedBin(listOf(a), complete = true), processed, pending,
            existsInLibrary = { true }, enqueueRestore = { asked.add(it); "" },
        )

        // The core is asked and answers that the server needs to hear nothing.
        assertEquals(listOf(b.contentUri), asked)
        assertEquals(0, restores)
        assertEquals(listOf(a.contentUri), PendingServerTrashStore(prefs).items().map { it.contentUri })
    }

    @Test
    fun testIncompleteBinKeepsPendingItems() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val a = trashed(images, 1)
        val pending = PendingServerTrashStore(prefs)
        runPass("ask", listOf(a), pending, mutableListOf())

        TrashSyncObserver.pruneLeftBin(
            TrashSyncObserver.TrashedBin(emptyList(), complete = false), ProcessedTrashStore(prefs), pending,
            existsInLibrary = { true }, enqueueRestore = { "" },
        )

        assertEquals(1, pending.items().size)
    }

    @Test
    fun testAskSkipsItemsWithNoServerCopy() {
        val a = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val processed = ProcessedTrashStore(prefs)
        TrashSyncObserver.processNewlyTrashed(
            items = listOf(a),
            processed = processed,
            isOffloaded = { false },
            hasServerCopy = { false },
            deleteDefault = "ask",
            pending = pending,
            enqueueDelete = { _, _ -> error("must not enqueue") },
        )
        assertTrue(pending.items().isEmpty())
        assertTrue(a.contentUri in processed)
    }

    @Test
    fun testAskLeavesTheItemForARetryWhenTheServerCopyCheckErrors() {
        val a = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val processed = ProcessedTrashStore(prefs)
        TrashSyncObserver.processNewlyTrashed(
            items = listOf(a),
            processed = processed,
            isOffloaded = { false },
            hasServerCopy = { throw IllegalStateException("db error") },
            deleteDefault = "ask",
            pending = pending,
            enqueueDelete = { _, _ -> error("must not enqueue") },
        )
        assertTrue(pending.items().isEmpty())
        assertFalse(a.contentUri in processed)
    }

    @Test
    fun testDeleteDefaultSurvivesAColdStart() {
        assertEquals("", TrashSyncObserver.rememberDeleteDefault(prefs, ""))
        assertEquals("ask", TrashSyncObserver.rememberDeleteDefault(prefs, "ask"))
        // After a restart the engine reports "": the last known value applies.
        assertEquals("ask", TrashSyncObserver.rememberDeleteDefault(prefs, ""))
        assertEquals("trash", TrashSyncObserver.rememberDeleteDefault(prefs, "trash"))
        assertEquals("trash", TrashSyncObserver.rememberDeleteDefault(prefs, "bogus"))
        assertEquals("hide_and_review", TrashSyncObserver.rememberDeleteDefault(prefs, "hide_and_review"))
        assertEquals("hide_and_review", TrashSyncObserver.rememberDeleteDefault(prefs, ""))
    }

    @Test
    fun testPendingStoreRemoveAllAndNameSanitising() {
        val store = PendingServerTrashStore(prefs)
        store.addAll(listOf(PendingServerTrash("content://a/1", "a\tb\nc.jpg"), PendingServerTrash("content://a/2", "d.jpg")))
        assertEquals("a b c.jpg", PendingServerTrashStore(prefs).items().first().displayName)

        store.removeAll(listOf("content://a/1"))

        assertEquals(listOf("content://a/2"), PendingServerTrashStore(prefs).items().map { it.contentUri })
    }

    @Test
    fun testRestoredItemIsReportedToTheEngine() {
        val images = MediaStore.Images.Media.EXTERNAL_CONTENT_URI
        val inBin = trashed(images, 1)
        val restored = trashed(images, 2)
        val purged = trashed(images, 3)
        val processed = ProcessedTrashStore(prefs)
        processed.addAll(listOf(inBin.contentUri, restored.contentUri, purged.contentUri))
        val reported = mutableListOf<String>()

        val queued = TrashSyncObserver.pruneLeftBin(
            TrashSyncObserver.TrashedBin(listOf(inBin), complete = true), processed, PendingServerTrashStore(prefs),
            existsInLibrary = { it != purged.contentUri },
            enqueueRestore = { reported.add(it); "event" },
        )

        assertEquals(1, queued)
        assertEquals(listOf(restored.contentUri), reported)
        assertEquals(setOf(inBin.contentUri), ProcessedTrashStore(prefs).snapshot())
    }

    @Test
    fun testRestoreIsRetriedUntilTheEngineRecordsIt() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val processed = ProcessedTrashStore(prefs)
        processed.add(item.contentUri)
        val empty = TrashSyncObserver.TrashedBin(emptyList(), complete = true)
        fun pass(exists: Boolean?, answer: String?) = TrashSyncObserver.pruneLeftBin(
            empty, processed, PendingServerTrashStore(prefs),
            existsInLibrary = { exists }, enqueueRestore = { answer },
        )

        assertEquals(0, pass(exists = null, answer = "event"))
        assertTrue(item.contentUri in processed)
        assertEquals(0, pass(exists = true, answer = null))
        assertTrue(item.contentUri in processed)
        assertEquals(1, pass(exists = true, answer = "event"))
        assertFalse(item.contentUri in processed)
    }

    @Test
    fun testBinThenRestoreThenBinAgainReportsEachStep() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val pending = PendingServerTrashStore(prefs)
        val sent = mutableListOf<Pair<String, String>>()
        fun bin() = runPass("trash", listOf(item), pending, sent)
        fun restore() = TrashSyncObserver.pruneLeftBin(
            TrashSyncObserver.TrashedBin(emptyList(), complete = true), ProcessedTrashStore(prefs), pending,
            existsInLibrary = { true }, enqueueRestore = { sent.add(it to "restore"); "event" },
        )

        bin()
        restore()
        restore()
        bin()

        val delete = item.contentUri to "everywhere"
        assertEquals(listOf(delete, item.contentUri to "restore", delete), sent)
    }

    @Test
    fun testItemDeletedForGoodSendsNoRestore() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val processed = ProcessedTrashStore(prefs)
        processed.add(item.contentUri)

        TrashSyncObserver.pruneLeftBin(
            TrashSyncObserver.TrashedBin(emptyList(), complete = true), processed, PendingServerTrashStore(prefs),
            existsInLibrary = { false }, enqueueRestore = { error("a purged item is not restored") },
        )

        assertFalse(item.contentUri in processed)
    }

    @Test
    fun testUnreadableBinSendsNoRestoreAndIsTriedAgain() {
        val item = trashed(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, 1)
        val processed = ProcessedTrashStore(prefs)
        processed.add(item.contentUri)

        TrashSyncObserver.pruneLeftBin(
            TrashSyncObserver.TrashedBin(emptyList(), complete = false), processed, PendingServerTrashStore(prefs),
            existsInLibrary = { true }, enqueueRestore = { error("an incomplete bin decides nothing") },
        )

        assertTrue(item.contentUri in processed)
    }

    private fun trashCursor(vararg ids: Long): MatrixCursor {
        val cursor = MatrixCursor(
            arrayOf(
                MediaStore.MediaColumns._ID,
                MediaStore.MediaColumns.DISPLAY_NAME,
                MediaStore.MediaColumns.IS_TRASHED,
            )
        )
        for (id in ids) cursor.addRow(arrayOf<Any>(id, "item_$id", 1))
        return cursor
    }
}
