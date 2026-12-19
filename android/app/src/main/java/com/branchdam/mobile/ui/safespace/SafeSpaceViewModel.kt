package com.branchdam.mobile.ui.safespace

import android.app.Application
import android.content.Context
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.observer.MediaScanner
import com.branchdam.mobile.triage.MediaDeleteCoordinator
import com.branchdam.mobile.triage.MediaStoreDeleter
import com.branchdam.mobile.triage.PendingDeleteConsent
import com.branchdam.mobile.triage.ReclaimCandidate
import com.branchdam.mobile.triage.SafeSpaceManager
import com.branchdam.mobile.triage.NotYetSafeReason
import com.branchdam.mobile.triage.SafeSpaceGroup
import com.branchdam.mobile.triage.bucketNotYetSafe
import com.branchdam.mobile.triage.groupSafeSpaceByMonth
import com.branchdam.mobile.triage.LocalFileState
import com.branchdam.mobile.triage.reclaimCandidateItems
import com.branchdam.mobile.triage.selectedBytes
import com.branchdam.mobile.triage.selectedItems
import com.branchdam.mobile.triage.summarizeSafeSpace
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch

data class SafeSpaceUiState(
    /** The selected groups' total: what "Free Up" frees. */
    val reclaimableBytes: Long = 0L,
    /** Eligible items by month, newest first. */
    val groups: List<SafeSpaceGroup> = emptyList(),
    /** Keys of the groups "Free Up" will act on; all of them by default. */
    val selectedKeys: Set<String> = emptySet(),
    /** Items not yet safe to free, by the engine's reason. */
    val notYetSafe: Map<NotYetSafeReason, Int> = emptyMap(),
    /** Items in the selected groups: verified on a live Tier-3 master, ready to reclaim. */
    val verifiedCount: Int = 0,
    /** Backed-up items checked against the server. */
    val checkedCount: Int = 0,
    /** Backed-up items the server does not (yet) consider safe to reclaim. */
    val notYetVerifiedCount: Int = 0,
    val isLoading: Boolean = false,
    val isReclaiming: Boolean = false,
    val reclaimMessage: String? = null,
    val loadError: String? = null,
)

class SafeSpaceViewModel(application: Application) : AndroidViewModel(application) {

    private val _uiState = MutableStateFlow(SafeSpaceUiState())
    val uiState: StateFlow<SafeSpaceUiState> = _uiState.asStateFlow()

    private val deleteCoordinator = MediaDeleteCoordinator(viewModelScope) { ioDispatcher }

    /** System delete confirmation the screen must launch (API 29+). */
    val pendingDeleteConsent: StateFlow<PendingDeleteConsent?> = deleteCoordinator.pendingConsent

    init {
        loadCandidates()
    }

    fun loadCandidates() {
        viewModelScope.launch(ioDispatcher) {
            _uiState.update { it.copy(isLoading = true, loadError = null) }
            val context = getApplication<Application>()
            // limit = 0 loads every row: the newest-N cap would hide older backed-up items.
            val allItems = MediaScanner.queryRecentImages(context, limit = 0) +
                MediaScanner.queryRecentVideos(context, limit = 0)
            val candidates = reclaimCandidateItems(allItems, EngineHolder.getAllMediaStatuses())

            // The batch check also runs the engine's local gate, so an item whose bytes
            // changed since upload (or that has no baseline) is not offered as freeable.
            // The state comes from the scan's own SIZE/DATE_MODIFIED columns: no per-item
            // ContentResolver query over a full library. The pre-reclaim path still re-reads.
            val verdicts = EngineHolder.checkSafeSpaceCandidates(
                candidates.map { it.contentUri to LocalFileState(it.sizeBytes, it.dateModifiedUnix) },
            )
            if (verdicts == null) {
                _uiState.update {
                    it.copy(
                        reclaimableBytes = 0L,
                        groups = emptyList(),
                        selectedKeys = emptySet(),
                        notYetSafe = emptyMap(),
                        verifiedCount = 0,
                        checkedCount = candidates.size,
                        notYetVerifiedCount = 0,
                        isLoading = false,
                        loadError = "Couldn't check archive status with the branchDAM server. " +
                            "Nothing will be removed until it can be verified.",
                    )
                }
                return@launch
            }

            val summary = summarizeSafeSpace(candidates, verdicts)
            val groups = groupSafeSpaceByMonth(summary.eligible)
            val keys = groups.map { it.key }.toSet()
            _uiState.update {
                it.copy(
                    reclaimableBytes = selectedBytes(groups, keys),
                    groups = groups,
                    selectedKeys = keys,
                    notYetSafe = bucketNotYetSafe(candidates, verdicts),
                    verifiedCount = summary.eligible.size,
                    checkedCount = summary.checkedCount,
                    notYetVerifiedCount = summary.ineligibleCount,
                    isLoading = false,
                )
            }
        }
    }

    /** Selects or deselects one month's group and updates the total. */
    fun toggleGroup(key: String) {
        _uiState.update {
            val keys = if (key in it.selectedKeys) it.selectedKeys - key else it.selectedKeys + key
            it.copy(
                selectedKeys = keys,
                reclaimableBytes = selectedBytes(it.groups, keys),
                verifiedCount = selectedItems(it.groups, keys).size,
            )
        }
    }

    /**
     * Frees up the eligible items in the selected groups: the engine's reclaim gate runs first
     * (re-verifying each node with the server and setting the offloaded
     * flag), and only the items it approves are handed to MediaStore for
     * deletion -- which on API 29+ waits for the user's confirmation via
     * [pendingDeleteConsent]. Anything not deleted is rolled back.
     */
    fun reclaim() {
        if (_uiState.value.isReclaiming || deleteCoordinator.isBusy) return
        val state = _uiState.value
        val toReclaim = selectedItems(state.groups, state.selectedKeys)
        if (toReclaim.isEmpty()) return
        _uiState.update { it.copy(isReclaiming = true, reclaimMessage = null) }

        viewModelScope.launch(ioDispatcher) {
            val context = getApplication<Application>()
            val plan = SafeSpaceManager.planReclaim(
                toReclaim.map { ReclaimCandidate(it.contentUri, it.sizeBytes) },
            ) { uri -> SafeSpaceManager.reclaimWithCurrentState(context, uri) }
            if (plan.approved.isEmpty()) {
                finishReclaim(SafeSpaceManager.nothingApprovedMessage(plan.keptReasons))
                return@launch
            }

            val accepted = deleteCoordinator.delete(
                deleterFactory(context),
                plan.approved.map { it.uri },
            ) { done ->
                val result = SafeSpaceManager.completeReclaim(plan, done.deleted)
                val freedMb = result.freedBytesEstimate / (1024L * 1024L)
                val message = if (result.reclaimedCount == 0) {
                    "Nothing was removed from this device."
                } else {
                    "Reclaimed ${result.reclaimedCount} of ${result.eligibleCount} items, freed ~$freedMb MB"
                }
                finishReclaim(message)
            }
            if (!accepted) {
                // Another delete is still waiting on the user; undo the
                // gate's flags rather than leave them dangling.
                SafeSpaceManager.completeReclaim(plan, emptySet())
                finishReclaim("Another delete is still waiting for confirmation.")
            }
        }
    }

    fun onDeleteConsentLaunched(id: Long) = deleteCoordinator.onConsentLaunched(id)

    fun onDeleteConsentResult(approved: Boolean) = deleteCoordinator.onConsentResult(approved)

    private fun finishReclaim(message: String) {
        _uiState.update { it.copy(isReclaiming = false, reclaimMessage = message) }
        loadCandidates()
    }

    companion object {
        @androidx.annotation.VisibleForTesting
        internal var ioDispatcher: CoroutineDispatcher = Dispatchers.IO

        @androidx.annotation.VisibleForTesting
        internal var deleterFactory: (Context) -> MediaStoreDeleter = { MediaStoreDeleter.forContext(it) }
    }
}
