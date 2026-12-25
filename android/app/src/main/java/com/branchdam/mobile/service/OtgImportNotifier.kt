package com.branchdam.mobile.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import androidx.core.app.NotificationCompat
import com.branchdam.mobile.MainActivity
import com.branchdam.mobile.R
import com.branchdam.mobile.otg.OtgIngestProgress
import com.branchdam.mobile.otg.OtgState
import com.branchdam.mobile.ui.navigation.Screen

/** Notifications for a card import: progress while it runs, and the interruption. */
object OtgImportNotifier {
    const val PROGRESS_NOTIFICATION_ID = 4203
    const val INTERRUPTED_NOTIFICATION_ID = 4204

    private const val PROGRESS_CHANNEL_ID = "branchdam_card_import_channel"
    private const val INTERRUPTED_CHANNEL_ID = "branchdam_card_import_interrupted_channel"

    /** [progress] is null before the first file has started. */
    fun progressNotification(context: Context, progress: OtgIngestProgress?): Notification {
        ensureChannel(
            context,
            PROGRESS_CHANNEL_ID,
            R.string.otg_import_channel_name,
            NotificationManager.IMPORTANCE_LOW,
        )
        val builder = NotificationCompat.Builder(context, PROGRESS_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_menu_save)
            .setContentTitle(context.getString(R.string.otg_importing_title))
            .setOngoing(true)
            .setSilent(true)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(openApp(context))
        if (progress == null) {
            builder.setProgress(0, 0, true)
        } else {
            builder
                .setContentText(
                    context.getString(R.string.otg_import_progress_text, progress.currentFileIndex, progress.totalFiles),
                )
                .setProgress(progress.totalFiles, progress.currentFileIndex - 1, false)
        }
        return builder.build()
    }

    fun showInterrupted(context: Context, result: OtgState.Interrupted) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        ensureChannel(
            context,
            INTERRUPTED_CHANNEL_ID,
            R.string.otg_import_interrupted_channel_name,
            NotificationManager.IMPORTANCE_DEFAULT,
        )
        val text = context.resources.getQuantityString(
            R.plurals.otg_interrupted_summary,
            result.totalFiles,
            result.importedCount,
            result.totalFiles,
        )
        val notification = NotificationCompat.Builder(context, INTERRUPTED_CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_error)
            .setContentTitle(context.getString(R.string.otg_interrupted_title))
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setAutoCancel(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(openApp(context))
            .build()
        manager.notify(INTERRUPTED_NOTIFICATION_ID, notification)
    }

    fun cancelInterrupted(context: Context) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        manager.cancel(INTERRUPTED_NOTIFICATION_ID)
    }

    private fun ensureChannel(context: Context, id: String, nameRes: Int, importance: Int) {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        if (manager.getNotificationChannel(id) == null) {
            manager.createNotificationChannel(NotificationChannel(id, context.getString(nameRes), importance))
        }
    }

    private fun openApp(context: Context): PendingIntent = PendingIntent.getActivity(
        context,
        PROGRESS_NOTIFICATION_ID,
        MainActivity.openRouteIntent(context, Screen.Sync.route),
        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
    )
}
