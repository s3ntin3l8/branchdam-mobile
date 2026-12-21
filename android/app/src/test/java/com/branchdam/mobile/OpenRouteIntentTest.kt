package com.branchdam.mobile

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Bundle
import androidx.navigation.NavHostController
import androidx.navigation.compose.ComposeNavigator
import androidx.navigation.compose.composable
import androidx.navigation.createGraph
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.SyncNotificationHelper
import com.branchdam.mobile.ui.navigation.Screen
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OpenRouteIntentTest {

    private val context: Context
        get() = RuntimeEnvironment.getApplication()

    @Test
    fun openRouteIntentSetsExtraFlagsAndTarget() {
        val intent = MainActivity.openRouteIntent(context, Screen.Sync.route)

        assertEquals(MainActivity::class.java.name, intent.component?.className)
        assertEquals(Screen.Sync.route, intent.getStringExtra(MainActivity.EXTRA_OPEN_ROUTE))
        assertEquals(
            Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP,
            intent.flags,
        )
    }

    @Test
    fun syncNotificationContentIntentOpensSyncRoute() {
        val notification = SyncNotificationHelper.buildNotification(context)
        val contentIntent = notification.contentIntent
        assertNotNull("sync notification must carry a contentIntent", contentIntent)

        val savedIntent = shadowOf(contentIntent).savedIntent
        assertEquals(Screen.Sync.route, savedIntent.getStringExtra(MainActivity.EXTRA_OPEN_ROUTE))
        assertEquals(SyncNotificationHelper.NOTIFICATION_ID, shadowOf(contentIntent).requestCode)
    }

    @Test
    fun repairNotificationContentIntentOpensConnectionRoute() {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancelAll()

        SyncNotificationHelper.showRepairRequired(context)

        val posted = shadowOf(manager).getNotification(SyncNotificationHelper.REPAIR_NOTIFICATION_ID)
        assertNotNull("repair notification must be posted", posted)
        val contentIntent = posted!!.contentIntent
        assertNotNull("repair notification must carry a contentIntent", contentIntent)

        val savedIntent = shadowOf(contentIntent).savedIntent
        assertEquals(Screen.Connection.route, savedIntent.getStringExtra(MainActivity.EXTRA_OPEN_ROUTE))
        assertEquals(SyncNotificationHelper.REPAIR_NOTIFICATION_ID, shadowOf(contentIntent).requestCode)

        // Ensure sync notification's PendingIntent was not overwritten.
        val syncNotification = SyncNotificationHelper.buildNotification(context)
        assertEquals(
            Screen.Sync.route,
            shadowOf(syncNotification.contentIntent).savedIntent.getStringExtra(MainActivity.EXTRA_OPEN_ROUTE),
        )
    }

    @Test
    fun importConfirmationNotificationContentIntentOpensSyncRouteAndKeepsActions() {
        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.cancelAll()

        ImportConfirmationNotifier.showImportConfirmation(context, pendingCount = 2, stagedBeforeUnix = 1234L)

        val posted = shadowOf(manager).getNotification(ImportConfirmationNotifier.NOTIFICATION_ID)
        assertNotNull("import confirmation notification must be posted", posted)
        val contentIntent = posted!!.contentIntent
        assertNotNull("import confirmation notification must carry a contentIntent", contentIntent)

        val savedIntent = shadowOf(contentIntent).savedIntent
        assertEquals(Screen.Sync.route, savedIntent.getStringExtra(MainActivity.EXTRA_OPEN_ROUTE))
        assertEquals(ImportConfirmationNotifier.NOTIFICATION_ID, shadowOf(contentIntent).requestCode)

        val actionActions = posted.actions.map { action ->
            shadowOf(action.actionIntent).savedIntent.action
        }
        assertEquals(
            listOf(
                ImportConfirmationNotifier.ACTION_IMPORT_NOW,
                ImportConfirmationNotifier.ACTION_LATER,
                ImportConfirmationNotifier.ACTION_SKIP,
            ),
            actionActions,
        )
    }

    @Test
    fun syncRouteNavigatesToSyncDestination() {
        val navController = createTestNavController(startDestination = Screen.Lineage.route)
        val navigated = handleOpenRoute(
            route = Screen.Sync.route,
            isOnboardingCompleted = true,
            navigate = { target -> navigateFromTopLevel(navController, target) },
        )

        assertTrue(navigated)
        assertEquals(Screen.Sync.route, navController.currentDestination?.route)
    }

    @Test
    fun connectionRouteNavigatesToConnectionDestination() {
        val navController = createTestNavController(startDestination = Screen.Lineage.route)
        val navigated = handleOpenRoute(
            route = Screen.Connection.route,
            isOnboardingCompleted = true,
            navigate = { target -> navigateFromTopLevel(navController, target) },
        )

        assertTrue(navigated)
        assertEquals(Screen.Connection.route, navController.currentDestination?.route)
    }

    @Test
    fun unknownRouteIsIgnored() {
        val navController = createTestNavController(startDestination = Screen.Lineage.route)
        for (badRoute in listOf("unknown", Screen.Settings.route, Screen.QrScan.route, "", null)) {
            val navigated = handleOpenRoute(
                route = badRoute,
                isOnboardingCompleted = true,
                navigate = { target -> navigateFromTopLevel(navController, target) },
            )
            assertFalse("route $badRoute must be ignored", navigated)
            assertEquals(Screen.Lineage.route, navController.currentDestination?.route)
        }
    }

    @Test
    fun routeIsIgnoredWhileOnboardingIsIncomplete() {
        val navController = createTestNavController(startDestination = Screen.Onboarding.route)
        val navigated = handleOpenRoute(
            route = Screen.Sync.route,
            isOnboardingCompleted = false,
            navigate = { target -> navigateFromTopLevel(navController, target) },
        )

        assertFalse(navigated)
        assertEquals(Screen.Onboarding.route, navController.currentDestination?.route)
    }

    @Test
    fun sameIntentHandledTwiceNavigatesOnlyOnce() {
        val intent = MainActivity.openRouteIntent(context, Screen.Sync.route)
        val calls = mutableListOf<String>()

        val firstRoute = takeOpenRouteExtra(intent)
        assertTrue(
            handleOpenRoute(
                route = firstRoute,
                isOnboardingCompleted = true,
                navigate = { calls.add(it) },
            ),
        )
        assertFalse(
            "extra must be removed after first consumption",
            intent.hasExtra(MainActivity.EXTRA_OPEN_ROUTE),
        )

        val secondRoute = takeOpenRouteExtra(intent)
        assertNull(secondRoute)
        assertFalse(
            handleOpenRoute(
                route = secondRoute,
                isOnboardingCompleted = true,
                navigate = { calls.add(it) },
            ),
        )
        assertEquals(listOf(Screen.Sync.route), calls)
    }

    @Test
    fun unknownRouteExtraIsStillStrippedFromIntent() {
        val intent = MainActivity.openRouteIntent(context, "not_allowed")

        assertNull(takeOpenRouteExtra(intent))
        assertFalse(intent.hasExtra(MainActivity.EXTRA_OPEN_ROUTE))
    }

    @Test
    fun mainActivityOnCreateAndOnNewIntentConsumeAndStripExtra() {
        val launchIntent = MainActivity.openRouteIntent(context, Screen.Sync.route)
        val controller = Robolectric.buildActivity(MainActivity::class.java, launchIntent).create(null)
        val activity = controller.get()

        assertFalse(
            "onCreate must strip EXTRA_OPEN_ROUTE from the launch intent",
            activity.intent.hasExtra(MainActivity.EXTRA_OPEN_ROUTE),
        )
        assertEquals(Screen.Sync.route, activity.pendingRoute.value)
        // Consume/clear as LaunchedEffect would, then deliver a new intent.
        activity.pendingRoute.value = null

        val newIntent = MainActivity.openRouteIntent(context, Screen.Connection.route)
        controller.newIntent(newIntent)

        assertEquals(newIntent, activity.intent)
        assertFalse(
            "onNewIntent must strip EXTRA_OPEN_ROUTE from the new intent",
            activity.intent.hasExtra(MainActivity.EXTRA_OPEN_ROUTE),
        )
        assertEquals(Screen.Connection.route, activity.pendingRoute.value)
        controller.destroy()
    }

    @Test
    fun mainActivityOnCreateWithSavedStateIgnoresBaseIntentExtra() {
        val launchIntent = MainActivity.openRouteIntent(context, Screen.Sync.route)
        val savedState = Bundle()
        val controller = Robolectric.buildActivity(MainActivity::class.java, launchIntent).create(savedState)
        val activity = controller.get()

        assertNull(
            "recreated MainActivity must not re-consume EXTRA_OPEN_ROUTE when savedInstanceState is non-null",
            activity.pendingRoute.value,
        )
        controller.destroy()
    }

    private fun createTestNavController(startDestination: String): NavHostController {
        val navController = NavHostController(context)
        navController.navigatorProvider.addNavigator(ComposeNavigator())
        navController.graph = navController.createGraph(startDestination = startDestination) {
            composable(Screen.Onboarding.route) {}
            composable(Screen.Lineage.route) {}
            composable(Screen.Sync.route) {}
            composable(Screen.Connection.route) {}
            composable(Screen.Settings.route) {}
            composable(Screen.QrScan.route) {}
        }
        return navController
    }
}
