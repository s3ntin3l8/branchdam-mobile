package com.branchdam.mobile.ui.safespace

import android.app.Application
import android.content.Context
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.R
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
import com.branchdam.mobile.triage.FreeUpKind
import com.branchdam.mobile.triage.FreeUpPreview
import com.branchdam.mobile.triage.FreeUpTarget
import com.branchdam.mobile.triage.LocalFileState
import com.branchdam.mobile.triage.buildFreeUpMode
import com.branchdam.mobile.triage.pairInputs
import com.branchdam.mobile.triage.resolveFreeUp
import com.branchdam.mobile.triage.reclaimCandidateItems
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
    /** Which "Free up" mode is picked, its target and the amount typed for it. */
    val kind: FreeUpKind = FreeUpKind.EVERYTHING,
    val target: FreeUpTarget = FreeUpTarget.GIGABYTES,
    val amount: String = "",
    /** The items the picked mode would free: exactly what "Free Up" sends to the reclaim gate. */
    val preview: FreeUpPreview = FreeUpPreview(emptyList()),
    /** Content URIs of verified RAWs whose same-folder JPEG is on the phone. */
    val rawIdsWithJpeg: Set<String> = emptySet(),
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
                        preview = FreeUpPreview(emptyList()),
                        rawIdsWithJpeg = emptySet(),
                        notYetSafe = emptyMap(),
                        verifiedCount = 0,
                        checkedCount = candidates.size,
                        notYetVerifiedCount = 0,
                        isLoading = false,
                        loadError = context.getString(R.string.safespace_check_failed),
                    )
                }
                return@launch
            }

            val summary = summarizeSafeSpace(candidates, verdicts)
            val groups = groupSafeSpaceByMonth(summary.eligible)
            val keys = groups.map { it.key }.toSet()
            // The pairing looks at every photo on the phone: the JPEG stays whatever its state,
            // only the RAW must be verified (it is a verified item to be picked at all).
            val rawIds = EngineHolder.rawIdsWithJpeg(pairInputs(allItems))
            _uiState.update {
                it.copy(
                    groups = groups,
                    selectedKeys = keys,
                    rawIdsWithJpeg = rawIds,
                    notYetSafe = bucketNotYetSafe(candidates, verdicts),
                    verifiedCount = summary.eligible.size,
                    checkedCount = summary.checkedCount,
                    notYetVerifiedCount = summary.ineligibleCount,
                    isLoading = false,
                ).withPreview()
            }
        }
    }

    fun setKind(kind: FreeUpKind) = _uiState.update {
        val target = when (kind) {
            FreeUpKind.OLDEST -> FreeUpTarget.GIGABYTES
            FreeUpKind.LARGEST_VIDEOS -> FreeUpTarget.GIGABYTES
            else -> it.target
        }
        it.copy(kind = kind, target = target, amount = defaultAmount(target)).withPreview()
    }

    fun setTarget(target: FreeUpTarget) =
        _uiState.update { it.copy(target = target, amount = defaultAmount(target)).withPreview() }

    fun setAmount(amount: String) = _uiState.update { it.copy(amount = amount.take(8)).withPreview() }

    private fun defaultAmount(target: FreeUpTarget) = when (target) {
        FreeUpTarget.GIGABYTES -> "5"
        FreeUpTarget.MONTHS -> "12"
        FreeUpTarget.COUNT -> "10"
    }

    /** Selects or deselects one month's group and updates the total. */
    fun toggleGroup(key: String) {
        _uiState.update {
            val keys = if (key in it.selectedKeys) it.selectedKeys - key else it.selectedKeys + key
            it.copy(selectedKeys = keys).withPreview()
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
        // The preview's own list: what the screen shows is what is sent to the gate.
        val toReclaim = state.preview.items
        if (toReclaim.isEmpty()) return
        _uiState.update { it.copy(isReclaiming = true, reclaimMessage = null) }

        viewModelScope.launch(ioDispatcher) {
            val context = getApplication<Application>()
            val plan = SafeSpaceManager.planReclaim(
                toReclaim.map { ReclaimCandidate(it.contentUri, it.sizeBytes) },
            ) { uri -> SafeSpaceManager.reclaimWithCurrentState(context, uri) }
            if (plan.approved.isEmpty()) {
                finishReclaim(context.getString(SafeSpaceManager.nothingApprovedMessage(plan.keptReasons)))
                return@launch
            }

            val accepted = deleteCoordinator.delete(
                deleterFactory(context),
                plan.approved.map { it.uri },
            ) { done ->
                val result = SafeSpaceManager.completeReclaim(plan, done.deleted)
                val freedMb = result.freedBytesEstimate / (1024L * 1024L)
                val message = if (result.reclaimedCount == 0) {
                    context.getString(R.string.safespace_nothing_removed)
                } else {
                    context.resources.getQuantityString(
                        R.plurals.safespace_reclaimed,
                        result.eligibleCount,
                        result.reclaimedCount,
                        result.eligibleCount,
                        freedMb,
                    )
                }
                finishReclaim(message)
            }
            if (!accepted) {
                // Another delete is still waiting on the user; undo the
                // gate's flags rather than leave them dangling.
                SafeSpaceManager.completeReclaim(plan, emptySet())
                finishReclaim(context.getString(R.string.safespace_delete_in_progress))
            }
        }
    }

    private fun SafeSpaceUiState.withPreview(): SafeSpaceUiState {
        val preview = resolveFreeUp(buildFreeUpMode(kind, target, amount), groups, selectedKeys, rawIdsWithJpeg)
        return copy(preview = preview, reclaimableBytes = preview.bytes, verifiedCount = preview.count)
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
