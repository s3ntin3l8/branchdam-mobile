package com.branchdam.mobile.ui.navigation

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.Button
import androidx.compose.material3.Text
import androidx.compose.material3.windowsizeclass.ExperimentalMaterial3WindowSizeClassApi
import androidx.compose.material3.windowsizeclass.WindowSizeClass
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.test.assertIsDisplayed
import androidx.compose.ui.test.junit4.createComposeRule
import androidx.compose.ui.test.onNodeWithText
import androidx.compose.ui.test.performClick
import androidx.compose.ui.unit.DpSize
import androidx.compose.ui.unit.dp
import androidx.navigation.NavHostController
import androidx.navigation.compose.NavHost
import androidx.navigation.compose.composable
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@OptIn(ExperimentalMaterial3WindowSizeClassApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class NavigationSuiteScaffoldTest {
    @get:Rule
    val composeRule = createComposeRule()

    private fun assertTabStateSurvivesDetailRoundTrip(windowSize: DpSize) {
        val windowSizeClass = WindowSizeClass.calculateFromSize(windowSize)
        lateinit var navController: NavHostController
        lateinit var scope: CoroutineScope
        var firstVisibleItemIndex = -1

        composeRule.setContent {
            navController = rememberNavController()
            scope = rememberCoroutineScope()
            val backStackEntry by navController.currentBackStackEntryAsState()
            val currentRoute = backStackEntry?.destination?.route

            NavigationSuiteScaffold(
                windowSizeClass = windowSizeClass,
                currentRoute = currentRoute,
                onNavigate = { route -> navController.navigate(route) },
            ) {
                NavHost(
                    navController = navController,
                    startDestination = Screen.Gallery.route,
                ) {
                    composable(Screen.Gallery.route) {
                        val listState = rememberLazyListState()
                        var count by rememberSaveable { mutableIntStateOf(0) }
                        firstVisibleItemIndex = listState.firstVisibleItemIndex

                        Column(modifier = Modifier.fillMaxSize()) {
                            Button(onClick = { count += 1 }) {
                                Text("Count: $count")
                            }
                            Button(onClick = { scope.launch { listState.scrollToItem(120) } }) {
                                Text("Scroll to 120")
                            }
                            Button(onClick = { navController.navigate(Screen.GalleryDetail.createRoute(1L)) }) {
                                Text("Open detail")
                            }
                            LazyColumn(state = listState, modifier = Modifier.weight(1f)) {
                                items(200, key = { it }) { index ->
                                    Text(
                                        text = "Item $index",
                                        modifier = Modifier.height(48.dp),
                                    )
                                }
                            }
                        }
                    }
                    composable(Screen.GalleryDetail.route) {
                        Text("Detail screen")
                    }
                }
            }
        }

        // Navigation chrome is visible on the tab route.
        composeRule.onNodeWithText("Gallery").assertIsDisplayed()
        composeRule.onNodeWithText("Lineage").assertIsDisplayed()

        // Scroll to item 120 and increment the rememberSaveable counter.
        composeRule.onNodeWithText("Scroll to 120").performClick()
        composeRule.onNodeWithText("Count: 0").performClick()
        composeRule.onNodeWithText("Count: 1").performClick()
        composeRule.waitForIdle()
        assertEquals(120, firstVisibleItemIndex)
        composeRule.onNodeWithText("Item 120").assertIsDisplayed()
        composeRule.onNodeWithText("Item 0").assertDoesNotExist()
        composeRule.onNodeWithText("Count: 2").assertIsDisplayed()

        // Navigate to a detail route outside bottomNavRoutes, then pop back.
        composeRule.onNodeWithText("Open detail").performClick()
        composeRule.waitForIdle()
        composeRule.onNodeWithText("Detail screen").assertIsDisplayed()
        composeRule.onNodeWithText("Gallery").assertDoesNotExist()
        composeRule.onNodeWithText("Lineage").assertDoesNotExist()

        composeRule.runOnIdle { navController.popBackStack() }
        composeRule.waitForIdle()

        composeRule.onNodeWithText("Gallery").assertIsDisplayed()
        assertEquals(120, firstVisibleItemIndex)
        composeRule.onNodeWithText("Item 120").assertIsDisplayed()
        composeRule.onNodeWithText("Item 0").assertDoesNotExist()
        composeRule.onNodeWithText("Count: 2").assertIsDisplayed()
    }

    @Test
    fun bottomBarKeepsScrollPositionAndSaveableStateAcrossDetailTrip() {
        assertTabStateSurvivesDetailRoundTrip(DpSize(400.dp, 800.dp))
    }

    @Test
    fun railKeepsScrollPositionAndSaveableStateAcrossDetailTrip() {
        assertTabStateSurvivesDetailRoundTrip(DpSize(700.dp, 800.dp))
    }

    @Test
    fun drawerKeepsScrollPositionAndSaveableStateAcrossDetailTrip() {
        assertTabStateSurvivesDetailRoundTrip(DpSize(1000.dp, 800.dp))
    }
}
