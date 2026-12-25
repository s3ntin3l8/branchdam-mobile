package com.branchdam.mobile.service

import android.content.Context
import android.os.Build
import android.util.Log
import androidx.work.CoroutineWorker
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import com.branchdam.mobile.otg.OtgIngestManager
import com.branchdam.mobile.otg.OtgIngestProgress
import com.branchdam.mobile.otg.OtgState
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.takeWhile

/**
 * Holds the process in the foreground (`dataSync`) while
 * [OtgIngestManager] copies a card, and mirrors its progress into the
 * notification. The copy itself stays in the manager: the candidate list
 * exists only in memory, so a worker restarted in a new process has
 * nothing to resume and only reports the interruption.
 */
class OtgImportWorker(
    context: Context,
    params: WorkerParameters,
) : CoroutineWorker(context, params) {

    override suspend fun doWork(): Result {
        val manager = OtgIngestManager.getInstance(applicationContext)
        val sessionId = inputData.getString(KEY_SESSION_ID) ?: return Result.success()
        if (!manager.isImportRunning(sessionId)) {
            (manager.state.value as? OtgState.Interrupted)?.let {
                OtgImportNotifier.showInterrupted(applicationContext, it)
            }
            return Result.success()
        }
        try {
            showProgress(null)
            manager.state
                .takeWhile { manager.isImportRunning(sessionId) }
                .collect { state ->
                    if (state is OtgState.Ingesting) showProgress(state.progress)
                }
        } catch (ce: CancellationException) {
            // Android 15 caps dataSync work at 6 h a day. Say the import
            // stopped rather than let it go on unprotected.
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                stopReason == WorkInfo.STOP_REASON_FOREGROUND_SERVICE_TIMEOUT
            ) {
                manager.interruptImport(sessionId)
            }
            throw ce
        }
        return Result.success()
    }

    override suspend fun getForegroundInfo(): ForegroundInfo = foregroundInfo(null)

    private suspend fun showProgress(progress: OtgIngestProgress?) {
        try {
            setForeground(foregroundInfo(progress))
        } catch (ce: CancellationException) {
            // A subclass of IllegalStateException: keep it away from the
            // handler below so a stopped worker reaches doWork's.
            throw ce
        } catch (e: IllegalStateException) {
            // Foreground start refused (e.g. the daily dataSync quota is
            // used up): the import still runs, without the protection.
            Log.w(TAG, "card import could not run in the foreground", e)
        }
    }

    private fun foregroundInfo(progress: OtgIngestProgress?) = ForegroundInfo(
        OtgImportNotifier.PROGRESS_NOTIFICATION_ID,
        OtgImportNotifier.progressNotification(applicationContext, progress),
        SyncNotificationHelper.foregroundServiceType(),
    )

    companion object {
        private const val TAG = "OtgImportWorker"
        private const val UNIQUE_WORK_NAME = "branchdam_card_import"
        private const val KEY_SESSION_ID = "session_id"

        fun start(context: Context, sessionId: String) {
            val request = OneTimeWorkRequestBuilder<OtgImportWorker>()
                .setInputData(workDataOf(KEY_SESSION_ID to sessionId))
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .build()
            WorkManager.getInstance(context)
                .enqueueUniqueWork(UNIQUE_WORK_NAME, ExistingWorkPolicy.REPLACE, request)
        }
    }
}
