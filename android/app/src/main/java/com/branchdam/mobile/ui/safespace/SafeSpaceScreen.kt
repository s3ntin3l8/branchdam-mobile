package com.branchdam.mobile.ui.safespace

import androidx.compose.animation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.clickable
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalLocale
import coil.compose.AsyncImage
import android.text.format.Formatter
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.ui.text.input.KeyboardType
import com.branchdam.mobile.triage.FreeUpKind
import com.branchdam.mobile.triage.FreeUpTarget
import com.branchdam.mobile.triage.formatDuration
import com.branchdam.mobile.triage.NotYetSafeReason
import com.branchdam.mobile.triage.SafeSpaceGroup
import com.branchdam.mobile.ui.buildAuditImageRequest
import java.time.Month
import java.time.format.TextStyle
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.CleaningServices
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import com.branchdam.mobile.R
import com.branchdam.mobile.rememberIsPaired
import com.branchdam.mobile.ui.components.ConnectionActionPrompt
import com.branchdam.mobile.ui.components.MediaDeleteConsentEffect
import com.branchdam.mobile.ui.components.maybeShowManageMediaHint
import com.branchdam.mobile.ui.components.quantityStringResource
import com.branchdam.mobile.ui.theme.BranchDamTheme

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SafeSpaceScreen(
    onNavigateBack: () -> Unit,
    onPairDevice: () -> Unit = {},
    modifier: Modifier = Modifier,
    viewModel: SafeSpaceViewModel = viewModel(),
) {
    val paired by rememberIsPaired()
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val pendingDeleteConsent by viewModel.pendingDeleteConsent.collectAsStateWithLifecycle()

    val context = LocalContext.current
    val snackbarHostState = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()

    // API 29+: MediaStore only deletes camera-roll items this app did not
    // create after the user confirms in a system dialog.
    MediaDeleteConsentEffect(
        pending = pendingDeleteConsent,
        onLaunched = viewModel::onDeleteConsentLaunched,
        onResult = { approved ->
            viewModel.onDeleteConsentResult(approved)
            maybeShowManageMediaHint(
                context = context,
                snackbarHostState = snackbarHostState,
                scope = scope,
                approved = approved,
            )
        },
    )

    val reclaimableMb = uiState.reclaimableBytes / (1024L * 1024L)

    Scaffold(
        snackbarHost = { SnackbarHost(snackbarHostState) },
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text(stringResource(R.string.safespace_title)) },
                navigationIcon = {
                    IconButton(onClick = onNavigateBack) {
                        Icon(
                            Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = stringResource(R.string.common_back),
                        )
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
                .padding(12.dp),
            verticalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(
                modifier = Modifier
                    .weight(1f)
                    .verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                // Storage Gauge Card
                ElevatedCard(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.medium,
                    colors = CardDefaults.elevatedCardColors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh
                    )
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(24.dp),
                        horizontalAlignment = Alignment.CenterHorizontally
                    ) {
                        Text(
                            text = stringResource(R.string.safespace_megabytes, reclaimableMb),
                            style = MaterialTheme.typography.displayMedium,
                            fontWeight = FontWeight.ExtraBold,
                            color = MaterialTheme.colorScheme.primary
                        )
                        Spacer(Modifier.height(6.dp))
                        Text(
                            text = if (uiState.isLoading) {
                                stringResource(R.string.safespace_checking)
                            } else {
                                quantityStringResource(R.plurals.safespace_verified_ready, uiState.verifiedCount, uiState.verifiedCount)
                            },
                            style = MaterialTheme.typography.titleMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant
                        )
                        if (!uiState.isLoading && uiState.notYetVerifiedCount > 0) {
                            Spacer(Modifier.height(4.dp))
                            Text(
                                text = quantityStringResource(R.plurals.safespace_not_yet_verified, uiState.notYetVerifiedCount, uiState.notYetVerifiedCount),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant
                            )
                        }
                    }
                }

                if (!uiState.isLoading && uiState.groups.isNotEmpty()) {
                    FreeUpModePicker(uiState, viewModel)
                }

                if (!uiState.isLoading && uiState.groups.isNotEmpty() && uiState.kind != FreeUpKind.EVERYTHING) {
                    FreeUpPreviewCard(uiState)
                }

                if (!uiState.isLoading && uiState.groups.isNotEmpty() && uiState.kind == FreeUpKind.EVERYTHING) {
                    Text(
                        text = stringResource(R.string.safespace_will_free),
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Bold,
                    )
                    uiState.groups.forEach { group ->
                        SafeSpaceGroupCard(
                            group = group,
                            selected = group.key in uiState.selectedKeys,
                            enabled = !uiState.isReclaiming,
                            onToggle = { viewModel.toggleGroup(group.key) },
                        )
                    }
                }

                if (!uiState.isLoading && uiState.notYetSafe.isNotEmpty()) {
                    Text(
                        text = stringResource(R.string.safespace_not_yet_safe_title),
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Bold,
                    )
                    uiState.notYetSafe.forEach { (reason, count) ->
                        Column {
                            Text(
                                text = "$count × " + stringResource(notYetSafeLabel(reason)),
                                style = MaterialTheme.typography.bodyMedium,
                            )
                        }
                    }
                }

                uiState.loadError?.let { error ->
                    Surface(
                        color = MaterialTheme.colorScheme.errorContainer,
                        shape = MaterialTheme.shapes.medium,
                        modifier = Modifier.fillMaxWidth()
                    ) {
                        ConnectionActionPrompt(
                            message = error,
                            onPairDevice = onPairDevice,
                            paired = paired,
                            outlined = true,
                            textColor = MaterialTheme.colorScheme.onErrorContainer,
                            modifier = Modifier.padding(14.dp),
                        )
                    }
                }

                AnimatedContent(
                    targetState = uiState.isReclaiming,
                    transitionSpec = { fadeIn() togetherWith fadeOut() },
                    label = "reclaim_status"
                ) { isReclaiming ->
                    if (isReclaiming) {
                        Column(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalAlignment = Alignment.CenterHorizontally,
                            verticalArrangement = Arrangement.spacedBy(8.dp)
                        ) {
                            LinearProgressIndicator(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .height(6.dp),
                                strokeCap = androidx.compose.ui.graphics.StrokeCap.Round
                            )
                            Text(
                                text = stringResource(R.string.safespace_optimizing),
                                style = MaterialTheme.typography.labelLarge,
                                color = MaterialTheme.colorScheme.primary
                            )
                        }
                    } else {
                        uiState.reclaimMessage?.let { msg ->
                            Surface(
                                color = MaterialTheme.colorScheme.secondaryContainer,
                                shape = MaterialTheme.shapes.medium,
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                Text(
                                    text = msg,
                                    modifier = Modifier.padding(14.dp),
                                    style = MaterialTheme.typography.bodyMedium,
                                    color = MaterialTheme.colorScheme.onSecondaryContainer,
                                )
                            }
                        }
                    }
                }
            }

            // Bottom Fixed Action Button
            Button(
                onClick = { viewModel.reclaim() },
                enabled = uiState.preview.count > 0 && !uiState.isReclaiming && !uiState.isLoading,
                modifier = Modifier
                    .fillMaxWidth()
                    .height(50.dp),
                shape = MaterialTheme.shapes.medium
            ) {
                Icon(Icons.Default.CleaningServices, contentDescription = null, modifier = Modifier.size(18.dp))
                Spacer(Modifier.width(8.dp))
                Text(
                    text = stringResource(R.string.safespace_free_up, reclaimableMb),
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold
                )
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun FreeUpModePicker(state: SafeSpaceUiState, viewModel: SafeSpaceViewModel) {
    val enabled = !state.isReclaiming
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        Text(
            text = stringResource(R.string.safespace_mode_title),
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.Bold,
        )
        FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            listOf(
                FreeUpKind.EVERYTHING to R.string.safespace_mode_everything,
                FreeUpKind.OLDEST to R.string.safespace_mode_oldest,
                FreeUpKind.LARGEST_VIDEOS to R.string.safespace_mode_largest_videos,
                FreeUpKind.RAW_PAIRS to R.string.safespace_mode_raw_pairs,
            ).forEach { (kind, label) ->
                FilterChip(
                    selected = state.kind == kind,
                    enabled = enabled,
                    onClick = { viewModel.setKind(kind) },
                    label = { Text(stringResource(label)) },
                )
            }
        }
        val targets = when (state.kind) {
            FreeUpKind.OLDEST -> listOf(
                FreeUpTarget.GIGABYTES to R.string.safespace_target_gb,
                FreeUpTarget.MONTHS to R.string.safespace_target_months,
            )
            FreeUpKind.LARGEST_VIDEOS -> listOf(
                FreeUpTarget.GIGABYTES to R.string.safespace_target_gb,
                FreeUpTarget.COUNT to R.string.safespace_target_count,
            )
            else -> emptyList()
        }
        if (targets.isNotEmpty()) {
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                targets.forEach { (target, label) ->
                    FilterChip(
                        selected = state.target == target,
                        enabled = enabled,
                        onClick = { viewModel.setTarget(target) },
                        label = { Text(stringResource(label)) },
                    )
                }
            }
            OutlinedTextField(
                value = state.amount,
                onValueChange = viewModel::setAmount,
                enabled = enabled,
                singleLine = true,
                label = {
                    Text(
                        stringResource(
                            when (state.target) {
                                FreeUpTarget.GIGABYTES -> R.string.safespace_amount_gb
                                FreeUpTarget.MONTHS -> R.string.safespace_amount_months
                                FreeUpTarget.COUNT -> R.string.safespace_amount_count
                            },
                        ),
                    )
                },
                keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Decimal),
                modifier = Modifier.fillMaxWidth(),
            )
        }
        if (state.kind == FreeUpKind.RAW_PAIRS) {
            Text(
                text = stringResource(R.string.safespace_raw_pairs_hint),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

/** Count, size and date range of what the mode picked; for videos, each one with size, duration and date. */
@Composable
private fun FreeUpPreviewCard(state: SafeSpaceUiState) {
    val context = LocalContext.current
    val preview = state.preview
    val dateFormat = remember { java.text.DateFormat.getDateInstance(java.text.DateFormat.MEDIUM) }
    fun date(millis: Long) = dateFormat.format(java.util.Date(millis))
    ElevatedCard(modifier = Modifier.fillMaxWidth(), shape = MaterialTheme.shapes.medium) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text(
                text = stringResource(R.string.safespace_preview_title),
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.Bold,
            )
            if (preview.count == 0) {
                Text(stringResource(R.string.safespace_preview_nothing), style = MaterialTheme.typography.bodyMedium)
            } else {
                Text(
                    text = stringResource(
                        R.string.safespace_preview_summary,
                        preview.count,
                        Formatter.formatShortFileSize(context, preview.bytes),
                    ),
                    style = MaterialTheme.typography.bodyMedium,
                )
                val oldest = preview.oldestMillis
                val newest = preview.newestMillis
                if (oldest != null && newest != null) {
                    Text(
                        text = stringResource(R.string.safespace_preview_range, date(oldest), date(newest)),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                if (state.kind == FreeUpKind.LARGEST_VIDEOS) {
                    preview.items.take(50).forEach { video ->
                        Text(
                            text = stringResource(
                                R.string.safespace_preview_video_row,
                                video.displayName,
                                Formatter.formatShortFileSize(context, video.sizeBytes),
                                formatDuration(video.durationMillis),
                                if (video.sortDateMillis > 0L) date(video.sortDateMillis) else "",
                            ),
                            style = MaterialTheme.typography.bodySmall,
                        )
                    }
                }
            }
        }
    }
}

private fun notYetSafeLabel(reason: NotYetSafeReason): Int = when (reason) {
    NotYetSafeReason.NOT_VERIFIED -> R.string.safespace_reason_not_verified
    NotYetSafeReason.NOT_ARCHIVE_COPY -> R.string.safespace_reason_not_archive_copy
    NotYetSafeReason.TRASHED_ON_SERVER -> R.string.safespace_reason_trashed
    NotYetSafeReason.CHANGED_ON_PHONE -> R.string.safespace_reason_changed
    NotYetSafeReason.OTHER -> R.string.safespace_reason_other
}

@Composable
private fun SafeSpaceGroupCard(
    group: SafeSpaceGroup,
    selected: Boolean,
    enabled: Boolean,
    onToggle: () -> Unit,
) {
    val context = LocalContext.current
    val title = if (group.isUndated) {
        stringResource(R.string.safespace_group_unknown_date)
    } else {
        Month.of(group.month).getDisplayName(TextStyle.FULL, LocalLocale.current.platformLocale) + " " + group.year
    }
    val types = listOfNotNull(
        group.photoCount.takeIf { it > 0 }?.let { quantityStringResource(R.plurals.safespace_group_photos, it, it) },
        group.videoCount.takeIf { it > 0 }?.let { quantityStringResource(R.plurals.safespace_group_videos, it, it) },
    ).joinToString(", ")
    val sizeMb = group.bytes / (1024L * 1024L)
    val sizeText = if (sizeMb == 0L && group.bytes > 0L) {
        stringResource(R.string.safespace_under_one_megabyte)
    } else {
        stringResource(R.string.safespace_megabytes, sizeMb)
    }
    ElevatedCard(
        modifier = Modifier
            .fillMaxWidth()
            .clickable(enabled = enabled, onClick = onToggle),
        shape = MaterialTheme.shapes.medium,
    ) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(checked = selected, onCheckedChange = { onToggle() }, enabled = enabled)
                Column(Modifier.weight(1f)) {
                    Text(title, style = MaterialTheme.typography.titleSmall, fontWeight = FontWeight.Bold)
                    Text(
                        text = stringResource(
                            R.string.safespace_group_summary,
                            types,
                            sizeText,
                        ),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            LazyRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                items(group.items.take(6), key = { it.contentUri }) { item ->
                    AsyncImage(
                        model = remember(item.contentUri) {
                            buildAuditImageRequest(context, item.contentUri, item.displayName, item.mimeType)
                        },
                        contentDescription = null,
                        contentScale = ContentScale.Crop,
                        modifier = Modifier
                            .size(56.dp)
                            .clip(RoundedCornerShape(6.dp)),
                    )
                }
            }
        }
    }
}

@Preview(showBackground = true)
@Composable
fun SafeSpacePreview() {
    BranchDamTheme {
        SafeSpaceScreen(onNavigateBack = {})
    }
}
