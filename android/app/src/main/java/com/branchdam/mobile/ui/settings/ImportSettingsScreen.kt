package com.branchdam.mobile.ui.settings

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.CloudUpload
import androidx.compose.material.icons.filled.DateRange
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.SdCard
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.branchdam.mobile.MediaAccessLevel
import com.branchdam.mobile.R
import com.branchdam.mobile.mediaAccessLevel
import com.branchdam.mobile.observer.MediaScanner
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.otg.OtgIngestManager
import com.branchdam.mobile.service.BackfillState
import com.branchdam.mobile.service.BackfillWaitReason
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.ui.rememberOtgCardFolderPicker
import java.time.Instant
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ImportSettingsScreen(
    onNavigateBack: () -> Unit,
    modifier: Modifier = Modifier,
    viewModel: SettingsViewModel,
) {
    val autoImportEnabled by viewModel.autoImportEnabled.collectAsStateWithLifecycle()
    val backupFolders by viewModel.backupFolders.collectAsStateWithLifecycle()
    val backfillUiState by viewModel.backfillUiState.collectAsStateWithLifecycle()
    val includedFolders by viewModel.includedFolders.collectAsStateWithLifecycle()
    val noFoldersSelected by viewModel.noFoldersSelected.collectAsStateWithLifecycle()
    val context = LocalContext.current

    // Re-checked on resume: the user changes this in system settings.
    var notificationsBlocked by remember {
        mutableStateOf(ImportConfirmationNotifier.areNotificationsBlocked(context))
    }
    LifecycleResumeEffect(context) {
        notificationsBlocked = ImportConfirmationNotifier.areNotificationsBlocked(context)
        onPauseOrDispose {}
    }

    var selectedFromDateUtcMillis by remember { mutableStateOf<Long?>(null) }
    var showDatePicker by remember { mutableStateOf(false) }
    var showBackfillConfirm by remember { mutableStateOf(false) }
    var locationPermissionDenied by remember { mutableStateOf(false) }
    var hasMediaLocation by remember {
        mutableStateOf(
            Build.VERSION.SDK_INT < Build.VERSION_CODES.Q ||
                UploadStaging.hasMediaLocationPermission(context),
        )
    }

    val mediaLocationLauncher = rememberLauncherForActivityResult(
        contract = ActivityResultContracts.RequestPermission(),
    ) { granted ->
        hasMediaLocation = granted || Build.VERSION.SDK_INT < Build.VERSION_CODES.Q
        locationPermissionDenied = !hasMediaLocation
        if (hasMediaLocation) {
            if (backfillUiState.state == BackfillState.WAITING &&
                backfillUiState.waitReason == BackfillWaitReason.MISSING_MEDIA_LOCATION
            ) {
                viewModel.startBackfill(backfillUiState.fromDateUnixSeconds)
            } else {
                showBackfillConfirm = true
            }
        }
    }

    val accessLevel = remember(context) {
        mediaAccessLevel(Build.VERSION.SDK_INT) { perm ->
            ContextCompat.checkSelfPermission(context, perm) == PackageManager.PERMISSION_GRANTED
        }
    }

    val discoveredFolders = remember(context) {
        MediaScanner.queryAvailableFolders(context)
    }

    Scaffold(
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text(stringResource(R.string.settings_import)) },
                navigationIcon = {
                    IconButton(onClick = onNavigateBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = stringResource(R.string.common_back))
                    }
                },
            )
        },
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        modifier = modifier,
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .verticalScroll(rememberScrollState()),
            verticalArrangement = Arrangement.spacedBy(16.dp)
        ) {
            Spacer(Modifier.height(4.dp))

            // Auto-Import Section
            Card(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp),
                colors = CardDefaults.cardColors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainerLow
                ),
                shape = MaterialTheme.shapes.large
            ) {
                ListItem(
                    supportingContent = { Text(stringResource(R.string.import_auto_import_summary)) },
                    trailingContent = {
                        Switch(
                            checked = autoImportEnabled,
                            onCheckedChange = null,
                        )
                    },
                    modifier = Modifier.toggleable(
                        value = autoImportEnabled,
                        role = androidx.compose.ui.semantics.Role.Switch,
                        onValueChange = { viewModel.setAutoImportEnabled(it) },
                    ),
                    colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                ) {
                    Text(stringResource(R.string.import_auto_import))
                }
                if (!autoImportEnabled && notificationsBlocked) {
                    Text(
                        text = stringResource(R.string.import_notifications_blocked),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                        modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp),
                    )
                }
            }

            // Manual card import: opens the system folder picker. The
            // scan, confirmation and progress dialogs are hosted by
            // MainActivity, which observes the same OtgIngestManager.
            val pickCardFolder = rememberOtgCardFolderPicker { uri ->
                OtgIngestManager.getInstance(context).onDocumentTreeSelected(uri)
            }
            Card(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp),
                colors = CardDefaults.cardColors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainerLow
                ),
                shape = MaterialTheme.shapes.large
            ) {
                ListItem(
                    supportingContent = { Text(stringResource(R.string.otg_import_from_card_summary)) },
                    leadingContent = {
                        Icon(Icons.Default.SdCard, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                    },
                    modifier = Modifier.clickable(onClick = pickCardFolder),
                    colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                ) {
                    Text(stringResource(R.string.otg_import_from_card_title))
                }
            }

            // Back up existing camera roll
            val dateFormatter = remember { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM) }
            val formattedFromDate = remember(selectedFromDateUtcMillis) {
                selectedFromDateUtcMillis?.let { millis ->
                    Instant.ofEpochMilli(millis)
                        .atZone(ZoneOffset.UTC)
                        .toLocalDate()
                        .format(dateFormatter)
                }
            }
            val fromDateUnixSeconds = remember(selectedFromDateUtcMillis) {
                selectedFromDateUtcMillis?.let { millis ->
                    Instant.ofEpochMilli(millis)
                        .atZone(ZoneOffset.UTC)
                        .toLocalDate()
                        .atStartOfDay(ZoneId.systemDefault())
                        .toEpochSecond()
                } ?: 0L
            }
            val isBackfillActive =
                backfillUiState.state == BackfillState.RUNNING || backfillUiState.state == BackfillState.WAITING

            Card(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 16.dp),
                colors = CardDefaults.cardColors(
                    containerColor = MaterialTheme.colorScheme.surfaceContainerLow
                ),
                shape = MaterialTheme.shapes.large
            ) {
                Column(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(16.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Row(
                        horizontalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Icon(
                            Icons.Default.CloudUpload,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.primary,
                        )
                        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                            Text(
                                text = stringResource(R.string.import_backfill_title),
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.Medium,
                            )
                            Text(
                                text = stringResource(R.string.import_backfill_summary),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }

                    if (accessLevel == MediaAccessLevel.LIMITED) {
                        Text(
                            text = stringResource(R.string.import_backfill_partial_access_notice),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.tertiary,
                        )
                    }

                    if (locationPermissionDenied && !hasMediaLocation) {
                        Text(
                            text = stringResource(R.string.import_backfill_location_permission_required),
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.error,
                        )
                    }

                    if (isBackfillActive) {
                        if (backfillUiState.totalCount > 0) {
                            LinearProgressIndicator(
                                progress = {
                                    (backfillUiState.processedCount.toFloat() / backfillUiState.totalCount.toFloat())
                                        .coerceIn(0f, 1f)
                                },
                                modifier = Modifier.fillMaxWidth(),
                            )
                        } else {
                            LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                        }

                        Text(
                            text = stringResource(
                                R.string.import_backfill_progress,
                                backfillUiState.processedCount,
                                backfillUiState.totalCount,
                            ),
                            style = MaterialTheme.typography.bodyMedium,
                        )

                        if (backfillUiState.failedCount > 0) {
                            Text(
                                text = stringResource(
                                    R.string.import_backfill_failed_count,
                                    backfillUiState.failedCount,
                                ),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.error,
                            )
                        }

                        val waitResId = when {
                            backfillUiState.state == BackfillState.WAITING -> when (backfillUiState.waitReason) {
                                BackfillWaitReason.STAGING_CAP -> R.string.import_backfill_waiting_staging_cap
                                BackfillWaitReason.LOW_SPACE -> R.string.import_backfill_waiting_low_space
                                BackfillWaitReason.MISSING_MEDIA_LOCATION -> R.string.import_backfill_waiting_permission
                                BackfillWaitReason.ENGINE_NOT_READY -> R.string.import_backfill_waiting_engine
                                BackfillWaitReason.MEDIA_READ_FAILED -> R.string.import_backfill_waiting_media_read
                                BackfillWaitReason.NONE -> null
                            }
                            backfillUiState.waitingForConstraints -> R.string.import_backfill_waiting_constraints
                            else -> null
                        }
                        if (waitResId != null) {
                            Text(
                                text = stringResource(waitResId),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }

                        Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                            if (backfillUiState.waitReason == BackfillWaitReason.MISSING_MEDIA_LOCATION &&
                                Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q
                            ) {
                                Button(
                                    onClick = {
                                        mediaLocationLauncher.launch(Manifest.permission.ACCESS_MEDIA_LOCATION)
                                    },
                                ) {
                                    Text(stringResource(R.string.import_backfill_grant_permission))
                                }
                            } else if (backfillUiState.state == BackfillState.WAITING &&
                                backfillUiState.waitReason == BackfillWaitReason.ENGINE_NOT_READY
                            ) {
                                Button(
                                    onClick = {
                                        if (!viewModel.resumeBackfill() &&
                                            Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                                            !UploadStaging.hasMediaLocationPermission(context)
                                        ) {
                                            hasMediaLocation = false
                                            locationPermissionDenied = true
                                        }
                                    },
                                ) {
                                    Text(stringResource(R.string.import_backfill_resume))
                                }
                            }
                            OutlinedButton(onClick = { viewModel.cancelBackfill() }) {
                                Text(stringResource(R.string.import_backfill_cancel))
                            }
                        }
                    } else {
                        if (backfillUiState.state == BackfillState.COMPLETED) {
                            Text(
                                text = stringResource(
                                    R.string.import_backfill_completed,
                                    backfillUiState.processedCount,
                                ),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.primary,
                            )
                            if (backfillUiState.failedCount > 0) {
                                Text(
                                    text = stringResource(
                                        R.string.import_backfill_failed_count,
                                        backfillUiState.failedCount,
                                    ),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.error,
                                )
                            }
                        } else if (backfillUiState.state == BackfillState.CANCELLED) {
                            Text(
                                text = stringResource(
                                    R.string.import_backfill_cancelled,
                                    backfillUiState.processedCount,
                                    backfillUiState.totalCount,
                                ),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            TextButton(onClick = { showDatePicker = true }) {
                                Icon(
                                    Icons.Default.DateRange,
                                    contentDescription = null,
                                    modifier = Modifier.size(18.dp),
                                )
                                Spacer(Modifier.width(6.dp))
                                Text(
                                    formattedFromDate
                                        ?: "${stringResource(R.string.import_backfill_from_date_label)}: ${stringResource(R.string.import_backfill_from_date_all)}",
                                )
                            }
                            if (selectedFromDateUtcMillis != null) {
                                TextButton(onClick = { selectedFromDateUtcMillis = null }) {
                                    Text(stringResource(R.string.import_backfill_from_date_clear))
                                }
                            }
                        }

                        Button(
                            onClick = {
                                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q &&
                                    !UploadStaging.hasMediaLocationPermission(context)
                                ) {
                                    mediaLocationLauncher.launch(Manifest.permission.ACCESS_MEDIA_LOCATION)
                                } else {
                                    showBackfillConfirm = true
                                }
                            },
                            enabled = backupFolders.isNotEmpty(),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Text(stringResource(R.string.import_backfill_button))
                        }
                    }
                }
            }

            Column(modifier = Modifier.fillMaxWidth()) {
                Text(
                    text = stringResource(R.string.import_backup_folders),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
                )
                Text(
                    text = stringResource(R.string.import_backup_folders_summary),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 2.dp)
                )

                Spacer(Modifier.height(8.dp))

                Card(
                    modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp),
                    colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.surfaceContainerLow),
                    shape = MaterialTheme.shapes.large,
                ) {
                    val folders = (discoveredFolders + backupFolders).distinct().sorted()
                    folders.forEachIndexed { index, folder ->
                        val checked = folder in backupFolders
                        ListItem(
                            leadingContent = {
                                Icon(Icons.Default.Folder, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                            },
                            trailingContent = { Switch(checked = checked, onCheckedChange = null) },
                            modifier = Modifier.toggleable(
                                value = checked,
                                role = Role.Switch,
                                onValueChange = { viewModel.setBackupFolderEnabled(folder, it) },
                            ),
                            colors = ListItemDefaults.colors(containerColor = Color.Transparent),
                        ) {
                            Text(folder, fontWeight = FontWeight.Medium)
                        }
                        if (index < folders.lastIndex) {
                            HorizontalDivider(
                                modifier = Modifier.padding(start = 52.dp),
                                thickness = 0.5.dp,
                                color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f),
                            )
                        }
                    }
                }
                if (backupFolders.isEmpty()) {
                    Text(
                        text = stringResource(R.string.import_backup_folders_empty),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        modifier = Modifier.padding(start = 20.dp, end = 20.dp, top = 8.dp),
                    )
                }
            }

            // Gallery display settings
            Column(modifier = Modifier.fillMaxWidth()) {
                Text(
                    text = stringResource(R.string.import_included_folders),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                    fontWeight = FontWeight.Bold,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 4.dp)
                )
                Text(
                    text = stringResource(R.string.import_included_folders_summary),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(horizontal = 20.dp, vertical = 2.dp)
                )

                Spacer(Modifier.height(8.dp))

                Card(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp),
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerLow
                    ),
                    shape = MaterialTheme.shapes.large
                ) {
                    Column {
                        if (discoveredFolders.isEmpty()) {
                            ListItem(
                                supportingContent = { Text(stringResource(R.string.import_camera_folder_summary)) },
                                leadingContent = {
                                    Icon(Icons.Default.Folder, contentDescription = null, tint = MaterialTheme.colorScheme.primary)
                                },
                                trailingContent = {
                                    Switch(checked = true, onCheckedChange = null, enabled = false)
                                },
                                colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                            ) {
                                Text(stringResource(R.string.import_camera_folder))
                            }
                        } else {
                            discoveredFolders.forEachIndexed { index, folder ->
                                val isChecked = !noFoldersSelected && (includedFolders.isEmpty() || includedFolders.contains(folder))
                                ListItem(
                                    leadingContent = {
                                        Icon(
                                            Icons.Default.Folder,
                                            contentDescription = null,
                                            tint = if (isChecked) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.outline
                                        )
                                    },
                                    supportingContent = {
                                        Text(stringResource(if (isChecked) R.string.import_folder_visible else R.string.import_folder_hidden))
                                    },
                                    trailingContent = {
                                        Switch(
                                            checked = isChecked,
                                            onCheckedChange = null
                                        )
                                    },
                                    modifier = Modifier.toggleable(
                                        value = isChecked,
                                        role = androidx.compose.ui.semantics.Role.Switch,
                                        onValueChange = { viewModel.toggleFolderIncluded(folder, discoveredFolders) },
                                    ),
                                    colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                                ) {
                                    Text(folder, fontWeight = FontWeight.Medium)
                                }
                                if (index < discoveredFolders.size - 1) {
                                    HorizontalDivider(
                                        modifier = Modifier.padding(start = 52.dp),
                                        thickness = 0.5.dp,
                                        color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)
                                    )
                                }
                            }
                        }
                    }
                }
            }

            Spacer(Modifier.height(24.dp))
        }
    }

    if (showDatePicker) {
        val datePickerState = rememberDatePickerState(initialSelectedDateMillis = selectedFromDateUtcMillis)
        DatePickerDialog(
            onDismissRequest = { showDatePicker = false },
            confirmButton = {
                TextButton(
                    onClick = {
                        selectedFromDateUtcMillis = datePickerState.selectedDateMillis
                        showDatePicker = false
                    },
                ) {
                    Text(stringResource(R.string.import_backfill_confirm_action))
                }
            },
            dismissButton = {
                TextButton(onClick = { showDatePicker = false }) {
                    Text(stringResource(R.string.import_backfill_cancel))
                }
            },
        ) {
            DatePicker(state = datePickerState)
        }
    }

    if (showBackfillConfirm) {
        val dateFormatter = remember { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM) }
        val formattedFromDate = remember(selectedFromDateUtcMillis) {
            selectedFromDateUtcMillis?.let { millis ->
                Instant.ofEpochMilli(millis)
                    .atZone(ZoneOffset.UTC)
                    .toLocalDate()
                    .format(dateFormatter)
            }
        }
        val fromDateUnixSeconds = remember(selectedFromDateUtcMillis) {
            selectedFromDateUtcMillis?.let { millis ->
                Instant.ofEpochMilli(millis)
                    .atZone(ZoneOffset.UTC)
                    .toLocalDate()
                    .atStartOfDay(ZoneId.systemDefault())
                    .toEpochSecond()
            } ?: 0L
        }
        AlertDialog(
            onDismissRequest = { showBackfillConfirm = false },
            title = { Text(stringResource(R.string.import_backfill_confirm_title)) },
            text = {
                Text(
                    if (formattedFromDate != null) {
                        stringResource(R.string.import_backfill_confirm_body_since, formattedFromDate)
                    } else {
                        stringResource(R.string.import_backfill_confirm_body_all)
                    },
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showBackfillConfirm = false
                        viewModel.startBackfill(fromDateUnixSeconds)
                    },
                ) {
                    Text(stringResource(R.string.import_backfill_confirm_action))
                }
            },
            dismissButton = {
                TextButton(onClick = { showBackfillConfirm = false }) {
                    Text(stringResource(R.string.import_backfill_cancel))
                }
            },
        )
    }
}
