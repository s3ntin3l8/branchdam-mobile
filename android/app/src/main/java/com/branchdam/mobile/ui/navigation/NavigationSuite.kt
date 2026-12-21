package com.branchdam.mobile.ui.navigation

import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.material3.windowsizeclass.WindowSizeClass
import androidx.compose.material3.windowsizeclass.WindowWidthSizeClass
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp

/**
 * Hosts the app's top-level navigation chrome around [content].
 *
 * Within a single layout type (BottomBar, Rail, or Drawer), [content] must be composed exactly
 * once and in the same place in the composition for every value of [currentRoute]. Only the
 * navigation chrome itself is shown or hidden when navigating to or from a route outside
 * [bottomNavRoutes]. Moving [content] to a different branch disposes the `NavHost` and discards
 * every back stack entry's `SaveableStateHolder` state (scroll positions, `rememberSaveable`
 * values).
 *
 * A change of window size class (for example rotation or folding/unfolding) can still move
 * [content] between layout types; preserving state across layout-type changes is out of scope
 * here.
 */
@Composable
fun NavigationSuiteScaffold(
    windowSizeClass: WindowSizeClass,
    currentRoute: String?,
    onNavigate: (String) -> Unit,
    modifier: Modifier = Modifier,
    content: @Composable () -> Unit,
) {
    val layoutType = when (windowSizeClass.widthSizeClass) {
        WindowWidthSizeClass.Compact -> NavigationLayoutType.BottomBar
        WindowWidthSizeClass.Medium -> NavigationLayoutType.Rail
        WindowWidthSizeClass.Expanded -> NavigationLayoutType.Drawer
        else -> NavigationLayoutType.BottomBar
    }

    // Only show navigation chrome for bottom nav routes; keep content() in a fixed slot.
    val showNavigation = currentRoute in bottomNavRoutes && currentRoute != Screen.Onboarding.route

    val insetsModifier = if (showNavigation) {
        Modifier.windowInsetsPadding(
            WindowInsets.safeDrawing.only(WindowInsetsSides.Horizontal + WindowInsetsSides.Vertical)
        )
    } else {
        Modifier
    }

    when (layoutType) {
        NavigationLayoutType.BottomBar -> {
            Scaffold(
                modifier = modifier,
                bottomBar = {
                    if (showNavigation) {
                        NavigationBar {
                            navigationItems.forEach { item ->
                                val isSelected = currentRoute == item.route
                                NavigationBarItem(
                                    icon = {
                                        Icon(
                                            imageVector = if (isSelected) item.selectedIcon else item.unselectedIcon,
                                            contentDescription = null
                                        )
                                    },
                                    label = { Text(stringResource(item.labelRes)) },
                                    selected = isSelected,
                                    onClick = { if (!isSelected) onNavigate(item.route) },
                                    alwaysShowLabel = true
                                )
                            }
                        }
                    }
                },
                contentWindowInsets = WindowInsets(0, 0, 0, 0)
            ) { padding ->
                Box(modifier = Modifier.padding(padding)) {
                    content()
                }
            }
        }
        NavigationLayoutType.Rail -> {
            Row(
                modifier = modifier
                    .fillMaxSize()
                    .then(insetsModifier)
            ) {
                if (showNavigation) {
                    NavigationRail {
                        Spacer(Modifier.weight(1f))
                        navigationItems.forEach { item ->
                            val isSelected = currentRoute == item.route
                            NavigationRailItem(
                                icon = {
                                    Icon(
                                        imageVector = if (isSelected) item.selectedIcon else item.unselectedIcon,
                                        contentDescription = null
                                    )
                                },
                                label = { Text(stringResource(item.labelRes)) },
                                selected = isSelected,
                                onClick = { if (!isSelected) onNavigate(item.route) },
                                alwaysShowLabel = true
                            )
                        }
                        Spacer(Modifier.weight(1f))
                    }
                }
                Box(modifier = Modifier.weight(1f)) {
                    content()
                }
            }
        }
        NavigationLayoutType.Drawer -> {
            PermanentNavigationDrawer(
                modifier = modifier.then(insetsModifier),
                drawerContent = {
                    if (showNavigation) {
                        PermanentDrawerSheet(modifier = Modifier.width(240.dp)) {
                            Spacer(Modifier.height(12.dp))
                            navigationItems.forEach { item ->
                                val isSelected = currentRoute == item.route
                                NavigationDrawerItem(
                                    label = { Text(stringResource(item.labelRes)) },
                                    icon = {
                                        Icon(
                                            imageVector = if (isSelected) item.selectedIcon else item.unselectedIcon,
                                            contentDescription = null
                                        )
                                    },
                                    selected = isSelected,
                                    onClick = { if (!isSelected) onNavigate(item.route) },
                                    modifier = Modifier.padding(NavigationDrawerItemDefaults.ItemPadding)
                                )
                            }
                        }
                    }
                }
            ) {
                Box(modifier = Modifier.fillMaxSize()) {
                    content()
                }
            }
        }
    }
}

private enum class NavigationLayoutType {
    BottomBar,
    Rail,
    Drawer
}
