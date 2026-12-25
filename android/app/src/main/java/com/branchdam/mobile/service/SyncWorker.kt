package com.branchdam.mobile.service

import android.content.Context
import android.content.SharedPreferences
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.ForegroundInfo
import androidx.work.WorkerParameters
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.CoreErrorCodes
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.SyncBatchOutcome
import com.branchdam.mobile.observer.MediaIntakeScanner
import com.branchdam.mobile.observer.UploadStaging
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.isActive
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext

class SyncWorker(
    appContext: Context,
    workerParams: WorkerParameters
) : CoroutineWorker(appContext, workerParams) {

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        try {
            var foregroundPromoted = false
            try {
                setForeground(getForegroundInfo())
                foregroundPromoted = true
            } catch (e: CancellationException) {
                throw e
            } catch (e: Throwable) {
                Log.w(TAG, "foreground promotion denied, falling back to background: $e")
            }

            if (tags.contains(SyncScheduler.PERIODIC_WORK_TAG)) {
                try {
                    periodicCatchUpScanFn(applicationContext)
                } catch (e: CancellationException) {
                    throw e
                } catch (e: Throwable) {
                    Log.w(TAG, "periodic catch-up scan failed; continuing with upload", e)
                }
            }

            val prefs = applicationContext.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)
            val batchSize = prefs.getInt(BranchDamKeys.UPLOAD_BATCH_SIZE, BranchDamKeys.DEFAULT_UPLOAD_BATCH_SIZE)
            val configuredTimeoutSecs = prefs.getInt(BranchDamKeys.SYNC_TIMEOUT_SECS, BranchDamKeys.DEFAULT_SYNC_TIMEOUT_SECS)
                .coerceAtLeast(1)
            val budgetMs = if (foregroundPromoted) FOREGROUND_BUDGET_MS else BACKGROUND_BUDGET_MS
            val deadlineMs = clockMsFn() + budgetMs

            var batchesRun = 0
            var totalUploaded = 0
            var totalEventsSent = 0
            var lastOutcome: SyncBatchOutcome = SyncBatchOutcome.Success()
            var madeProgressInLastBatch = false
            var budgetExhaustedAfterProgress = false

            while (true) {
                if (!coroutineContext.isActive) {
                    throw CancellationException()
                }
                val remainingMs = deadlineMs - clockMsFn()
                if (remainingMs < MIN_BATCH_BUDGET_MS) {
                    if (madeProgressInLastBatch) {
                        budgetExhaustedAfterProgress = true
                    }
                    break
                }
                val remainingSecs = (remainingMs / 1000L).toInt()
                val batchTimeoutSecs = minOf(configuredTimeoutSecs, remainingSecs)

                SyncLogger.log(applicationContext, "Starting syncBatch (batch=$batchSize, timeout=${batchTimeoutSecs}s)")
                val pendingBefore = pendingCountFn()
                // When WorkManager stops this worker (constraints lost, the
                // work replaced, quota), the coroutine is cancelled:
                // runCancellingEngine then sets the core's cancel flag, which
                // aborts the upload streaming in Go instead of letting it run
                // on unwanted (e.g. metered) network.
                val outcome = runCancellingEngine(onCancel = onCancelFn) {
                    syncBatchFn(batchTimeoutSecs, batchSize)
                }
                cleanupStagedUploads()
                batchesRun++
                lastOutcome = outcome

                when (outcome) {
                    is SyncBatchOutcome.Success -> {
                        totalUploaded += outcome.uploaded
                        totalEventsSent += outcome.eventsSent
                        val progress = outcome.uploaded + outcome.eventsSent
                        madeProgressInLastBatch = progress > 0
                        // A cancel flag left over from an earlier run makes
                        // the first batch upload nothing and still succeed.
                        // That batch consumed the flag, so one more runs
                        // normally before the run counts as a success.
                        if (progress == 0) {
                            if (batchesRun == 1 && pendingCountFn() > 0) continue
                            break
                        }
                    }
                    is SyncBatchOutcome.Failed -> {
                        if (outcome.code == CoreErrorCodes.CONTEXT_CANCELED && coroutineContext.isActive) {
                            val pendingAfter = pendingCountFn()
                            if (pendingAfter < pendingBefore) {
                                madeProgressInLastBatch = true
                                continue
                            }
                        }
                        madeProgressInLastBatch = false
                        break
                    }
                }
            }

            val decision = if (budgetExhaustedAfterProgress) {
                Decision.SUCCESS
            } else {
                decide(lastOutcome, runAttemptCount, MAX_ATTEMPTS)
            }
            recordOutcome(prefs, decision, clockMsFn())

            when (decision) {
                Decision.SUCCESS -> {
                    if (budgetExhaustedAfterProgress) {
                        val isPeriodic = tags.contains(SyncScheduler.PERIODIC_WORK_TAG)
                        SyncScheduler.enqueueContinuation(applicationContext, isPeriodic = isPeriodic)
                        SyncLogger.log(
                            applicationContext,
                            "syncBatch budget spent after $batchesRun batches ($totalUploaded uploaded, $totalEventsSent events); continuation enqueued"
                        )
                    } else {
                        SyncLogger.log(
                            applicationContext,
                            "syncBatch succeeded ($batchesRun batches, $totalUploaded uploaded, $totalEventsSent events)"
                        )
                    }
                    Log.i(TAG, "syncBatch complete (batches=$batchesRun, uploaded=$totalUploaded, events=$totalEventsSent)")
                    SyncNotificationHelper.cancelRepairRequired(applicationContext)
                    Result.success()
                }
                Decision.AUTH_FAILED -> {
                    // Retrying with the same credentials cannot help: tell
                    // the user to re-pair instead of reporting a network
                    // error.
                    SyncLogger.log(applicationContext, "syncBatch rejected: server refused this device's credentials")
                    Log.w(TAG, "syncBatch AUTH_FAILED; device must be re-paired")
                    SyncNotificationHelper.showRepairRequired(applicationContext)
                    Result.failure()
                }
                Decision.ACCOUNT_DISABLED -> {
                    // Neither retrying nor re-pairing helps: an admin has to
                    // re-enable the account. A later scheduled sync notices.
                    SyncLogger.log(applicationContext, "syncBatch refused: the account that paired this device is disabled")
                    Log.w(TAG, "syncBatch ACCOUNT_DISABLED; waiting for an admin")
                    SyncNotificationHelper.cancelRepairRequired(applicationContext)
                    Result.failure()
                }
                Decision.RETRY -> {
                    SyncLogger.log(applicationContext, "syncBatch failed: ${failureText(lastOutcome)}")
                    Log.w(TAG, "syncBatch failed (batches=$batchesRun, timeout=${configuredTimeoutSecs}s)")
                    Result.retry()
                }
                Decision.FAILURE -> {
                    SyncLogger.log(applicationContext, "syncBatch failed: ${failureText(lastOutcome)}")
                    Log.w(TAG, "syncBatch failed (batches=$batchesRun, timeout=${configuredTimeoutSecs}s)")
                    Result.failure()
                }
            }
        } catch (e: CancellationException) {
            // Stopped by WorkManager: the result is ignored, and the
            // cancellation must propagate.
            throw e
        } catch (e: Exception) {
            SyncLogger.log(applicationContext, "SyncWorker exception: ${e.message}", e)
            if (runAttemptCount < MAX_ATTEMPTS) {
                Result.retry()
            } else {
                Result.failure()
            }
        }
    }

    /**
     * Deletes the staged original copies (see [UploadStaging]) whose
     * upload the batch just COMPLETED. Runs after every batch, successful
     * or not, and never fails the work.
     */
    private fun cleanupStagedUploads() {
        try {
            val removed = UploadStaging.cleanup(applicationContext)
            if (removed > 0) Log.i(TAG, "removed $removed staged upload copies")
        } catch (e: Exception) {
            Log.w(TAG, "staged upload cleanup failed", e)
        }
    }

    override suspend fun getForegroundInfo(): ForegroundInfo {
        val notification = SyncNotificationHelper.buildNotification(applicationContext)
        return ForegroundInfo(
            SyncNotificationHelper.NOTIFICATION_ID,
            notification,
            SyncNotificationHelper.foregroundServiceType()
        )
    }

    /** What a finished sync batch means for the worker. */
    enum class Decision { SUCCESS, AUTH_FAILED, ACCOUNT_DISABLED, RETRY, FAILURE }

    companion object {
        private const val TAG = "SyncWorker"
        const val MAX_ATTEMPTS = 3
        const val BACKGROUND_BUDGET_MS = 8L * 60L * 1000L
        const val FOREGROUND_BUDGET_MS = 60L * 60L * 1000L
        const val MIN_BATCH_BUDGET_MS = 30_000L

        internal var syncBatchFn: (Int, Int) -> SyncBatchOutcome = { timeoutSecs, batchSize ->
            EngineHolder.syncBatchDetailed(timeoutSecs = timeoutSecs, batchSize = batchSize)
        }
        internal var pendingCountFn: () -> Long = { EngineHolder.countPendingUploads() }
        internal var onCancelFn: () -> Unit = EngineHolder::setCancelFlag
        internal var clockMsFn: () -> Long = { System.currentTimeMillis() }
        internal var periodicCatchUpScanFn: suspend (Context) -> Unit = { ctx ->
            MediaIntakeScanner.scanOnePass(ctx, triggerSync = false)
        }

        /**
         * Maps a batch outcome to the worker's result. AUTH_FAILED is
         * terminal (the credentials won't fix themselves), as are
         * ACCOUNT_DISABLED (only an admin can lift it) and PATH_RESERVED
         * and PATH_CONFLICT (the core has already failed that item for
         * good). A batch that ran out of time (CONTEXT_CANCELED) didn't
         * fail on its own, so it gets one attempt beyond the
         * transient-failure budget; other failures retry until
         * [maxAttempts]. A batch stopped by the cancel flag is a
         * [SyncBatchOutcome.Success], not a failure.
         */
        internal fun decide(outcome: SyncBatchOutcome, runAttemptCount: Int, maxAttempts: Int): Decision =
            when (outcome) {
                is SyncBatchOutcome.Success -> Decision.SUCCESS
                is SyncBatchOutcome.Failed -> when {
                    outcome.code == CoreErrorCodes.AUTH_FAILED -> Decision.AUTH_FAILED
                    outcome.code == CoreErrorCodes.ACCOUNT_DISABLED -> Decision.ACCOUNT_DISABLED
                    outcome.code == CoreErrorCodes.PATH_RESERVED ||
                        outcome.code == CoreErrorCodes.PATH_CONFLICT -> Decision.FAILURE
                    outcome.code == CoreErrorCodes.CONTEXT_CANCELED ->
                        if (runAttemptCount <= maxAttempts) Decision.RETRY else Decision.FAILURE
                    runAttemptCount < maxAttempts -> Decision.RETRY
                    else -> Decision.FAILURE
                }
            }

        /**
         * Persists what the Sync screen shows: the time of the last
         * successful sync (written here, when it happens, rather than by
         * the screen when it sees a replayed SUCCEEDED state) and whether
         * the server is rejecting this device.
         */
        internal fun recordOutcome(prefs: SharedPreferences, decision: Decision, nowMs: Long) {
            when (decision) {
                Decision.SUCCESS -> prefs.edit()
                    .putLong(BranchDamKeys.LAST_SYNC_TIME, nowMs)
                    .remove(BranchDamKeys.SYNC_AUTH_FAILED_AT)
                    .remove(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT)
                    .apply()
                Decision.AUTH_FAILED -> prefs.edit()
                    .putLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, nowMs)
                    .remove(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT)
                    .apply()
                Decision.ACCOUNT_DISABLED -> prefs.edit()
                    .putLong(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT, nowMs)
                    .remove(BranchDamKeys.SYNC_AUTH_FAILED_AT)
                    .apply()
                Decision.RETRY, Decision.FAILURE -> Unit
            }
        }

        /**
         * Runs the blocking engine call [block] so that cancelling the
         * calling coroutine interrupts the wait and calls [onCancel]
         * (which tells the Go engine to abort the batch) before the
         * cancellation propagates.
         */
        internal suspend fun <T> runCancellingEngine(onCancel: () -> Unit, block: () -> T): T =
            try {
                runInterruptible { block() }
            } catch (e: CancellationException) {
                onCancel()
                throw e
            }

        private fun failureText(outcome: SyncBatchOutcome): String = when (outcome) {
            is SyncBatchOutcome.Success -> "none"
            is SyncBatchOutcome.Failed -> listOfNotNull(outcome.code, outcome.message).joinToString(": ")
        }
    }
}
