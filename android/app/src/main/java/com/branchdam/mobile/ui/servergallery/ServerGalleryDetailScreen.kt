package com.branchdam.mobile.ui.servergallery

import android.text.format.Formatter
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material3.*
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import coil.compose.SubcomposeAsyncImage
import coil.request.ImageRequest
import com.branchdam.mobile.R
import com.branchdam.mobile.servergallery.ServerAssetSaver
import com.branchdam.mobile.servergallery.formatCamera
import com.branchdam.mobile.servergallery.formatCapturedAt
import com.branchdam.mobile.servergallery.formatDimensions
import com.branchdam.mobile.servergallery.formatDuration
import com.branchdam.mobile.servergallery.formatMegapixels
import com.branchdam.mobile.ui.components.ServerThumbnail
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ServerGalleryDetailScreen(
    nodeUuid: String,
    onNavigateBack: () -> Unit,
    modifier: Modifier = Modifier,
    viewModel: ServerGalleryViewModel = viewModel(),
) {
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    val item = uiState.items.find { it.nodeUuid == nodeUuid || it.blake3Hash == nodeUuid || it.localId == nodeUuid }
        ?: uiState.filteredItems.find { it.nodeUuid == nodeUuid || it.blake3Hash == nodeUuid || it.localId == nodeUuid }
    val context = LocalContext.current

    // Load the camera/dimensions/tags once the list resolved the asset's UUID;
    // leaving the screen cancels the load.
    // Only a real UUID is requested: a local-only row has an empty nodeUuid and
    // the view model maps a missing one to the blake3 hash.
    val detailUuid = item?.nodeUuid?.takeIf { detailUuidPattern.matches(it) }
    LaunchedEffect(detailUuid) {
        if (detailUuid != null) viewModel.loadDetail(detailUuid)
    }
    DisposableEffect(Unit) {
        onDispose { viewModel.cancelDetail() }
    }

    val saveState = uiState.save
    if (saveState is SaveToPhoneState.ConfirmMetered && saveState.nodeUuid == item?.nodeUuid) {
        AlertDialog(
            onDismissRequest = viewModel::dismissSave,
            title = { Text(stringResource(R.string.server_gallery_save_metered_title)) },
            text = {
                Text(
                    stringResource(
                        R.string.server_gallery_save_metered_message,
                        Formatter.formatShortFileSize(context, saveState.bytes),
                    ),
                )
            },
            confirmButton = {
                TextButton(onClick = viewModel::confirmSave) {
                    Text(stringResource(R.string.server_gallery_save_metered_confirm))
                }
            },
            dismissButton = {
                TextButton(onClick = viewModel::dismissSave) { Text(stringResource(R.string.common_cancel)) }
            },
        )
    }

    Scaffold(
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text(item?.filename ?: stringResource(R.string.server_gallery_detail_title)) },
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
        if (uiState.isLoading) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding),
                contentAlignment = Alignment.Center,
            ) {
                CircularProgressIndicator()
            }
        } else if (item == null) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = stringResource(R.string.server_gallery_empty),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        } else {
            Column(
                modifier = Modifier
                    .fillMaxSize()
                    .padding(padding)
                    .verticalScroll(rememberScrollState())
                    .padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                // Image preview or Cloud placeholder
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(280.dp)
                        .background(MaterialTheme.colorScheme.surfaceContainerHigh, shape = MaterialTheme.shapes.medium),
                    contentAlignment = Alignment.Center,
                ) {
                    val model = thumbnailModel(item)
                    if (model != null) {
                        SubcomposeAsyncImage(
                            model = ImageRequest.Builder(context)
                                .data(model)
                                .crossfade(true)
                                .build(),
                            contentDescription = item.filename,
                            contentScale = ContentScale.Fit,
                            modifier = Modifier.fillMaxSize(),
                            loading = { if (model is ServerThumbnail) ServerDetailPlaceholder(item) },
                            error = { ServerDetailPlaceholder(item) },
                        )
                    } else {
                        ServerDetailPlaceholder(item)
                    }
                }

                // Metadata Card
                ElevatedCard(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.medium,
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(16.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        Text(
                            text = stringResource(R.string.server_gallery_detail_title),
                            style = MaterialTheme.typography.titleSmall,
                            color = MaterialTheme.colorScheme.primary,
                            fontWeight = FontWeight.Bold,
                        )
                        HorizontalDivider()

                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_node_uuid),
                            value = item.nodeUuid.ifEmpty { "—" },
                            isMonospace = true,
                        )

                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_blake3),
                            value = item.blake3Hash.ifEmpty { "—" },
                            isMonospace = true,
                        )

                        val formattedSize = Formatter.formatShortFileSize(context, item.sizeBytes)
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_size),
                            value = formattedSize,
                        )

                        val capturedDate = if (item.capturedAtUnix > 0) {
                            SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.getDefault()).format(Date(item.capturedAtUnix * 1000L))
                        } else {
                            "—"
                        }
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_captured),
                            value = capturedDate,
                        )

                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_type),
                            value = item.mimeType.ifEmpty { "—" },
                        )
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_verified),
                            value = stringResource(
                                if (item.verified) R.string.server_gallery_detail_yes else R.string.server_gallery_detail_no,
                            ),
                        )
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_tier),
                            value = item.tier.ifEmpty { "—" },
                        )
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_lifecycle),
                            value = item.lifecycleState.ifEmpty { "—" },
                        )

                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Text(
                                text = stringResource(R.string.server_gallery_detail_offloaded),
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                            ) {
                                Icon(
                                    imageVector = storageStatus(item).icon,
                                    contentDescription = null,
                                    tint = storageStatus(item).tint(),
                                    modifier = Modifier.size(16.dp),
                                )
                                Text(
                                    text = stringResource(storageStatus(item).labelRes),
                                    style = MaterialTheme.typography.bodyMedium,
                                    fontWeight = FontWeight.Medium,
                                )
                            }
                        }
                    }
                }

                if (ServerAssetSaver.isSupported() &&
                    (storageStatus(item) == StorageStatus.SERVER_ONLY || storageStatus(item) == StorageStatus.CLOUD_ONLY)
                ) {
                    SaveToPhoneSection(
                        item = item,
                        state = uiState.save,
                        onSave = { viewModel.requestSave(item) },
                        onCancel = viewModel::cancelSave,
                    )
                }

                // The view model is shared across detail entries, so a state
                // for another asset must not render here.
                val detailForThisAsset = detailStateForAsset(uiState.detail, detailUuid)
                if (detailForThisAsset != null) DetailsCard(detailForThisAsset)
            }
        }
    }
}

/** The "Save to phone" button, or its progress and Cancel while the download runs. */
@Composable
private fun SaveToPhoneSection(
    item: ServerAssetItem,
    state: SaveToPhoneState,
    onSave: () -> Unit,
    onCancel: () -> Unit,
) {
    val context = LocalContext.current
    Column(verticalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
        when {
            state is SaveToPhoneState.Downloading && state.nodeUuid == item.nodeUuid -> {
                if (state.total > 0L) {
                    LinearProgressIndicator(
                        progress = { (state.bytes.toFloat() / state.total).coerceIn(0f, 1f) },
                        modifier = Modifier.fillMaxWidth(),
                    )
                } else {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                }
                Text(
                    text = stringResource(
                        R.string.server_gallery_save_progress,
                        Formatter.formatShortFileSize(context, state.bytes),
                        Formatter.formatShortFileSize(context, if (state.total > 0L) state.total else item.sizeBytes),
                    ),
                    style = MaterialTheme.typography.bodySmall,
                )
                OutlinedButton(onClick = onCancel, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.common_cancel))
                }
            }
            else -> {
                if (state is SaveToPhoneState.Failed && state.nodeUuid == item.nodeUuid) {
                    Text(
                        text = state.message,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
                Button(onClick = onSave, modifier = Modifier.fillMaxWidth()) {
                    Text(stringResource(R.string.server_gallery_save_to_phone))
                }
            }
        }
    }
}

private val detailUuidPattern =
    Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")

/**
 * The view model is shared across detail entries, so only a state for the
 * opened asset renders: null for no real UUID, Idle, or another asset's state.
 */
internal fun detailStateForAsset(state: ServerAssetDetailState, detailUuid: String?): ServerAssetDetailState? {
    if (detailUuid == null) return null
    return when (state) {
        is ServerAssetDetailState.Idle -> null
        is ServerAssetDetailState.Loading -> state.takeIf { it.nodeUuid == detailUuid }
        is ServerAssetDetailState.Loaded -> state.takeIf { it.nodeUuid == detailUuid }
        is ServerAssetDetailState.Failed -> state.takeIf { it.nodeUuid == detailUuid }
    }
}

/** The "Details" section: a placeholder while loading (Idle never reaches it), a note when the detail is unavailable. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun DetailsCard(state: ServerAssetDetailState) {
    ElevatedCard(
        modifier = Modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.medium,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Text(
                text = stringResource(R.string.server_gallery_detail_section),
                style = MaterialTheme.typography.titleSmall,
                color = MaterialTheme.colorScheme.primary,
                fontWeight = FontWeight.Bold,
            )
            HorizontalDivider()
            when (state) {
                is ServerAssetDetailState.Idle, is ServerAssetDetailState.Loading -> {
                    LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
                }
                is ServerAssetDetailState.Failed -> {
                    Text(
                        text = state.message,
                        style = MaterialTheme.typography.bodyMedium,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                is ServerAssetDetailState.Loaded -> {
                    val d = state.detail
                    formatCapturedAt(d.capturedAt)?.let { at ->
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_captured_at),
                            value = if (d.captureTimeSource.isNotEmpty()) {
                                stringResource(R.string.server_gallery_detail_capture_source_fmt, at, d.captureTimeSource)
                            } else {
                                at
                            },
                        )
                    }
                    formatCamera(d.cameraMake, d.cameraModel)?.let {
                        MetadataRow(label = stringResource(R.string.server_gallery_detail_camera), value = it)
                    }
                    if (d.lensModel.isNotEmpty()) {
                        MetadataRow(label = stringResource(R.string.server_gallery_detail_lens), value = d.lensModel)
                    }
                    formatDimensions(d.width, d.height)?.let { dims ->
                        val mp = formatMegapixels(d.width, d.height)
                        MetadataRow(
                            label = stringResource(R.string.server_gallery_detail_dimensions),
                            value = if (mp != null) stringResource(R.string.server_gallery_detail_dimensions_fmt, dims, mp) else dims,
                        )
                    }
                    formatDuration(d.durationMs)?.let {
                        MetadataRow(label = stringResource(R.string.server_gallery_detail_duration), value = it)
                    }
                    if (d.tags.isNotEmpty()) {
                        Text(
                            text = stringResource(R.string.server_gallery_detail_tags),
                            style = MaterialTheme.typography.labelMedium,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                        FlowRow(
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            d.tags.forEach { tag -> SuggestionChip(onClick = {}, label = { Text(tag) }) }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun MetadataRow(
    label: String,
    value: String,
    isMonospace: Boolean = false,
) {
    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
        Text(
            text = label,
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text(
            text = value,
            style = if (isMonospace) MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace) else MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
        )
    }
}

/** The cloud icon and file name shown while a thumbnail loads or when none exists. */
@Composable
private fun ServerDetailPlaceholder(item: ServerAssetItem) {
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(
            imageVector = Icons.Default.Cloud,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
            modifier = Modifier.size(64.dp),
        )
        Text(
            text = item.filename,
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.Bold,
        )
    }
}
