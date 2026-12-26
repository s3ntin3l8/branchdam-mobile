package com.branchdam.mobile

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.splashscreen.SplashScreen.Companion.installSplashScreen
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.windowsizeclass.calculateWindowSizeClass
import androidx.compose.material3.windowsizeclass.ExperimentalMaterial3WindowSizeClassApi
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalView
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.viewmodel.compose.viewModel
import androidx.core.view.WindowCompat
import androidx.navigation.NavHostController
import androidx.navigation.compose.currentBackStackEntryAsState
import androidx.navigation.compose.rememberNavController
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import com.branchdam.mobile.otg.OtgIngestManager
import com.branchdam.mobile.otg.OtgState
import com.branchdam.mobile.ui.OtgCardAccessDialog
import com.branchdam.mobile.ui.gallery.GalleryViewModel
import com.branchdam.mobile.ui.OtgImportConfirmationDialog
import com.branchdam.mobile.ui.OtgIngestCompletedDialog
import com.branchdam.mobile.ui.OtgIngestErrorDialog
import com.branchdam.mobile.ui.OtgIngestInterruptedDialog
import com.branchdam.mobile.ui.OtgIngestProgressDialog
import com.branchdam.mobile.ui.rememberOtgCardFolderPicker
import com.branchdam.mobile.ui.navigation.AppNavGraph
import com.branchdam.mobile.ui.navigation.NavigationSuiteScaffold
import com.branchdam.mobile.ui.navigation.Screen
import com.branchdam.mobile.ui.navigation.bottomNavRoutes
import com.branchdam.mobile.ui.settings.SettingsViewModel
import com.branchdam.mobile.ui.theme.BranchDamTheme
import com.branchdam.mobile.ui.theme.ThemeMode
import com.branchdam.mobile.ui.theme.ThemePreferences

/**
 * Drives the permission request state machine. Lives in a top-level
 * Composable so unit tests can call [nextPermissionAction] directly
 * with the same parameters and inspect state transitions without
 * instantiating a Compose runtime.
 *
 * The [LaunchedEffect] re-runs only when [batch] changes. The state
 * machine reaches [PermissionBatch.DONE] on its own once every
 * permission is granted (or after the media-batch callback fires),
 * so the loop is bounded regardless of how many times the user denies.
 */
@Composable
internal fun DrivePermissionFlow(
    flow: PermissionFlowState,
    autoStart: Boolean,
    notificationsBatch: List<String>,
    mediaBatch: List<String>,
    hasPermission: (String) -> Boolean,
    launchNotifications: (Array<String>) -> Unit,
    launchMedia: (Array<String>) -> Unit,
) {
    val batch by flow.batch.collectAsState()
    LaunchedEffect(batch) {
        // Onboarding holds the sequence at NONE; its Grant Access button
        // starts it (PermissionFlowState.start()).
        if (batch == PermissionBatch.NONE && !autoStart) return@LaunchedEffect
        when (
            val action = nextPermissionAction(
                batch,
                notificationsBatch,
                mediaBatch,
                hasPermission,
            )
        ) {
            PermissionAction.Advance -> flow.nextBatch()
            PermissionAction.MarkDone -> flow.markDone()
            PermissionAction.Stay -> Unit
            is PermissionAction.LaunchNotifications ->
                launchNotifications(action.perms.toTypedArray())
            is PermissionAction.LaunchMedia ->
                launchMedia(action.perms.toTypedArray())
        }
    }
}

internal val ALLOWED_OPEN_ROUTES: Set<String> = setOf(
    Screen.Sync.route,
    Screen.Connection.route,
)

internal fun allowedOpenRoute(route: String?): String? =
    route?.takeIf { it in ALLOWED_OPEN_ROUTES }

internal fun navigateFromTopLevel(navController: NavHostController, route: String) {
    navController.navigate(route) {
        popUpTo(navController.graph.startDestinationId) { saveState = true }
        launchSingleTop = true
        restoreState = true
    }
}

internal fun takeOpenRouteExtra(source: Intent?): String? {
    val route = source?.getStringExtra(MainActivity.EXTRA_OPEN_ROUTE) ?: return null
    source.removeExtra(MainActivity.EXTRA_OPEN_ROUTE)
    return allowedOpenRoute(route)
}

internal fun handleOpenRoute(
    route: String?,
    isOnboardingCompleted: Boolean,
    navigate: (String) -> Unit,
): Boolean {
    if (!isOnboardingCompleted) return false
    val target = allowedOpenRoute(route) ?: return false
    navigate(target)
    return true
}

class MainActivity : ComponentActivity() {

    companion object {
        const val EXTRA_OPEN_ROUTE = "com.branchdam.mobile.extra.OPEN_ROUTE"

        fun openRouteIntent(context: Context, route: String): Intent =
            Intent(context, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra(EXTRA_OPEN_ROUTE, route)
            }
    }

    internal val pendingRoute = MutableStateFlow<String?>(null)

    private fun consumeOpenRoute(source: Intent?) {
        val route = takeOpenRouteExtra(source) ?: return
        pendingRoute.value = route
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        consumeOpenRoute(intent)
    }

    @OptIn(ExperimentalMaterial3WindowSizeClassApi::class)
    override fun onCreate(savedInstanceState: Bundle?) {
        installSplashScreen()
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        if (savedInstanceState == null) {
            consumeOpenRoute(intent)
        }

        val otgManager = OtgIngestManager.getInstance(this)

        setContent {
            val themePrefs = remember {
                ThemePreferences(
                    applicationContext.getSharedPreferences(
                        BranchDamKeys.PREFS_NAME,
                        android.content.Context.MODE_PRIVATE,
                    ),
                )
            }
            val themeMode by themePrefs.mode.collectAsState()
            val systemDark = isSystemInDarkTheme()
            val darkTheme = when (themeMode) {
                ThemeMode.SYSTEM -> systemDark
                ThemeMode.LIGHT -> false
                ThemeMode.DARK -> true
            }
            val view = LocalView.current
            if (!view.isInEditMode) {
                SideEffect {
                    WindowCompat.getInsetsController(window, view).apply {
                        isAppearanceLightStatusBars = !darkTheme
                        isAppearanceLightNavigationBars = !darkTheme
                    }
                }
            }
            BranchDamTheme(themeMode = themeMode) {
                val windowSizeClass = calculateWindowSizeClass(this)
                val permissionFlow = remember { PermissionFlowState() }

                val (notificationsBatch, mediaBatch) = remember { runtimePermissionBatches() }

                val settingsViewModel = viewModel<SettingsViewModel>()

                val hasPermission: (String) -> Boolean = { perm ->
                    checkSelfPermission(perm) == android.content.pm.PackageManager.PERMISSION_GRANTED
                }
                var mediaAccess by remember {
                    mutableStateOf(mediaAccessLevel(Build.VERSION.SDK_INT, hasPermission))
                }
                // Bumped whenever a permission dialog returns, so the gallery
                // reloads even when the level stays LIMITED but the user
                // picked a different set of photos.
                var mediaAccessGeneration by remember { mutableIntStateOf(0) }
                // The user can change a "Select photos" grant from system
                // settings at any time; re-read it whenever we come back.
                LifecycleResumeEffect(Unit) {
                    mediaAccess = mediaAccessLevel(Build.VERSION.SDK_INT, hasPermission)
                    // Resumed means no system delete dialog is on top, so a
                    // delete the last process never reported can be settled.
                    (application as? BranchDamApplication)?.appScope?.launch {
                        GalleryViewModel.recoverInterruptedDeletes(applicationContext)
                    }
                    onPauseOrDispose { }
                }

                // Re-request launched from the "Select more photos" banner.
                // On API 34+ this re-opens the system picker for a partial
                // grant (or lets the user allow everything).
                val reselectMediaLauncher = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.RequestMultiplePermissions(),
                ) { _ ->
                    mediaAccess = mediaAccessLevel(Build.VERSION.SDK_INT, hasPermission)
                    mediaAccessGeneration++
                }

                val mediaLauncher = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.RequestMultiplePermissions(),
                ) { _ ->
                    mediaAccess = mediaAccessLevel(Build.VERSION.SDK_INT, hasPermission)
                    mediaAccessGeneration++
                    // Advance to the next batch even on denial. The
                    // next LaunchedEffect pass will short-circuit
                    // to MarkDone if the user has now granted or
                    // permanently refused everything. This is the
                    // fix for the "infinite no-op loop" the previous
                    // design introduced when both launchers reset
                    // back to NONE on every callback.
                    permissionFlow.nextBatch()
                }

                val notificationsLauncher = rememberLauncherForActivityResult(
                    contract = ActivityResultContracts.RequestMultiplePermissions(),
                ) { _ ->
                    permissionFlow.nextBatch()
                }

                val sharedPrefs = applicationContext.getSharedPreferences(
                    BranchDamKeys.PREFS_NAME,
                    android.content.Context.MODE_PRIVATE,
                )
                val initialOnboardingCompleted = remember {
                    sharedPrefs.getBoolean(BranchDamKeys.ONBOARDING_COMPLETED, hasServerUrl(sharedPrefs, EncryptedPrefs.get(applicationContext)))
                }
                var isOnboardingCompleted by remember { mutableStateOf(initialOnboardingCompleted) }

                val permissionBatch by permissionFlow.batch.collectAsState()
                DrivePermissionFlow(
                    flow = permissionFlow,
                    autoStart = initialOnboardingCompleted,
                    notificationsBatch = notificationsBatch,
                    mediaBatch = mediaBatch,
                    hasPermission = hasPermission,
                    launchNotifications = notificationsLauncher::launch,
                    launchMedia = mediaLauncher::launch,
                )

                val navController = rememberNavController()
                val navBackStackEntry by navController.currentBackStackEntryAsState()
                val currentRoute = navBackStackEntry?.destination?.route
                val routeToOpen by pendingRoute.collectAsState()

                Surface(modifier = Modifier.fillMaxSize()) {
                    NavigationSuiteScaffold(
                        windowSizeClass = windowSizeClass,
                        currentRoute = currentRoute,
                        onNavigate = { route ->
                            if (route == Screen.Settings.route) {
                                settingsViewModel.triggerNavigationReset()
                            }
                            navigateFromTopLevel(navController, route)
                        }
                    ) {
                        AppNavGraph(
                            navController = navController,
                            windowSizeClass = windowSizeClass,
                            startDestination = if (initialOnboardingCompleted) Screen.Lineage.route else Screen.Onboarding.route,
                            mediaAccess = mediaAccess,
                            mediaAccessGeneration = mediaAccessGeneration,
                            onSelectMorePhotos = {
                                reselectMediaLauncher.launch(
                                    mediaReselectPermissions(mediaBatch).toTypedArray(),
                                )
                            },
                            onboardingAccess = onboardingAccess(mediaAccess, permissionBatch),
                            onRequestPermissions = permissionFlow::start
                        )
                    }

                    LaunchedEffect(routeToOpen, isOnboardingCompleted) {
                        val route = routeToOpen ?: return@LaunchedEffect
                        pendingRoute.value = null
                        handleOpenRoute(
                            route = route,
                            isOnboardingCompleted = isOnboardingCompleted,
                            navigate = { target -> navigateFromTopLevel(navController, target) },
                        )
                    }

                    // Handle onboarding completion persistence
                    LaunchedEffect(currentRoute) {
                        if (currentRoute == Screen.Lineage.route && !isOnboardingCompleted) {
                            sharedPrefs.edit().putBoolean(BranchDamKeys.ONBOARDING_COMPLETED, true).apply()
                            isOnboardingCompleted = true
                        }
                    }

                    val otgState by otgManager.state.collectAsState()
                    val pickCardFolder = rememberOtgCardFolderPicker { uri ->
                        val label = (otgState as? OtgState.NeedsCardAccess)?.deviceLabel
                        if (label != null) {
                            otgManager.onDocumentTreeSelected(uri, label)
                        } else {
                            otgManager.onDocumentTreeSelected(uri)
                        }
                    }
                    when (val state = otgState) {
                        is OtgState.NeedsCardAccess -> {
                            OtgCardAccessDialog(
                                deviceLabel = state.deviceLabel,
                                onChooseFolder = pickCardFolder,
                                onDismiss = { otgManager.reset() },
                            )
                        }
                        is OtgState.AwaitingConfirmation -> {
                            OtgImportConfirmationDialog(
                                scanResult = state.scanResult,
                                freeBytes = state.freeBytes,
                                fitsOnPhone = state.fitsOnPhone,
                                // The manager copies, verifies and enqueues
                                // each file itself (see OtgIngestManager).
                                onConfirm = { otgManager.confirmImport(scanResult = state.scanResult) },
                                onDismiss = { otgManager.cancelImport() },
                            )
                        }
                        is OtgState.Ingesting -> {
                            OtgIngestProgressDialog(
                                progress = state.progress,
                                onCancel = { otgManager.cancelImport() },
                            )
                        }
                        is OtgState.Completed -> {
                            OtgIngestCompletedDialog(
                                importedCount = state.importedCount,
                                totalBytes = state.totalBytes,
                                notImportedForSpace = state.notImportedForSpace,
                                fileErrors = state.fileErrors,
                                otherFiles = state.otherFiles,
                                onDismiss = { otgManager.reset() },
                            )
                        }
                        is OtgState.Interrupted -> {
                            OtgIngestInterruptedDialog(
                                result = state,
                                onDismiss = { otgManager.reset() },
                            )
                        }
                        is OtgState.Error -> {
                            OtgIngestErrorDialog(
                                errorMessage = state.message,
                                onDismiss = { otgManager.reset() },
                            )
                        }
                        else -> Unit
                    }
                }
            }
        }
    }
}
