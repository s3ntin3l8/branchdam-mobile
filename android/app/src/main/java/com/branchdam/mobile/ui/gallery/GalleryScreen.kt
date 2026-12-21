package com.branchdam.mobile.ui.gallery

import android.net.Uri
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.grid.*
import androidx.compose.runtime.mutableStateListOf
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Sort
import androidx.compose.material.icons.filled.Check
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.CleaningServices
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.CloudDone
import androidx.compose.material.icons.filled.CloudSync
import androidx.compose.material.icons.filled.CloudUpload
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.RadioButtonUnchecked
import androidx.compose.material.icons.filled.RemoveCircle
import androidx.compose.material.icons.filled.SelectAll
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.outlined.CheckCircle
import androidx.compose.material.icons.outlined.MotionPhotosOn
import androidx.compose.material.icons.outlined.PhotoLibrary
import androidx.compose.material3.*
import androidx.compose.material3.pulltorefresh.*
import androidx.compose.runtime.*
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.time.format.FormatStyle
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.onLongClick
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.toggleableState
import androidx.compose.ui.state.ToggleableState
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import coil.compose.AsyncImage
import coil.decode.VideoFrameDecoder
import coil.request.ImageRequest
import com.branchdam.mobile.MediaAccessLevel
import com.branchdam.mobile.R
import com.branchdam.mobile.triage.PendingServerTrash
import com.branchdam.mobile.ui.components.*
import com.branchdam.mobile.ui.theme.*
import kotlinx.coroutines.launch

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GalleryScreen(
    modifier: Modifier = Modifier,
    viewModel: GalleryViewModel = viewModel(),
    onNavigateToDetail: (Long) -> Unit = {},
    onNavigateToSafeSpace: () -> Unit = {},
    mediaAccess: MediaAccessLevel = MediaAccessLevel.FULL,
    mediaAccessGeneration: Int = 0,
    onSelectMorePhotos: () -> Unit = {},
) {
    val rawItems by viewModel.items.collectAsStateWithLifecycle()
    val displayedItems by viewModel.displayedItems.collectAsStateWithLifecycle()
    val isLoading by viewModel.isLoading.collectAsStateWithLifecycle()
    val loadError by viewModel.loadError.collectAsStateWithLifecycle()
    val selectedItemIds by viewModel.selectedItemIds.collectAsStateWithLifecycle()
    val pendingDeleteConsent by viewModel.pendingDeleteConsent.collectAsStateWithLifecycle()

    val context = LocalContext.current
    val snackbarHostState = remember { SnackbarHostState() }
    val scope = rememberCoroutineScope()

    // API 29+: MediaStore deletes camera-roll items this app did not create
    // only after the user confirms in a system dialog.
    com.branchdam.mobile.ui.components.MediaDeleteConsentEffect(
        pending = pendingDeleteConsent,
        onLaunched = viewModel::onDeleteConsentLaunched,
        onResult = { approved ->
            viewModel.onDeleteConsentResult(approved)
            com.branchdam.mobile.ui.components.maybeShowManageMediaHint(
                context = context,
                snackbarHostState = snackbarHostState,
                scope = scope,
                approved = approved,
            )
        },
    )

    val selectedMediaTypes by viewModel.selectedMediaTypes.collectAsStateWithLifecycle()
    val selectedFolders by viewModel.selectedFolders.collectAsStateWithLifecycle()
    val selectedStatuses by viewModel.selectedStatuses.collectAsStateWithLifecycle()
    val favoritesOnly by viewModel.favoritesOnly.collectAsStateWithLifecycle()
    val pairsOnly by viewModel.pairsOnly.collectAsStateWithLifecycle()
    val dateRange by viewModel.dateRange.collectAsStateWithLifecycle()
    val selectedCollection by viewModel.selectedCollection.collectAsStateWithLifecycle()
    val collectionsState by viewModel.collectionsState.collectAsStateWithLifecycle()
    val collectionBanner by viewModel.collectionBanner.collectAsStateWithLifecycle()
    val pendingRemovals by viewModel.pendingRemovals.collectAsStateWithLifecycle()
    val pendingServerTrash by viewModel.pendingServerTrash.collectAsStateWithLifecycle()
    var showServerTrashReviewRequested by rememberSaveable { mutableStateOf(false) }
    val showServerTrashReview = showServerTrashReviewRequested && pendingServerTrash.isNotEmpty()
    LaunchedEffect(pendingServerTrash.isEmpty()) {
        if (pendingServerTrash.isEmpty()) showServerTrashReviewRequested = false
    }
    var showRemovalReviewRequested by rememberSaveable { mutableStateOf(false) }
    val showRemovalReview = showRemovalReviewRequested && pendingRemovals.isNotEmpty()
    LaunchedEffect(pendingRemovals.isEmpty()) {
        if (pendingRemovals.isEmpty()) showRemovalReviewRequested = false
    }
    // A sync can store removals while this screen's ViewModel is alive on
    // another tab; look again whenever the screen comes back.
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) { viewModel.refreshPendingRemovals() }
    var showUploadAllDialog by remember { mutableStateOf(false) }
    val activeFilterCount by viewModel.activeFilterCount.collectAsStateWithLifecycle()
    val noFoldersSelected by viewModel.noFoldersSelected.collectAsStateWithLifecycle()
    val availableFolders by viewModel.availableFolders.collectAsStateWithLifecycle()
    val selectedSortProperty by viewModel.selectedSortProperty.collectAsStateWithLifecycle()
    val selectedSortDirection by viewModel.selectedSortDirection.collectAsStateWithLifecycle()
    val grouping by viewModel.grouping.collectAsStateWithLifecycle()
    val gridState = rememberLazyGridState()
    val groupLabels = GalleryGroupLabels(
        today = stringResource(R.string.gallery_group_today),
        yesterday = stringResource(R.string.gallery_group_yesterday),
    )
    // Items and the sort they were built under come from one emission, so a sort
    // switch never pairs the new sort with the previous list.
    val displayedGallery by viewModel.displayed.collectAsStateWithLifecycle()
    val gridEntries = remember(displayedGallery, grouping, groupLabels) {
        buildGridEntries(displayedGallery.items, displayedGallery.sortProperty, grouping, ZoneId.systemDefault(), labels = groupLabels)
    }

    var showDeleteConfirmDialog by remember { mutableStateOf(false) }
    var showTrashedUploadDialog by remember { mutableStateOf(false) }

    val state = rememberPullToRefreshState()
    val uploadBatchProgress by viewModel.uploadBatchProgress.collectAsStateWithLifecycle()

    LaunchedEffect(uploadBatchProgress) {
        val progress = uploadBatchProgress ?: return@LaunchedEffect
        val message = when {
            !progress.isDone -> context.resources.getQuantityString(
                R.plurals.gallery_upload_batch_progress,
                progress.total,
                progress.completed,
                progress.total,
            )
            progress.failed > 0 -> context.resources.getQuantityString(
                R.plurals.gallery_upload_batch_done_with_failures,
                progress.succeeded,
                progress.succeeded,
                progress.failed,
            )
            else -> context.resources.getQuantityString(
                R.plurals.gallery_upload_batch_done,
                progress.succeeded,
                progress.succeeded,
            )
        }
        snackbarHostState.currentSnackbarData?.dismiss()
        val duration = if (progress.isDone) SnackbarDuration.Short else SnackbarDuration.Indefinite
        snackbarHostState.showSnackbar(message = message, duration = duration)
        if (progress.isDone) {
            viewModel.clearUploadBatchProgress()
        }
    }

    val isSelectionMode = selectedItemIds.isNotEmpty()

    // A permission dialog returned (e.g. the user picked a different set
    // of photos): reload once. Saved across navigation so coming back to
    // the gallery does not reload for an already-handled change.
    var handledAccessGeneration by rememberSaveable { mutableIntStateOf(mediaAccessGeneration) }
    LaunchedEffect(mediaAccessGeneration) {
        if (mediaAccessGeneration != handledAccessGeneration) {
            handledAccessGeneration = mediaAccessGeneration
            viewModel.loadItems()
        }
    }

    LaunchedEffect(loadError) {
        val currentError = loadError
        if (currentError != null && rawItems.isNotEmpty()) {
            scope.launch {
                snackbarHostState.showSnackbar(
                    message = currentError,
                    duration = SnackbarDuration.Short
                )
            }
        }
    }

    if (showDeleteConfirmDialog) {
        val savedCopyUris by produceState<Set<String>?>(null, selectedItemIds) {
            value = viewModel.savedCopyUris(viewModel.selectedItems())
        }
        val savedCopyCount = savedCopyUris?.size
        // A saved copy has a server node too, but deleting it never trashes
        // the master, so only the other backed-up items count.
        val backedUpOriginals = viewModel.selectedItems().count {
            it.isBackedUp && it.primaryMediaItem.contentUri !in (savedCopyUris ?: emptySet())
        }
        AlertDialog(
            onDismissRequest = { showDeleteConfirmDialog = false },
            title = { Text(stringResource(R.string.gallery_delete_title)) },
            text = {
                val total = selectedItemIds.size
                val saved = savedCopyCount
                val backedUp = backedUpOriginals
                Text(
                    when {
                        saved == null -> ""
                        saved >= total ->
                            quantityStringResource(R.plurals.gallery_delete_body_saved_copies, total, total)
                        // No backed-up original: the dialog offers no server action.
                        backedUp == 0 ->
                            quantityStringResource(R.plurals.gallery_delete_body_phone_only, total, total)
                        saved == 0 && backedUp >= total ->
                            quantityStringResource(R.plurals.gallery_delete_body, total, total)
                        else -> stringResource(
                            R.string.gallery_delete_body_mixed,
                            backedUp, total, total - backedUp,
                        )
                    }
                )
            },
            confirmButton = {
                val onDeleted: (Int) -> Unit = { count ->
                    scope.launch {
                        snackbarHostState.showSnackbar(context.resources.getQuantityString(R.plurals.gallery_deleted_snackbar, count, count))
                    }
                }
                // Only backed-up originals have a server copy to trash.
                val saved = savedCopyCount
                val offerServerTrash = saved != null &&
                    backedUpOriginals > 0
                DeleteChoiceButtons(
                    enabled = savedCopyCount != null,
                    offerServerTrash = offerServerTrash,
                    onPhoneOnly = {
                        showDeleteConfirmDialog = false
                        viewModel.deleteSelectedItems(context, alsoOnServer = false, onComplete = onDeleted)
                    },
                    onAlsoServer = {
                        showDeleteConfirmDialog = false
                        viewModel.deleteSelectedItems(context, alsoOnServer = true, onComplete = onDeleted)
                    },
                )
            },
            dismissButton = {
                OutlinedButton(onClick = { showDeleteConfirmDialog = false }) {
                    Text(stringResource(R.string.common_cancel))
                }
            }
        )
    }

    if (showTrashedUploadDialog) {
        AlertDialog(
            onDismissRequest = { showTrashedUploadDialog = false },
            title = { Text(stringResource(R.string.gallery_trashed_upload_title)) },
            text = { Text(stringResource(R.string.gallery_trashed_upload_message)) },
            confirmButton = {
                Button(onClick = {
                    showTrashedUploadDialog = false
                    viewModel.uploadSelectedItems(context, includeTrashed = true, onComplete = {})
                }) { Text(stringResource(R.string.gallery_trashed_upload_confirm)) }
            },
            dismissButton = {
                OutlinedButton(onClick = {
                    showTrashedUploadDialog = false
                    viewModel.uploadSelectedItems(context, includeTrashed = false, onComplete = {})
                }) { Text(stringResource(R.string.gallery_trashed_upload_skip)) }
            },
        )
    }

    if (showServerTrashReview) {
        PendingServerTrashReviewDialog(
            items = pendingServerTrash,
            onDismiss = { showServerTrashReviewRequested = false },
            onApply = { trashUris, keepUris ->
                showServerTrashReviewRequested = false
                if (trashUris.isNotEmpty()) viewModel.answerPendingServerTrash(context, trashUris, alsoOnServer = true)
                if (keepUris.isNotEmpty()) viewModel.answerPendingServerTrash(context, keepUris, alsoOnServer = false)
            },
        )
    }

    if (showRemovalReview) {
        PendingRemovalsReviewDialog(
            items = pendingRemovals,
            onDismiss = { showRemovalReviewRequested = false },
            onConfirm = { removeIds ->
                showRemovalReviewRequested = false
                viewModel.removePendingFromPhone(context, removeIds) { removed ->
                    if (removed > 0) {
                        scope.launch {
                            snackbarHostState.showSnackbar(
                                context.resources.getQuantityString(R.plurals.gallery_removals_done, removed, removed),
                            )
                        }
                    }
                }
            },
        )
    }

    val banner = collectionBanner
    if (showUploadAllDialog && banner != null && banner.count > 0) {
        AlertDialog(
            onDismissRequest = { showUploadAllDialog = false },
            title = { Text(stringResource(R.string.gallery_collection_upload_all)) },
            text = {
                Text(collectionUploadConfirmText(context.resources, banner, formatFileSize(banner.totalBytes)))
            },
            confirmButton = {
                Button(onClick = {
                    showUploadAllDialog = false
                    viewModel.uploadCollectionMissing(context) {}
                }) { Text(stringResource(R.string.gallery_collection_upload_all)) }
            },
            dismissButton = {
                OutlinedButton(onClick = { showUploadAllDialog = false }) {
                    Text(stringResource(R.string.common_cancel))
                }
            },
        )
    }

    Scaffold(
        topBar = {
            if (isSelectionMode) {
                TopAppBar(
                    title = {
                        Text(
                            text = stringResource(R.string.gallery_selected_count, selectedItemIds.size),
                            style = MaterialTheme.typography.titleMedium
                        )
                    },
                    navigationIcon = {
                        IconButton(onClick = { viewModel.clearSelection() }) {
                            Icon(
                                imageVector = Icons.Default.Close,
                                contentDescription = stringResource(R.string.gallery_clear_selection)
                            )
                        }
                    },
                    actions = {
                        val selectableIds = remember(displayedItems) {
                            displayedItems.filter { !it.isOffloaded }.map { it.mediaItem.id }
                        }
                        val isAllSelectableSelected = selectableIds.isNotEmpty() && selectedItemIds.containsAll(selectableIds)
                        IconButton(onClick = {
                            if (isAllSelectableSelected) {
                                viewModel.clearSelection()
                            } else {
                                viewModel.selectAll()
                            }
                        }) {
                            Icon(
                                imageVector = Icons.Default.SelectAll,
                                contentDescription = stringResource(if (isAllSelectableSelected) R.string.gallery_deselect_all else R.string.gallery_select_all)
                            )
                        }
                        IconButton(onClick = { showDeleteConfirmDialog = true }) {
                            Icon(
                                imageVector = Icons.Default.Delete,
                                contentDescription = stringResource(R.string.gallery_delete_selected),
                                tint = MaterialTheme.colorScheme.error
                            )
                        }
                        FilledTonalButton(
                            onClick = {
                                if (viewModel.selectedTrashedCount() > 0) {
                                    showTrashedUploadDialog = true
                                } else {
                                    viewModel.uploadSelectedItems(context) {}
                                }
                            },
                            modifier = Modifier.padding(end = 8.dp)
                        ) {
                            Icon(
                                imageVector = Icons.Default.CloudUpload,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp)
                            )
                            Spacer(Modifier.width(4.dp))
                            Text(stringResource(R.string.gallery_upload))
                        }
                    }
                )
            } else {
                var showFilterMenu by remember { mutableStateOf(false) }
                var showSortMenu by remember { mutableStateOf(false) }

                CenterAlignedTopAppBar(
                    title = { Text(stringResource(R.string.gallery_title)) },
                    actions = {
                        IconButton(onClick = { showFilterMenu = true }) {
                            if (activeFilterCount > 0) {
                                BadgedBox(
                                    badge = { Badge { Text(stringResource(R.string.gallery_filter_active_count, activeFilterCount)) } }
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.Tune,
                                        contentDescription = stringResource(R.string.gallery_filter_media),
                                        tint = MaterialTheme.colorScheme.primary
                                    )
                                }
                            } else {
                                Icon(
                                    imageVector = Icons.Default.Tune,
                                    contentDescription = stringResource(R.string.gallery_filter_media)
                                )
                            }
                        }

                        if (showFilterMenu) {
                            GalleryFilterSheet(
                                availableFolders = availableFolders,
                                selectedFolders = selectedFolders,
                                selectedMediaTypes = selectedMediaTypes,
                                selectedStatuses = selectedStatuses,
                                favoritesSupported = viewModel.favoritesSupported,
                                favoritesOnly = favoritesOnly,
                                pairsOnly = pairsOnly,
                                dateRange = dateRange,
                                selectedCollection = selectedCollection,
                                collectionsState = collectionsState,
                                onLoadCollections = viewModel::loadCollections,
                                onSelectCollection = viewModel::selectCollection,
                                onSetDateRange = viewModel::setDateRange,
                                onToggleFolder = viewModel::toggleFolder,
                                onToggleMediaType = viewModel::toggleMediaType,
                                onToggleStatus = viewModel::toggleStatus,
                                onToggleFavorites = viewModel::toggleFavoritesOnly,
                                onTogglePairs = viewModel::togglePairsOnly,
                                onClear = viewModel::clearFilters,
                                onDismiss = { showFilterMenu = false },
                            )
                        }

                        Box {
                            IconButton(onClick = { showSortMenu = true }) {
                                Icon(
                                    imageVector = Icons.AutoMirrored.Filled.Sort,
                                    contentDescription = stringResource(R.string.gallery_sort_media)
                                )
                            }

                            DropdownMenu(
                                expanded = showSortMenu,
                                onDismissRequest = { showSortMenu = false }
                            ) {
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.gallery_sort_date_newest)) },
                                    onClick = {
                                        viewModel.setSort(GallerySortProperty.DATE, GallerySortDirection.DESC)
                                        showSortMenu = false
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.gallery_sort_date_oldest)) },
                                    onClick = {
                                        viewModel.setSort(GallerySortProperty.DATE, GallerySortDirection.ASC)
                                        showSortMenu = false
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.gallery_sort_size_largest)) },
                                    onClick = {
                                        viewModel.setSort(GallerySortProperty.SIZE, GallerySortDirection.DESC)
                                        showSortMenu = false
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.gallery_sort_size_smallest)) },
                                    onClick = {
                                        viewModel.setSort(GallerySortProperty.SIZE, GallerySortDirection.ASC)
                                        showSortMenu = false
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.gallery_sort_name_az)) },
                                    onClick = {
                                        viewModel.setSort(GallerySortProperty.NAME, GallerySortDirection.ASC)
                                        showSortMenu = false
                                    }
                                )
                                DropdownMenuItem(
                                    text = { Text(stringResource(R.string.gallery_sort_name_za)) },
                                    onClick = {
                                        viewModel.setSort(GallerySortProperty.NAME, GallerySortDirection.DESC)
                                        showSortMenu = false
                                    }
                                )
                                HorizontalDivider()
                                // Grouping only applies under date sort.
                                val dateSort = selectedSortProperty == GallerySortProperty.DATE
                                for ((option, labelRes) in listOf(
                                    GalleryGrouping.DAY to R.string.gallery_group_by_day,
                                    GalleryGrouping.MONTH to R.string.gallery_group_by_month,
                                )) {
                                    DropdownMenuItem(
                                        text = { Text(stringResource(labelRes)) },
                                        enabled = dateSort,
                                        trailingIcon = {
                                            if (grouping == option) {
                                                Icon(Icons.Default.Check, contentDescription = null)
                                            }
                                        },
                                        onClick = {
                                            viewModel.setGrouping(option)
                                            showSortMenu = false
                                        }
                                    )
                                }
                            }
                        }

                        IconButton(onClick = onNavigateToSafeSpace) {
                            Icon(
                                imageVector = Icons.Default.CleaningServices,
                                contentDescription = stringResource(R.string.gallery_free_up_storage)
                            )
                        }
                    }
                )
            }
        },
        snackbarHost = { SnackbarHost(snackbarHostState) },
        contentWindowInsets = WindowInsets(0, 0, 0, 0),
        modifier = modifier,
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
        ) {
            if (pendingServerTrash.isNotEmpty()) {
                PendingServerTrashBanner(
                    count = pendingServerTrash.size,
                    onTrash = { viewModel.answerPendingServerTrash(context, pendingServerTrash.mapTo(HashSet()) { it.contentUri }, alsoOnServer = true) },
                    onKeep = { viewModel.answerPendingServerTrash(context, pendingServerTrash.mapTo(HashSet()) { it.contentUri }, alsoOnServer = false) },
                    onReview = { showServerTrashReviewRequested = true },
                )
            }
            if (pendingRemovals.isNotEmpty()) {
                PendingRemovalsBanner(
                    count = pendingRemovals.size,
                    onRemove = { viewModel.removePendingFromPhone(context, pendingRemovals.mapTo(HashSet()) { it.id }) },
                    onReview = { showRemovalReviewRequested = true },
                )
            }
            val collection = selectedCollection
            if (collection != null) {
                CollectionChip(collection = collection, onClear = { viewModel.setDateRange(null) })
                collectionBanner?.let { banner ->
                    CollectionBannerRow(banner = banner, onUploadAll = { showUploadAllDialog = true })
                }
            } else {
                dateRange?.let { range ->
                    DateRangeChip(range = range, onClear = { viewModel.setDateRange(null) })
                }
            }
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .weight(1f)
        ) {
            PullToRefreshBox(
                isRefreshing = isLoading,
                onRefresh = { viewModel.loadItems() },
                state = state,
                modifier = Modifier.fillMaxSize()
            ) {
                val currentError = loadError
                when {
                    isLoading && rawItems.isEmpty() -> {
                        LazyVerticalGrid(
                            columns = GridCells.Adaptive(minSize = 110.dp),
                            modifier = Modifier.fillMaxSize(),
                            contentPadding = PaddingValues(2.dp),
                            verticalArrangement = Arrangement.spacedBy(2.dp),
                            horizontalArrangement = Arrangement.spacedBy(2.dp),
                            userScrollEnabled = false
                        ) {
                            items(12) {
                                Box(
                                    modifier = Modifier
                                        .aspectRatio(1f)
                                        .clip(RoundedCornerShape(2.dp))
                                        .shimmer()
                                )
                            }
                        }
                    }
                    currentError != null && rawItems.isEmpty() -> {
                        Box(
                            modifier = Modifier.fillMaxSize().padding(16.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            Text(
                                currentError,
                                style = MaterialTheme.typography.bodyMedium,
                                color = MaterialTheme.colorScheme.error,
                            )
                        }
                    }
                    displayedItems.isEmpty() -> {
                        // "All folders" with every folder unchecked in
                        // Settings is empty by choice, not for want of media.
                        if (noFoldersSelected && selectedFolders.isEmpty()) {
                            EmptyGalleryState(
                                title = stringResource(R.string.gallery_no_folders_title),
                                body = stringResource(R.string.gallery_no_folders_body),
                            )
                        } else {
                            EmptyGalleryState()
                        }
                    }
                    else -> {
                        Box(modifier = Modifier.fillMaxSize()) {
                            GalleryEntriesGrid(
                                entries = gridEntries,
                                gridState = gridState,
                                selectedIds = selectedItemIds,
                                onHeaderClick = { viewModel.toggleSection(it.items) },
                                modifier = Modifier.fillMaxSize(),
                            ) { galleryItem ->
                                val isSelected = selectedItemIds.contains(galleryItem.mediaItem.id)
                                GalleryItemCard(
                                    galleryItem = galleryItem,
                                    isSelected = isSelected,
                                    isSelectionMode = isSelectionMode,
                                    onToggleSelect = { viewModel.toggleSelection(galleryItem.mediaItem.id) },
                                    onClick = { onNavigateToDetail(galleryItem.mediaItem.id) }
                                )
                            }
                            GalleryDateScrubber(
                                gridState = gridState,
                                entries = gridEntries,
                                modifier = Modifier.align(Alignment.CenterEnd),
                            )
                        }
                    }
                }
            }

            // API 34+ "Select photos": only the picked items are visible to
            // the app (and backed up), so keep that in view.
            if (mediaAccess == MediaAccessLevel.LIMITED) {
                LimitedMediaAccessBanner(
                    onSelectMorePhotos = onSelectMorePhotos,
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .padding(12.dp),
                )
            }
        }
        }
    }
}

const val GALLERY_HEADER_TAG = "gallery_section_header"

/**
 * The Gallery grid: each date section is a full-width header followed by its
 * items. Header keys are Strings and item keys the media Long ids, so they
 * cannot collide. Headers toggle their section via [onHeaderClick].
 */
@Composable
internal fun GalleryEntriesGrid(
    entries: List<GalleryGridEntry>,
    gridState: LazyGridState,
    selectedIds: Set<Long>,
    onHeaderClick: (GallerySection) -> Unit,
    modifier: Modifier = Modifier,
    itemContent: @Composable (GalleryItem) -> Unit,
) {
    LazyVerticalGrid(
        state = gridState,
        columns = GridCells.Adaptive(minSize = 110.dp),
        modifier = modifier,
        contentPadding = PaddingValues(2.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp),
        horizontalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        items(
            entries,
            key = { it.key },
            span = { entry ->
                if (entry is GalleryGridEntry.Header) GridItemSpan(maxLineSpan) else GridItemSpan(1)
            },
            contentType = { if (it is GalleryGridEntry.Header) "header" else "item" },
        ) { entry ->
            when (entry) {
                is GalleryGridEntry.Header -> GallerySectionHeader(
                    section = entry.section,
                    selectedIds = selectedIds,
                    onToggle = { onHeaderClick(entry.section) },
                )
                is GalleryGridEntry.Item -> itemContent(entry.item)
            }
        }
    }
}

/** The active server collection, with a clear icon, shown above the grid. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CollectionChip(collection: SelectedCollection, onClear: () -> Unit) {
    val label = if (collection.datesOnly) {
        stringResource(R.string.gallery_collection_chip_dates_only, collection.name)
    } else {
        collection.name
    }
    InputChip(
        selected = true,
        onClick = onClear,
        label = { Text(label) },
        trailingIcon = {
            Icon(
                imageVector = Icons.Default.Close,
                contentDescription = stringResource(R.string.gallery_filter_collection_clear),
                modifier = Modifier.size(InputChipDefaults.IconSize),
            )
        },
        modifier = Modifier.padding(horizontal = 12.dp),
    )
}

/** "N photos deleted on phone. Also trash on server?" with Trash on server, Keep on server and Review. */
@Composable
private fun PendingServerTrashBanner(count: Int, onTrash: () -> Unit, onKeep: () -> Unit, onReview: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.secondaryContainer,
        modifier = Modifier.fillMaxWidth().testTag(PENDING_SERVER_TRASH_BANNER_TAG),
    ) {
        Column(modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp)) {
            Text(
                text = pluralStringResource(R.plurals.gallery_pending_trash_banner, count, count),
                style = MaterialTheme.typography.bodyMedium,
            )
            Row(horizontalArrangement = Arrangement.End, modifier = Modifier.fillMaxWidth()) {
                TextButton(onClick = onReview) { Text(stringResource(R.string.gallery_pending_trash_review)) }
                TextButton(onClick = onKeep) { Text(stringResource(R.string.gallery_pending_trash_keep)) }
                TextButton(onClick = onTrash) { Text(stringResource(R.string.gallery_pending_trash_trash)) }
            }
        }
    }
}

internal const val PENDING_SERVER_TRASH_BANNER_TAG = "pending_server_trash_banner"
/**
 * The delete dialog's two actions: "Delete from phone only" always, and
 * "Also move to server trash" only when [offerServerTrash] (a backed-up
 * original exists). Shared by the grid and detail dialogs.
 */
@Composable
internal fun DeleteChoiceButtons(
    enabled: Boolean,
    offerServerTrash: Boolean,
    onPhoneOnly: () -> Unit,
    onAlsoServer: () -> Unit,
) {
    Column(horizontalAlignment = Alignment.End) {
        Button(
            enabled = enabled,
            onClick = onPhoneOnly,
            modifier = Modifier.testTag(DELETE_PHONE_ONLY_TAG),
            colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
        ) {
            Text(stringResource(R.string.gallery_delete_phone_only))
        }
        if (offerServerTrash) {
            Button(
                onClick = onAlsoServer,
                modifier = Modifier.testTag(DELETE_ALSO_SERVER_TAG),
                colors = ButtonDefaults.buttonColors(containerColor = MaterialTheme.colorScheme.error),
            ) {
                Text(stringResource(R.string.gallery_delete_also_server))
            }
        }
    }
}

internal const val DELETE_PHONE_ONLY_TAG = "delete_phone_only"
internal const val DELETE_ALSO_SERVER_TAG = "delete_also_server"

/**
 * The review list: a thumbnail and a trash/keep choice per item. Items start
 * undecided; [onApply] gets the URIs chosen for each scope, and undecided
 * ones stay pending.
 */
@Composable
private fun PendingServerTrashReviewDialog(
    items: List<PendingServerTrash>,
    onDismiss: () -> Unit,
    onApply: (trash: Set<String>, keep: Set<String>) -> Unit,
) {
    val context = LocalContext.current
    val choices = remember { mutableStateMapOf<String, Boolean>() }
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.gallery_pending_trash_review_title)) },
        text = {
            Column {
                Text(
                    stringResource(R.string.gallery_pending_trash_review_hint),
                    style = MaterialTheme.typography.bodySmall,
                )
                Spacer(Modifier.height(8.dp))
                LazyColumn(modifier = Modifier.heightIn(max = 360.dp)) {
                    items(items, key = { it.contentUri }) { item ->
                        val request = remember(item.contentUri) {
                            ImageRequest.Builder(context)
                                .data(Uri.parse(item.contentUri))
                                .size(160, 160)
                                .decoderFactory(VideoFrameDecoder.Factory())
                                .build()
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AsyncImage(
                                model = request,
                                contentDescription = item.displayName,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(56.dp),
                            )
                            Text(
                                text = item.displayName,
                                style = MaterialTheme.typography.bodyMedium,
                                maxLines = 2,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f).padding(horizontal = 8.dp),
                            )
                            Column {
                                FilterChip(
                                    selected = choices[item.contentUri] == true,
                                    onClick = { choices[item.contentUri] = true },
                                    label = { Text(stringResource(R.string.gallery_pending_trash_item_trash)) },
                                )
                                FilterChip(
                                    selected = choices[item.contentUri] == false,
                                    onClick = { choices[item.contentUri] = false },
                                    label = { Text(stringResource(R.string.gallery_pending_trash_item_keep)) },
                                )
                            }
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(
                enabled = choices.isNotEmpty(),
                onClick = {
                    onApply(
                        choices.filterValues { it }.keys.toSet(),
                        choices.filterValues { !it }.keys.toSet(),
                    )
                },
            ) { Text(stringResource(R.string.gallery_pending_trash_apply)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.gallery_removals_cancel)) }
        },
    )
}

/** "Server trashed N photos. Remove from phone?" with Remove (all) and Review (pick per item). */
@Composable
private fun PendingRemovalsBanner(count: Int, onRemove: () -> Unit, onReview: () -> Unit) {
    Surface(
        color = MaterialTheme.colorScheme.secondaryContainer,
        modifier = Modifier.fillMaxWidth().testTag(PENDING_REMOVALS_BANNER_TAG),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = pluralStringResource(R.plurals.gallery_removals_banner, count, count),
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.weight(1f),
            )
            TextButton(onClick = onReview) { Text(stringResource(R.string.gallery_removals_review)) }
            TextButton(onClick = onRemove) { Text(stringResource(R.string.gallery_removals_remove)) }
        }
    }
}

internal const val PENDING_REMOVALS_BANNER_TAG = "pending_removals_banner"

/** The review list: a thumbnail and a keep/remove choice per item; everything starts as remove. */
@Composable
private fun PendingRemovalsReviewDialog(
    items: List<PendingRemovalItem>,
    onDismiss: () -> Unit,
    onConfirm: (Set<Long>) -> Unit,
) {
    val context = LocalContext.current
    val keep = remember { mutableStateListOf<Long>() }
    val removeIds = items.map { it.id }.filter { it !in keep }.toSet()
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.gallery_removals_review_title)) },
        text = {
            Column {
                Text(
                    stringResource(R.string.gallery_removals_review_hint),
                    style = MaterialTheme.typography.bodySmall,
                )
                Spacer(Modifier.height(8.dp))
                LazyColumn(modifier = Modifier.heightIn(max = 360.dp)) {
                    items(items, key = { it.id }) { item ->
                        val removing = item.id !in keep
                        val request = remember(item.contentUri) {
                            ImageRequest.Builder(context)
                                .data(Uri.parse(item.contentUri))
                                .size(160, 160)
                                .decoderFactory(VideoFrameDecoder.Factory())
                                .build()
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth().padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            AsyncImage(
                                model = request,
                                contentDescription = item.fileName,
                                contentScale = ContentScale.Crop,
                                modifier = Modifier.size(56.dp),
                            )
                            Text(
                                text = item.fileName,
                                style = MaterialTheme.typography.bodyMedium,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f).padding(horizontal = 12.dp),
                            )
                            FilterChip(
                                selected = removing,
                                onClick = { if (removing) keep.add(item.id) else keep.remove(item.id) },
                                label = {
                                    Text(
                                        stringResource(
                                            if (removing) R.string.gallery_removals_item_remove else R.string.gallery_removals_item_keep,
                                        ),
                                    )
                                },
                            )
                        }
                    }
                }
            }
        },
        confirmButton = {
            Button(onClick = { onConfirm(removeIds) }) {
                Text(
                    if (removeIds.isEmpty()) {
                        stringResource(R.string.gallery_removals_keep_all)
                    } else {
                        pluralStringResource(R.plurals.gallery_removals_confirm, removeIds.size, removeIds.size)
                    },
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.gallery_removals_cancel)) }
        },
    )
}

/** "Aug 10 – 24 · 37 not backed up from this phone · Upload all", or the all-backed-up line. */
@Composable
private fun CollectionBannerRow(banner: CollectionBanner, onUploadAll: () -> Unit) {
    val context = LocalContext.current
    val dates = remember(banner.range) {
        formatCollectionDates(
            range = banner.range,
            zone = ZoneId.systemDefault(),
            locale = java.util.Locale.getDefault(),
            from = { context.getString(R.string.gallery_collection_from, it) },
            until = { context.getString(R.string.gallery_collection_until, it) },
        )
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 12.dp, vertical = 4.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = if (banner.count == 0) {
                stringResource(R.string.gallery_collection_all_backed_up)
            } else {
                pluralStringResource(R.plurals.gallery_collection_banner, banner.count, dates, banner.count)
            },
            style = MaterialTheme.typography.bodyMedium,
            modifier = Modifier.weight(1f),
        )
        if (banner.count > 0) {
            TextButton(onClick = onUploadAll) { Text(stringResource(R.string.gallery_collection_upload_all)) }
        }
    }
}

@Composable
private fun GallerySectionHeader(
    section: GallerySection,
    selectedIds: Set<Long>,
    onToggle: () -> Unit,
) {
    val currentToggle by rememberUpdatedState(onToggle)
    val showCheckbox = selectedIds.isNotEmpty() && section.selectableCount > 0
    val selection = sectionSelectionState(section, selectedIds)
    val actionLabel = stringResource(
        if (selection == SectionSelection.ALL) R.string.gallery_group_deselect_section
        else R.string.gallery_group_select_section,
    )
    val interaction = when {
        showCheckbox -> Modifier
            .clickable(role = Role.Checkbox, onClickLabel = actionLabel, onClick = onToggle)
            .semantics {
                toggleableState = when (selection) {
                    SectionSelection.NONE -> ToggleableState.Off
                    SectionSelection.PARTIAL -> ToggleableState.Indeterminate
                    SectionSelection.ALL -> ToggleableState.On
                }
            }
        section.selectableCount > 0 -> Modifier
            .semantics(mergeDescendants = true) {
                onLongClick(label = actionLabel) {
                    currentToggle()
                    true
                }
            }
            .pointerInput(Unit) {
                detectTapGestures(onLongPress = { currentToggle() })
            }
        else -> Modifier
    }
    val label = if (selection != SectionSelection.NONE) {
        val selectedCount = section.selectedCount(selectedIds)
        pluralStringResource(
            R.plurals.gallery_group_selected_count,
            selectedCount,
            section.label,
            selectedCount,
            section.selectableCount,
        )
    } else {
        section.label
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 48.dp)
            .testTag(GALLERY_HEADER_TAG)
            .then(interaction)
            .padding(horizontal = 8.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.titleSmall,
            fontWeight = FontWeight.SemiBold,
            modifier = Modifier.weight(1f),
        )
        if (showCheckbox) {
            Icon(
                imageVector = when (selection) {
                    SectionSelection.NONE -> Icons.Default.RadioButtonUnchecked
                    SectionSelection.PARTIAL -> Icons.Default.RemoveCircle
                    SectionSelection.ALL -> Icons.Default.CheckCircle
                },
                contentDescription = null,
                tint = if (selection == SectionSelection.NONE) MaterialTheme.colorScheme.onSurfaceVariant
                else MaterialTheme.colorScheme.primary,
            )
        }
    }
}

/** The active date filter, with a clear icon, shown above the grid. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DateRangeChip(range: GalleryDateRange, onClear: () -> Unit) {
    val formatter = remember { DateTimeFormatter.ofLocalizedDate(FormatStyle.MEDIUM) }
    val label = formatDateRange(range, formatter, ZoneId.systemDefault())
    InputChip(
        selected = true,
        onClick = onClear,
        label = { Text(label) },
        trailingIcon = {
            Icon(
                imageVector = Icons.Default.Close,
                contentDescription = stringResource(R.string.gallery_filter_date_clear),
                modifier = Modifier.size(InputChipDefaults.IconSize),
            )
        },
        modifier = Modifier.padding(horizontal = 12.dp),
    )
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun GalleryItemCard(
    galleryItem: GalleryItem,
    isSelected: Boolean,
    isSelectionMode: Boolean,
    onToggleSelect: () -> Unit,
    onClick: () -> Unit,
) {
    val context = LocalContext.current
    val currentToggleSelect by rememberUpdatedState(onToggleSelect)
    val currentClick by rememberUpdatedState(onClick)

    val imageRequest = remember(galleryItem.mediaItem.contentUri, galleryItem.mediaItem.isVideo, galleryItem.mediaItem.orientationDegrees) {
        val builder = ImageRequest.Builder(context)
            .data(Uri.parse(galleryItem.mediaItem.contentUri))
            .size(300, 300)
            .scale(coil.size.Scale.FILL)
            .precision(coil.size.Precision.INEXACT)
            .allowHardware(true)
            .crossfade(150)
        if (galleryItem.mediaItem.isVideo) {
            builder.decoderFactory(VideoFrameDecoder.Factory())
        } else {
            ExifOrientationHelper.applyExifOrientation(
                builder,
                galleryItem.mediaItem.orientationDegrees,
                galleryItem.mediaItem.isDng || galleryItem.mediaItem.isRaw
            )
        }
        builder.build()
    }

    Card(
        modifier = Modifier
            .aspectRatio(1f)
            .clip(RoundedCornerShape(2.dp))
            .combinedClickable(
                onClick = {
                    if (isSelectionMode) {
                        currentToggleSelect()
                    } else {
                        currentClick()
                    }
                },
                onLongClick = {
                    currentToggleSelect()
                }
            ),
        shape = RoundedCornerShape(2.dp),
        border = if (isSelected) BorderStroke(2.5.dp, MaterialTheme.colorScheme.primary) else null,
    ) {
        Box(modifier = Modifier.fillMaxSize()) {
            AsyncImage(
                model = imageRequest,
                contentDescription = galleryItem.mediaItem.displayName,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize(),
            )

            if (isSelected) {
                Surface(
                    modifier = Modifier.fillMaxSize(),
                    color = MaterialTheme.colorScheme.primary.copy(alpha = 0.3f)
                ) {}
            }

            // Top-Left Lineage Status Badge (only when paired or non-default)
            if (galleryItem.lineageStatus != "Unpaired") {
                Surface(
                    modifier = Modifier.align(Alignment.TopStart).padding(4.dp),
                    color = MaterialTheme.colorScheme.primaryContainer.copy(alpha = 0.9f),
                    shape = RoundedCornerShape(4.dp),
                ) {
                    Text(
                        text = galleryItem.lineageStatus,
                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                        style = MaterialTheme.typography.labelSmall,
                        fontWeight = FontWeight.Bold
                    )
                }
            }

            // Top-Right Format / Selection Badge
            if (isSelectionMode || isSelected) {
                Surface(
                    modifier = Modifier.align(Alignment.TopEnd).padding(4.dp),
                    color = if (isSelected) MaterialTheme.colorScheme.primary else Color.Black.copy(alpha = 0.5f),
                    shape = CircleShape,
                ) {
                    Icon(
                        imageVector = if (isSelected) Icons.Default.CheckCircle else Icons.Outlined.CheckCircle,
                        contentDescription = stringResource(R.string.gallery_badge_selected),
                        tint = Color.White,
                        modifier = Modifier.padding(2.dp).size(18.dp)
                    )
                }
            } else if (galleryItem.mediaItem.isDng) {
                Surface(
                    modifier = Modifier.align(Alignment.TopEnd).padding(4.dp),
                    color = MaterialTheme.colorScheme.tertiaryContainer.copy(alpha = 0.9f),
                    shape = RoundedCornerShape(4.dp),
                ) {
                    Text(
                        text = stringResource(R.string.gallery_badge_raw),
                        modifier = Modifier.padding(horizontal = 5.dp, vertical = 2.dp),
                        style = MaterialTheme.typography.labelSmall,
                        fontWeight = FontWeight.ExtraBold
                    )
                }
            } else if (galleryItem.mediaItem.isVideo) {
                Surface(
                    modifier = Modifier.align(Alignment.TopEnd).padding(4.dp),
                    color = Color.Black.copy(alpha = 0.6f),
                    shape = RoundedCornerShape(4.dp),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 5.dp, vertical = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(2.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Default.PlayArrow,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(12.dp)
                        )
                        Text(
                            text = stringResource(R.string.gallery_badge_video),
                            style = MaterialTheme.typography.labelSmall,
                            color = Color.White,
                            fontWeight = FontWeight.Bold
                        )
                    }
                }
            }

            // Bottom-Left Motion Photo Badge (the other corners are taken)
            if (galleryItem.isMotionPhoto) {
                Surface(
                    modifier = Modifier.align(Alignment.BottomStart).padding(4.dp),
                    color = Color.Black.copy(alpha = 0.5f),
                    shape = CircleShape,
                ) {
                    Icon(
                        imageVector = Icons.Outlined.MotionPhotosOn,
                        contentDescription = stringResource(R.string.gallery_badge_motion_photo),
                        tint = Color.White,
                        modifier = Modifier.padding(2.dp).size(16.dp)
                    )
                }
            }

            // Bottom-Right Backup / Offload Status Badge
            if (galleryItem.isOffloaded) {
                Surface(
                    modifier = Modifier.align(Alignment.BottomEnd).padding(4.dp),
                    color = MaterialTheme.colorScheme.secondaryContainer.copy(alpha = 0.9f),
                    shape = RoundedCornerShape(4.dp),
                ) {
                    Text(
                        text = stringResource(R.string.gallery_badge_offloaded),
                        modifier = Modifier.padding(horizontal = 5.dp, vertical = 2.dp),
                        style = MaterialTheme.typography.labelSmall,
                        fontWeight = FontWeight.Bold
                    )
                }
            } else if (galleryItem.isTrashedOnServer) {
                Surface(
                    modifier = Modifier.align(Alignment.BottomEnd).padding(4.dp),
                    color = MaterialTheme.colorScheme.errorContainer.copy(alpha = 0.9f),
                    shape = RoundedCornerShape(4.dp),
                ) {
                    Text(
                        text = stringResource(R.string.gallery_badge_trashed_on_server),
                        modifier = Modifier.padding(horizontal = 5.dp, vertical = 2.dp),
                        style = MaterialTheme.typography.labelSmall,
                        fontWeight = FontWeight.Bold
                    )
                }
            } else if (galleryItem.isBackedUp) {
                Surface(
                    modifier = Modifier.align(Alignment.BottomEnd).padding(4.dp),
                    color = Color.Black.copy(alpha = 0.5f),
                    shape = CircleShape,
                ) {
                    Icon(
                        imageVector = Icons.Default.CloudDone,
                        contentDescription = stringResource(R.string.gallery_badge_backed_up),
                        tint = Color.White,
                        modifier = Modifier.padding(3.dp).size(14.dp)
                    )
                }
            } else if (galleryItem.isPendingUpload) {
                Surface(
                    modifier = Modifier.align(Alignment.BottomEnd).padding(4.dp),
                    color = Color.Black.copy(alpha = 0.5f),
                    shape = CircleShape,
                ) {
                    Icon(
                        imageVector = Icons.Default.CloudSync,
                        contentDescription = stringResource(R.string.gallery_badge_pending),
                        tint = Color.White,
                        modifier = Modifier.padding(3.dp).size(14.dp)
                    )
                }
            } else if (galleryItem.isUploadFailed) {
                Surface(
                    modifier = Modifier.align(Alignment.BottomEnd).padding(4.dp),
                    color = MaterialTheme.colorScheme.errorContainer.copy(alpha = 0.9f),
                    shape = CircleShape,
                ) {
                    Icon(
                        imageVector = Icons.Default.Warning,
                        contentDescription = stringResource(R.string.gallery_badge_failed),
                        tint = MaterialTheme.colorScheme.onErrorContainer,
                        modifier = Modifier.padding(3.dp).size(14.dp)
                    )
                }
            }
        }
    }
}

@Preview(showBackground = true)
@Composable
fun EmptyGalleryPreview() {
    BranchDamTheme {
        EmptyGalleryState()
    }
}

@Composable
private fun EmptyGalleryState(
    title: String = stringResource(R.string.gallery_empty_title),
    body: String = stringResource(R.string.gallery_empty_body),
) {
    Column(
        modifier = Modifier.fillMaxSize().padding(32.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.Center
    ) {
        Icon(
            Icons.Outlined.PhotoLibrary,
            contentDescription = null,
            modifier = Modifier.size(80.dp),
            tint = MaterialTheme.colorScheme.primary.copy(alpha = 0.4f)
        )
        Spacer(Modifier.height(24.dp))
        Text(
            title,
            style = MaterialTheme.typography.headlineSmall,
            fontWeight = FontWeight.Bold
        )
        Spacer(Modifier.height(8.dp))
        Text(
            body,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            textAlign = androidx.compose.ui.text.style.TextAlign.Center
        )
    }
}

/**
 * Shown when the user granted access to selected photos only (API 34+
 * "Select photos"). Items outside the selection are invisible to the app
 * and are never backed up, so say so and offer the system picker again.
 */
@Composable
private fun LimitedMediaAccessBanner(
    onSelectMorePhotos: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Surface(
        color = MaterialTheme.colorScheme.secondaryContainer,
        shape = MaterialTheme.shapes.medium,
        shadowElevation = 3.dp,
        modifier = modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 16.dp, vertical = 8.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Icon(
                imageVector = Icons.Outlined.PhotoLibrary,
                contentDescription = null,
                tint = MaterialTheme.colorScheme.onSecondaryContainer,
            )
            Text(
                text = stringResource(R.string.gallery_limited_access),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSecondaryContainer,
                modifier = Modifier.weight(1f),
            )
            TextButton(onClick = onSelectMorePhotos) {
                Text(stringResource(R.string.gallery_select_more))
            }
        }
    }
}

/** Confirm text for "Upload all"; names the Gallery's folder filter when one is active. */
internal fun collectionUploadConfirmText(resources: android.content.res.Resources, banner: CollectionBanner, size: String): String =
    if (banner.folders.isEmpty()) {
        resources.getQuantityString(R.plurals.gallery_collection_upload_confirm, banner.count, banner.count, size)
    } else {
        resources.getQuantityString(
            R.plurals.gallery_collection_upload_confirm_folders, banner.count, banner.count, size,
            banner.folders.joinToString(", "),
        )
    }
