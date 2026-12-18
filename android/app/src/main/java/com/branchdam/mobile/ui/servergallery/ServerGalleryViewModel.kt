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
import kotlinx.coroutines.withContext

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
)

class ServerGalleryViewModel @JvmOverloads constructor(
    application: Application,
    private val getEngineAssets: () -> com.branchdam.mobile.servergallery.ServerAssetList? = { EngineHolder.getServerAssets() },
    private val localUrisProvider: (() -> Map<String, Uri>)? = null,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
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
