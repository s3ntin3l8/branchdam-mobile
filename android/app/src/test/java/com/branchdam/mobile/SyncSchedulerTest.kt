package com.branchdam.mobile

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import androidx.work.Configuration
import androidx.work.NetworkType
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.testing.WorkManagerTestInitHelper
import com.branchdam.mobile.service.SyncScheduler
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncSchedulerTest {

    private lateinit var context: Context
    private lateinit var workManager: WorkManager

    @Before
    fun setUp() {
        context = ApplicationProvider.getApplicationContext()
        val config = Configuration.Builder()
            .setMinimumLoggingLevel(android.util.Log.DEBUG)
            .build()
        WorkManagerTestInitHelper.initializeTestWorkManager(context, config)
        workManager = WorkManager.getInstance(context)
        context.getSharedPreferences(SyncScheduler.PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .clear()
            .commit()
    }

    @Test
    fun testSchedulerConstants() {
        assertEquals("branchdam_periodic_sync", SyncScheduler.PERIODIC_WORK_TAG)
        assertEquals("branchdam_immediate_sync", SyncScheduler.IMMEDIATE_WORK_TAG)
        assertEquals("branchdam_prefs", SyncScheduler.PREFS_NAME)
        assertEquals("branchdam_sync_on_mobile_data", SyncScheduler.KEY_SYNC_ON_MOBILE_DATA)
    }

    @Test
    fun testNetworkTypeResolution() {
        // Default: syncOnMobileData = false -> UNMETERED (Wi-Fi only)
        assertEquals(NetworkType.UNMETERED, SyncScheduler.resolveImmediateNetworkType(false))

        // Opted in: syncOnMobileData = true -> CONNECTED (Any connection including cellular)
        assertEquals(NetworkType.CONNECTED, SyncScheduler.resolveImmediateNetworkType(true))
    }

    @Test
    fun testTriggerImmediateSyncKeepsExistingAndRestartReplacesIt() {
        SyncScheduler.triggerImmediateSync(context)
        val initial = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
        assertEquals(1, initial.size)
        val initialId = initial[0].id
        assertEquals(WorkInfo.State.ENQUEUED, initial[0].state)

        // A second triggerImmediateSync (e.g. MediaStore scan) must KEEP the existing run.
        SyncScheduler.triggerImmediateSync(context)
        val afterKeep = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
        assertEquals(1, afterKeep.size)
        assertEquals(initialId, afterKeep[0].id)

        // Explicit restart ("Sync now" / connect) must REPLACE it with a new WorkRequest.
        SyncScheduler.restartImmediateSync(context)
        val afterReplace = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
        val activeAfterReplace = afterReplace.single { !it.state.isFinished }
        assertNotEquals(initialId, activeAfterReplace.id)
    }

    @Test
    fun testRestartImmediateSyncIfActiveOnlyRestartsWhenWorkExists() {
        // Idle: nothing enqueued, so toggling mobile data does not start a sync.
        SyncScheduler.setSyncOnMobileData(context, true)
        SyncScheduler.restartImmediateSyncIfActive(context)
        assertTrue(workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get().isEmpty())

        // Active: enqueued on UNMETERED, then mobile data enabled -> replaced with CONNECTED.
        SyncScheduler.setSyncOnMobileData(context, false)
        SyncScheduler.triggerImmediateSync(context)
        val before = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get().single()
        assertEquals(NetworkType.UNMETERED, before.constraints.requiredNetworkType)

        SyncScheduler.setSyncOnMobileData(context, true)
        SyncScheduler.restartImmediateSyncIfActive(context)
        val after = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
            .single { !it.state.isFinished }
        assertNotEquals(before.id, after.id)
        assertEquals(NetworkType.CONNECTED, after.constraints.requiredNetworkType)
    }

    @Test
    fun testTriggerImmediateSyncReplacesIncompatibleQueuedWork() {
        // Periodic continuation is UNMETERED.
        SyncScheduler.enqueueContinuation(context, isPeriodic = true)
        val blocked = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get().single()
        assertEquals(NetworkType.UNMETERED, blocked.constraints.requiredNetworkType)

        // User enables mobile data and triggers an immediate upload: must REPLACE the blocked UNMETERED work.
        SyncScheduler.setSyncOnMobileData(context, true)
        SyncScheduler.triggerImmediateSync(context)
        val replaced = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
            .single { !it.state.isFinished }
        assertNotEquals(blocked.id, replaced.id)
        assertEquals(NetworkType.CONNECTED, replaced.constraints.requiredNetworkType)

        // Another trigger with matching constraint keeps the existing work.
        SyncScheduler.triggerImmediateSync(context)
        val kept = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
            .single { !it.state.isFinished }
        assertEquals(replaced.id, kept.id)
    }

    private fun periodicInfo(): WorkInfo =
        workManager.getWorkInfosForUniqueWork(SyncScheduler.PERIODIC_WORK_TAG).get()
            .single { !it.state.isFinished }

    @Test
    fun testPeriodicSyncNetworkFollowsMobileDataSetting() {
        // Default: mobile data off -> scheduled syncs are Wi-Fi only.
        SyncScheduler.schedulePeriodicSync(context)
        assertEquals(NetworkType.UNMETERED, periodicInfo().constraints.requiredNetworkType)

        SyncScheduler.setSyncOnMobileData(context, true)
        SyncScheduler.schedulePeriodicSync(context)
        assertEquals(NetworkType.CONNECTED, periodicInfo().constraints.requiredNetworkType)

        SyncScheduler.setSyncOnMobileData(context, false)
        SyncScheduler.schedulePeriodicSync(context)
        assertEquals(NetworkType.UNMETERED, periodicInfo().constraints.requiredNetworkType)
    }

    @Test
    fun testPeriodicSyncChargingFollowsOnlyWhileChargingSetting() {
        SyncScheduler.schedulePeriodicSync(context)
        assertEquals(false, periodicInfo().constraints.requiresCharging())

        SyncScheduler.setSyncOnlyWhileCharging(context, true)
        SyncScheduler.schedulePeriodicSync(context)
        assertEquals(true, periodicInfo().constraints.requiresCharging())

        SyncScheduler.setSyncOnlyWhileCharging(context, false)
        SyncScheduler.schedulePeriodicSync(context)
        assertEquals(false, periodicInfo().constraints.requiresCharging())
    }

    @Test
    fun testPeriodicContinuationKeepsScheduledConstraints() {
        SyncScheduler.setSyncOnMobileData(context, true)
        SyncScheduler.setSyncOnlyWhileCharging(context, true)
        SyncScheduler.enqueueContinuation(context, isPeriodic = true)
        val c = workManager.getWorkInfosForUniqueWork(SyncScheduler.IMMEDIATE_WORK_TAG).get()
            .single().constraints
        assertEquals(NetworkType.CONNECTED, c.requiredNetworkType)
        assertEquals(true, c.requiresCharging())
    }
}
