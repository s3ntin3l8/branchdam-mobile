package com.branchdam.mobile

import android.content.Context
import androidx.work.WorkerParameters
import com.branchdam.mobile.service.SyncWorker
import kotlinx.coroutines.launch
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.mockito.kotlin.mock
import org.mockito.kotlin.whenever

/**
 * Tests for the SyncWorker structural contract. With isReturnDefaultValues=true
 * in testOptions, the test JVM returns default values for Android framework
 * calls — so we focus on the structural and override-based contract:
 *   * SyncWorker extends CoroutineWorker (runtime check guards against a
 *     refactor that drops the base type)
 *   * SyncWorker declares a getForegroundInfo() override so WorkManager's
 *     reflection-based dispatch finds it
 *
 * The actual doWork() lifecycle (setForeground call, engine dispatch, retry
 * logic) and buildNotification() output require a real WorkManager runtime
 * and Notification stack; those are exercised by androidTest/ instrumentation
 * tests.
 */
class SyncWorkerTest {

    @Suppress("USELESS_IS_CHECK")
    @Test
    fun testSyncWorkerIsCoroutineWorker() {
        val context: Context = mock()
        val params: WorkerParameters = mock()
        whenever(params.runAttemptCount).thenReturn(0)
        val worker = SyncWorker(context, params)
        // Runtime check guards against a refactor that drops the
        // CoroutineWorker base class.
        assertEquals(
            androidx.work.CoroutineWorker::class.java,
            worker.javaClass.superclass
        )
    }

    @Test
    fun testGetForegroundInfoOverrideExists() {
        // WorkManager calls ListenableWorker.getForegroundInfoAsync(), which
        // internally invokes the suspend getForegroundInfo() override.
        // Verify the override is declared on the SyncWorker class so the
        // runtime reflection-based dispatch in androidx.work finds it.
        val declared = SyncWorker::class.java.declaredMethods
            .any { it.name == "getForegroundInfo" }
        org.junit.Assert.assertTrue(
            "SyncWorker must declare a getForegroundInfo() override",
            declared
        )
    }
}

/**
 * M6: how a sync batch's outcome is turned into a worker result and the
 * state the Sync screen reads, and that a stopped worker cancels Go.
 */
@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [34])
class SyncWorkerOutcomeTest {

    private lateinit var prefs: android.content.SharedPreferences

    @org.junit.Before
    fun setUp() {
        prefs = androidx.test.core.app.ApplicationProvider.getApplicationContext<Context>()
            .getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().clear().commit()
    }

    @Test
    fun testAuthFailedIsTerminalAndDistinctFromNetworkErrors() {
        val auth = SyncBatchOutcome.Failed(CoreErrorCodes.AUTH_FAILED, "branchdam: AUTH_FAILED: 401")
        val network = SyncBatchOutcome.Failed("NETWORK_ERROR", "branchdam: NETWORK_ERROR: dial tcp")

        assertEquals(SyncWorker.Decision.AUTH_FAILED, SyncWorker.decide(auth, 0, SyncWorker.MAX_ATTEMPTS))
        assertEquals(SyncWorker.Decision.RETRY, SyncWorker.decide(network, 0, SyncWorker.MAX_ATTEMPTS))
        assertEquals(
            SyncWorker.Decision.FAILURE,
            SyncWorker.decide(network, SyncWorker.MAX_ATTEMPTS, SyncWorker.MAX_ATTEMPTS)
        )
        assertEquals(
            SyncWorker.Decision.SUCCESS,
            SyncWorker.decide(SyncBatchOutcome.Success(1, 0), 2, SyncWorker.MAX_ATTEMPTS)
        )
    }

    @Test
    fun testServerPathRejectionsAreNotRetried() {
        for (code in listOf(CoreErrorCodes.PATH_RESERVED, CoreErrorCodes.PATH_CONFLICT)) {
            val rejected = SyncBatchOutcome.Failed(code, "branchdam: $code: rejected")
            assertEquals(code, coreErrorCode(rejected.message))
            assertEquals(SyncWorker.Decision.FAILURE, SyncWorker.decide(rejected, 0, SyncWorker.MAX_ATTEMPTS))
        }
    }

    @Test
    fun testCancelledBatchGetsOneAttemptBeyondTheTransientBudget() {
        val cancelled = SyncBatchOutcome.Failed(CoreErrorCodes.CONTEXT_CANCELED, "branchdam: CONTEXT_CANCELED: sync uploads cancelled")
        val max = SyncWorker.MAX_ATTEMPTS
        assertEquals(SyncWorker.Decision.RETRY, SyncWorker.decide(cancelled, max, max))
        assertEquals(SyncWorker.Decision.FAILURE, SyncWorker.decide(cancelled, max + 1, max))
    }

    @Test
    fun testSuccessPersistsLastSyncTimeAndClearsRepairFlag() {
        SyncWorker.recordOutcome(prefs, SyncWorker.Decision.AUTH_FAILED, 1_000L)
        assertEquals(1_000L, prefs.getLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, 0L))
        assertEquals("a failed sync is not a sync", 0L, prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L))

        SyncWorker.recordOutcome(prefs, SyncWorker.Decision.SUCCESS, 2_000L)
        assertEquals(2_000L, prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L))
        assertEquals(0L, prefs.getLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, 0L))

        SyncWorker.recordOutcome(prefs, SyncWorker.Decision.RETRY, 3_000L)
        assertEquals(2_000L, prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L))
    }

    @Test
    fun testStoppingTheWorkerSetsTheEngineCancelFlag() = kotlinx.coroutines.runBlocking {
        val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)
        val started = java.util.concurrent.CountDownLatch(1)
        val interrupted = java.util.concurrent.atomic.AtomicBoolean(false)

        val job = launch(kotlinx.coroutines.Dispatchers.IO) {
            SyncWorker.runCancellingEngine(onCancel = { cancelled.set(true) }) {
                started.countDown()
                try {
                    Thread.sleep(30_000L) // a long, blocking syncBatch
                } catch (e: InterruptedException) {
                    interrupted.set(true)
                    throw e
                }
            }
        }
        assertTrue(started.await(5, java.util.concurrent.TimeUnit.SECONDS))
        job.cancel() // WorkManager stops the worker
        job.join()

        assertTrue("the blocked engine wait must be interrupted", interrupted.get())
        assertTrue("stopping must ask Go to abort the batch", cancelled.get())
    }

    @Test
    fun testCompletedBatchDoesNotSetTheCancelFlag() = kotlinx.coroutines.runBlocking {
        var cancelled = false
        val result = SyncWorker.runCancellingEngine(onCancel = { cancelled = true }) { 42 }
        assertEquals(42, result)
        org.junit.Assert.assertFalse(cancelled)
    }

    @Test
    fun testCoreErrorCodeParsing() {
        assertEquals("AUTH_FAILED", coreErrorCode("branchdam: AUTH_FAILED: server rejected credentials (401)"))
        assertEquals("CONTEXT_CANCELED", coreErrorCode("go.Error: branchdam: CONTEXT_CANCELED: sync uploads cancelled"))
        assertEquals(null, coreErrorCode("connection refused"))
        assertEquals(null, coreErrorCode(null))
    }

    @Test
    fun testParseSyncBatchCounts() {
        assertEquals(SyncBatchOutcome.Success(10, 3), parseSyncBatchCounts("10,3"))
        assertEquals(SyncBatchOutcome.Success(0, 0), parseSyncBatchCounts("0,0"))
        assertEquals(SyncBatchOutcome.Success(0, 0), parseSyncBatchCounts(null))
        assertEquals(SyncBatchOutcome.Success(0, 0), parseSyncBatchCounts("malformed"))
        assertEquals(SyncBatchOutcome.Success(0, 0), parseSyncBatchCounts("-1,abc"))
    }
}

/**
 * End-to-end [SyncWorker.doWork] drain loop tests driven through
 * [androidx.work.testing.TestListenableWorkerBuilder] with injected batch,
 * pending-count, cancel, and clock seams.
 */
@org.junit.runner.RunWith(org.robolectric.RobolectricTestRunner::class)
@org.robolectric.annotation.Config(sdk = [34])
class SyncWorkerDrainLoopTest {

    private lateinit var context: Context
    private lateinit var prefs: android.content.SharedPreferences

    @org.junit.Before
    fun setUp() {
        context = androidx.test.core.app.ApplicationProvider.getApplicationContext()
        val config = androidx.work.Configuration.Builder()
            .setMinimumLoggingLevel(android.util.Log.DEBUG)
            .build()
        androidx.work.testing.WorkManagerTestInitHelper.initializeTestWorkManager(context, config)
        prefs = context.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().clear().commit()
    }

    @org.junit.After
    fun tearDown() {
        SyncWorker.syncBatchFn = { timeoutSecs, batchSize ->
            EngineHolder.syncBatchDetailed(timeoutSecs = timeoutSecs, batchSize = batchSize)
        }
        SyncWorker.pendingCountFn = { EngineHolder.countPendingUploads() }
        SyncWorker.onCancelFn = EngineHolder::setCancelFlag
        SyncWorker.clockMsFn = { System.currentTimeMillis() }
    }

    private fun buildWorker(
        tags: Set<String> = setOf(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG),
        runAttemptCount: Int = 0,
        foregroundSucceeds: Boolean = false,
    ): SyncWorker = androidx.work.testing.TestListenableWorkerBuilder.from(context, SyncWorker::class.java)
        .setTags(tags.toList())
        .setRunAttemptCount(runAttemptCount)
        .setForegroundUpdater { _, _, _ ->
            androidx.concurrent.futures.CallbackToFutureAdapter.getFuture { completer ->
                if (foregroundSucceeds) {
                    completer.set(null)
                } else {
                    completer.setException(IllegalStateException("background start not allowed"))
                }
                "test-foreground"
            }
        }
        .build()

    @Test
    fun testDrains35QueuedItemsWithBatchSize10InOneRun() = kotlinx.coroutines.runBlocking {
        prefs.edit().putInt(BranchDamKeys.UPLOAD_BATCH_SIZE, 10).commit()
        var remaining = 35L
        var batches = 0
        SyncWorker.pendingCountFn = { remaining }
        SyncWorker.syncBatchFn = { _, batchSize ->
            batches++
            val uploaded = minOf(batchSize.toLong(), remaining).toInt()
            remaining -= uploaded
            SyncBatchOutcome.Success(uploaded = uploaded, eventsSent = 0)
        }

        val result = buildWorker().doWork()

        assertEquals(androidx.work.ListenableWorker.Result.success(), result)
        assertEquals(0L, remaining)
        assertEquals(5, batches) // 10, 10, 10, 5, 0 -> stops on zero-progress batch
        val continuations = androidx.work.WorkManager.getInstance(context)
            .getWorkInfosForUniqueWork(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG)
            .get()
        assertTrue("no continuation when queue drained", continuations.isEmpty())
    }

    @Test
    fun testCancellingMidLoopSetsCancelFlagAndStartsNoFurtherBatch() = kotlinx.coroutines.runBlocking {
        val batch1Started = java.util.concurrent.CountDownLatch(1)
        val cancelFlagSet = java.util.concurrent.atomic.AtomicBoolean(false)
        val batchesStarted = java.util.concurrent.atomic.AtomicInteger(0)

        SyncWorker.onCancelFn = { cancelFlagSet.set(true) }
        SyncWorker.syncBatchFn = { _, _ ->
            val n = batchesStarted.incrementAndGet()
            if (n == 1) {
                SyncBatchOutcome.Success(uploaded = 10, eventsSent = 0)
            } else {
                batch1Started.countDown()
                Thread.sleep(30_000L)
                SyncBatchOutcome.Success(uploaded = 10, eventsSent = 0)
            }
        }

        val worker = buildWorker()
        val job = launch(kotlinx.coroutines.Dispatchers.IO) {
            worker.doWork()
        }
        assertTrue(batch1Started.await(5, java.util.concurrent.TimeUnit.SECONDS))
        job.cancel()
        job.join()

        assertTrue("cancel flag must be set", cancelFlagSet.get())
        assertEquals("no further batch may start after cancel", 2, batchesStarted.get())
    }

    @Test
    fun testZeroProgressBatchEndsLoopAndAuthFailedEndsWithFailure() = kotlinx.coroutines.runBlocking {
        var zeroCalls = 0
        SyncWorker.pendingCountFn = { 5L } // e.g. backoff rows waiting
        SyncWorker.syncBatchFn = { _, _ ->
            zeroCalls++
            SyncBatchOutcome.Success(uploaded = 0, eventsSent = 0)
        }
        assertEquals(androidx.work.ListenableWorker.Result.success(), buildWorker().doWork())
        assertEquals("one recheck, then the loop ends", 2, zeroCalls)

        var authCalls = 0
        SyncWorker.syncBatchFn = { _, _ ->
            authCalls++
            if (authCalls == 1) {
                SyncBatchOutcome.Success(uploaded = 4, eventsSent = 0)
            } else {
                SyncBatchOutcome.Failed(CoreErrorCodes.AUTH_FAILED, "branchdam: AUTH_FAILED: 401")
            }
        }
        val authResult = buildWorker().doWork()
        assertEquals(androidx.work.ListenableWorker.Result.failure(), authResult)
        assertEquals(2, authCalls)
        assertTrue(prefs.getLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, 0L) > 0L)
    }

    @Test
    fun testLeftoverCancelFlagDoesNotEndTheRunBeforeTheQueueUploads() = kotlinx.coroutines.runBlocking {
        var leftoverFlag = true
        var pending = 3L
        var failAfterFlag = false
        var calls = 0
        SyncWorker.pendingCountFn = { pending }
        SyncWorker.syncBatchFn = { _, _ ->
            calls++
            when {
                // The core consumes the flag and reports an empty success.
                leftoverFlag -> {
                    leftoverFlag = false
                    SyncBatchOutcome.Success(uploaded = 0, eventsSent = 0)
                }
                failAfterFlag -> SyncBatchOutcome.Failed("NETWORK_ERROR", "branchdam: NETWORK_ERROR: down")
                else -> {
                    val uploaded = pending.toInt()
                    pending = 0L
                    SyncBatchOutcome.Success(uploaded = uploaded, eventsSent = 0)
                }
            }
        }

        assertEquals(androidx.work.ListenableWorker.Result.success(), buildWorker().doWork())
        assertEquals(0L, pending)

        // The batch after the skipped one decides what is recorded.
        prefs.edit().putLong(BranchDamKeys.LAST_SYNC_TIME, 12_345L).commit()
        leftoverFlag = true
        failAfterFlag = true
        pending = 3L
        calls = 0
        assertEquals(androidx.work.ListenableWorker.Result.retry(), buildWorker().doWork())
        assertEquals(2, calls)
        assertEquals(12_345L, prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L))
    }

    @Test
    fun testNetworkFailureAsksForRetryAndLeavesLastSyncTimeUnchanged() = kotlinx.coroutines.runBlocking {
        prefs.edit().putLong(BranchDamKeys.LAST_SYNC_TIME, 12_345L).commit()
        var calls = 0
        SyncWorker.pendingCountFn = { 5L }
        SyncWorker.syncBatchFn = { _, _ ->
            calls++
            SyncBatchOutcome.Failed("NETWORK_ERROR", "branchdam: NETWORK_ERROR: server unreachable")
        }

        assertEquals(androidx.work.ListenableWorker.Result.retry(), buildWorker().doWork())
        assertEquals(1, calls)
        assertEquals(12_345L, prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L))
    }

    @Test
    fun testAccountDisabledStopsWithoutRetryOrRepairFlag() = kotlinx.coroutines.runBlocking {
        SyncWorker.recordOutcome(prefs, SyncWorker.Decision.AUTH_FAILED, 1_000L)
        var calls = 0
        SyncWorker.pendingCountFn = { 5L }
        SyncWorker.syncBatchFn = { _, _ ->
            calls++
            SyncBatchOutcome.Failed(CoreErrorCodes.ACCOUNT_DISABLED, "branchdam: ACCOUNT_DISABLED: http error 403")
        }

        assertEquals(androidx.work.ListenableWorker.Result.failure(), buildWorker().doWork())
        assertEquals(1, calls)
        assertTrue(prefs.getLong(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT, 0L) > 0L)
        assertEquals(0L, prefs.getLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, 0L))

        SyncWorker.recordOutcome(prefs, SyncWorker.Decision.SUCCESS, 2_000L)
        assertEquals(0L, prefs.getLong(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT, 0L))
    }

    @Test
    fun testContextCanceledContinuesOnlyWhenPendingCountDropped() = kotlinx.coroutines.runBlocking {
        var pending = 15L
        var calls = 0
        SyncWorker.pendingCountFn = { pending }
        SyncWorker.syncBatchFn = { _, _ ->
            calls++
            when (calls) {
                1 -> {
                    pending -= 5
                    SyncBatchOutcome.Failed(CoreErrorCodes.CONTEXT_CANCELED, "branchdam: CONTEXT_CANCELED: deadline")
                }
                2 -> {
                    pending -= 10
                    SyncBatchOutcome.Success(uploaded = 10, eventsSent = 0)
                }
                else -> SyncBatchOutcome.Success(uploaded = 0, eventsSent = 0)
            }
        }
        assertEquals(androidx.work.ListenableWorker.Result.success(), buildWorker().doWork())
        assertEquals(3, calls)

        // When pending count did NOT drop on CONTEXT_CANCELED, stop and retry.
        calls = 0
        SyncWorker.syncBatchFn = { _, _ ->
            calls++
            SyncBatchOutcome.Failed(CoreErrorCodes.CONTEXT_CANCELED, "branchdam: CONTEXT_CANCELED: deadline")
        }
        assertEquals(androidx.work.ListenableWorker.Result.retry(), buildWorker().doWork())
        assertEquals(1, calls)
    }

    @Test
    fun testBudgetExhaustionEnqueuesExactlyOneContinuationWithMatchingConstraints() = kotlinx.coroutines.runBlocking {
        // Immediate run with mobile data enabled -> CONNECTED
        com.branchdam.mobile.service.SyncScheduler.setSyncOnMobileData(context, true)
        var nowMs = 1_000_000L
        val recordedTimeouts = mutableListOf<Int>()
        SyncWorker.clockMsFn = { nowMs }
        SyncWorker.syncBatchFn = { timeoutSecs, _ ->
            recordedTimeouts.add(timeoutSecs)
            // Advance past 8-minute background budget on batch 2.
            nowMs += if (recordedTimeouts.size == 1) 7L * 60L * 1000L else 2L * 60L * 1000L
            SyncBatchOutcome.Success(uploaded = 10, eventsSent = 0)
        }

        val immediateResult = buildWorker(
            tags = setOf(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG),
            foregroundSucceeds = false,
        ).doWork()

        assertEquals(androidx.work.ListenableWorker.Result.success(), immediateResult)
        assertEquals(listOf(120, 60), recordedTimeouts)
        val wm = androidx.work.WorkManager.getInstance(context)
        val immediateInfos = wm.getWorkInfosForUniqueWork(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG).get()
        assertEquals(1, immediateInfos.size)
        assertEquals(androidx.work.NetworkType.CONNECTED, immediateInfos[0].constraints.requiredNetworkType)
        org.junit.Assert.assertFalse(immediateInfos[0].tags.contains(com.branchdam.mobile.service.SyncScheduler.PERIODIC_WORK_TAG))

        // Periodic run with foreground promotion (60-minute budget) -> keeps the scheduled constraints:
        // mobile data is on, so CONNECTED, plus batteryNotLow
        wm.cancelUniqueWork(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG).result.get()
        wm.pruneWork().result.get()
        nowMs = 10_000_000L
        recordedTimeouts.clear()
        SyncWorker.syncBatchFn = { timeoutSecs, _ ->
            recordedTimeouts.add(timeoutSecs)
            nowMs += 31L * 60L * 1000L // 2 batches = 62 minutes > 60m foreground budget
            SyncBatchOutcome.Success(uploaded = 10, eventsSent = 0)
        }

        val periodicResult = buildWorker(
            tags = setOf(com.branchdam.mobile.service.SyncScheduler.PERIODIC_WORK_TAG),
            foregroundSucceeds = true,
        ).doWork()

        assertEquals(androidx.work.ListenableWorker.Result.success(), periodicResult)
        assertEquals(2, recordedTimeouts.size)
        val periodicInfos = wm.getWorkInfosForUniqueWork(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG).get()
        val continuation = periodicInfos.single { !it.state.isFinished }
        assertEquals(androidx.work.NetworkType.CONNECTED, continuation.constraints.requiredNetworkType)
        assertTrue(continuation.constraints.requiresBatteryNotLow())
        assertTrue(continuation.tags.contains(com.branchdam.mobile.service.SyncScheduler.PERIODIC_WORK_TAG))
    }

    @Test
    fun testStopsBeforeStartingBatchBelowMinBudgetFloor() = kotlinx.coroutines.runBlocking {
        var nowMs = 1_000_000L
        var calls = 0
        SyncWorker.clockMsFn = { nowMs }
        SyncWorker.syncBatchFn = { _, _ ->
            calls++
            // Leave only 500ms (< MIN_BATCH_BUDGET_MS) of the 8-minute background budget.
            nowMs += SyncWorker.BACKGROUND_BUDGET_MS - 500L
            SyncBatchOutcome.Success(uploaded = 10, eventsSent = 0)
        }

        val result = buildWorker(foregroundSucceeds = false).doWork()

        assertEquals(androidx.work.ListenableWorker.Result.success(), result)
        assertEquals("must not launch a batch with < MIN_BATCH_BUDGET_MS left", 1, calls)
        val continuations = androidx.work.WorkManager.getInstance(context)
            .getWorkInfosForUniqueWork(com.branchdam.mobile.service.SyncScheduler.IMMEDIATE_WORK_TAG)
            .get()
        assertEquals(1, continuations.count { !it.state.isFinished })
    }
}
