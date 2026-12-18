package com.branchdam.mobile.ui.servergallery

import android.text.format.Formatter
import androidx.compose.animation.*
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Cloud
import androidx.compose.material.icons.filled.CloudDone
import androidx.compose.material.icons.filled.CloudQueue
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import coil.compose.AsyncImage
import coil.compose.SubcomposeAsyncImage
import coil.decode.VideoFrameDecoder
import coil.request.ImageRequest
import com.branchdam.mobile.ui.isVideoSide
import com.branchdam.mobile.R
import com.branchdam.mobile.ui.components.ServerThumbnail
import com.branchdam.mobile.OnPaired
import com.branchdam.mobile.rememberIsPaired
import com.branchdam.mobile.ui.components.ConnectionActionPrompt

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ServerGalleryScreen(
    onNavigateToDetail: (String) -> Unit = {},
    onPairDevice: () -> Unit = {},
    modifier: Modifier = Modifier,
    viewModel: ServerGalleryViewModel = viewModel(),
) {
    val paired by rememberIsPaired()
    val uiState by viewModel.uiState.collectAsStateWithLifecycle()
    OnPaired(paired, stale = uiState.loadError != null || (!uiState.isLoading && uiState.items.isEmpty())) { viewModel.refresh() }
    val context = LocalContext.current

    Scaffold(
        topBar = {
            CenterAlignedTopAppBar(
                title = { Text(stringResource(R.string.server_gallery_title)) },
                actions = {
                    IconButton(onClick = { viewModel.refresh() }) {
                        Icon(
                            Icons.Default.Refresh,
                            contentDescription = stringResource(R.string.sync_refresh),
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
                .padding(horizontal = 12.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            if (!paired) {
                ConnectionActionPrompt(
                    message = stringResource(R.string.server_gallery_unpaired),
                    onPairDevice = onPairDevice,
                    paired = false,
                    modifier = Modifier.padding(vertical = 8.dp),
                )
            } else {
                // Header Summary Card
                val formattedBytes = Formatter.formatShortFileSize(context, uiState.totalBytes)
                val formattedCount = java.text.NumberFormat.getIntegerInstance().format(uiState.totalCount)
                ElevatedCard(
                    modifier = Modifier.fillMaxWidth(),
                    shape = MaterialTheme.shapes.medium,
                    colors = CardDefaults.elevatedCardColors(
                        containerColor = MaterialTheme.colorScheme.surfaceContainerHigh
                    ),
                ) {
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(16.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(16.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.CloudQueue,
                            contentDescription = null,
                            tint = MaterialTheme.colorScheme.primary,
                            modifier = Modifier.size(36.dp),
                        )
                        Column {
                            Text(
                                text = if (uiState.truncated) {
                                    stringResource(
                                        R.string.server_gallery_summary_truncated_fmt,
                                        formattedCount,
                                        formattedBytes
                                    )
                                } else {
                                    stringResource(
                                        R.string.server_gallery_summary_fmt,
                                        uiState.totalCount,
                                        formattedBytes
                                    )
                                },
                                style = MaterialTheme.typography.titleMedium,
                                fontWeight = FontWeight.Bold,
                            )
                            Text(
                                text = stringResource(R.string.server_gallery_title),
                                style = MaterialTheme.typography.bodySmall,
                                color = MaterialTheme.colorScheme.onSurfaceVariant,
                            )
                        }
                    }
                }

                if (uiState.truncated) {
                    Text(
                        text = stringResource(R.string.server_gallery_truncated_notice, formattedCount),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }

                // Filter Chips
                Row(
                    modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    FilterChip(
                        selected = uiState.filter == ServerGalleryFilter.ALL,
                        onClick = { viewModel.setFilter(ServerGalleryFilter.ALL) },
                        label = { Text(stringResource(R.string.server_gallery_filter_all)) },
                    )
                    FilterChip(
                        selected = uiState.filter == ServerGalleryFilter.OFFLOADED_ONLY,
                        onClick = { viewModel.setFilter(ServerGalleryFilter.OFFLOADED_ONLY) },
                        label = { Text(stringResource(R.string.server_gallery_filter_offloaded)) },
                        leadingIcon = {
                            Icon(
                                Icons.Default.Cloud,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp)
                            )
                        },
                    )
                    FilterChip(
                        selected = uiState.filter == ServerGalleryFilter.ON_DEVICE_ONLY,
                        onClick = { viewModel.setFilter(ServerGalleryFilter.ON_DEVICE_ONLY) },
                        label = { Text(stringResource(R.string.server_gallery_filter_on_device)) },
                        leadingIcon = {
                            Icon(
                                Icons.Default.CloudDone,
                                contentDescription = null,
                                modifier = Modifier.size(16.dp)
                            )
                        },
                    )
                    FilterChip(
                        selected = uiState.filter == ServerGalleryFilter.SERVER_ONLY,
                        onClick = { viewModel.setFilter(ServerGalleryFilter.SERVER_ONLY) },
                        label = { Text(stringResource(R.string.server_gallery_filter_server_only)) },
                    )
                }

                // Search TextField
                OutlinedTextField(
                    value = uiState.searchQuery,
                    onValueChange = viewModel::setSearchQuery,
                    placeholder = { Text(stringResource(R.string.server_gallery_search_placeholder)) },
                    leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
                    trailingIcon = {
                        if (uiState.searchQuery.isNotEmpty()) {
                            IconButton(onClick = { viewModel.setSearchQuery("") }) {
                                Icon(Icons.Default.Close, contentDescription = null)
                            }
                        }
                    },
                    singleLine = true,
                    shape = MaterialTheme.shapes.medium,
                    modifier = Modifier.fillMaxWidth(),
                )

                if (uiState.loadError != null) {
                    Card(
                        colors = CardDefaults.cardColors(
                            containerColor = MaterialTheme.colorScheme.errorContainer
                        ),
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        Column {
                            Row(
                                modifier = Modifier.padding(16.dp),
                                horizontalArrangement = Arrangement.spacedBy(12.dp),
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Icon(Icons.Default.Warning, contentDescription = null, tint = MaterialTheme.colorScheme.error)
                                Text(
                                    text = uiState.loadError ?: "",
                                    color = MaterialTheme.colorScheme.onErrorContainer,
                                    style = MaterialTheme.typography.bodyMedium,
                                )
                            }
                            if (uiState.needsRepair) {
                                FilledTonalButton(
                                    onClick = onPairDevice,
                                    modifier = Modifier.padding(start = 16.dp, end = 16.dp, bottom = 12.dp).fillMaxWidth(),
                                ) { Text(stringResource(R.string.repair_notification_title)) }
                            }
                        }
                    }
                }

                // Grid or Empty State
                if (uiState.isLoading) {
                    Box(
                        modifier = Modifier.fillMaxSize(),
                        contentAlignment = Alignment.Center,
                    ) {
                        CircularProgressIndicator()
                    }
                } else if (uiState.filteredItems.isEmpty()) {
                    Box(
                        modifier = Modifier.fillMaxSize(),
                        contentAlignment = Alignment.Center,
                    ) {
                        Text(
                            text = stringResource(R.string.server_gallery_empty),
                            style = MaterialTheme.typography.bodyLarge,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                } else {
                    LazyVerticalGrid(
                        columns = GridCells.Adaptive(minSize = 110.dp),
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        verticalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier.fillMaxSize(),
                    ) {
                        items(uiState.filteredItems, key = { "${it.nodeUuid}_${it.localId}_${it.blake3Hash}" }) { item ->
                            ServerAssetGridCard(
                                item = item,
                                onClick = { onNavigateToDetail(item.nodeUuid.ifEmpty { item.localId.ifEmpty { item.blake3Hash } }) },
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun ServerAssetGridCard(
    item: ServerAssetItem,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Card(
        modifier = modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(8.dp))
            .clickable(onClick = onClick),
        colors = CardDefaults.cardColors(
            containerColor = MaterialTheme.colorScheme.surfaceContainer
        ),
    ) {
        Box(modifier = Modifier.fillMaxSize()) {
            ServerAssetPreview(item)

            // Badge overlay
            Surface(
                color = MaterialTheme.colorScheme.surface.copy(alpha = 0.85f),
                shape = RoundedCornerShape(topStart = 4.dp, bottomEnd = 4.dp),
                modifier = Modifier.align(Alignment.TopStart),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 4.dp, vertical = 2.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(2.dp),
                ) {
                    Icon(
                        imageVector = storageStatus(item).icon,
                        contentDescription = null,
                        tint = storageStatus(item).tint(),
                        modifier = Modifier.size(14.dp),
                    )
                }
            }
        }
    }
}

/**
 * The grid picture for [item]. A file on this phone loads from its MediaStore
 * URI (a video through [VideoFrameDecoder], which Coil's default decoders lack).
 * If that load fails, or the phone has no copy, the server's thumbnail stands
 * in; with neither, the cloud placeholder stays.
 */
@Composable
internal fun ServerAssetPreview(
    item: ServerAssetItem,
    contentScale: ContentScale = ContentScale.Crop,
    maxSidePx: Int? = 300,
) {
    val context = LocalContext.current
    var localFailed by remember(item.contentUri) { mutableStateOf(false) }
    val local = item.contentUri.takeIf { !localFailed }
    if (local != null) {
        val request = remember(local, item.filename, item.mimeType, maxSidePx) {
            val builder = ImageRequest.Builder(context)
                .data(local)
                .crossfade(true)
            if (maxSidePx != null) builder.size(maxSidePx, maxSidePx)
            if (isVideoSide(item.filename, item.mimeType)) {
                builder.decoderFactory(VideoFrameDecoder.Factory())
            }
            builder.build()
        }
        // Plain AsyncImage: no SubcomposeLayout per grid cell.
        AsyncImage(
            model = request,
            contentDescription = item.filename,
            contentScale = contentScale,
            modifier = Modifier.fillMaxSize(),
            onError = { localFailed = true },
        )
        return
    }
    if (item.nodeUuid.isNotBlank()) {
        SubcomposeAsyncImage(
            model = ImageRequest.Builder(context)
                .data(ServerThumbnail(item.nodeUuid))
                .crossfade(true)
                .build(),
            contentDescription = item.filename,
            contentScale = contentScale,
            modifier = Modifier.fillMaxSize(),
            loading = { ServerAssetPlaceholder(item) },
            error = { ServerAssetPlaceholder(item) },
        )
    } else {
        ServerAssetPlaceholder(item)
    }
}

/** The cloud icon and file name shown while a thumbnail loads or when none exists. */
@Composable
private fun ServerAssetPlaceholder(item: ServerAssetItem) {
    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(MaterialTheme.colorScheme.surfaceContainerHigh),
        contentAlignment = Alignment.Center,
    ) {
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Cloud,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.primary,
                modifier = Modifier.size(32.dp),
            )
            Text(
                text = item.filename,
                style = MaterialTheme.typography.labelSmall,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.padding(horizontal = 4.dp),
            )
        }
    }
}
