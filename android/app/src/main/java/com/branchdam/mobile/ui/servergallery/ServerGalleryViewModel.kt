package com.branchdam.mobile.ui.servergallery

import android.app.Application
import android.content.ContentUris
import android.net.Uri
import android.provider.MediaStore
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.branchdam.mobile.CoreErrorCodes
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.R
import com.branchdam.mobile.coreErrorCode
import com.branchdam.mobile.servergallery.SaveRequest
import com.branchdam.mobile.servergallery.SavedMediaSignal
import com.branchdam.mobile.servergallery.SaveResult
import com.branchdam.mobile.servergallery.ServerAssetDetail
import com.branchdam.mobile.servergallery.ServerAssetSaver
import com.branchdam.mobile.service.SyncScheduler
import kotlinx.coroutines.delay
import org.json.JSONObject
import android.net.ConnectivityManager
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.isActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.runInterruptible
import kotlinx.coroutines.withContext

/** The camera/dimensions/tags section of the detail screen. */
sealed interface ServerAssetDetailState {
    data object Idle : ServerAssetDetailState
    data class Loading(val nodeUuid: String) : ServerAssetDetailState
    data class Loaded(val nodeUuid: String, val detail: ServerAssetDetail) : ServerAssetDetailState

    /** [message] is the one-line note shown under the list fields. */
    data class Failed(val nodeUuid: String, val message: String) : ServerAssetDetailState
}

/** The "Save to phone" action of the detail screen, for one asset at a time. */
sealed interface SaveToPhoneState {
    data object Idle : SaveToPhoneState

    /** Metered network with mobile-data sync off: ask before downloading [bytes]. */
    data class ConfirmMetered(val nodeUuid: String, val bytes: Long) : SaveToPhoneState

    /** [total] is 0 until the server's headers arrive. */
    data class Downloading(val nodeUuid: String, val bytes: Long, val total: Long) : SaveToPhoneState
    data class Failed(val nodeUuid: String, val message: String) : SaveToPhoneState
}

data class ServerGalleryUiState(
    val isLoading: Boolean = true,
    val items: List<ServerAssetItem> = emptyList(),
    val filteredItems: List<ServerAssetItem> = emptyList(),
    val filter: ServerGalleryFilter = ServerGalleryFilter.ALL,
    val searchQuery: String = "",
    val totalCount: Int = 0,
    val totalBytes: Long = 0L,
    /** The server holds more than [items]: [totalCount] is a lower bound. */
    val truncated: Boolean = false,
    val loadError: String? = null,
    /** [loadError] is the device-key rejection: offer the way to Settings → Connection. */
    val needsRepair: Boolean = false,
    val detail: ServerAssetDetailState = ServerAssetDetailState.Idle,
    val save: SaveToPhoneState = SaveToPhoneState.Idle,
)

class ServerGalleryViewModel @JvmOverloads constructor(
    application: Application,
    private val getEngineAssets: () -> com.branchdam.mobile.servergallery.ServerAssetList? = { EngineHolder.getServerAssets() },
    private val getEngineAssetDetail: (String) -> ServerAssetDetail? = { EngineHolder.getServerAssetDetail(it) },
    private val localUrisProvider: (() -> Map<String, Uri>)? = null,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val saver: ServerAssetSaver = ServerAssetSaver.forContext(application),
    private val isMetered: () -> Boolean = {
        application.getSystemService(ConnectivityManager::class.java)?.isActiveNetworkMetered ?: false
    },
    private val syncOnMobileData: () -> Boolean = { SyncScheduler.getSyncOnMobileData(application) },
    private val downloadProgress: () -> String = { EngineHolder.serverDownloadProgress() },
    private val onSaved: () -> Unit = { SavedMediaSignal.notifySaved() },
    private val progressIntervalMs: Long = SAVE_PROGRESS_INTERVAL_MS,
) : AndroidViewModel(application) {

    private val _uiState = MutableStateFlow(ServerGalleryUiState())
    val uiState: StateFlow<ServerGalleryUiState> = _uiState.asStateFlow()

    init {
        loadServerAssets()
    }

    fun refresh() {
        loadServerAssets()
    }

    fun setFilter(filter: ServerGalleryFilter) {
        _uiState.update { current ->
            val newFiltered = applyFilterAndSearch(current.items, filter, current.searchQuery)
            current.copy(filter = filter, filteredItems = newFiltered)
        }
    }

    fun setSearchQuery(query: String) {
        _uiState.update { current ->
            val newFiltered = applyFilterAndSearch(current.items, current.filter, query)
            current.copy(searchQuery = query, filteredItems = newFiltered)
        }
    }

    private var loadJob: Job? = null
    private var detailJob: Job? = null

    /**
     * Loads [nodeUuid]'s camera, dimensions and tags when the detail screen
     * opens. It runs on the engine query pool and is cancelled when another
     * asset is opened or [cancelDetail] is called. A detail already loaded
     * for the same asset is kept; a failed one is retried.
     */
    fun loadDetail(nodeUuid: String) {
        val current = _uiState.value.detail
        val same = when (current) {
            is ServerAssetDetailState.Loading -> current.nodeUuid == nodeUuid
            is ServerAssetDetailState.Loaded -> current.nodeUuid == nodeUuid
            else -> false
        }
        if (same) return
        detailJob?.cancel()
        _uiState.update { it.copy(detail = ServerAssetDetailState.Loading(nodeUuid)) }
        detailJob = viewModelScope.launch {
            val result: ServerAssetDetailState = try {
                val detail = runInterruptible(ioDispatcher) { getEngineAssetDetail(nodeUuid) }
                if (detail == null) {
                    ServerAssetDetailState.Failed(
                        nodeUuid,
                        getApplication<Application>().getString(R.string.server_gallery_engine_not_ready),
                    )
                } else {
                    ServerAssetDetailState.Loaded(nodeUuid, detail)
                }
            } catch (c: CancellationException) {
                throw c
            } catch (t: Throwable) {
                val app = getApplication<Application>()
                val message = when (coreErrorCode(t.message)) {
                    CoreErrorCodes.AUTH_FAILED -> app.getString(R.string.sync_repair_required)
                    CoreErrorCodes.ACCOUNT_DISABLED -> app.getString(R.string.sync_account_disabled)
                    CoreErrorCodes.SERVER_UNSUPPORTED -> app.getString(R.string.server_gallery_detail_server_unsupported)
                    else -> app.getString(R.string.server_gallery_detail_load_failed)
                }
                ServerAssetDetailState.Failed(nodeUuid, message)
            }
            _uiState.update { it.copy(detail = result) }
        }
    }

    /** Stops an in-flight detail load (the detail screen left composition). */
    fun cancelDetail() {
        detailJob?.cancel()
        detailJob = null
        _uiState.update { if (it.detail is ServerAssetDetailState.Loading) it.copy(detail = ServerAssetDetailState.Idle) else it }
    }

    private var saveJob: Job? = null

    /**
     * Starts saving [item] to the phone. On a metered network with the "sync on
     * mobile data" setting off, it asks first ([SaveToPhoneState.ConfirmMetered]);
     * [confirmSave] then goes ahead. Does nothing while a save runs.
     */
    fun requestSave(item: ServerAssetItem) {
        if (saveJob?.isActive == true) return
        if (!ServerAssetSaver.isSupported()) return
        if (isMetered() && !syncOnMobileData()) {
            _uiState.update { it.copy(save = SaveToPhoneState.ConfirmMetered(item.nodeUuid, item.sizeBytes)) }
            pendingItem = item
            return
        }
        startSave(item)
    }

    private var pendingItem: ServerAssetItem? = null

    fun confirmSave() {
        val item = pendingItem ?: return
        pendingItem = null
        startSave(item)
    }

    fun dismissSave() {
        pendingItem = null
        _uiState.update { it.copy(save = SaveToPhoneState.Idle) }
    }

    /** Cancels the download in flight. The part file stays, so a retry resumes. */
    fun cancelSave() {
        saver.cancel()
    }

    private fun startSave(item: ServerAssetItem) {
        val request = SaveRequest(
            nodeUuid = item.nodeUuid,
            blake3 = item.blake3Hash,
            filename = item.filename,
            mimeType = item.mimeType,
            capturedAtUnix = item.capturedAtUnix,
        )
        _uiState.update { it.copy(save = SaveToPhoneState.Downloading(item.nodeUuid, 0L, 0L)) }
        saveJob = viewModelScope.launch {
            val poller = launch {
                while (isActive) {
                    delay(progressIntervalMs)
                    val (bytes, total) = parseDownloadProgress(downloadProgress(), item.nodeUuid)
                    _uiState.update { cur ->
                        if (cur.save is SaveToPhoneState.Downloading) {
                            cur.copy(save = SaveToPhoneState.Downloading(item.nodeUuid, bytes, total))
                        } else {
                            cur
                        }
                    }
                }
            }
            val result = try {
                withContext(ioDispatcher) { saver.save(request) }
            } catch (c: CancellationException) {
                saver.cancel()
                throw c
            } catch (t: Throwable) {
                SaveResult.Failed(coreErrorCode(t.message), SaveResult.Reason.DOWNLOAD)
            } finally {
                poller.cancel()
            }
            val app = getApplication<Application>()
            when (result) {
                is SaveResult.Saved -> {
                    _uiState.update { it.copy(save = SaveToPhoneState.Idle) }
                    onSaved()
                    refresh()
                }
                is SaveResult.Cancelled -> _uiState.update { it.copy(save = SaveToPhoneState.Idle) }
                is SaveResult.Failed -> {
                    val message = when {
                        result.code == CoreErrorCodes.AUTH_FAILED -> app.getString(R.string.sync_repair_required)
                        result.code == CoreErrorCodes.ACCOUNT_DISABLED -> app.getString(R.string.sync_account_disabled)
                        result.code == CoreErrorCodes.SERVER_UNSUPPORTED -> app.getString(R.string.server_gallery_detail_server_unsupported)
                        result.reason == SaveResult.Reason.DOWNLOAD -> app.getString(R.string.server_gallery_save_download_failed)
                        else -> app.getString(R.string.server_gallery_save_failed)
                    }
                    _uiState.update { it.copy(save = SaveToPhoneState.Failed(item.nodeUuid, message)) }
                }
            }
        }
    }

    private fun loadServerAssets() {
        // A load is a network call now: a slower earlier one must not land
        // on top of (or fail over) a newer result.
        loadJob?.cancel()
        loadJob = viewModelScope.launch {
            _uiState.update { it.copy(isLoading = true, loadError = null, needsRepair = false) }
            try {
                val serverList = withContext(ioDispatcher) {
                    getEngineAssets()
                }
                if (serverList == null) {
                    _uiState.update {
                        it.copy(
                            isLoading = false,
                            items = emptyList(),
                            filteredItems = emptyList(),
                            totalCount = 0,
                            totalBytes = 0L,
                            truncated = false,
                            loadError = getApplication<Application>().getString(R.string.server_gallery_engine_not_ready),
                        )
                    }
                    return@launch
                }

                val localMediaStoreUris = withContext(ioDispatcher) {
                    localUrisProvider?.invoke() ?: fetchLocalMediaStoreUris()
                }

                val mappedItems = serverList.assets.map { asset ->
                    val uri = findLocalUri(asset.localId, localMediaStoreUris)
                    val isOffloaded = asset.isOffloaded || (asset.localId.startsWith("content://") && uri == null)
                    val hasLocalCopy = !isOffloaded && uri != null
                    ServerAssetItem(
                        nodeUuid = asset.nodeUuid.ifEmpty { asset.blake3Hash },
                        localId = asset.localId,
                        blake3Hash = asset.blake3Hash,
                        filename = asset.filename.ifEmpty { "Asset_${asset.blake3Hash.take(8)}" },
                        sizeBytes = asset.sizeBytes,
                        capturedAtUnix = asset.capturedAtUnix,
                        isOffloaded = isOffloaded,
                        hasLocalCopy = hasLocalCopy,
                        contentUri = uri,
                        mimeType = asset.mimeType,
                        verified = asset.verified,
                        tier = asset.tier,
                        lifecycleState = asset.lifecycleState,
                        serverOnly = asset.serverOnly,
                    )
                }

                val totalCount = mappedItems.size
                val totalBytes = mappedItems.sumOf { it.sizeBytes }

                _uiState.update { current ->
                    val filtered = applyFilterAndSearch(mappedItems, current.filter, current.searchQuery)
                    current.copy(
                        isLoading = false,
                        items = mappedItems,
                        filteredItems = filtered,
                        totalCount = totalCount,
                        totalBytes = totalBytes,
                        truncated = serverList.truncated,
                    )
                }
            } catch (c: CancellationException) {
                // Cancelled with this coroutine still active means the engine
                // dropped the walk for another listing (a second view model):
                // don't leave the spinner up.
                if (!isActive) throw c
                _uiState.update { it.copy(isLoading = false, loadError = getApplication<Application>().getString(R.string.server_gallery_listing_superseded)) }
            } catch (t: Throwable) {
                val code = coreErrorCode(t.message)
                val repair = code == CoreErrorCodes.AUTH_FAILED
                val app = getApplication<Application>()
                val message = when {
                    repair -> app.getString(R.string.sync_repair_required)
                    code == CoreErrorCodes.ACCOUNT_DISABLED -> app.getString(R.string.sync_account_disabled)
                    code == CoreErrorCodes.SERVER_UNSUPPORTED -> app.getString(R.string.server_gallery_server_unsupported)
                    else -> t.message ?: t.toString()
                }
                _uiState.update { it.copy(isLoading = false, loadError = message, needsRepair = repair) }
            }
        }
    }

    private fun fetchLocalMediaStoreUris(): Map<String, Uri> {
        val out = mutableMapOf<String, Uri>()
        val projection = arrayOf(MediaStore.MediaColumns._ID)
        val resolver = getApplication<Application>().contentResolver

        val collections = listOf(
            MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
            MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        )
        for (collection in collections) {
            try {
                resolver.query(collection, projection, null, null, null)?.use { cursor ->
                    val idCol = cursor.getColumnIndexOrThrow(MediaStore.MediaColumns._ID)
                    while (cursor.moveToNext()) {
                        val id = cursor.getLong(idCol)
                        val uri = ContentUris.withAppendedId(collection, id)
                        out[uri.toString()] = uri
                    }
                }
            } catch (_: Throwable) {
                // Best-effort MediaStore lookup
            }
        }
        return out
    }

    private fun findLocalUri(localId: String, localUris: Map<String, Uri>): Uri? {
        if (localId.isEmpty()) return null
        return localUris[localId]
    }

    private fun applyFilterAndSearch(
        items: List<ServerAssetItem>,
        filter: ServerGalleryFilter,
        query: String,
    ): List<ServerAssetItem> {
        val q = query.trim().lowercase()
        return items.filter { item ->
            val matchesFilter = when (filter) {
                ServerGalleryFilter.ALL -> true
                ServerGalleryFilter.OFFLOADED_ONLY -> item.isOffloaded && !item.serverOnly
                ServerGalleryFilter.ON_DEVICE_ONLY -> item.hasLocalCopy
                ServerGalleryFilter.SERVER_ONLY -> item.serverOnly
            }
            val matchesQuery = q.isEmpty() ||
                    item.filename.lowercase().contains(q) ||
                    item.nodeUuid.lowercase().contains(q) ||
                    item.blake3Hash.lowercase().contains(q)
            matchesFilter && matchesQuery
        }
    }
}

internal const val SAVE_PROGRESS_INTERVAL_MS = 300L

/** `(bytes, total)` of the core's progress JSON when it is for [nodeUuid], else (0, 0). */
internal fun parseDownloadProgress(json: String, nodeUuid: String): Pair<Long, Long> = try {
    val obj = JSONObject(json)
    if (obj.optString("nodeUuid") == nodeUuid) obj.optLong("bytes", 0L) to obj.optLong("total", 0L) else 0L to 0L
} catch (_: Exception) {
    0L to 0L
}
