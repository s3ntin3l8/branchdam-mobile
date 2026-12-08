package com.branchdam.mobile.service

import android.content.Context
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.branchdam.mobile.BranchDamKeys
import java.util.concurrent.TimeUnit

object SyncScheduler {

    const val PREFS_NAME = BranchDamKeys.PREFS_NAME
    const val KEY_SYNC_ON_MOBILE_DATA = BranchDamKeys.SYNC_ON_MOBILE_DATA
    const val PERIODIC_WORK_TAG = "branchdam_periodic_sync"
    const val IMMEDIATE_WORK_TAG = "branchdam_immediate_sync"

    fun getSyncOnMobileData(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(KEY_SYNC_ON_MOBILE_DATA, false)
    }

    fun setSyncOnMobileData(context: Context, enabled: Boolean) {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        prefs.edit().putBoolean(KEY_SYNC_ON_MOBILE_DATA, enabled).apply()
    }

    fun getSyncIntervalMinutes(context: Context): Int {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getInt(BranchDamKeys.SYNC_INTERVAL_MINUTES, BranchDamKeys.DEFAULT_SYNC_INTERVAL_MINUTES)
    }

    fun getSyncOnBatteryOnly(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return prefs.getBoolean(BranchDamKeys.SYNC_ON_BATTERY_ONLY, false)
    }

    fun schedulePeriodicSync(context: Context, requireCharging: Boolean = false) {
        val intervalMinutes = getSyncIntervalMinutes(context)
        val batteryOnly = getSyncOnBatteryOnly(context)

        val constraints = Constraints.Builder()
            .setRequiredNetworkType(NetworkType.UNMETERED)
            .apply {
                if (!batteryOnly) {
                    setRequiresBatteryNotLow(true)
                }
            }
            .apply {
                if (requireCharging) {
                    setRequiresCharging(true)
                }
            }
            .build()

        val syncRequest = PeriodicWorkRequestBuilder<SyncWorker>(intervalMinutes.toLong(), TimeUnit.MINUTES)
            .setConstraints(constraints)
            .addTag(PERIODIC_WORK_TAG)
            .setBackoffCriteria(
                androidx.work.BackoffPolicy.EXPONENTIAL,
                androidx.work.WorkRequest.MIN_BACKOFF_MILLIS,
                TimeUnit.MILLISECONDS
            )
            .build()

        WorkManager.getInstance(context).enqueueUniquePeriodicWork(
            PERIODIC_WORK_TAG,
            ExistingPeriodicWorkPolicy.UPDATE,
            syncRequest
        )
    }

    fun resolveImmediateNetworkType(syncOnMobileData: Boolean): NetworkType {
        return if (syncOnMobileData) NetworkType.CONNECTED else NetworkType.UNMETERED
    }

    /**
     * Enqueues an immediate sync, keeping any already-running drain or any
     * queued work whose network constraint already matches the current
     * mobile-data setting. Replaces a blocked/queued run with an incompatible
     * constraint (for example a periodic `UNMETERED` continuation when the user
     * has enabled mobile data and taps upload).
     */
    fun triggerImmediateSync(context: Context) {
        val desiredNetworkType = resolveImmediateNetworkType(getSyncOnMobileData(context))
        val existing = try {
            WorkManager.getInstance(context).getWorkInfosForUniqueWork(IMMEDIATE_WORK_TAG).get()
        } catch (e: Exception) {
            null
        }
        val shouldKeep = existing?.any { info ->
            !info.state.isFinished &&
                (info.state == WorkInfo.State.RUNNING ||
                    info.constraints.requiredNetworkType == desiredNetworkType)
        } ?: true
        val policy = if (shouldKeep) ExistingWorkPolicy.KEEP else ExistingWorkPolicy.REPLACE
        enqueueImmediateSync(context, policy, desiredNetworkType)
    }

    /**
     * Explicit restart ("Sync now", connect/re-pair, or a network-constraint
     * change): replaces any running or queued immediate sync so the new
     * request or constraints take effect immediately.
     */
    fun restartImmediateSync(context: Context) {
        enqueueImmediateSync(context, ExistingWorkPolicy.REPLACE)
    }

    /**
     * Restarts immediate work only if an immediate run is currently running or
     * enqueued/blocked, so changing the mobile-data setting applies the new
     * network constraint without starting a spurious sync when idle.
     */
    fun restartImmediateSyncIfActive(context: Context) {
        val infos = try {
            WorkManager.getInstance(context).getWorkInfosForUniqueWork(IMMEDIATE_WORK_TAG).get()
        } catch (e: Exception) {
            return
        }
        if (infos.any { !it.state.isFinished }) {
            restartImmediateSync(context)
        }
    }

    /**
     * Appends a one-shot continuation after a run's time budget is exhausted,
     * preserving the originating run's constraints (periodic runs stay
     * UNMETERED and battery-not-low when applicable; immediate runs follow the
     * mobile-data setting). Uses `APPEND_OR_REPLACE` so the worker never
     * cancels itself.
     */
    internal fun enqueueContinuation(context: Context, isPeriodic: Boolean) {
        val constraints = if (isPeriodic) {
            val batteryOnly = getSyncOnBatteryOnly(context)
            Constraints.Builder()
                .setRequiredNetworkType(NetworkType.UNMETERED)
                .apply {
                    if (!batteryOnly) {
                        setRequiresBatteryNotLow(true)
                    }
                }
                .build()
        } else {
            val syncOnMobile = getSyncOnMobileData(context)
            Constraints.Builder()
                .setRequiredNetworkType(resolveImmediateNetworkType(syncOnMobile))
                .build()
        }

        val continuationRequest = OneTimeWorkRequestBuilder<SyncWorker>()
            .setConstraints(constraints)
            .addTag(IMMEDIATE_WORK_TAG)
            .apply {
                if (isPeriodic) {
                    addTag(PERIODIC_WORK_TAG)
                }
            }
            .setBackoffCriteria(
                androidx.work.BackoffPolicy.EXPONENTIAL,
                androidx.work.WorkRequest.MIN_BACKOFF_MILLIS,
                TimeUnit.MILLISECONDS
            )
            .build()

        WorkManager.getInstance(context).enqueueUniqueWork(
            IMMEDIATE_WORK_TAG,
            ExistingWorkPolicy.APPEND_OR_REPLACE,
            continuationRequest
        )
    }

    private fun enqueueImmediateSync(
        context: Context,
        policy: ExistingWorkPolicy,
        networkType: NetworkType = resolveImmediateNetworkType(getSyncOnMobileData(context))
    ) {
        val constraints = Constraints.Builder()
            .setRequiredNetworkType(networkType)
            .build()

        val immediateRequest = OneTimeWorkRequestBuilder<SyncWorker>()
            .setConstraints(constraints)
            .addTag(IMMEDIATE_WORK_TAG)
            .setBackoffCriteria(
                androidx.work.BackoffPolicy.EXPONENTIAL,
                androidx.work.WorkRequest.MIN_BACKOFF_MILLIS,
                TimeUnit.MILLISECONDS
            )
            .build()

        WorkManager.getInstance(context).enqueueUniqueWork(
            IMMEDIATE_WORK_TAG,
            policy,
            immediateRequest
        )
    }
}
