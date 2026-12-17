package com.branchdam.mobile.ui.navigation

import androidx.navigation.NavHostController
import androidx.navigation.compose.ComposeNavigator
import androidx.navigation.compose.composable
import androidx.navigation.createGraph
import org.junit.Assert.assertEquals
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment

@RunWith(RobolectricTestRunner::class)
class ServerGalleryRouteTest {

    @Test
    fun testDetailArgumentSurvivesTheRouteRoundTrip() {
        val navController = NavHostController(RuntimeEnvironment.getApplication())
        navController.navigatorProvider.addNavigator(ComposeNavigator())
        navController.graph = navController.createGraph(startDestination = Screen.ServerGallery.route) {
            composable(Screen.ServerGallery.route) {}
            composable(Screen.ServerGalleryDetail.route) {}
        }

        listOf(
            "content://media/external/images/media/42",
            "/data/staged/my%20photo #1?.jpg",
        ).forEach { id ->
            navController.navigate(Screen.ServerGalleryDetail.createRoute(id))
            assertEquals(id, navController.currentBackStackEntry?.arguments?.getString("nodeUuid"))
        }
    }
}
