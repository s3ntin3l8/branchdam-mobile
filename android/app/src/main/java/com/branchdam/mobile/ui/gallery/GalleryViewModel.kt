package com.branchdam.mobile.ui.gallery

import android.app.Application
import android.content.Context
import android.util.Log
import androidx.annotation.StringRes
import androidx.compose.runtime.Immutable
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import android.content.SharedPreferences
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import com.branchdam.mobile.BranchDamApplication
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.CoreErrorCodes
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.coreErrorCode
import com.branchdam.mobile.MediaAccessLevel
import com.branchdam.mobile.mediaAccessLevel
import com.branchdam.mobile.R
import com.branchdam.mobile.lineage.LineageReview
import com.branchdam.mobile.lineage.PairDetector
import com.branchdam.mobile.observer.MediaItem
import com.branchdam.mobile.observer.MediaScanner
import com.branchdam.mobile.observer.UploadStaging
import com.branchdam.mobile.triage.GalleryDeleteJournal
import com.branchdam.mobile.triage.canProveDeletion
import com.branchdam.mobile.triage.mediaMayExist
import com.branchdam.mobile.triage.mediaStoreStamp
import com.branchdam.mobile.triage.mediaVolumeName
import com.branchdam.mobile.triage.recoverDeletes
import com.branchdam.mobile.triage.reportDeletedMedia
import com.branchdam.mobile.service.SyncScheduler
import com.branchdam.mobile.triage.MediaDeleteCoordinator
import com.branchdam.mobile.triage.MediaStoreStamp
import com.branchdam.mobile.triage.MediaStoreDeleter
import com.branchdam.mobile.triage.PendingDeleteConsent
import com.branchdam.mobile.triage.PendingServerTrash
import com.branchdam.mobile.triage.PendingServerTrashStore
import com.branchdam.mobile.triage.TrashSyncObserver
import com.branchdam.mobile.ui.settings.GalleryFolderPrefs
import com.branchdam.mobile.lineage.MotionPhotoExtractor
import com.branchdam.mobile.lineage.MotionPhotoIndex
import java.io.File
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.yield
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.time.LocalDate
import java.time.ZoneId

/** A media-type filter chip. An empty selection means every type. */
enum class GalleryMediaType(@StringRes val labelRes: Int) {
    PHOTO(R.string.gallery_filter_photos),
    VIDEO(R.string.gallery_filter_videos),
    RAW(R.string.gallery_filter_raw),
    MOTION_PHOTO(R.string.gallery_filter_motion_photos);

    fun matches(item: GalleryItem): Boolean = when (this) {
        PHOTO -> !item.primaryMediaItem.isVideo
        VIDEO -> item.primaryMediaItem.isVideo
        RAW -> item.primaryMediaItem.isDng || item.primaryMediaItem.isRaw || item.companionMediaItem != null
        MOTION_PHOTO -> item.isMotionPhoto
    }
}

/**
 * A backup-status filter chip. Chips in this section OR together; an empty
 * selection means every status. The five states partition all items.
 */
enum class GalleryBackupStatus(@StringRes val labelRes: Int) {
    NOT_BACKED_UP(R.string.gallery_filter_status_not_backed_up),
    UPLOADING(R.string.gallery_filter_status_uploading),
    FAILED(R.string.gallery_filter_status_failed),
    BACKED_UP(R.string.gallery_filter_status_backed_up),
    CLOUD_ONLY(R.string.gallery_filter_status_cloud_only),
    TRASHED_ON_SERVER(R.string.gallery_filter_status_trashed_on_server);

    fun matches(item: GalleryItem): Boolean = when (this) {
        NOT_BACKED_UP -> !item.isOffloaded && item.backupStatus == "NOT_ENQUEUED"
        UPLOADING -> !item.isOffloaded && item.isPendingUpload
        FAILED -> !item.isOffloaded && item.isUploadFailed
        BACKED_UP -> !item.isOffloaded && item.backupStatus == "COMPLETED" && !item.isTrashedOnServer
        CLOUD_ONLY -> item.isOffloaded
        TRASHED_ON_SERVER -> !item.isOffloaded && item.isTrashedOnServer
    }
}

/**
 * A half-open `[fromMillis, toMillisExclusive)` window on
 * [MediaItem.sortDateMillis] (capture date, else date added).
 */
data class GalleryDateRange(val fromMillis: Long, val toMillisExclusive: Long) {
    fun contains(millis: Long): Boolean = millis >= fromMillis && millis < toMillisExclusive

    /** False for a collection's range with an open end (no usable first/last day). */
    val isBounded: Boolean get() = fromMillis != Long.MIN_VALUE && toMillisExclusive != Long.MAX_VALUE

    /** The first local day of this range in [zone]. */
    fun firstLocalDay(zone: ZoneId): LocalDate =
        java.time.Instant.ofEpochMilli(fromMillis).atZone(zone).toLocalDate()

    /** The last local day (inclusive) of this range in [zone]. */
    fun lastLocalDay(zone: ZoneId): LocalDate =
        java.time.Instant.ofEpochMilli(toMillisExclusive - 1).atZone(zone).toLocalDate()

    /**
     * The (start, end) UTC-midnight millis the M3 date-range picker uses to
     * represent this range's first and last local day in [zone].
     */
    fun toPickerMillis(zone: ZoneId): Pair<Long, Long> =
        pickerMillisOf(firstLocalDay(zone)) to pickerMillisOf(lastLocalDay(zone))

    companion object {
        /**
         * The range covering the local days [first]..[last] inclusive in [zone]:
         * from the start of [first] to the start of the day after [last]. The
         * instants come from the zone rules, so a 23 h or 25 h day is exact.
         */
        fun ofLocalDays(first: LocalDate, last: LocalDate, zone: ZoneId): GalleryDateRange =
            GalleryDateRange(
                fromMillis = first.atStartOfDay(zone).toInstant().toEpochMilli(),
                toMillisExclusive = last.plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli(),
            )

        /** The M3 picker's UTC-midnight millis for [day]. */
        fun pickerMillisOf(day: LocalDate): Long =
            day.atStartOfDay(java.time.ZoneOffset.UTC).toInstant().toEpochMilli()

        /**
         * The range for the picker's selection: UTC-midnight [startMillis] and
         * [endMillis] (a single-day pick when null) become local days in [zone].
         */
        fun fromPickerMillis(startMillis: Long, endMillis: Long?, zone: ZoneId): GalleryDateRange {
            fun day(m: Long) = java.time.Instant.ofEpochMilli(m).atZone(java.time.ZoneOffset.UTC).toLocalDate()
            return ofLocalDays(day(startMillis), day(endMillis ?: startMillis), zone)
        }
    }
}

/** "Aug 10, 2026 – Aug 24, 2026": the first and last local day of [range]. */
fun formatDateRange(
    range: GalleryDateRange,
    formatter: java.time.format.DateTimeFormatter,
    zone: ZoneId,
): String {
    return "${formatter.format(range.firstLocalDay(zone))} – ${formatter.format(range.lastLocalDay(zone))}"
}

enum class GallerySortProperty {
    DATE,
    SIZE,
    NAME
}

enum class GallerySortDirection {
    DESC,
    ASC
}

@Immutable
data class GalleryItem(
    val primaryMediaItem: MediaItem,
    val companionMediaItem: MediaItem? = null,
    /**
     * Confidence of the RAW/JPEG pairing behind [companionMediaItem]. Only
     * an exact (1.00) stem-match pair is sent as a lineage edge on upload;
     * a capture-time guess (0.95) waits for the user in the lineage
     * review screen.
     */
    val companionConfidence: Double = 0.0,
    val lineageStatus: String = "Unpaired",
    val isOffloaded: Boolean = false,
    val backupStatus: String = "NOT_ENQUEUED",
    /** What the server last said about the item's node: "live", "trashed", "missing" or "" (unknown). */
    val serverState: String = "",
    /** Filled in after the load by the background motion-photo scan; false until known. */
    val isMotionPhoto: Boolean = false,
) {
    val mediaItem: MediaItem get() = primaryMediaItem
    val isPair: Boolean get() = companionMediaItem != null
    /** Uploaded, then trashed in branchDAM: it no longer reads as backed up. */
    val isTrashedOnServer: Boolean get() = serverState == "trashed" && backupStatus == "COMPLETED"
    val isBackedUp: Boolean get() = (backupStatus == "COMPLETED" && !isTrashedOnServer) || isOffloaded
    val isPendingUpload: Boolean get() = backupStatus == "PENDING" || backupStatus == "IN_PROGRESS"
    val isUploadFailed: Boolean get() = backupStatus == "FAILED"
}

/** A photo the server trashed everywhere and asks this phone to remove. */
@Immutable
data class PendingRemovalItem(
    val id: Long,
    /** The camera-roll item's content URI. */
    val contentUri: String,
    val fileName: String,
)

/** Progress of a background Gallery upload-enqueue batch. */
@Immutable
data class UploadBatchProgress(
    val completed: Int,
    val total: Int,
    val succeeded: Int,
    val failed: Int,
    val isDone: Boolean,
)

class GalleryViewModel(application: Application) : AndroidViewModel(application) {

    private val prefs = application.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)

    private val _folderSelection = MutableStateFlow(GalleryFolderPrefs.read(prefs))

    /** Folders shown under "All folders"; empty means all, unless [noFoldersSelected]. */
    val includedFolders: StateFlow<Set<String>> = _folderSelection
        .map { it.folders }
        .stateIn(viewModelScope, SharingStarted.Eagerly, _folderSelection.value.folders)

    /** True when the user has unchecked every folder in Settings. */
    val noFoldersSelected: StateFlow<Boolean> = _folderSelection
        .map { it.noneSelected }
        .stateIn(viewModelScope, SharingStarted.Eagerly, _folderSelection.value.noneSelected)

    private val pendingServerTrashStore = PendingServerTrashStore(prefs)

    private val _pendingServerTrash = MutableStateFlow(pendingServerTrashStore.items())

    /**
     * Photos deleted in another app that wait for "Also trash on server?"
     * (deleteDefault `ask`): the banner "N photos deleted on phone".
     */
    val pendingServerTrash: StateFlow<List<PendingServerTrash>> = _pendingServerTrash.asStateFlow()

    private val prefListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == BranchDamKeys.INCLUDED_GALLERY_FOLDERS || key == BranchDamKeys.NO_GALLERY_FOLDERS_SELECTED) {
            _folderSelection.value = GalleryFolderPrefs.read(prefs)
        } else if (key == BranchDamKeys.TRASH_PENDING_SERVER) {
            _pendingServerTrash.value = pendingServerTrashStore.items()
        }
    }

    private val _items = MutableStateFlow<List<GalleryItem>>(emptyList())
    val items: StateFlow<List<GalleryItem>> = _items.asStateFlow()

    private val _selectedMediaTypes = MutableStateFlow(readMediaTypes())

    /** Media types the Gallery is narrowed to; empty means all. */
    val selectedMediaTypes: StateFlow<Set<GalleryMediaType>> = _selectedMediaTypes.asStateFlow()

    private val _selectedFolders = MutableStateFlow(
        prefs.getStringSet(BranchDamKeys.GALLERY_FILTER_FOLDERS, null)?.toSet() ?: emptySet()
    )

    /** Folders the Gallery is narrowed to; empty means all folders Settings allows. */
    val selectedFolders: StateFlow<Set<String>> = _selectedFolders.asStateFlow()

    private val _selectedStatuses = MutableStateFlow(readStatuses())

    /** Backup statuses the Gallery is narrowed to; empty means all. */
    val selectedStatuses: StateFlow<Set<GalleryBackupStatus>> = _selectedStatuses.asStateFlow()

    /** `IS_FAVORITE` exists from API 30; below it the favorites filter is hidden and inert. */
    val favoritesSupported: Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    private val _favoritesOnly = MutableStateFlow(
        favoritesSupported && prefs.getBoolean(BranchDamKeys.GALLERY_FILTER_FAVORITES, false)
    )
    val favoritesOnly: StateFlow<Boolean> = _favoritesOnly.asStateFlow()

    private val _pairsOnly = MutableStateFlow(prefs.getBoolean(BranchDamKeys.GALLERY_FILTER_PAIRS, false))
    val pairsOnly: StateFlow<Boolean> = _pairsOnly.asStateFlow()

    private val _dateRange = MutableStateFlow(readDateRange())

    /** Date window the Gallery is narrowed to; null means any date. */
    val dateRange: StateFlow<GalleryDateRange?> = _dateRange.asStateFlow()

    private val _selectedCollection = MutableStateFlow(readCollection())

    /**
     * The server collection whose dates set [dateRange], or null. Picking a
     * manual range or clearing the filters drops it.
     */
    val selectedCollection: StateFlow<SelectedCollection?> = _selectedCollection.asStateFlow()

    private val _collectionsState = MutableStateFlow<CollectionsState>(CollectionsState.Idle)

    /** The "Server collection" section of the filter sheet; see [loadCollections]. */
    val collectionsState: StateFlow<CollectionsState> = _collectionsState.asStateFlow()

    /** Number of active filter selections, for the badge on the filter icon. */
    val activeFilterCount: StateFlow<Int> = combine(
        combine(_selectedMediaTypes, _selectedFolders, _selectedStatuses, _favoritesOnly, _pairsOnly) {
                types, folders, statuses, favorites, pairs ->
            types.size + folders.size + statuses.size + (if (favorites) 1 else 0) + (if (pairs) 1 else 0)
        },
        _dateRange,
    ) { count, range -> count + (if (range != null) 1 else 0) }
        .stateIn(viewModelScope, SharingStarted.Eagerly, 0)

    private val _availableFolders = MutableStateFlow<List<String>>(emptyList())
    val availableFolders: StateFlow<List<String>> = _availableFolders.asStateFlow()

    private val _selectedSortProperty = MutableStateFlow(GallerySortProperty.DATE)
    val selectedSortProperty: StateFlow<GallerySortProperty> = _selectedSortProperty.asStateFlow()

    private val _selectedSortDirection = MutableStateFlow(GallerySortDirection.DESC)
    val selectedSortDirection: StateFlow<GallerySortDirection> = _selectedSortDirection.asStateFlow()

    private val _grouping = MutableStateFlow(
        GalleryGrouping.entries.firstOrNull { it.name == prefs.getString(BranchDamKeys.GALLERY_GROUPING, null) }
            ?: GalleryGrouping.DAY
    )
    val grouping: StateFlow<GalleryGrouping> = _grouping.asStateFlow()

    private data class Filters(
        val types: Set<GalleryMediaType>,
        val folders: Set<String>,
        val statuses: Set<GalleryBackupStatus>,
        val favoritesOnly: Boolean,
        val pairsOnly: Boolean,
        val dateRange: GalleryDateRange? = null,
    )

    private val filters = combine(
        combine(_selectedMediaTypes, _selectedFolders, _selectedStatuses, _favoritesOnly, _pairsOnly, ::Filters),
        _dateRange,
    ) { base, range -> base.copy(dateRange = range) }

    /** The filtered, sorted items together with the sort they were produced under. */
    data class DisplayedGallery(val items: List<GalleryItem>, val sortProperty: GallerySortProperty)

    val displayed: StateFlow<DisplayedGallery> = combine(
        _items,
        filters,
        combine(_selectedSortProperty, _selectedSortDirection, _folderSelection) { sortProp, sortDir, folders -> Triple(sortProp, sortDir, folders) }
    ) { items, filters, (sortProp, sortDir, folderSelection) ->
        val chosen = filters.folders
        var filtered = items.filter { item ->
            val passesType = filters.types.isEmpty() || filters.types.any { it.matches(item) }
            val passesStatus = filters.statuses.isEmpty() || filters.statuses.any { it.matches(item) }
            val passesFavorite = !filters.favoritesOnly || item.primaryMediaItem.isFavorite ||
                item.companionMediaItem?.isFavorite == true
            val passesPair = !filters.pairsOnly || item.companionMediaItem != null
            val passesDate = filters.dateRange?.contains(item.primaryMediaItem.sortDateMillis) ?: true

            val passesFolder = if (chosen.isEmpty()) {
                passesSettingsFolders(item, folderSelection)
            } else {
                chosen.any { item.primaryMediaItem.folderName.equals(it, ignoreCase = true) } ||
                    (item.companionMediaItem != null && chosen.any { item.companionMediaItem.folderName.equals(it, ignoreCase = true) })
            }
            passesType && passesStatus && passesFavorite && passesPair && passesDate && passesFolder
        }

        when (sortProp) {
            GallerySortProperty.DATE -> {
                filtered = if (sortDir == GallerySortDirection.DESC) {
                    filtered.sortedByDescending { it.primaryMediaItem.sortDateMillis }
                } else {
                    filtered.sortedBy { it.primaryMediaItem.sortDateMillis }
                }
            }
            GallerySortProperty.SIZE -> {
                filtered = if (sortDir == GallerySortDirection.DESC) {
                    filtered.sortedByDescending { it.primaryMediaItem.sizeBytes + (it.companionMediaItem?.sizeBytes ?: 0L) }
                } else {
                    filtered.sortedBy { it.primaryMediaItem.sizeBytes + (it.companionMediaItem?.sizeBytes ?: 0L) }
                }
            }
            GallerySortProperty.NAME -> {
                filtered = if (sortDir == GallerySortDirection.DESC) {
                    filtered.sortedByDescending { it.primaryMediaItem.displayName }
                } else {
                    filtered.sortedBy { it.primaryMediaItem.displayName }
                }
            }
        }
        DisplayedGallery(filtered, sortProp)
    }.flowOn(defaultDispatcher)
    .stateIn(viewModelScope, SharingStarted.Eagerly, DisplayedGallery(emptyList(), GallerySortProperty.DATE))

    val displayedItems: StateFlow<List<GalleryItem>> = displayed
        .map { it.items }
        .stateIn(viewModelScope, SharingStarted.Eagerly, emptyList())

    /**
     * While a collection is active: the items in its date range this phone has
     * not backed up (NOT_ENQUEUED or FAILED). Two folder choices narrow it
     * further: the Settings folders and, when any are selected, the Gallery's
     * Folders filter (a statement of *what* to upload). The transient Gallery
     * filters (status, type, ...) never change what "Upload all" would send.
     */
    val collectionBanner: StateFlow<CollectionBanner?> = combine(
        _items, _dateRange, _selectedCollection, _folderSelection, _selectedFolders,
    ) { items, range, collection, folderSelection, chipFolders ->
        if (collection == null || range == null) return@combine null
        CollectionBanner(
            range = range,
            folders = chipFolders.sorted(),
            missing = items.filter { item ->
                range.contains(item.primaryMediaItem.sortDateMillis) &&
                    passesSettingsFolders(item, folderSelection) &&
                    (chipFolders.isEmpty() ||
                        chipFolders.any { item.primaryMediaItem.folderName.equals(it, ignoreCase = true) } ||
                        (item.companionMediaItem != null &&
                            chipFolders.any { item.companionMediaItem.folderName.equals(it, ignoreCase = true) })) &&
                    item.isMissingFromServer()
            },
        )
    }.flowOn(defaultDispatcher)
        .stateIn(viewModelScope, SharingStarted.Eagerly, null)

    private fun passesSettingsFolders(item: GalleryItem, selection: com.branchdam.mobile.ui.settings.GalleryFolderSelection): Boolean {
        if (selection.noneSelected) return false
        val included = selection.folders
        if (included.isEmpty()) return true
        return included.contains(item.primaryMediaItem.folderName) ||
            (item.companionMediaItem != null && included.contains(item.companionMediaItem.folderName))
    }

    private val _isLoading = MutableStateFlow(true)
    val isLoading: StateFlow<Boolean> = _isLoading.asStateFlow()

    private val _loadError = MutableStateFlow<String?>(null)
    val loadError: StateFlow<String?> = _loadError.asStateFlow()

    private val deleteCoordinator = MediaDeleteCoordinator(viewModelScope) { ioDispatcher }
    private val deleteJournal = GalleryDeleteJournal(prefs)

    /** The URIs of the latest user delete, to hand to recovery if this ViewModel dies first. */
    @Volatile
    private var journaledUris: List<String> = emptyList()

    private val _selectedItemIds = MutableStateFlow<Set<Long>>(emptySet())
    val selectedItemIds: StateFlow<Set<Long>> = _selectedItemIds.asStateFlow()

    // Declared before init because loadItems() -> refreshPendingRemovals() can
    // resume on the main dispatcher before later properties are initialized.
    private val _pendingRemovals = MutableStateFlow<List<PendingRemovalItem>>(emptyList())

    /**
     * Photos the server trashed "everywhere" that the user has not decided
     * on: the banner "Server trashed N photos. Remove from phone?".
     */
    val pendingRemovals: StateFlow<List<PendingRemovalItem>> = _pendingRemovals.asStateFlow()

    private val uploadBatchLock = Any()
    private var activeUploadBatchId = 0L

    private val _uploadBatchProgress = MutableStateFlow<UploadBatchProgress?>(null)
    val uploadBatchProgress: StateFlow<UploadBatchProgress?> = _uploadBatchProgress.asStateFlow()

    /** Dismisses a completed upload batch progress message so it is not replayed. */
    fun clearUploadBatchProgress() {
        synchronized(uploadBatchLock) {
            if (_uploadBatchProgress.value?.isDone == true) {
                _uploadBatchProgress.value = null
            }
        }
    }

    private val fallbackUploadScope: CoroutineScope by lazy {
        CoroutineScope(SupervisorJob() + ioDispatcher)
    }

    private val uploadScope: CoroutineScope
        get() = appScope
            ?: (getApplication<Application>() as? BranchDamApplication)?.appScope
            ?: fallbackUploadScope

    private val motionIndex = MotionPhotoIndex(
        File(application.noBackupFilesDir, MotionPhotoIndex.FILE_NAME),
    ) { uri -> motionPhotoDetector(application, uri) }

    /** Resolved flags keyed by `uri|modified|size`, so a republished list keeps its badges. */
    private val motionFlags = ConcurrentHashMap<String, Boolean>()
    private var motionScanJob: Job? = null

    init {
        prefs.registerOnSharedPreferenceChangeListener(prefListener)
        loadItems()
        // A server asset saved to the phone is a new local item.
        viewModelScope.launch {
            com.branchdam.mobile.servergallery.SavedMediaSignal.saved.collect { loadItems() }
        }
    }

    /**
     * Answers "Also trash on server?" for [uris] of the pending list: each
     * gets a delete event with scope `everywhere` ([alsoOnServer]) or `here`,
     * then leaves the list. An item whose event could not be recorded (the
     * engine is not open yet) stays pending. [onFinished] gets how many were
     * answered.
     */
    fun answerPendingServerTrash(
        context: Context,
        uris: Set<String>,
        alsoOnServer: Boolean,
        onFinished: (Int) -> Unit = {},
    ) {
        val scope = deleteScope(alsoOnServer)
        viewModelScope.launch {
            val answered = withContext(ioDispatcher) {
                val done = pendingServerTrashStore.items()
                    .map { it.contentUri }
                    .filter { it in uris && enqueueDeleteEvent(it, scope).isNotEmpty() }
                pendingServerTrashStore.removeAll(done)
                done
            }
            _pendingServerTrash.value = pendingServerTrashStore.items()
            if (answered.isNotEmpty()) {
                try {
                    SyncScheduler.triggerImmediateSync(context)
                } catch (e: Exception) {
                    Log.w(TAG, "triggerImmediateSync failed", e)
                }
            }
            onFinished(answered.size)
        }
    }

    override fun onCleared() {
        super.onCleared()
        motionScanJob?.cancel()
        deleteJournal.release(journaledUris)
        prefs.unregisterOnSharedPreferenceChangeListener(prefListener)
    }

    fun loadItems() {
        refreshPendingRemovals()
        _pendingServerTrash.value = pendingServerTrashStore.items()
        viewModelScope.launch {
            _isLoading.value = true
            try {
                // Phase 1: Fast initial query (top 100 recent items) for <30ms time-to-first-frame
                val initialItems = withContext(ioDispatcher) {
                    val context = getApplication<Application>()
                    val fastImages = MediaScanner.queryRecentImages(context, limit = 100)
                    val fastVideos = MediaScanner.queryRecentVideos(context, limit = 30)
                    val fastAll = fastImages + fastVideos
                    val statuses = EngineHolder.getAllMediaStatuses()
                    val (fastResult, fastFolders) = processMediaItems(fastAll, statuses, EngineHolder.getServerStates())
                    _availableFolders.value = fastFolders
                    fastResult
                }
                _items.value = withMotionFlags(initialItems)
                startMotionPhotoScan()
                _isLoading.value = false
                _loadError.value = null

                // Phase 2: Full background scan for complete gallery history
                withContext(ioDispatcher) {
                    val context = getApplication<Application>()
                    // limit = 0: no cap, so the whole camera roll loads.
                    val fullImages = MediaScanner.queryRecentImages(context, limit = 0)
                    val fullVideos = MediaScanner.queryRecentVideos(context, limit = 0)
                    val fullAll = fullImages + fullVideos
                    if (fullAll.size > initialItems.size) {
                        val statuses = EngineHolder.getAllMediaStatuses()
                        val (fullResult, fullFolders) = processMediaItems(fullAll, statuses, EngineHolder.getServerStates())
                        _availableFolders.value = fullFolders
                        _items.value = withMotionFlags(fullResult)
                        startMotionPhotoScan()
                    }
                    // The scan is complete: a persisted folder filter that
                    // is not in it any more is dropped silently.
                    pruneMissingFolders(_availableFolders.value)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "loadItems failed", t)
                if (_items.value.isEmpty()) {
                    _loadError.value = t.message
                        ?: getApplication<Application>().getString(R.string.gallery_load_failed)
                }
            } finally {
                _isLoading.value = false
            }
        }
    }

    private fun motionKey(m: MediaItem) = "${m.contentUri}|${m.dateModifiedUnix}|${m.sizeBytes}"

    private fun withMotionFlags(list: List<GalleryItem>): List<GalleryItem> {
        if (motionFlags.isEmpty()) return list
        return list.map { g ->
            val flag = motionFlags[motionKey(g.primaryMediaItem)] ?: return@map g
            if (flag == g.isMotionPhoto) g else g.copy(isMotionPhoto = flag)
        }
    }

    /**
     * Fills missing motion-photo entries for JPEG/HEIC stills off the main
     * thread: at most [MOTION_SCAN_CONCURRENCY] reads at once, yielding between
     * items, republishing in batches. Replaces any scan already running.
     */
    private fun startMotionPhotoScan() {
        motionScanJob?.cancel()
        val snapshot = _items.value
        motionScanJob = viewModelScope.launch(ioDispatcher) {
            val gate = Semaphore(MOTION_SCAN_CONCURRENCY)
            var sinceFlush = 0
            val todo = snapshot.map { it.primaryMediaItem }
                .filter { MotionPhotoIndex.isCandidate(it.mimeType) && motionFlags[motionKey(it)] == null }
            try {
                coroutineScope {
                    todo.chunked(MOTION_PUBLISH_BATCH).forEach { batch ->
                        batch.map { m ->
                            async {
                                gate.withPermit {
                                    ensureActive()
                                    val r = motionIndex.resolve(m.contentUri, m.mimeType, m.dateModifiedUnix, m.sizeBytes)
                                    motionFlags[motionKey(m)] = r
                                    yield()
                                }
                            }
                        }.awaitAll()
                        sinceFlush += batch.size
                        // Persist progress so a process kill mid-scan keeps what was resolved.
                        motionIndex.flush()
                        // Only republish when a batch found a motion photo; false is the default.
                        if (batch.any { motionFlags[motionKey(it)] == true }) {
                            _items.update { withMotionFlags(it) }
                        }
                    }
                }
            } finally {
                if (sinceFlush > 0 || todo.isNotEmpty()) motionIndex.flush()
            }
        }
    }

    internal fun processMediaItems(
        allItems: List<MediaItem>,
        allStatuses: Map<String, String>,
        serverStates: Map<String, String> = emptyMap(),
    ): Pair<List<GalleryItem>, List<String>> {
        fun stateOf(item: MediaItem?): String? = item?.let {
            serverStates[it.contentUri] ?: serverStates[it.filePath] ?: serverStates[it.displayName]
        }
        val pairs = PairDetector.findPairs(allItems)
        val pairedRawIds = mutableSetOf<Long>()
        val pairedJpegIds = mutableSetOf<Long>()
        val pairMapByJpegId = mutableMapOf<Long, com.branchdam.mobile.lineage.LineagePair>()

        for (pair in pairs) {
            pairedRawIds.add(pair.masterRaw.id)
            pairedJpegIds.add(pair.derivativeJpeg.id)
            pairMapByJpegId[pair.derivativeJpeg.id] = pair
        }

        val resultList = mutableListOf<GalleryItem>()

        for (item in allItems) {
            if (pairedRawIds.contains(item.id)) {
                // Grouped under companion JPEG card
                continue
            }

            if (pairedJpegIds.contains(item.id)) {
                val pair = pairMapByJpegId[item.id]
                val companionRaw = pair?.masterRaw

                val jpegStatus = allStatuses[item.contentUri]
                    ?: allStatuses[item.filePath]
                    ?: allStatuses[item.displayName]
                    ?: "NOT_ENQUEUED"
                val rawStatus = companionRaw?.let {
                    allStatuses[it.contentUri]
                        ?: allStatuses[it.filePath]
                        ?: allStatuses[it.displayName]
                } ?: "NOT_ENQUEUED"

                val combinedStatus = when {
                    jpegStatus == "FAILED" || rawStatus == "FAILED" -> "FAILED"
                    jpegStatus == "PENDING" || rawStatus == "PENDING" || jpegStatus == "IN_PROGRESS" || rawStatus == "IN_PROGRESS" -> "PENDING"
                    jpegStatus == "OFFLOADED" || rawStatus == "OFFLOADED" -> "OFFLOADED"
                    jpegStatus == "COMPLETED" || rawStatus == "COMPLETED" -> "COMPLETED"
                    else -> "NOT_ENQUEUED"
                }
                val isOffloaded = combinedStatus == "OFFLOADED"
                // A pair reads as trashed when either file is.
                val pairState = listOf(stateOf(item), stateOf(companionRaw))
                    .let { s -> if ("trashed" in s) "trashed" else s.firstNotNullOfOrNull { it } ?: "" }

                resultList.add(
                    GalleryItem(
                        primaryMediaItem = item,
                        companionMediaItem = companionRaw,
                        companionConfidence = pair?.confidence ?: 0.0,
                        lineageStatus = "RAW+JPEG",
                        isOffloaded = isOffloaded,
                        backupStatus = combinedStatus,
                        serverState = pairState,
                    )
                )
            } else {
                val backupStatus = allStatuses[item.contentUri]
                    ?: allStatuses[item.filePath]
                    ?: allStatuses[item.displayName]
                    ?: "NOT_ENQUEUED"
                val isOffloaded = backupStatus == "OFFLOADED"
                val status = if (item.isDng) "RAW" else "Unpaired"
                resultList.add(
                    GalleryItem(
                        primaryMediaItem = item,
                        companionMediaItem = null,
                        lineageStatus = status,
                        isOffloaded = isOffloaded,
                        backupStatus = backupStatus,
                        serverState = stateOf(item) ?: "",
                    )
                )
            }
        }

        val folderList = resultList.map { it.primaryMediaItem.folderName }.filter { it.isNotBlank() }.toSet().sorted()

        return Pair(resultList, folderList)
    }

    fun toggleSelection(id: Long) {
        _selectedItemIds.update { current ->
            if (current.contains(id)) current - id else current + id
        }
    }

    fun selectAll() {
        _selectedItemIds.value = displayedItems.value.filter { !it.isOffloaded }.map { it.mediaItem.id }.toSet()
    }

    /** Toggles all selectable items of one date section together. */
    fun toggleSection(items: List<GalleryItem>) {
        val ids = items.mapNotNull { item -> item.mediaItem.id.takeUnless { item.isOffloaded } }.toSet()
        if (ids.isEmpty()) return
        _selectedItemIds.update { current ->
            if (current.containsAll(ids)) current - ids else current + ids
        }
    }

    fun clearSelection() {
        _selectedItemIds.value = emptySet()
    }

    /** How many selected items are trashed on the server (upload asks first). */
    fun selectedTrashedCount(): Int {
        val selectedIds = _selectedItemIds.value
        return _items.value.count { selectedIds.contains(it.mediaItem.id) && it.isTrashedOnServer }
    }

    /**
     * Uploads the selection. Items trashed on the server are skipped unless
     * [includeTrashed] (the user answered "Trashed on server — upload again?").
     */
    fun uploadSelectedItems(context: Context, includeTrashed: Boolean = false, onComplete: (Int) -> Unit) {
        val selectedIds = _selectedItemIds.value
        uploadItems(
            context,
            _items.value.filter {
                selectedIds.contains(it.mediaItem.id) && !it.isOffloaded && (includeTrashed || !it.isTrashedOnServer)
            },
            onComplete,
            reuploadTrashed = includeTrashed,
        )
    }

    /**
     * Uploads exactly the items [collectionBanner] counts (in the collection's
     * dates, NOT_ENQUEUED or FAILED) through the same path as a manual upload.
     * [onComplete] gets how many were enqueued.
     */
    fun uploadCollectionMissing(context: Context, onComplete: (Int) -> Unit) {
        uploadItems(context, collectionBanner.value?.missing.orEmpty(), onComplete)
    }

    private fun uploadItems(
        context: Context,
        itemsToUpload: List<GalleryItem>,
        onComplete: (Int) -> Unit,
        reuploadTrashed: Boolean = false,
    ) {
        if (itemsToUpload.isEmpty()) {
            clearSelection()
            onComplete(0)
            return
        }

        val appContext = context.applicationContext ?: context
        val previousStatuses = itemsToUpload.associate { it.mediaItem.id to it.backupStatus }
        val targetIds = previousStatuses.keys
        val total = itemsToUpload.size

        clearSelection()
        _items.update { list ->
            list.map { item ->
                if (item.mediaItem.id in targetIds && !item.isOffloaded) {
                    item.copy(backupStatus = "PENDING")
                } else item
            }
        }
        val batchId = synchronized(uploadBatchLock) {
            val id = ++activeUploadBatchId
            _uploadBatchProgress.value = UploadBatchProgress(
                completed = 0,
                total = total,
                succeeded = 0,
                failed = 0,
                isDone = false,
            )
            id
        }

        uploadScope.launch(ioDispatcher) {
            var completed = 0
            var succeeded = 0
            var failed = 0
            val firstSyncTriggered = AtomicBoolean(false)

            coroutineScope {
                itemsToUpload.map { item ->
                    async {
                        uploadEnqueueGate.withPermit {
                            val reupload = reuploadTrashed && item.isTrashedOnServer
                            val ok = try {
                                enqueueItemSuspending?.invoke(appContext, item, reupload)
                                    ?: enqueueGalleryItem(appContext, item, reupload)
                            } catch (ce: CancellationException) {
                                throw ce
                            } catch (e: Exception) {
                                Log.w(TAG, "enqueueGalleryItem failed for ${item.mediaItem.contentUri}", e)
                                false
                            }

                            if (ok) {
                                if (firstSyncTriggered.compareAndSet(false, true)) {
                                    triggerImmediateSync(appContext)
                                }
                            } else {
                                val prevStatus = previousStatuses[item.mediaItem.id] ?: item.backupStatus
                                _items.update { list ->
                                    list.map { cur ->
                                        if (cur.mediaItem.id == item.mediaItem.id && !cur.isOffloaded) {
                                            cur.copy(backupStatus = prevStatus)
                                        } else cur
                                    }
                                }
                            }

                            synchronized(uploadBatchLock) {
                                if (ok) {
                                    succeeded++
                                } else {
                                    failed++
                                }
                                completed++
                                if (batchId == activeUploadBatchId) {
                                    _uploadBatchProgress.value = UploadBatchProgress(
                                        completed = completed,
                                        total = total,
                                        succeeded = succeeded,
                                        failed = failed,
                                        isDone = false,
                                    )
                                }
                            }
                        }
                    }
                }.awaitAll()
            }

            val (successCount, failCount) = synchronized(uploadBatchLock) { succeeded to failed }
            if (successCount > 0) {
                triggerImmediateSync(appContext)
            }
            synchronized(uploadBatchLock) {
                if (batchId == activeUploadBatchId) {
                    _uploadBatchProgress.value = UploadBatchProgress(
                        completed = total,
                        total = total,
                        succeeded = successCount,
                        failed = failCount,
                        isDone = true,
                    )
                }
            }
            withContext(Dispatchers.Main) {
                onComplete(successCount)
            }
        }
    }

    /**
     * Uploads one item. An item trashed on the server is refused (false)
     * unless [includeTrashed]: callers ask the user first.
     */
    fun uploadItem(context: Context, mediaItem: MediaItem, includeTrashed: Boolean = false, onComplete: (Boolean) -> Unit) {
        val galleryItem = _items.value.find { it.primaryMediaItem.id == mediaItem.id || it.companionMediaItem?.id == mediaItem.id }
            ?: GalleryItem(primaryMediaItem = mediaItem)
        val primary = galleryItem.primaryMediaItem
        if (galleryItem.isTrashedOnServer && !includeTrashed) {
            onComplete(false)
            return
        }

        val appContext = context.applicationContext ?: context
        uploadScope.launch(ioDispatcher) {
            // The offload lookup is a blocking engine call: keep it off
            // the main thread, on the same dispatcher as the enqueue.
            if (EngineHolder.isMediaOffloaded(mediaItem.contentUri)) {
                withContext(Dispatchers.Main) { onComplete(false) }
                return@launch
            }
            val success = enqueueGalleryItem(appContext, galleryItem, includeTrashed && galleryItem.isTrashedOnServer)
            if (success) {
                _items.update { list ->
                    list.map { item ->
                        if (item.primaryMediaItem.id == primary.id) {
                            item.copy(backupStatus = "PENDING")
                        } else item
                    }
                }
                triggerImmediateSync(appContext)
            }
            withContext(Dispatchers.Main) {
                onComplete(success)
            }
        }
    }

    /**
     * [reupload] is the user's confirmed "Trashed on server — upload again?":
     * the engine is told first, so this enqueue re-queues the completed row
     * and sends the bytes instead of answering from it.
     */
    private fun enqueueGalleryItem(context: Context, item: GalleryItem, reupload: Boolean = false): Boolean {
        val primary = item.primaryMediaItem
        val companion = item.companionMediaItem
        if (reupload) {
            requestReupload(primary.contentUri)
            if (companion != null) requestReupload(companion.contentUri)
        }

        val primaryId = UploadStaging.enqueue(context, primary, enqueueMedia = enqueueMedia)
        if (primaryId > 0L) {
            UploadStaging.enqueueMicroVideo(
                context,
                primary,
                enqueueMedia = enqueueMedia,
                enqueueLineageEvent = enqueueLineageEvent,
                statusProvider = mediaStatusProvider,
            )
        }
        var companionId = 0L
        if (companion != null) {
            companionId = UploadStaging.enqueue(context, companion, enqueueMedia = enqueueMedia)
            if (primaryId > 0L && companionId > 0L && LineageReview.isAutomatic(item.companionConfidence)) {
                val eventId = enqueueLineageEvent(
                    companion.contentUri,
                    primary.contentUri,
                    "DERIVED_FROM",
                    "android_camera_pair",
                    1.00,
                )
                if (eventId.isEmpty()) {
                    // The edge was not recorded (the engine is not open
                    // yet): the media upload still stands, but the edge
                    // is missing.
                    Log.w(TAG, "lineage edge not recorded: ${companion.contentUri} -> ${primary.contentUri}")
                }
            }
        }
        return primaryId > 0L || companionId > 0L
    }

    fun getItemById(id: Long): GalleryItem? {
        return _items.value.find { it.primaryMediaItem.id == id || it.companionMediaItem?.id == id }
    }

    fun toggleMediaType(type: GalleryMediaType) {
        clearSelection()
        val next = _selectedMediaTypes.value.let { if (type in it) it - type else it + type }
        _selectedMediaTypes.value = next
        prefs.edit().putStringSet(BranchDamKeys.GALLERY_FILTER_MEDIA_TYPES, next.map { it.name }.toSet()).apply()
    }

    fun toggleFolder(folder: String) {
        clearSelection()
        val next = _selectedFolders.value.let { if (it.contains(folder)) it - folder else it + folder }
        _selectedFolders.value = next
        prefs.edit().putStringSet(BranchDamKeys.GALLERY_FILTER_FOLDERS, next).apply()
    }

    fun toggleStatus(status: GalleryBackupStatus) {
        clearSelection()
        val next = _selectedStatuses.value.let { if (status in it) it - status else it + status }
        _selectedStatuses.value = next
        prefs.edit().putStringSet(BranchDamKeys.GALLERY_FILTER_STATUSES, next.map { it.name }.toSet()).apply()
    }

    fun toggleFavoritesOnly() {
        if (!favoritesSupported) return
        clearSelection()
        val next = !_favoritesOnly.value
        _favoritesOnly.value = next
        prefs.edit().putBoolean(BranchDamKeys.GALLERY_FILTER_FAVORITES, next).apply()
    }

    fun togglePairsOnly() {
        clearSelection()
        val next = !_pairsOnly.value
        _pairsOnly.value = next
        prefs.edit().putBoolean(BranchDamKeys.GALLERY_FILTER_PAIRS, next).apply()
    }

    /** Sets a manual date range (or clears it); either way the collection is dropped. */
    fun setDateRange(range: GalleryDateRange?) {
        applyDateRange(range, collection = null)
    }

    /**
     * Scopes the Gallery to [collection]'s dates (a missing bound is
     * open-ended) and remembers it with the other filters. A collection
     * without usable dates is ignored.
     */
    fun selectCollection(collection: ServerCollection) {
        val range = collection.toDateRange() ?: return
        applyDateRange(range, SelectedCollection(collection.id, collection.name, collection.hasOtherFilters))
    }

    private fun applyDateRange(range: GalleryDateRange?, collection: SelectedCollection?) {
        clearSelection()
        _dateRange.value = range
        _selectedCollection.value = collection
        val editor = prefs.edit()
        if (collection == null) {
            editor.remove(BranchDamKeys.GALLERY_FILTER_COLLECTION_ID)
                .remove(BranchDamKeys.GALLERY_FILTER_COLLECTION_NAME)
                .remove(BranchDamKeys.GALLERY_FILTER_COLLECTION_DATES_ONLY)
        } else {
            editor.putLong(BranchDamKeys.GALLERY_FILTER_COLLECTION_ID, collection.id)
                .putString(BranchDamKeys.GALLERY_FILTER_COLLECTION_NAME, collection.name)
                .putBoolean(BranchDamKeys.GALLERY_FILTER_COLLECTION_DATES_ONLY, collection.datesOnly)
        }
        if (range == null) {
            editor.remove(BranchDamKeys.GALLERY_FILTER_DATE_FROM).remove(BranchDamKeys.GALLERY_FILTER_DATE_TO)
        } else {
            editor.putLong(BranchDamKeys.GALLERY_FILTER_DATE_FROM, range.fromMillis)
                .putLong(BranchDamKeys.GALLERY_FILTER_DATE_TO, range.toMillisExclusive)
        }
        editor.apply()
    }

    /** A persisted collection only counts together with the date range it set. */
    private fun readCollection(): SelectedCollection? {
        if (!prefs.contains(BranchDamKeys.GALLERY_FILTER_COLLECTION_ID) || readDateRange() == null) return null
        return SelectedCollection(
            id = prefs.getLong(BranchDamKeys.GALLERY_FILTER_COLLECTION_ID, 0L),
            name = prefs.getString(BranchDamKeys.GALLERY_FILTER_COLLECTION_NAME, "").orEmpty(),
            datesOnly = prefs.getBoolean(BranchDamKeys.GALLERY_FILTER_COLLECTION_DATES_ONLY, false),
        )
    }

    /**
     * Loads the server's collections for the filter sheet. Call it when the
     * sheet opens; a load already running is not started twice.
     */
    fun loadCollections() {
        if (_collectionsState.value == CollectionsState.Loading) return
        _collectionsState.value = CollectionsState.Loading
        viewModelScope.launch(ioDispatcher) {
            _collectionsState.value = try {
                val list = listCollections()
                    ?: throw IllegalStateException(getApplication<Application>().getString(R.string.gallery_filter_collection_unavailable))
                CollectionsState.Loaded(list)
            } catch (c: kotlinx.coroutines.CancellationException) {
                throw c
            } catch (t: Throwable) {
                Log.w(TAG, "loadCollections failed: $t")
                when (coreErrorCode(t.message)) {
                    CoreErrorCodes.AUTH_FAILED -> CollectionsState.AuthFailed
                    CoreErrorCodes.ACCOUNT_DISABLED -> CollectionsState.AccountDisabled
                    CoreErrorCodes.SERVER_UNSUPPORTED -> CollectionsState.Unsupported
                    else -> CollectionsState.Failed(t.message ?: t.toString())
                }
            }
        }
    }

    private fun readDateRange(): GalleryDateRange? {
        if (!prefs.contains(BranchDamKeys.GALLERY_FILTER_DATE_FROM) ||
            !prefs.contains(BranchDamKeys.GALLERY_FILTER_DATE_TO)
        ) return null
        val from = prefs.getLong(BranchDamKeys.GALLERY_FILTER_DATE_FROM, 0L)
        val to = prefs.getLong(BranchDamKeys.GALLERY_FILTER_DATE_TO, 0L)
        return if (to > from) GalleryDateRange(from, to) else null
    }

    fun clearFilters() {
        clearSelection()
        _dateRange.value = null
        _selectedCollection.value = null
        _selectedMediaTypes.value = emptySet()
        _selectedFolders.value = emptySet()
        _selectedStatuses.value = emptySet()
        _favoritesOnly.value = false
        _pairsOnly.value = false
        prefs.edit()
            .remove(BranchDamKeys.GALLERY_FILTER_MEDIA_TYPES)
            .remove(BranchDamKeys.GALLERY_FILTER_FOLDERS)
            .remove(BranchDamKeys.GALLERY_FILTER_STATUSES)
            .remove(BranchDamKeys.GALLERY_FILTER_FAVORITES)
            .remove(BranchDamKeys.GALLERY_FILTER_PAIRS)
            .remove(BranchDamKeys.GALLERY_FILTER_DATE_FROM)
            .remove(BranchDamKeys.GALLERY_FILTER_DATE_TO)
            .remove(BranchDamKeys.GALLERY_FILTER_COLLECTION_ID)
            .remove(BranchDamKeys.GALLERY_FILTER_COLLECTION_NAME)
            .remove(BranchDamKeys.GALLERY_FILTER_COLLECTION_DATES_ONLY)
            .remove(BranchDamKeys.GALLERY_FILTER_BACKED_UP)
            .apply()
    }

    /**
     * Reads the persisted status chips. The interim "Backed up only" toggle
     * (`GALLERY_FILTER_BACKED_UP`) migrates once to {Backed up, Cloud only}
     * and is then removed.
     */
    private fun readStatuses(): Set<GalleryBackupStatus> {
        if (prefs.contains(BranchDamKeys.GALLERY_FILTER_BACKED_UP)) {
            val legacy = prefs.getBoolean(BranchDamKeys.GALLERY_FILTER_BACKED_UP, false)
            val editor = prefs.edit().remove(BranchDamKeys.GALLERY_FILTER_BACKED_UP)
            if (legacy && !prefs.contains(BranchDamKeys.GALLERY_FILTER_STATUSES)) {
                editor.putStringSet(
                    BranchDamKeys.GALLERY_FILTER_STATUSES,
                    setOf(GalleryBackupStatus.BACKED_UP.name, GalleryBackupStatus.CLOUD_ONLY.name),
                )
            }
            editor.apply()
        }
        return prefs.getStringSet(BranchDamKeys.GALLERY_FILTER_STATUSES, null).orEmpty()
            .mapNotNull { name -> GalleryBackupStatus.entries.firstOrNull { it.name == name } }
            .toSet()
    }

    private fun readMediaTypes(): Set<GalleryMediaType> =
        prefs.getStringSet(BranchDamKeys.GALLERY_FILTER_MEDIA_TYPES, null).orEmpty()
            .mapNotNull { name -> GalleryMediaType.entries.firstOrNull { it.name == name } }
            .toSet()

    /** Drops persisted folder filters whose folder is no longer on the device. */
    private fun pruneMissingFolders(existing: List<String>) {
        val current = _selectedFolders.value
        // Under partial ("Select photos") access the scan only sees the picked
        // items, so a missing folder says nothing about the device.
        val context = getApplication<Application>()
        val access = mediaAccessLevel(Build.VERSION.SDK_INT) { perm ->
            ContextCompat.checkSelfPermission(context, perm) == PackageManager.PERMISSION_GRANTED
        }
        if (access != MediaAccessLevel.FULL) return
        // An empty scan (no media access yet) says nothing about which folders exist.
        if (current.isEmpty() || existing.isEmpty()) return
        val kept = current.filterTo(mutableSetOf()) { sel -> existing.any { it.equals(sel, ignoreCase = true) } }
        if (kept.size != current.size) {
            _selectedFolders.value = kept
            prefs.edit().putStringSet(BranchDamKeys.GALLERY_FILTER_FOLDERS, kept).apply()
        }
    }

    fun setGrouping(grouping: GalleryGrouping) {
        _grouping.value = grouping
        prefs.edit().putString(BranchDamKeys.GALLERY_GROUPING, grouping.name).apply()
    }

    fun setSort(property: GallerySortProperty, direction: GallerySortDirection) {
        _selectedSortProperty.value = property
        _selectedSortDirection.value = direction
    }

    /**
     * System delete confirmation the gallery screens must launch. MediaStore
     * refuses to delete camera-roll items this app did not create without
     * it on API 29+ (see [MediaStoreDeleter]).
     */
    val pendingDeleteConsent: StateFlow<PendingDeleteConsent?> get() = deleteCoordinator.pendingConsent

    fun onDeleteConsentLaunched(id: Long) = deleteCoordinator.onConsentLaunched(id)

    fun onDeleteConsentResult(approved: Boolean) = deleteCoordinator.onConsentResult(approved)

    /**
     * Reloads [pendingRemovals] from the core. A removal whose local file is
     * already gone is answered `not_found` right away (it needs nobody's
     * decision), so it never shows in the banner.
     */
    fun refreshPendingRemovals() {
        viewModelScope.launch {
            val context = getApplication<Application>()
            val pending = withContext(ioDispatcher) {
                val all = pendingRemovalsProvider()
                val gone = all.filter { !localItemExists(context, it.localId) }
                if (gone.isNotEmpty() && recordRemovalResults(gone.associate { it.id to REMOVAL_NOT_FOUND })) {
                    val goneIds = gone.mapTo(HashSet()) { it.id }
                    all.filter { it.id !in goneIds }
                } else {
                    all
                }
            }
            _pendingRemovals.value = pending.map { PendingRemovalItem(it.id, it.localId, it.fileName) }
        }
    }

    /**
     * Carries out the user's choice for the pending removals: [removeIds] are
     * deleted from the phone through one system confirmation, every other
     * pending removal is kept.
     *
     * Afterwards the items that were deleted are acked `removed` and the ones
     * the user kept `declined`. A removal the user chose to remove that was
     * not deleted stays pending. If the user cancels the system dialog
     * nothing is acked at all, so the banner stays. No delete event is
     * queued for a removed item: the server asked for it.
     */
    fun removePendingFromPhone(context: Context, removeIds: Set<Long>, onFinished: (Int) -> Unit = {}) {
        val pending = _pendingRemovals.value
        val toRemove = pending.filter { it.id in removeIds }
        val toKeep = pending.filter { it.id !in removeIds }
        if (toRemove.isEmpty()) {
            // Nothing to delete, so no dialog: the user kept them all.
            viewModelScope.launch {
                withContext(ioDispatcher) {
                    recordRemovalResults(toKeep.associate { it.id to REMOVAL_DECLINED })
                }
                refreshPendingRemovals()
                onFinished(0)
            }
            return
        }
        val uris = toRemove.map { it.contentUri }
        val accepted = deleteCoordinator.delete(deleterFactory(context), uris) { done ->
            val removed = toRemove.filter { it.contentUri in done.deleted }
            val cancelled = removed.isEmpty()
            if (!cancelled) {
                val results = LinkedHashMap<Long, String>()
                removed.forEach { results[it.id] = REMOVAL_REMOVED }
                toKeep.forEach { results[it.id] = REMOVAL_DECLINED }
                if (!recordRemovalResults(results)) {
                    Log.w(TAG, "recording ${results.size} removal answer(s) failed; they stay pending")
                }
                val removedUris = removed.mapTo(HashSet()) { it.contentUri }
                _items.update { list ->
                    list.filter {
                        it.primaryMediaItem.contentUri !in removedUris &&
                            it.companionMediaItem?.contentUri !in removedUris
                    }
                }
            }
            refreshPendingRemovals()
            withContext(Dispatchers.Main) { onFinished(removed.size) }
        }
        if (!accepted) {
            Log.w(TAG, "removal ignored: another delete is still waiting for confirmation")
            onFinished(0)
        }
    }

    /**
     * How many of [items] are copies saved from the server. The delete
     * confirmation uses it: deleting such a copy removes only the local
     * file, the server master stays. A check that can't answer counts as a
     * saved copy, because [deleteGalleryItems] keeps the master then too.
     */
    suspend fun countSavedCopies(items: List<GalleryItem>): Int = savedCopyUris(items).size

    /**
     * The content URIs of [items] that are copies saved from the server. A
     * check that cannot answer counts as saved, which keeps the server master.
     */
    suspend fun savedCopyUris(items: List<GalleryItem>): Set<String> = withContext(ioDispatcher) {
        items.map { it.primaryMediaItem.contentUri }.filterTo(HashSet()) { uri ->
            try {
                isDownloadedCopy(uri)
            } catch (e: Exception) {
                true
            }
        }
    }

    /** The items currently selected, for the delete confirmation. */
    fun selectedItems(): List<GalleryItem> {
        val selectedIds = _selectedItemIds.value
        return _items.value.filter { selectedIds.contains(it.mediaItem.id) }
    }

    /**
     * Deletes [item] from the phone. With [alsoOnServer] the delete event
     * carries scope `everywhere` (the server trashes the node), otherwise
     * `here` (the server keeps it).
     */
    fun deleteItem(context: Context, item: GalleryItem, alsoOnServer: Boolean, onComplete: (Boolean) -> Unit) {
        deleteGalleryItems(context, listOf(item), deleteScope(alsoOnServer)) { deleted -> onComplete(deleted.isNotEmpty()) }
    }

    fun deleteSelectedItems(context: Context, alsoOnServer: Boolean, onComplete: (Int) -> Unit) {
        val selectedIds = _selectedItemIds.value
        val itemsToDelete = _items.value.filter { selectedIds.contains(it.mediaItem.id) }
        if (itemsToDelete.isEmpty()) {
            clearSelection()
            onComplete(0)
            return
        }
        deleteGalleryItems(context, itemsToDelete, deleteScope(alsoOnServer)) { deleted ->
            clearSelection()
            onComplete(deleted.size)
        }
    }

    /**
     * Removes [items] from the list optimistically, asks MediaStore to
     * delete them (pausing for the user's confirmation on API 29+), then
     * emits delete events for what was actually deleted and restores the
     * rest. [onFinished] runs on the main dispatcher with the items whose
     * primary media was deleted.
     */
    private fun deleteGalleryItems(
        context: Context,
        items: List<GalleryItem>,
        scope: String,
        onFinished: (List<GalleryItem>) -> Unit,
    ) {
        val primaryIds = items.map { it.primaryMediaItem.id }.toSet()
        _items.update { list -> list.filter { it.primaryMediaItem.id !in primaryIds } }

        // Primary first so the API 28/29 sequential path attempts it
        // before its RAW companion.
        val uris = items.flatMap { item ->
            listOfNotNull(item.primaryMediaItem.contentUri, item.companionMediaItem?.contentUri)
        }

        val accepted = deleteCoordinator.delete(
            deleterFactory(context),
            uris,
            // On record before the system dialog: see [recoverInterruptedDeletes].
            beforeStart = {
                journaledUris = uris
                val app = getApplication<Application>()
                deleteJournal.record(uris, scope, currentMediaStoreStamp(app)) { deletedMediaVolume(app, it) }
            },
        ) { done ->
            try {
                for (uri in uris) {
                    // Not deleted owes no event; an unreported one stays for recovery.
                    if (uri !in done.deleted || reportDeleted(uri, scope)) deleteJournal.remove(uri)
                }
            } finally {
                deleteJournal.release(uris)
            }
            val deletedItems = items.filter { it.primaryMediaItem.contentUri in done.deleted }
            val failedItems = items.filter { it.primaryMediaItem.contentUri !in done.deleted }
            if (failedItems.isNotEmpty()) {
                restoreItems(failedItems)
            }
            if (done.deleted.isNotEmpty()) {
                try {
                    SyncScheduler.triggerImmediateSync(context)
                } catch (e: Exception) {
                    Log.w(TAG, "triggerImmediateSync failed", e)
                }
            }
            withContext(Dispatchers.Main) {
                onFinished(deletedItems)
            }
        }
        if (!accepted) {
            Log.w(TAG, "delete ignored: another delete is still waiting for confirmation")
            restoreItems(items)
            onFinished(emptyList())
        }
    }

    private fun restoreItems(toRestore: List<GalleryItem>) {
        _items.update { list ->
            list + toRestore.filter { restored -> list.none { it.primaryMediaItem.id == restored.primaryMediaItem.id } }
        }
    }

    @androidx.annotation.VisibleForTesting
    internal fun reloadMotionPhotosForTesting() = startMotionPhotoScan()

    @androidx.annotation.VisibleForTesting
    internal fun setItemsForTesting(testItems: List<GalleryItem>) {
        _items.value = testItems
    }

    companion object {
        private const val TAG = "GalleryViewModel"

        /** The scope of a delete the user chose in the app: `everywhere` or `here`. */
        internal fun deleteScope(alsoOnServer: Boolean): String =
            if (alsoOnServer) TrashSyncObserver.SCOPE_EVERYWHERE else TrashSyncObserver.SCOPE_HERE

        private fun reportDeleted(uri: String, scope: String): Boolean =
            reportDeletedMedia(uri, scope, isDownloadedCopy, forgetDownloadedMedia, enqueueDeleteEvent)

        /**
         * Queues the events of user deletes that an earlier process confirmed
         * but never reported. Blocking: call it off the main thread, and only
         * while no system delete dialog is on screen (the activity is
         * resumed), or a file the user is about to delete reads as kept.
         */
        fun recoverInterruptedDeletes(context: Context) = synchronized(recoveryLock) {
            val app = context.applicationContext
            val journal = GalleryDeleteJournal(app.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE))
            if (journal.interrupted().isEmpty()) return@synchronized
            EngineHolder.awaitInitialized(RECOVERY_ENGINE_WAIT_MS)
            val reported = recoverDeletes(
                journal = journal,
                current = currentMediaStoreStamp(app),
                hasFullAccess = canProveDeletion(Build.VERSION.SDK_INT) {
                    ContextCompat.checkSelfPermission(app, it) == PackageManager.PERMISSION_GRANTED
                },
                mayExist = { deletedMediaMayExist(app, it) },
                report = ::reportDeleted,
            )
            if (reported > 0) {
                try {
                    triggerImmediateSync(app)
                } catch (e: Exception) {
                    Log.w(TAG, "triggerImmediateSync failed", e)
                }
            }
        }

        private val recoveryLock = Any()
        private const val RECOVERY_ENGINE_WAIT_MS = 30_000L

        @androidx.annotation.VisibleForTesting
        internal var currentMediaStoreStamp: (Context) -> MediaStoreStamp? = ::mediaStoreStamp

        @androidx.annotation.VisibleForTesting
        internal var deletedMediaMayExist: (Context, String) -> Boolean = ::mediaMayExist

        @androidx.annotation.VisibleForTesting
        internal var deletedMediaVolume: (Context, String) -> String? = ::mediaVolumeName

        @androidx.annotation.VisibleForTesting
        internal var ioDispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.IO

        @androidx.annotation.VisibleForTesting
        internal var isDownloadedCopy: (String) -> Boolean = EngineHolder::isDownloadedCopy

        @androidx.annotation.VisibleForTesting
        internal var forgetDownloadedMedia: (String) -> Unit = EngineHolder::forgetDownloadedMedia

        @androidx.annotation.VisibleForTesting
        internal var enqueueDeleteEvent: (String, String) -> String = EngineHolder::enqueueDeleteEvent

        @androidx.annotation.VisibleForTesting
        internal var pendingRemovalsProvider: () -> List<EngineHolder.PendingRemoval> = EngineHolder::getPendingRemovals

        @androidx.annotation.VisibleForTesting
        internal var recordRemovalResults: (Map<Long, String>) -> Boolean = EngineHolder::recordRemovalResults

        /** Whether the camera-roll item still exists; a removal for a vanished one is `not_found`. */
        @androidx.annotation.VisibleForTesting
        internal var localItemExists: (Context, String) -> Boolean = { ctx, uri ->
            try {
                ctx.contentResolver.query(android.net.Uri.parse(uri), arrayOf("_id"), null, null, null)
                    ?.use { it.moveToFirst() } ?: true
            } catch (e: SecurityException) {
                true
            } catch (e: Exception) {
                Log.w(TAG, "existence check failed for $uri", e)
                true
            }
        }

        private const val REMOVAL_REMOVED = "removed"
        private const val REMOVAL_DECLINED = "declined"
        private const val REMOVAL_NOT_FOUND = "not_found"

        private const val MOTION_SCAN_CONCURRENCY = 2
        private const val MOTION_PUBLISH_BATCH = 96
        private const val UPLOAD_ENQUEUE_CONCURRENCY = 3
        private val uploadEnqueueGate = Semaphore(UPLOAD_ENQUEUE_CONCURRENCY)

        @androidx.annotation.VisibleForTesting
        internal var appScope: CoroutineScope? = null

        @androidx.annotation.VisibleForTesting
        internal var triggerImmediateSync: (Context) -> Unit = SyncScheduler::triggerImmediateSync

        @androidx.annotation.VisibleForTesting
        internal var enqueueItemSuspending: (suspend (Context, GalleryItem, Boolean) -> Boolean)? = null

        @androidx.annotation.VisibleForTesting
        internal var motionPhotoDetector: (Context, String) -> Boolean = { ctx, uri ->
            MotionPhotoExtractor.detectMotionPhoto(ctx, android.net.Uri.parse(uri)).isMotionPhoto
        }

        @androidx.annotation.VisibleForTesting
        internal var listCollections: () -> List<ServerCollection>? = EngineHolder::listServerCollections

        @androidx.annotation.VisibleForTesting
        internal var defaultDispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.Default

        @androidx.annotation.VisibleForTesting
        internal var deleterFactory: (Context) -> MediaStoreDeleter = { MediaStoreDeleter.forContext(it) }

        @androidx.annotation.VisibleForTesting
        internal var enqueueMedia: com.branchdam.mobile.observer.UploadEnqueuer = EngineHolder::enqueueMedia

        @androidx.annotation.VisibleForTesting
        internal var requestReupload: (String) -> Unit = EngineHolder::requestReupload

        @androidx.annotation.VisibleForTesting
        internal var enqueueLineageEvent: com.branchdam.mobile.observer.LineageEnqueuer = EngineHolder::enqueueLineageEvent

        @androidx.annotation.VisibleForTesting
        internal var mediaStatusProvider: (String) -> String = EngineHolder::getMediaStatus
    }
}
