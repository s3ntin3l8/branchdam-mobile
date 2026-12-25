package com.branchdam.mobile.ui.sync

import android.app.Application
import android.content.res.Resources
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.branchdam.mobile.ActiveUploadProgress
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.CoreErrorCodes
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.PendingImport
import com.branchdam.mobile.R
import com.branchdam.mobile.ServerStorage
import com.branchdam.mobile.coreErrorCode
import com.branchdam.mobile.coreHttpStatus
import com.branchdam.mobile.handshakeFailureRes
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.ImportConfirmationWorker
import com.branchdam.mobile.service.SyncScheduler
import com.branchdam.mobile.service.SyncWorker
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

data class SyncStatusUiState(
    val isConnected: Boolean = false,
    val isServerReachable: Boolean = false,
    val connectionError: String? = null,
    val isSyncing: Boolean = false,
    val lastSyncTime: Long = 0L,
    val workerState: String = "Idle",
    val pendingUploadsCount: Long = 0L,
    val failedUploadsCount: Long = 0L,
    val activeUploadProgress: ActiveUploadProgress? = null,
    val workerNeedsRepair: Boolean = false,
    val connectionAuthFailed: Boolean = false,
    val serverStorage: ServerStorage = ServerStorage.UNKNOWN,
    /** Photos waiting for an import decision. */
    val pendingImports: List<PendingImport> = emptyList(),
    val isApplyingImportAction: Boolean = false,
    val workerAccountDisabled: Boolean = false,
    val connectionAccountDisabled: Boolean = false,
    /** The server's minimum app version while this app is older, else "". */
    val requiredClientVersion: String = "",
) {
    /**
     * The server refuses this device because the account that paired it is
     * disabled (core ACCOUNT_DISABLED). A later auth failure wins over a
     * stale sync record.
     */
    val accountDisabled: Boolean
        get() = connectionAccountDisabled || (workerAccountDisabled && !connectionAuthFailed)

    /**
     * The last sync was refused because the server rejected this
     * device's credentials (core AUTH_FAILED), or the connection check
     * returned an auth failure (401/403): the user must re-pair.
     */
    val needsRepair: Boolean get() = (workerNeedsRepair || connectionAuthFailed) && !accountDisabled
}

typealias TestConnectionFn = suspend () -> Boolean
typealias TestConnectionDetailedFn = suspend () -> String?

class SyncStatusViewModel(application: Application) : AndroidViewModel(application) {

    private val prefs = application.getSharedPreferences(BranchDamKeys.PREFS_NAME, android.content.Context.MODE_PRIVATE)
    private val workManager = WorkManager.getInstance(application)

    private val _uiState = MutableStateFlow(
        SyncStatusUiState(workerState = application.getString(R.string.sync_state_idle)),
    )
    val uiState: StateFlow<SyncStatusUiState> = _uiState.asStateFlow()

    private var pollJob: kotlinx.coroutines.Job? = null

    private var pendingImportsJob: kotlinx.coroutines.Job? = null

    // The scanner records the announced IDs whenever it stages new photos,
    // which keeps the card current while the screen is open.
    private val announcedListener =
        android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if (key == BranchDamKeys.IMPORT_ANNOUNCED_IDS) loadPendingImports()
        }

    init {
        prefs.registerOnSharedPreferenceChangeListener(announcedListener)
        observeImportWork()
        observeWorker()
        checkConnection()
        pollActiveUploadProgress()
    }

    override fun onCleared() {
        prefs.unregisterOnSharedPreferenceChangeListener(announcedListener)
    }

    /** Re-reads the photos waiting for an import decision. */
    fun loadPendingImports() {
        pendingImportsJob?.cancel()
        pendingImportsJob = viewModelScope.launch {
            val rows = withContext(ioDispatcher) {
                EngineHolder.awaitInitialized(ImportConfirmationWorker.ENGINE_WAIT_MS)
                EngineHolder.listPendingImports()
            } ?: return@launch // unreadable is not "nothing pending"
            _uiState.update { it.copy(pendingImports = rows) }
        }
    }

    /**
     * Applies [action] (one of [ImportConfirmationNotifier.ACTIONS]) to
     * [shown], the rows on screen when the user tapped, and no others.
     */
    fun applyImportAction(action: String, shown: List<PendingImport>) {
        if (shown.isEmpty() || _uiState.value.isApplyingImportAction) return
        _uiState.update { it.copy(isApplyingImportAction = true) }
        val app = getApplication<Application>()
        val shownKey = ImportConfirmationNotifier.saveShownIds(app, shown.map { it.localId })
        ImportConfirmationWorker.enqueue(app, action, shown.maxOf { it.createdAtUnix }, shownKey)
    }

    private fun observeImportWork() {
        viewModelScope.launch {
            workManager.getWorkInfosForUniqueWorkFlow(ImportConfirmationWorker.UNIQUE_WORK_NAME).collect { infos ->
                _uiState.update { current ->
                    current.copy(isApplyingImportAction = infos.any { !it.state.isFinished })
                }
                loadPendingImports()
            }
        }
    }

    fun pollActiveUploadProgress() {
        if (pollJob?.isActive == true) return
        pollJob = viewModelScope.launch {
            while (isActive) {
                val storage = withContext(ioDispatcher) { serverStorageFn() }
                val required = withContext(ioDispatcher) { requiredClientVersionFn() }
                val activeProgress = withContext(ioDispatcher) {
                    EngineHolder.getActiveUploadProgress()
                }
                val failedCount = withContext(ioDispatcher) { failedUploadsCountFn() }
                val pendingCount = if (activeProgress != null || _uiState.value.isSyncing) {
                    withContext(ioDispatcher) { EngineHolder.countPendingUploads() }
                } else {
                    _uiState.value.pendingUploadsCount
                }

                _uiState.update { current ->
                    current.copy(
                        activeUploadProgress = activeProgress,
                        pendingUploadsCount = pendingCount,
                        failedUploadsCount = failedCount,
                        serverStorage = storage,
                        requiredClientVersion = required,
                    )
                }

                if (!_uiState.value.isSyncing && activeProgress == null) {
                    break
                }
                kotlinx.coroutines.delay(500L)
            }
        }
    }

    /**
     * True when the active network is metered or there is none: Wi-Fi-only
     * work can't start. ConnectivityManager unavailable reads as "not
     * metered" so the status falls back to plain "Enqueued".
     */
    private fun isOnMeteredNetwork(): Boolean {
        val cm = getApplication<Application>().getSystemService(android.net.ConnectivityManager::class.java)
            ?: return false
        return cm.isActiveNetworkMetered
    }

    private fun observeWorker() {
        viewModelScope.launch {
            workManager.getWorkInfosForUniqueWorkFlow(SyncScheduler.IMMEDIATE_WORK_TAG).collect { infos ->
                val latest = selectDisplayWorkInfo(infos)
                val engineReady = EngineHolder.isInitialized()
                // SyncWorker records the last sync time and the re-pair
                // flag when a sync actually happens; this collector only
                // reads them. (It used to stamp "now" whenever it saw a
                // SUCCEEDED state, which WorkManager replays every time
                // the screen opens.)
                val snapshot = workerSnapshot(
                    resources = getApplication<Application>().resources,
                    state = latest?.state,
                    runAttemptCount = latest?.runAttemptCount ?: 0,
                    lastSyncTime = prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L),
                    authFailedAt = prefs.getLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, 0L),
                    engineReady = engineReady,
                    accountDisabledAt = prefs.getLong(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT, 0L),
                    waitingForWifi = latest != null && latest.state == WorkInfo.State.ENQUEUED &&
                        latest.constraints.requiredNetworkType == androidx.work.NetworkType.UNMETERED &&
                        isOnMeteredNetwork(),
                )
                val isSyncing = snapshot.isSyncing
                val pendingUploads = withContext(ioDispatcher) { EngineHolder.countPendingUploads() }
                val storage = withContext(ioDispatcher) { serverStorageFn() }
                val failedUploads = withContext(ioDispatcher) { failedUploadsCountFn() }
                val required = withContext(ioDispatcher) { requiredClientVersionFn() }
                _uiState.update { current ->
                    current.copy(
                        serverStorage = storage,
                        failedUploadsCount = failedUploads,
                        requiredClientVersion = required,
                        isConnected = engineReady,
                        isSyncing = isSyncing,
                        lastSyncTime = snapshot.lastSyncTime,
                        workerState = snapshot.workerState,
                        pendingUploadsCount = pendingUploads,
                        workerNeedsRepair = snapshot.needsRepair,
                        workerAccountDisabled = snapshot.accountDisabled,
                    )
                }
                if (isSyncing) {
                    pollActiveUploadProgress()
                }
                onWorkerState(latest?.state)
            }
        }
    }

    /**
     * A successful sync can mean an admin re-enabled the account since the
     * connection check was refused, so ask again. WorkManager also replays
     * old successes, so the server's answer decides, not the state.
     */
    internal fun onWorkerState(state: WorkInfo.State?) {
        if (state == WorkInfo.State.SUCCEEDED && _uiState.value.connectionAccountDisabled) {
            checkConnection()
        }
    }

    fun checkConnection() {
        val app = getApplication<Application>()
        viewModelScope.launch {
            val isReachable = withContext(ioDispatcher) {
                withTimeoutOrNull(reachabilityTimeoutMs) {
                    testConnectionFn()
                } ?: false
            }
            var isAccountDisabled = false
            val formattedError = if (!isReachable) {
                val rawError = withContext(ioDispatcher) {
                    withTimeoutOrNull(reachabilityTimeoutMs) {
                        testConnectionDetailedFn()
                    } ?: app.getString(R.string.sync_error_timed_out)
                } ?: app.getString(R.string.sync_server_unreachable)

                isAccountDisabled = coreErrorCode(rawError) == CoreErrorCodes.ACCOUNT_DISABLED
                when {
                    // Before the status-text matches: the message says 403.
                    isAccountDisabled -> app.getString(R.string.sync_account_disabled)
                    coreErrorCode(rawError) == CoreErrorCodes.AUTH_FAILED -> app.getString(R.string.sync_repair_required)
                    coreHttpStatus(rawError) == 401 -> app.getString(R.string.sync_error_http_401)
                    coreHttpStatus(rawError) == 403 -> app.getString(R.string.sync_error_http_403)
                    coreHttpStatus(rawError) == 404 -> app.getString(R.string.sync_error_http_404)
                    else -> handshakeFailureRes(rawError)?.let { app.getString(it) } ?: rawError
                }
            } else {
                null
            }

            val isAuthError = !isReachable && formattedError != null && (
                formattedError == app.getString(R.string.sync_repair_required) ||
                formattedError == app.getString(R.string.sync_error_http_401) ||
                formattedError == app.getString(R.string.sync_error_http_403)
            )

            // The check above handshakes, so the answer is current now.
            val required = withContext(ioDispatcher) { requiredClientVersionFn() }

            // The server accepts this device again.
            if (isReachable) prefs.edit().remove(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT).apply()

            _uiState.update { current ->
                current.copy(
                    requiredClientVersion = required,
                    connectionAccountDisabled = isAccountDisabled,
                    workerAccountDisabled = current.workerAccountDisabled && !isReachable,
                    isServerReachable = isReachable,
                    connectionError = formattedError,
                    connectionAuthFailed = isAuthError,
                )
            }
        }
    }

    fun refresh() {
        checkConnection()
        pollActiveUploadProgress()
        loadPendingImports()
        viewModelScope.launch {
            val pendingUploads = withContext(ioDispatcher) { EngineHolder.countPendingUploads() }
            val storage = withContext(ioDispatcher) { serverStorageFn() }
            val failedUploads = withContext(ioDispatcher) { failedUploadsCountFn() }
            _uiState.update { current ->
                current.copy(
                    serverStorage = storage,
                    failedUploadsCount = failedUploads,
                    isConnected = EngineHolder.isInitialized(),
                    lastSyncTime = prefs.getLong(BranchDamKeys.LAST_SYNC_TIME, 0L),
                    pendingUploadsCount = pendingUploads,
                    workerNeedsRepair = prefs.getLong(BranchDamKeys.SYNC_AUTH_FAILED_AT, 0L) > 0L,
                    workerAccountDisabled = prefs.getLong(BranchDamKeys.SYNC_ACCOUNT_DISABLED_AT, 0L) > 0L,
                )
            }
        }
    }

    /**
     * "Sync Now", and "Retry" on the failed uploads row: retries FAILED uploads and explicitly restarts an immediate
     * sync through [SyncScheduler.restartImmediateSync] (`REPLACE`), so it
     * honours the "sync on mobile data" setting (Wi-Fi only unless the user
     * opted in) like every other immediate sync.
     */
    fun triggerSync() {
        val app = getApplication<Application>()
        viewModelScope.launch {
            withContext(ioDispatcher) { resetFailedUploadsFn() }
            // "Sync Now" is the manual retry: it lifts the server-full pause.
            val storage = withContext(ioDispatcher) { serverStorageFn() }
            val failedUploads = withContext(ioDispatcher) { failedUploadsCountFn() }
            _uiState.update { it.copy(serverStorage = storage, failedUploadsCount = failedUploads) }
            SyncScheduler.restartImmediateSync(app)
            pollActiveUploadProgress()
        }
    }

    /** What the worker-status card shows for one WorkInfo emission. */
    internal data class WorkerSnapshot(
        val isSyncing: Boolean,
        val workerState: String,
        val lastSyncTime: Long,
        val needsRepair: Boolean,
        val accountDisabled: Boolean = false,
    )

    companion object {
        /**
         * Picks which [WorkInfo] represents the immediate sync queue on the Sync
         * screen. With an appended continuation in the queue, prefers an
         * unfinished run (`RUNNING` over `ENQUEUED`/`BLOCKED`) over any
         * finished run, breaking ties by `runAttemptCount`.
         */
        internal fun selectDisplayWorkInfo(infos: List<WorkInfo>): WorkInfo? =
            infos.maxWithOrNull(
                compareBy<WorkInfo>(
                    { !it.state.isFinished },
                    { it.state == WorkInfo.State.RUNNING },
                    { it.state == WorkInfo.State.ENQUEUED || it.state == WorkInfo.State.BLOCKED },
                    { it.runAttemptCount },
                )
            )

        /**
         * Maps the immediate-sync WorkInfo and the persisted sync
         * records to the status card. Pure: the last sync time is
         * whatever SyncWorker persisted, whatever state is replayed.
         * [resources] supplies the (localized) status text.
         */
        internal fun workerSnapshot(
            resources: Resources,
            state: WorkInfo.State?,
            runAttemptCount: Int,
            lastSyncTime: Long,
            authFailedAt: Long,
            engineReady: Boolean,
            waitingForWifi: Boolean = false,
            accountDisabledAt: Long = 0L,
        ): WorkerSnapshot {
            // ENQUEUED work held back by its Wi-Fi-only constraint isn't
            // syncing: nothing can run until Wi-Fi returns, and showing it
            // as syncing kept the upload-progress poll looping meanwhile.
            val held = state == WorkInfo.State.ENQUEUED && waitingForWifi
            val isSyncing = (state == WorkInfo.State.ENQUEUED && !held) || state == WorkInfo.State.RUNNING
            val needsRepair = authFailedAt > 0L
            val accountDisabled = accountDisabledAt > 0L
            val workerState = if (accountDisabled && !isSyncing) {
                resources.getString(R.string.sync_account_disabled)
            } else if (needsRepair && !isSyncing) {
                resources.getString(R.string.sync_repair_required)
            } else {
                when (state) {
                    null -> resources.getString(if (engineReady) R.string.sync_state_idle else R.string.sync_engine_not_initialized)
                    WorkInfo.State.ENQUEUED -> resources.getString(
                        if (held) R.string.sync_state_waiting_for_wifi else R.string.sync_state_enqueued,
                    )
                    WorkInfo.State.RUNNING -> resources.getString(R.string.sync_state_running)
                    WorkInfo.State.SUCCEEDED -> resources.getString(R.string.sync_state_succeeded)
                    WorkInfo.State.FAILED -> resources.getString(
                        R.string.sync_state_failed,
                        runAttemptCount,
                        SyncWorker.MAX_ATTEMPTS,
                    )
                    WorkInfo.State.BLOCKED -> resources.getString(R.string.sync_state_blocked)
                    WorkInfo.State.CANCELLED -> resources.getString(R.string.sync_state_cancelled)
                }
            }
            return WorkerSnapshot(isSyncing, workerState, lastSyncTime, needsRepair, accountDisabled)
        }

        /**
         * Default upper bound on the time `checkConnection` will wait
         * for the server handshake before treating it as unreachable.
         * The default HTTP client in `core/client` does not expose a
         * timeout knob (T2-6), so 5s is the in-process guard against
         * the OS TCP default (~75s) hanging the Sync screen.
         *
         * Exposed as a `var` (not `const`) so the timeout test seam
         * can lower it to a sub-second value without spinning a
         * 5s wall-clock wait. Production reads this as the default
         * at every call site so a test override is automatically
         * picked up by the next `checkConnection()` invocation.
         */
        @androidx.annotation.VisibleForTesting
        var reachabilityTimeoutMs: Long = 5_000L

        /**
         * Test seam: defaults to the production [EngineHolder.testConnection]
         * call. Tests pass a lambda to drive success / failure / hang
         * paths without instantiating a real gomobile engine.
         */
        @androidx.annotation.VisibleForTesting
        var testConnectionFn: TestConnectionFn = { testConnectionDetailedFn() == null }

        @androidx.annotation.VisibleForTesting
        var testConnectionDetailedFn: TestConnectionDetailedFn = { EngineHolder.testConnectionDetailed() }

        /** Test seam: the server's minimum app version while an update is required. */
        @androidx.annotation.VisibleForTesting
        var requiredClientVersionFn: () -> String = { EngineHolder.requiredClientVersion() }

        /** Test seam: the server's free space and upload pause. */
        @androidx.annotation.VisibleForTesting
        var serverStorageFn: () -> ServerStorage = { EngineHolder.serverStorage() }

        /** Test seam: the number of uploads that ran out of retries. */
        @androidx.annotation.VisibleForTesting
        var failedUploadsCountFn: () -> Long = { EngineHolder.countFailedUploads() }

        /** Test seam: puts the failed uploads back in the queue. */
        @androidx.annotation.VisibleForTesting
        var resetFailedUploadsFn: () -> Long = { EngineHolder.resetFailedUploads() }

        /**
         * Test seam: the dispatcher used for the blocking handshake.
         * Defaults to [Dispatchers.IO]; tests substitute the test
         * scheduler so `withTimeoutOrNull` advances on the virtual
         * clock rather than wall-clock time.
         */
        @androidx.annotation.VisibleForTesting
        var ioDispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.IO
    }
}
