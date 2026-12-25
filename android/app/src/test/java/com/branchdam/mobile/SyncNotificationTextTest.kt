package com.branchdam.mobile

import android.app.Notification
import android.app.NotificationManager
import android.content.Context
import androidx.test.core.app.ApplicationProvider
import com.branchdam.mobile.service.SyncNotificationHelper
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SyncNotificationTextTest {

    @Test
    fun theNotificationAndItsChannelTakeTheirTextFromResources() {
        val context = ApplicationProvider.getApplicationContext<Context>()

        val notification = SyncNotificationHelper.buildNotification(context)

        assertEquals(
            context.getString(R.string.sync_notification_title),
            notification.extras.getCharSequence(Notification.EXTRA_TITLE).toString(),
        )
        assertEquals(
            context.getString(R.string.sync_notification_text),
            notification.extras.getCharSequence(Notification.EXTRA_TEXT).toString(),
        )
        val channel = context.getSystemService(NotificationManager::class.java)
            .getNotificationChannel(SyncNotificationHelper.CHANNEL_ID)
        assertEquals(context.getString(R.string.sync_channel_name), channel.name.toString())
        assertEquals(context.getString(R.string.sync_channel_description), channel.description)
    }
}
