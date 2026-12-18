package com.branchdam.mobile.ui.gallery

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.branchdam.mobile.R

/**
 * Gallery filters: multi-select folder and media-type chips. The sheet
 * stays open while the user toggles chips; an empty selection in a
 * section means "all".
 */
@OptIn(ExperimentalMaterial3Api::class, ExperimentalLayoutApi::class)
@Composable
fun GalleryFilterSheet(
    availableFolders: List<String>,
    selectedFolders: Set<String>,
    selectedMediaTypes: Set<GalleryMediaType>,
    selectedStatuses: Set<GalleryBackupStatus>,
    favoritesSupported: Boolean,
    favoritesOnly: Boolean,
    pairsOnly: Boolean,
    onToggleFolder: (String) -> Unit,
    onToggleMediaType: (GalleryMediaType) -> Unit,
    onToggleStatus: (GalleryBackupStatus) -> Unit,
    onToggleFavorites: () -> Unit,
    onTogglePairs: () -> Unit,
    onClear: () -> Unit,
    onDismiss: () -> Unit,
) {
    ModalBottomSheet(onDismissRequest = onDismiss) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 16.dp)
                .padding(bottom = 24.dp),
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    stringResource(R.string.gallery_filter_media),
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.Bold,
                )
                TextButton(
                    onClick = onClear,
                    enabled = selectedFolders.isNotEmpty() || selectedMediaTypes.isNotEmpty() ||
                        selectedStatuses.isNotEmpty() || favoritesOnly || pairsOnly,
                ) {
                    Text(stringResource(R.string.gallery_filter_clear))
                }
            }

            SectionTitle(stringResource(R.string.gallery_filter_folders_section))
            // Chips for selected folders that are not (yet) in the list
            // stay visible so they can still be switched off.
            val folders = (availableFolders + selectedFolders.filter { sel -> availableFolders.none { it.equals(sel, ignoreCase = true) } })
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                folders.forEach { folder ->
                    FilterChip(
                        selected = selectedFolders.any { it.equals(folder, ignoreCase = true) },
                        onClick = { onToggleFolder(selectedFolders.firstOrNull { it.equals(folder, ignoreCase = true) } ?: folder) },
                        label = { Text(folder) },
                    )
                }
            }

            Spacer(Modifier.height(16.dp))
            SectionTitle(stringResource(R.string.gallery_filter_media_type))
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GalleryMediaType.entries.forEach { type ->
                    FilterChip(
                        selected = type in selectedMediaTypes,
                        onClick = { onToggleMediaType(type) },
                        label = { Text(stringResource(type.labelRes)) },
                    )
                }
            }

            Spacer(Modifier.height(16.dp))
            SectionTitle(stringResource(R.string.gallery_filter_status_section))
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                GalleryBackupStatus.entries.forEach { status ->
                    FilterChip(
                        selected = status in selectedStatuses,
                        onClick = { onToggleStatus(status) },
                        label = { Text(stringResource(status.labelRes)) },
                    )
                }
            }

            Spacer(Modifier.height(16.dp))
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (favoritesSupported) {
                    FilterChip(
                        selected = favoritesOnly,
                        onClick = onToggleFavorites,
                        label = { Text(stringResource(R.string.gallery_filter_favorites_only)) },
                    )
                }
                FilterChip(
                    selected = pairsOnly,
                    onClick = onTogglePairs,
                    label = { Text(stringResource(R.string.gallery_filter_pairs_only)) },
                )
            }
        }
    }
}

@Composable
private fun SectionTitle(text: String) {
    Text(
        text,
        style = MaterialTheme.typography.labelLarge,
        fontWeight = FontWeight.Bold,
        color = MaterialTheme.colorScheme.primary,
        modifier = Modifier.padding(top = 8.dp, bottom = 8.dp),
    )
}
