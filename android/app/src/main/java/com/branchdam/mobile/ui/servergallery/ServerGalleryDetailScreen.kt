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
