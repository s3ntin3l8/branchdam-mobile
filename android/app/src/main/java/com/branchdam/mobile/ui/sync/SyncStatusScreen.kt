package com.branchdam.mobile.ui.sync

import android.text.format.DateUtils
import androidx.compose.animation.*
import androidx.compose.animation.core.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CloudDone
import androidx.compose.material.icons.filled.CloudOff
import androidx.compose.material.icons.filled.Storage
import androidx.compose.material.icons.filled.SystemUpdate
import androidx.compose.material.icons.filled.CloudSync
import androidx.compose.material.icons.filled.LinkOff
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.scale
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.LifecycleResumeEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.branchdam.mobile.R
import com.branchdam.mobile.ServerStorage
import com.branchdam.mobile.ui.gallery.formatFileSize
import com.branchdam.mobile.OnPaired
import com.branchdam.mobile.rememberIsPaired
import com.branchdam.mobile.ui.components.quantityStringResource
import com.branchdam.mobile.ui.theme.BranchDamTheme

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SyncStatusScreen(
    onPairDevice: () -> Unit = {},
    modifier: Modifier = Modifier,
    viewModel: SyncStatusViewModel = viewModel(),
) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val paired by rememberIsPaired()
    OnPaired(paired, stale = uiState.connectionError != null) { viewModel.refresh() }
    LifecycleResumeEffect(viewModel) {
        viewModel.loadPendingImports()
        onPauseOrDispose {}
    }

    Scaffold(
        topBar = { CenterAlignedTopAppBar(title = { Text(stringResource(R.string.sync_title)) }) },
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        modifier = modifier,
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(12.dp),
            verticalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                if (!paired) {
                    Card(
                        modifier = Modifier.fillMaxWidth(),
                        shape = MaterialTheme.shapes.medium,
                        colors = CardDefaults.cardColors(
                            containerColor = MaterialTheme.colorScheme.secondaryContainer.copy(alpha = 0.6f)
                        )
                    ) {
                        ListItem(
                            supportingContent = {
                                Text(
                                    stringResource(R.string.unpaired_sync_body),
                                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                                    style = MaterialTheme.typography.bodySmall,
                                )
                            },
                            leadingContent = {
                                Icon(
                                    Icons.Filled.LinkOff,
                                    contentDescription = null,
                                    tint = MaterialTheme.colorScheme.onSecondaryContainer,
                                )
                            },
                            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                        ) {
                            Text(
                                stringResource(R.string.unpaired_title),
                                fontWeight = FontWeight.Bold,
                                color = MaterialTheme.colorScheme.onSecondaryContainer,
                            )
                        }
                        FilledTonalButton(
                            onClick = onPairDevice,
                            modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp).fillMaxWidth(),
                        ) { Text(stringResource(R.string.unpaired_action)) }
                    }
                }

                // Connection Status Hero Card
                if (paired) Card(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.medium,
                    colors = CardDefaults.cardColors(
                        containerColor = if (uiState.isServerReachable)
                            MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.6f)
                        else MaterialTheme.colorScheme.errorContainer.copy(alpha = 0.6f)
                    )
                ) {
                    ListItem(
                        supportingContent = {
                            if (!uiState.isServerReachable) {
                                val errorDetail = uiState.connectionError ?: stringResource(if (uiState.isConnected) R.string.sync_handshake_failed else R.string.sync_engine_not_initialized)
                                Text(
                                    text = errorDetail,
                                    color = MaterialTheme.colorScheme.onErrorContainer,
                                    style = MaterialTheme.typography.bodySmall,
                                    fontWeight = FontWeight.Medium
                                )
                            }
                        },
                        leadingContent = {
                            PulsingConnectionDot(isReachable = uiState.isServerReachable)
                        },
                        colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                    ) {
                        Text(
                            text = stringResource(if (uiState.isServerReachable) R.string.settings_connected else R.string.sync_server_unreachable),
                            fontWeight = FontWeight.Bold,
                            color = if (uiState.isServerReachable)
                                MaterialTheme.colorScheme.onPrimaryContainer
                            else MaterialTheme.colorScheme.onErrorContainer
                        )
                    }
                    if (uiState.needsRepair || uiState.connectionError == stringResource(R.string.sync_repair_required)) {
                        FilledTonalButton(
                            onClick = onPairDevice,
                            modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp).fillMaxWidth(),
                        ) { Text(stringResource(R.string.repair_notification_title)) }
                    }
                }

                if (uiState.accountDisabled) AccountDisabledBanner()
                UpdateRequiredBanner(uiState.requiredClientVersion)

                PendingImportsCard(
                    pending = uiState.pendingImports,
                    busy = uiState.isApplyingImportAction,
                    onAction = viewModel::applyImportAction,
                )

                ServerStorageBanner(uiState.serverStorage)

                // Active Upload Card (Option 1 - Real-time progress & speed)
                val active = uiState.activeUploadProgress
                if (uiState.isSyncing || active != null) {
                    ElevatedCard(
                        modifier = Modifier.fillMaxWidth(),
                        shape = MaterialTheme.shapes.medium
                    ) {
                        Column(
                            modifier = Modifier.padding(16.dp),
                            verticalArrangement = Arrangement.spacedBy(10.dp)
                        ) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Row(
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                    modifier = Modifier.weight(1f)
                                ) {
                                    CircularProgressIndicator(
                                        modifier = Modifier.size(18.dp),
                                        strokeWidth = 2.5.dp
                                    )
                                    Text(
                                        text = active?.filename ?: stringResource(R.string.sync_uploading_asset),
                                        style = MaterialTheme.typography.titleMedium,
                                        fontWeight = FontWeight.Bold,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis
                                    )
                                }
                                if (active != null && active.totalItems > 0) {
                                    Surface(
                                        color = MaterialTheme.colorScheme.primaryContainer,
                                        shape = MaterialTheme.shapes.small
                                    ) {
                                        Text(
                                            text = stringResource(R.string.sync_item_of, active.itemIndex, active.totalItems),
                                            style = MaterialTheme.typography.labelSmall,
                                            fontWeight = FontWeight.Bold,
                                            color = MaterialTheme.colorScheme.onPrimaryContainer,
                                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp)
                                        )
                                    }
                                }
                            }

                            LinearProgressIndicator(
                                progress = { active?.progressFraction ?: 0f },
                                modifier = Modifier.fillMaxWidth().height(8.dp).clip(CircleShape)
                            )

                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Text(
                                    text = if (active != null) stringResource(R.string.sync_transferred, active.formattedTransferred, active.formattedTotal, (active.progressFraction * 100).toInt()) else stringResource(R.string.sync_preparing_upload),
                                    style = MaterialTheme.typography.bodySmall,
                                    color = MaterialTheme.colorScheme.onSurfaceVariant
                                )
                                if (active != null) {
                                    Text(
                                        text = active.formattedSpeed,
                                        style = MaterialTheme.typography.labelMedium,
                                        fontWeight = FontWeight.Bold,
                                        color = MaterialTheme.colorScheme.primary
                                    )
                                }
                            }
                        }
                    }
                }

                // Sync Metrics Card
                Card(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.medium,
                    colors = CardDefaults.cardColors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh
                    )
                ) {
                    Column {
                        ListItem(
                            overlineContent = { Text(stringResource(R.string.sync_worker_state)) },
                            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                        ) {
                            Text(uiState.workerState, fontWeight = FontWeight.SemiBold)
                        }
                        HorizontalDivider(
                            modifier = Modifier.padding(horizontal = 16.dp),
                            thickness = 0.5.dp,
                            color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)
                        )
                        ListItem(
                            overlineContent = { Text(stringResource(R.string.sync_pending_uploads_label)) },
                            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                        ) {
                            Text(
                                // Failed uploads aren't pending, but they aren't backed up either.
                                text = if (uiState.pendingUploadsCount == 0L && uiState.failedUploadsCount == 0L) {
                                    stringResource(R.string.sync_all_backed_up)
                                } else {
                                    quantityStringResource(
                                        R.plurals.sync_pending_uploads,
                                        uiState.pendingUploadsCount.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
                                        uiState.pendingUploadsCount,
                                    )
                                },
                                fontWeight = FontWeight.SemiBold
                            )
                        }
                        HorizontalDivider(
                            modifier = Modifier.padding(horizontal = 16.dp),
                            thickness = 0.5.dp,
                            color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)
                        )
                        if (uiState.failedUploadsCount > 0L) {
                            FailedUploadsRow(
                                count = uiState.failedUploadsCount,
                                retryEnabled = uiState.isServerReachable && !uiState.isSyncing,
                                onRetry = { viewModel.triggerSync() },
                            )
                            HorizontalDivider(
                                modifier = Modifier.padding(horizontal = 16.dp),
                                thickness = 0.5.dp,
                                color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)
                            )
                        }
                        if (uiState.serverStorage.known) {
                            ServerFreeSpaceRow(uiState.serverStorage)
                            HorizontalDivider(
                                modifier = Modifier.padding(horizontal = 16.dp),
                                thickness = 0.5.dp,
                                color = MaterialTheme.colorScheme.outlineVariant.copy(alpha = 0.5f)
                            )
                        }
                        ListItem(
                            overlineContent = { Text(stringResource(R.string.sync_last_sync)) },
                            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
                        ) {
                            Text(
                                text = if (uiState.lastSyncTime > 0) {
                                    DateUtils.getRelativeTimeSpanString(
                                        uiState.lastSyncTime,
                                        System.currentTimeMillis(),
                                        DateUtils.MINUTE_IN_MILLIS,
                                    ).toString()
                                } else {
                                    stringResource(R.string.sync_never_synced)
                                },
                                fontWeight = FontWeight.SemiBold
                            )
                        }
                    }
                }
            }

            // Action Buttons Fixed at Viewport Bottom
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 8.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Button(
                    onClick = { viewModel.triggerSync() },
                    enabled = uiState.isServerReachable && !uiState.isSyncing,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(50.dp),
                    shape = MaterialTheme.shapes.medium
                ) {
                    AnimatedContent(
                        targetState = uiState.isSyncing,
                        transitionSpec = { fadeIn() togetherWith fadeOut() },
                        label = "sync_button_content"
                    ) { isSyncing ->
                        if (isSyncing) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                CircularProgressIndicator(
                                    modifier = Modifier.size(20.dp),
                                    color = MaterialTheme.colorScheme.onPrimary,
                                    strokeWidth = 2.dp
                                )
                                Spacer(Modifier.width(10.dp))
                                Text(stringResource(R.string.sync_syncing))
                            }
                        } else {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Icon(Icons.Default.CloudSync, contentDescription = null, modifier = Modifier.size(18.dp))
                                Spacer(Modifier.width(8.dp))
                                Text(stringResource(R.string.sync_now), fontWeight = FontWeight.Bold)
                            }
                        }
                    }
                }

                OutlinedButton(
                    onClick = { viewModel.refresh() },
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(50.dp),
                    shape = MaterialTheme.shapes.medium
                ) {
                    Icon(Icons.Default.Refresh, contentDescription = null, modifier = Modifier.size(18.dp))
                    Spacer(Modifier.width(8.dp))
                    Text(stringResource(R.string.sync_refresh))
                }
            }
        }
    }
}

const val FAILED_UPLOADS_RETRY_TAG = "sync_failed_uploads_retry"
const val SERVER_FREE_SPACE_TAG = "sync_server_free_space"
const val SERVER_STORAGE_FULL_BANNER_TAG = "sync_server_storage_full_banner"
internal const val UPDATE_REQUIRED_BANNER_TAG = "update_required_banner"

/** "Update required" notice; nothing unless the core reports a newer minimum. Blocks nothing. */
@Composable
internal fun UpdateRequiredBanner(requiredVersion: String) {
    if (requiredVersion.isEmpty()) return
    Card(
        modifier = Modifier.fillMaxWidth().testTag(UPDATE_REQUIRED_BANNER_TAG),
        shape = MaterialTheme.shapes.medium,
        colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.tertiaryContainer),
    ) {
        ListItem(
            leadingContent = {
                Icon(
                    Icons.Filled.SystemUpdate,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onTertiaryContainer,
                )
            },
            headlineContent = {
                Text(
                    stringResource(R.string.sync_update_required, requiredVersion),
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onTertiaryContainer,
                )
            },
            colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        )
    }
}

/** The uploads that ran out of retries, with the manual retry. */
@Composable
internal fun FailedUploadsRow(count: Long, retryEnabled: Boolean, onRetry: () -> Unit) {
    ListItem(
        overlineContent = { Text(stringResource(R.string.sync_failed_uploads_label)) },
        trailingContent = {
            TextButton(
                onClick = onRetry,
                enabled = retryEnabled,
                modifier = Modifier.testTag(FAILED_UPLOADS_RETRY_TAG),
            ) { Text(stringResource(R.string.sync_failed_uploads_retry)) }
        },
        colors = ListItemDefaults.colors(containerColor = Color.Transparent),
    ) {
        Text(
            quantityStringResource(
                R.plurals.sync_failed_uploads,
                count.coerceAtMost(Int.MAX_VALUE.toLong()).toInt(),
                count,
            ),
            fontWeight = FontWeight.SemiBold,
            color = MaterialTheme.colorScheme.error,
        )
    }
}

/** "Server: 1.2 TB free", shown while the server's free space is known. */
@Composable
internal fun ServerFreeSpaceRow(storage: ServerStorage) {
    ListItem(
        modifier = Modifier.testTag(SERVER_FREE_SPACE_TAG),
        colors = ListItemDefaults.colors(containerColor = Color.Transparent),
        headlineContent = {
            Text(
                stringResource(R.string.sync_server_free_space, formatFileSize(storage.freeBytes)),
                fontWeight = FontWeight.SemiBold,
            )
        },
    )
}

/** Shown while the server refuses this device because its owner is disabled. */
@Composable
internal fun AccountDisabledBanner() {
    Card(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.medium,
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.errorContainer.copy(alpha = 0.6f)
        )
    ) {
        ListItem(
            headlineContent = {
                Text(
                    stringResource(R.string.sync_account_disabled_title),
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            },
            supportingContent = {
                Text(
                    stringResource(R.string.sync_account_disabled_hint),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            },
            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
        )
    }
}

/** The "uploads paused" banner; nothing unless the core paused uploads. */
@Composable
internal fun ServerStorageBanner(storage: ServerStorage) {
    if (!storage.paused) return
    Card(
        modifier = Modifier.fillMaxWidth().testTag(SERVER_STORAGE_FULL_BANNER_TAG),
        shape = MaterialTheme.shapes.medium,
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.errorContainer.copy(alpha = 0.6f)
        )
    ) {
        ListItem(
            leadingContent = {
                Icon(
                    Icons.Filled.Storage,
                    contentDescription = null,
                    tint = MaterialTheme.colorScheme.onErrorContainer,
                )
            },
            headlineContent = {
                Text(
                    stringResource(R.string.sync_server_storage_full),
                    fontWeight = FontWeight.Bold,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            },
            supportingContent = {
                Text(
                    stringResource(R.string.sync_server_storage_full_hint),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onErrorContainer,
                )
            },
            colors = ListItemDefaults.colors(containerColor = Color.Transparent)
        )
    }
}

@Composable
private fun PulsingConnectionDot(isReachable: Boolean) {
    val infiniteTransition = rememberInfiniteTransition(label = "pulse")
    val scale by infiniteTransition.animateFloat(
        initialValue = 1f,
        targetValue = 1.8f,
        animationSpec = infiniteRepeatable(
            animation = tween(1500, easing = FastOutSlowInEasing),
            repeatMode = RepeatMode.Restart
        ),
        label = "dot_scale"
    )
    val alpha by infiniteTransition.animateFloat(
        initialValue = 0.6f,
        targetValue = 0f,
        animationSpec = infiniteRepeatable(
            animation = tween(1500, easing = FastOutSlowInEasing),
            repeatMode = RepeatMode.Restart
        ),
        label = "dot_alpha"
    )

    val color = if (isReachable) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.error

    Box(contentAlignment = Alignment.Center, modifier = Modifier.size(20.dp)) {
        Surface(
            modifier = Modifier
                .size(10.dp)
                .scale(scale)
                .alpha(alpha),
            shape = CircleShape,
            color = color
        ) {}
        Icon(
            imageVector = if (isReachable) Icons.Default.CloudDone else Icons.Default.CloudOff,
            contentDescription = null,
            tint = color,
            modifier = Modifier.size(16.dp),
        )
    }
}

@Preview(showBackground = true)
@Composable
fun SyncStatusPreview() {
    BranchDamTheme {
        SyncStatusScreen()
    }
}
