package com.branchdam.mobile

import android.app.PendingIntent
import android.content.Intent
import android.content.IntentSender
import androidx.arch.core.executor.testing.InstantTaskExecutorRule
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.triage.MediaStoreDeleter
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.resetMain
import kotlinx.coroutines.test.runTest
import kotlinx.coroutines.test.setMain
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * The "Server trashed N photos. Remove from phone?" flow: what is acked after
 * the system delete confirmation, and that nothing is echoed back as a delete.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class GalleryRemovalsTest {

    @get:Rule
    val instantTaskExecutorRule = InstantTaskExecutorRule()

    private val testDispatcher = StandardTestDispatcher()
    private val app get() = ApplicationProvider.getApplicationContext<android.app.Application>()

    private val pending = mutableListOf<EngineHolder.PendingRemoval>()
    private val acked = mutableListOf<Map<Long, String>>()
    private val deleteEvents = mutableListOf<String>()
    private val requested = mutableListOf<List<String>>()
    private var existing: (String) -> Boolean = { true }

    @Before
    fun setUp() {
        Dispatchers.setMain(testDispatcher)
        GalleryViewModel.ioDispatcher = testDispatcher
        GalleryViewModel.defaultDispatcher = testDispatcher
        WorkManagerTestInitHelper.initializeTestWorkManager(
            app,
            Configuration.Builder().setMinimumLoggingLevel(android.util.Log.DEBUG).build(),
        )
        pending += listOf(
            EngineHolder.PendingRemoval(1, "content://images/1", "a.jpg", 100),
            EngineHolder.PendingRemoval(2, "content://images/2", "b.jpg", 101),
            EngineHolder.PendingRemoval(3, "content://images/3", "c.jpg", 102),
        )
        GalleryViewModel.pendingRemovalsProvider = { pending.toList() }
        GalleryViewModel.recordRemovalResults = { results ->
            acked += results
            pending.removeAll { it.id in results }
            true
        }
        GalleryViewModel.localItemExists = { _, uri -> existing(uri) }
        GalleryViewModel.enqueueDeleteEvent = { uri, _ -> deleteEvents += uri; "event-id" }
        val sender: IntentSender = PendingIntent.getActivity(
            app, 0, Intent("test.CONFIRM_DELETE"), PendingIntent.FLAG_IMMUTABLE,
        ).intentSender
        GalleryViewModel.deleterFactory = {
            MediaStoreDeleter(
                sdkInt = 30,
                directDelete = { error("API 30+ must not call ContentResolver.delete") },
                createDeleteRequest = { uris -> requested += uris; sender },
            )
        }
    }

    @After
    fun tearDown() {
        Dispatchers.resetMain()
        GalleryViewModel.ioDispatcher = Dispatchers.IO
        GalleryViewModel.defaultDispatcher = Dispatchers.Default
        GalleryViewModel.pendingRemovalsProvider = EngineHolder::getPendingRemovals
        GalleryViewModel.recordRemovalResults = EngineHolder::recordRemovalResults
        GalleryViewModel.enqueueDeleteEvent = EngineHolder::enqueueDeleteEvent
        GalleryViewModel.deleterFactory = { MediaStoreDeleter.forContext(it) }
        GalleryViewModel.localItemExists = { ctx, uri ->
            ctx.contentResolver.query(android.net.Uri.parse(uri), arrayOf("_id"), null, null, null)
                ?.use { it.moveToFirst() } ?: true
        }
    }

    @Test
    fun consentApprovedAcksRemovedAndKeptItems() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()
        assertEquals(listOf(1L, 2L, 3L), viewModel.pendingRemovals.value.map { it.id })

        // The user reviewed the list and kept item 3.
        viewModel.removePendingFromPhone(app, removeIds = setOf(1L, 2L))
        advanceUntilIdle()

        assertEquals("one system dialog for the chosen items", listOf(listOf("content://images/1", "content://images/2")), requested)
        val consent = viewModel.pendingDeleteConsent.value
        assertNotNull(consent)
        assertTrue(viewModel.onDeleteConsentLaunched(consent!!.id))
        assertTrue("nothing is acked before the user answers", acked.isEmpty())

        viewModel.onDeleteConsentResult(approved = true)
        advanceUntilIdle()

        assertEquals(listOf(mapOf(1L to "removed", 2L to "removed", 3L to "declined")), acked)
        assertTrue("no delete event for a delete the server asked for", deleteEvents.isEmpty())
        assertTrue(viewModel.pendingRemovals.value.isEmpty())
    }

    @Test
    fun cancelledConsentAcksNothingAndKeepsTheBanner() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()

        viewModel.removePendingFromPhone(app, removeIds = setOf(1L, 2L))
        advanceUntilIdle()
        val consent = viewModel.pendingDeleteConsent.value
        assertNotNull(consent)
        viewModel.onDeleteConsentLaunched(consent!!.id)
        viewModel.onDeleteConsentResult(approved = false)
        advanceUntilIdle()

        assertTrue("a cancelled dialog acks nothing, not even the kept item", acked.isEmpty())
        assertEquals(listOf(1L, 2L, 3L), viewModel.pendingRemovals.value.map { it.id })
        assertTrue(deleteEvents.isEmpty())
    }

    @Test
    fun keepingEverythingAcksDeclinedWithoutADialog() = runTest(testDispatcher) {
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()

        viewModel.removePendingFromPhone(app, removeIds = emptySet())
        advanceUntilIdle()

        assertNull(viewModel.pendingDeleteConsent.value)
        assertTrue(requested.isEmpty())
        assertEquals(listOf(mapOf(1L to "declined", 2L to "declined", 3L to "declined")), acked)
        assertTrue(viewModel.pendingRemovals.value.isEmpty())
    }

    @Test
    fun anItemAlreadyGoneIsAckedNotFoundAndNeverShown() = runTest(testDispatcher) {
        existing = { uri -> uri != "content://images/2" }
        val viewModel = GalleryViewModel(app)
        advanceUntilIdle()

        assertEquals(listOf(mapOf(2L to "not_found")), acked)
        assertEquals(listOf(1L, 3L), viewModel.pendingRemovals.value.map { it.id })
    }
}
