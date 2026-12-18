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
import androidx.compose.material3.DatePickerDialog
import androidx.compose.material3.DateRangePicker
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.rememberDateRangePickerState
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.branchdam.mobile.R
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle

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
    dateRange: GalleryDateRange?,
    onSetDateRange: (GalleryDateRange?) -> Unit,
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
                        selectedStatuses.isNotEmpty() || favoritesOnly || pairsOnly || dateRange != null,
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
            SectionTitle(stringResource(R.string.gallery_filter_date_section))
            var showPicker by remember { mutableStateOf(false) }
            val zone = ZoneId.systemDefault()
            val formatter = remember { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM) }
            FilterChip(
                selected = dateRange != null,
                onClick = { showPicker = true },
                label = {
                    Text(
                        dateRange?.let { formatDateRange(it, formatter, zone) }
                            ?: stringResource(R.string.gallery_filter_date_pick)
                    )
                },
            )
            if (showPicker) {
                DateRangePickerDialog(
                    initial = dateRange,
                    zone = zone,
                    onConfirm = { onSetDateRange(it); showPicker = false },
                    onDismiss = { showPicker = false },
                )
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

/**
 * Material 3 date-range picker in a dialog. The picked days are UTC-midnight
 * millis; they become local days in [zone] via [GalleryDateRange.ofLocalDays].
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DateRangePickerDialog(
    initial: GalleryDateRange?,
    zone: ZoneId,
    onConfirm: (GalleryDateRange) -> Unit,
    onDismiss: () -> Unit,
) {
    fun utcMillis(day: LocalDate) = day.atStartOfDay(ZoneOffset.UTC).toInstant().toEpochMilli()
    val state = rememberDateRangePickerState(
        initialSelectedStartDateMillis = initial?.let {
            utcMillis(Instant.ofEpochMilli(it.fromMillis).atZone(zone).toLocalDate())
        },
        initialSelectedEndDateMillis = initial?.let {
            utcMillis(Instant.ofEpochMilli(it.toMillisExclusive - 1).atZone(zone).toLocalDate())
        },
    )
    DatePickerDialog(
        onDismissRequest = onDismiss,
        confirmButton = {
            TextButton(
                enabled = state.selectedStartDateMillis != null,
                onClick = {
                    val start = state.selectedStartDateMillis ?: return@TextButton
                    val end = state.selectedEndDateMillis ?: start
                    fun day(m: Long) = Instant.ofEpochMilli(m).atZone(ZoneOffset.UTC).toLocalDate()
                    onConfirm(GalleryDateRange.ofLocalDays(day(start), day(end), zone))
                },
            ) { Text(stringResource(R.string.common_ok)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.common_cancel)) }
        },
    ) {
        DateRangePicker(state = state, modifier = Modifier.weight(1f, fill = false))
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
