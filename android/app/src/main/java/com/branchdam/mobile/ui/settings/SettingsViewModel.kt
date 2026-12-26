package com.branchdam.mobile.ui.settings

import android.app.Application
import android.content.Context
import android.content.SharedPreferences
import androidx.annotation.StringRes
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.branchdam.mobile.BranchDamApplication
import com.branchdam.mobile.BranchDamKeys
import com.branchdam.mobile.BuildConfig
import com.branchdam.mobile.ConnectionSettingsStore
import com.branchdam.mobile.CoreErrorCodes
import com.branchdam.mobile.coreHttpStatus
import com.branchdam.mobile.handshakeFailureRes
import com.branchdam.mobile.EncryptedPrefs
import com.branchdam.mobile.EngineHolder
import com.branchdam.mobile.InstallationGuard
import com.branchdam.mobile.PairingResult
import com.branchdam.mobile.mapPairingResult
import com.branchdam.mobile.R
import com.branchdam.mobile.UrlValidator
import com.branchdam.mobile.confirmPairing
import com.branchdam.mobile.coreErrorCode
import com.branchdam.mobile.defaultEngineDbPath
import com.branchdam.mobile.observer.BackupFolderPrefs
import com.branchdam.mobile.service.BackfillState
import com.branchdam.mobile.service.BackfillWaitReason
import com.branchdam.mobile.service.CameraRollBackfillScheduler
import com.branchdam.mobile.service.ImportConfirmationNotifier
import com.branchdam.mobile.service.SyncLogger
import com.branchdam.mobile.service.SyncScheduler
import androidx.work.WorkInfo
import androidx.work.WorkManager
import com.branchdam.mobile.ui.PairingConfig
import com.branchdam.mobile.ui.theme.ThemeMode
import com.branchdam.mobile.ui.theme.ThemePreferences
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

typealias EngineInit = (
    dbPath: String,
    baseURL: String,
    apiKey: String,
    agentID: String,
    version: String,
    devCleartextHosts: String,
) -> Boolean

/**
 * Test seam for [SettingsViewModel.checkConnection] — the production
 * lambda delegates to [EngineHolder.testConnection] which runs on the
 * gomobile binding. Tests pass a pure (suspending) lambda to drive
 * success / failure / hang paths without loading the AAR. Marked
 * `suspend` so the timeout test can use `delay`, which cooperates
 * with the test scheduler's virtual clock.
 */
typealias TestConnectionFn = suspend () -> Boolean
typealias TestConnectionDetailedFn = suspend () -> String?

/** Test seam for [SettingsViewModel.repairDeadlineUnix]; see [EngineHolder.repairDeadlineUnix]. */
typealias RepairDeadlineFn = suspend () -> Long

/** Test seam for [SettingsViewModel.failedEventsCount]; see [EngineHolder.failedEventsCount]. */
typealias FailedEventsCountFn = suspend () -> Long

/** Test seam for [SettingsViewModel.deleteDefault]; see [EngineHolder.deleteDefault]. */
typealias DeleteDefaultFn = suspend () -> String

data class BackfillUiState(
    val state: BackfillState = BackfillState.IDLE,
    val waitReason: BackfillWaitReason = BackfillWaitReason.NONE,
    val fromDateUnixSeconds: Long = 0L,
    val processedCount: Int = 0,
    val totalCount: Int = 0,
    val failedCount: Int = 0,
    val waitingForConstraints: Boolean = false,
)

class SettingsViewModel(application: Application) : AndroidViewModel(application) {

    /**
     * The Keystore-backed prefs that hold the API key, or null when the
     * Keystore is unavailable. There is deliberately no plaintext
     * fallback: see [ConnectionSettingsStore].
     */
    private val securePrefs: SharedPreferences? = securePrefsProvider(application)
    private val nonSecretPrefs: SharedPreferences = application.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE)

    private val initialConfig = BranchDamApplication.readSecureEngineConfig(application)

    private val _serverUrl = MutableStateFlow(initialConfig.serverUrl)
    val serverUrl: StateFlow<String> = _serverUrl.asStateFlow()

    private val _apiKey = MutableStateFlow(initialConfig.apiKey)
    val apiKey: StateFlow<String> = _apiKey.asStateFlow()

    private val _agentId = MutableStateFlow(initialConfig.agentId)
    val agentId: StateFlow<String> = _agentId.asStateFlow()

    private val _syncOnMobileData = MutableStateFlow(SyncScheduler.getSyncOnMobileData(application))
    val syncOnMobileData: StateFlow<Boolean> = _syncOnMobileData.asStateFlow()

    private val _autoImportEnabled = MutableStateFlow(ImportConfirmationNotifier.getAutoImportEnabled(application))
    val autoImportEnabled: StateFlow<Boolean> = _autoImportEnabled.asStateFlow()

    private val _backupFolders = MutableStateFlow(BackupFolderPrefs.read(nonSecretPrefs).keys)
    val backupFolders: StateFlow<Set<String>> = _backupFolders.asStateFlow()

    private val _backfillUiState = MutableStateFlow(readBackfillUiState())
    val backfillUiState: StateFlow<BackfillUiState> = _backfillUiState.asStateFlow()

    private val backfillPrefsListener = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key.startsWith("branchdam_backfill_")) {
            _backfillUiState.value = readBackfillUiState(
                waitingForConstraints = _backfillUiState.value.waitingForConstraints,
            )
        }
    }

    private val initialFolderSelection = GalleryFolderPrefs.read(nonSecretPrefs)

    /** Folders shown in Gallery; empty means all, unless [noFoldersSelected]. */
    private val _includedFolders = MutableStateFlow<Set<String>>(initialFolderSelection.folders)
    val includedFolders: StateFlow<Set<String>> = _includedFolders.asStateFlow()

    /** True when the user has unchecked every folder (Gallery shows nothing). */
    private val _noFoldersSelected = MutableStateFlow(initialFolderSelection.noneSelected)
    val noFoldersSelected: StateFlow<Boolean> = _noFoldersSelected.asStateFlow()

    private val _namingTemplate = MutableStateFlow("{yyyy}/{yyyy}-{mm}-{dd}_{camera_model}/{original_name}")
    val namingTemplate: StateFlow<String> = _namingTemplate.asStateFlow()

    // Sync settings
    private val _syncIntervalMinutes = MutableStateFlow(nonSecretPrefs.getInt(BranchDamKeys.SYNC_INTERVAL_MINUTES, BranchDamKeys.DEFAULT_SYNC_INTERVAL_MINUTES))
    val syncIntervalMinutes: StateFlow<Int> = _syncIntervalMinutes.asStateFlow()

    private val _syncOnlyWhileCharging = MutableStateFlow(SyncScheduler.getSyncOnlyWhileCharging(application))
    val syncOnlyWhileCharging: StateFlow<Boolean> = _syncOnlyWhileCharging.asStateFlow()

    private val _syncOnBatteryOnly = MutableStateFlow(nonSecretPrefs.getBoolean(BranchDamKeys.SYNC_ON_BATTERY_ONLY, false))
    val syncOnBatteryOnly: StateFlow<Boolean> = _syncOnBatteryOnly.asStateFlow()

    // Advanced settings
    private val _uploadBatchSize = MutableStateFlow(nonSecretPrefs.getInt(BranchDamKeys.UPLOAD_BATCH_SIZE, BranchDamKeys.DEFAULT_UPLOAD_BATCH_SIZE))
    val uploadBatchSize: StateFlow<Int> = _uploadBatchSize.asStateFlow()

    private val _syncTimeoutSecs = MutableStateFlow(nonSecretPrefs.getInt(BranchDamKeys.SYNC_TIMEOUT_SECS, BranchDamKeys.DEFAULT_SYNC_TIMEOUT_SECS))
    val syncTimeoutSecs: StateFlow<Int> = _syncTimeoutSecs.asStateFlow()

    private val _observerDebounceMs = MutableStateFlow(nonSecretPrefs.getLong(BranchDamKeys.OBSERVER_DEBOUNCE_MS, BranchDamKeys.DEFAULT_OBSERVER_DEBOUNCE_MS))
    val observerDebounceMs: StateFlow<Long> = _observerDebounceMs.asStateFlow()

    // Theme mode — each consumer constructs its own
    // ThemePreferences bound to the canonical prefs file; the
    // SharedPreferences listener keeps every instance's StateFlow
    // in sync without requiring a process-wide singleton.
    private val themePreferences: ThemePreferences = ThemePreferences(
        application.getSharedPreferences(BranchDamKeys.PREFS_NAME, Context.MODE_PRIVATE),
    )
    val themeMode: StateFlow<ThemeMode> = themePreferences.mode

    private val _navigationResetTrigger = MutableStateFlow(0)
    val navigationResetTrigger: StateFlow<Int> = _navigationResetTrigger.asStateFlow()

    val versionName: String = BuildConfig.VERSION_NAME
    val versionCode: Int = BuildConfig.VERSION_CODE

    // Initial value is false; checkConnection() runs immediately on
    // init to determine reachability. This ensures we don't show
    // "Connected" until a successful handshake has actually happened.
    private val _isConnected = MutableStateFlow(false)
    val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()

    /**
     * The URL or key was edited since the last connect. Lives here, not in
     * the screen, so rotation or a QR-scan round trip keeps it: the
     * Connection screen offers "Done" only for a live, unedited connection.
     */
    private val _hasUnsavedEdits = MutableStateFlow(false)
    val hasUnsavedEdits: StateFlow<Boolean> = _hasUnsavedEdits.asStateFlow()

    private val _isConnecting = MutableStateFlow(false)
    val isConnecting: StateFlow<Boolean> = _isConnecting.asStateFlow()

    private val _connectionError = MutableStateFlow<String?>(null)
    val connectionError: StateFlow<String?> = _connectionError.asStateFlow()

    /**
     * Unix seconds before which the user must pair this device again: the
     * server rotated its API key but could not deliver the new one (#218).
     * 0 when no such rotation is pending. Refreshed after every handshake
     * this screen makes; the Settings screen shows a re-pair prompt while
     * [shouldShowRepairPrompt] holds.
     */
    private val _repairDeadlineUnix = MutableStateFlow(0L)
    val repairDeadlineUnix: StateFlow<Long> = _repairDeadlineUnix.asStateFlow()

    /**
     * Events from this device that the server marked permanently failed; a
     * server admin can re-queue them. 0 when none or unknown. Refreshed with
     * [repairDeadlineUnix].
     */
    private val _failedEventsCount = MutableStateFlow(0L)
    val failedEventsCount: StateFlow<Long> = _failedEventsCount.asStateFlow()

    /**
     * What happens to a photo deleted in another app: "ignore" keeps the
     * server copy, "trash" moves it to the server trash, "ask" asks each
     * time; "" when the server did not say (the Settings line is hidden).
     * Refreshed with [repairDeadlineUnix].
     */
    private val _deleteDefault = MutableStateFlow("")
    val deleteDefault: StateFlow<String> = _deleteDefault.asStateFlow()

    /** True once [connect] has run: the cold-start check is not a pairing attempt. */
    private val _pairingAttempted = MutableStateFlow(false)

    private val _urlError = MutableStateFlow<String?>(null)
    val urlError: StateFlow<String?> = _urlError.asStateFlow()

    /**
     * Non-null when the API key can't be stored on this device (the
     * Android Keystore is unavailable). The connection screen shows it
     * next to the API key field.
     */
    private val _keyStorageError = MutableStateFlow(
        if (securePrefs == null) application.getString(R.string.connection_key_storage_unavailable) else null,
    )
    val keyStorageError: StateFlow<String?> = _keyStorageError.asStateFlow()

    /** The outcome of the last pairing attempt, for onboarding's pairing page. */
    val pairingResult: StateFlow<PairingResult> = combine(
        _pairingAttempted,
        _isConnecting,
        _isConnected,
        combine(_connectionError, _urlError) { connection, url -> connection ?: url },
        _serverUrl,
    ) { attempted, connecting, connected, error, url ->
        mapPairingResult(attempted, connecting, connected, error, url)
    }.stateIn(viewModelScope, SharingStarted.Eagerly, PairingResult.Idle)

    init {
        nonSecretPrefs.registerOnSharedPreferenceChangeListener(backfillPrefsListener)
        observeBackfillWork()
        // Cold-start refresh. The SettingsScreen also re-fires this
        // from its `LaunchedEffect(Unit)` on every re-entry, so a
        // user navigating back from the Sync Status screen sees a
        // fresh handshake result without having to tap Refresh.
        checkConnection()
    }

    override fun onCleared() {
        nonSecretPrefs.unregisterOnSharedPreferenceChangeListener(backfillPrefsListener)
        super.onCleared()
    }

    private fun observeBackfillWork() {
        val workManager = runCatching { WorkManager.getInstance(getApplication()) }.getOrNull() ?: return
        viewModelScope.launch {
            runCatching {
                workManager.getWorkInfosForUniqueWorkFlow(CameraRollBackfillScheduler.UNIQUE_WORK_NAME)
                    .collect { infos ->
                        val active = infos.firstOrNull { !it.state.isFinished }
                        val current = readBackfillUiState()
                        val waitingConstraints =
                            current.state == BackfillState.RUNNING && active?.state == WorkInfo.State.ENQUEUED
                        _backfillUiState.value = current.copy(waitingForConstraints = waitingConstraints)
                    }
            }
        }
    }

    private fun readBackfillUiState(waitingForConstraints: Boolean = false): BackfillUiState {
        val state = nonSecretPrefs.getString(BranchDamKeys.BACKFILL_STATE, null)
            ?.let { runCatching { BackfillState.valueOf(it) }.getOrNull() }
            ?: BackfillState.IDLE
        val waitReason = nonSecretPrefs.getString(BranchDamKeys.BACKFILL_WAIT_REASON, null)
            ?.takeIf { it.isNotEmpty() }
            ?.let { runCatching { BackfillWaitReason.valueOf(it) }.getOrNull() }
            ?: BackfillWaitReason.NONE
        return BackfillUiState(
            state = state,
            waitReason = waitReason,
            fromDateUnixSeconds = nonSecretPrefs.getLong(BranchDamKeys.BACKFILL_FROM_DATE_UNIX, 0L),
            processedCount = nonSecretPrefs.getInt(BranchDamKeys.BACKFILL_PROCESSED_COUNT, 0),
            totalCount = nonSecretPrefs.getInt(BranchDamKeys.BACKFILL_TOTAL_COUNT, 0),
            failedCount = nonSecretPrefs.getInt(BranchDamKeys.BACKFILL_FAILED_COUNT, 0),
            waitingForConstraints = waitingForConstraints && state == BackfillState.RUNNING,
        )
    }

    /**
     * Verifies the server handshake against the current server URL
     * and updates [isConnected]. Bounds the wait via
     * [reachabilityTimeoutMs] so a misconfigured server's TCP
     * timeout (~75s) can't lock the screen UI or the
     * single-threaded [EngineHolder] executor that backs the
     * gomobile binding.
     */
    fun checkConnection() {
        _connectionError.value = null
        viewModelScope.launch {
            val isReachable = withContext(testIoDispatcher) {
                withTimeoutOrNull(reachabilityTimeoutMs) {
                    testConnectionFn()
                } ?: false
            }
            _isConnected.value = isReachable
            if (isReachable) confirmPairing(nonSecretPrefs, securePrefs)
            _repairDeadlineUnix.value = withContext(testIoDispatcher) { repairDeadlineFn() }
            _failedEventsCount.value = withContext(testIoDispatcher) { failedEventsCountFn() }
            _deleteDefault.value = withContext(testIoDispatcher) { deleteDefaultFn() }
            _connectionError.value = if (!isReachable) {
                val rawError = withContext(testIoDispatcher) {
                    withTimeoutOrNull(reachabilityTimeoutMs) {
                        testConnectionDetailedFn()
                    }
                }
                connectionErrorMessage(rawError)
            } else null
        }
    }

    private fun string(@StringRes id: Int): String = getApplication<Application>().getString(id)

    private fun urlErrorMessage(url: String): String? = validateUrl(url, BuildConfig.DEBUG)?.let(::string)

    /** The text for a failed handshake; [rawError] is null when the probe timed out. */
    private fun connectionErrorMessage(rawError: String?): String {
        if (rawError == null) return string(R.string.sync_error_timed_out)
        // Before the status match: the message ends in 403.
        if (coreErrorCode(rawError) == CoreErrorCodes.ACCOUNT_DISABLED) return string(R.string.sync_account_disabled)
        val id = when (coreHttpStatus(rawError)) {
            401 -> R.string.connection_error_http_401
            403 -> R.string.sync_error_http_403
            404 -> R.string.sync_error_http_404
            else -> if (coreErrorCode(rawError) == CoreErrorCodes.AUTH_FAILED) {
                R.string.sync_repair_required
            } else {
                handshakeFailureRes(rawError)
            }
        }
        return id?.let(::string) ?: rawError
    }

    fun updateServerUrl(url: String) {
        _serverUrl.value = url
        _hasUnsavedEdits.value = true
        _urlError.value = urlErrorMessage(url)
    }

    fun updateApiKey(key: String) {
        _apiKey.value = key
        _hasUnsavedEdits.value = true
    }

    /**
     * Apply a QR-scanned pairing config and immediately kick off the
     * connect flow. The QR parser has already validated the URL
     * shape (see [QrParser.parseQrPayload]), so the URL validation
     * gate inside [connect] is purely defensive.
     */
    fun applyPairingConfig(config: PairingConfig) {
        _serverUrl.value = config.serverUrl
        _apiKey.value = config.apiKey
        _agentId.value = config.agentId
        _urlError.value = urlErrorMessage(config.serverUrl)
        connect()
    }

    fun setSyncOnMobileData(enabled: Boolean) {
        _syncOnMobileData.value = enabled
        val app = getApplication<Application>()
        SyncScheduler.setSyncOnMobileData(app, enabled)
        // Scheduled syncs follow the setting too, so re-apply their constraints.
        SyncScheduler.schedulePeriodicSync(app)
        viewModelScope.launch(testIoDispatcher) {
            SyncScheduler.restartImmediateSyncIfActive(app)
            CameraRollBackfillScheduler.applyNetworkSetting(app)
        }
    }

    fun setAutoImportEnabled(enabled: Boolean) {
        _autoImportEnabled.value = enabled
        ImportConfirmationNotifier.setAutoImportEnabled(getApplication(), enabled)
    }

    fun setBackupFolderEnabled(folder: String, enabled: Boolean) {
        _backupFolders.value = BackupFolderPrefs.setEnabled(nonSecretPrefs, folder, enabled)
    }

    fun startBackfill(fromDateUnixSeconds: Long): Boolean {
        val started = CameraRollBackfillScheduler.start(getApplication(), fromDateUnixSeconds)
        _backfillUiState.value = readBackfillUiState()
        return started
    }

    fun resumeBackfill(): Boolean {
        val resumed = CameraRollBackfillScheduler.resume(getApplication())
        _backfillUiState.value = readBackfillUiState()
        return resumed
    }

    fun cancelBackfill() {
        CameraRollBackfillScheduler.cancel(getApplication())
        _backfillUiState.value = readBackfillUiState()
    }

    fun toggleFolderIncluded(folder: String, availableFolders: List<String> = emptyList()) {
        val currentStored = _includedFolders.value
        val noneSelected = _noFoldersSelected.value
        val effectiveAvailable = if (availableFolders.isNotEmpty()) {
            availableFolders
        } else {
            listOf(folder)
        }

        val currentlySelected = if (currentStored.isEmpty() && !noneSelected) {
            effectiveAvailable.toSet()
        } else {
            currentStored
        }

        val updated = if (currentlySelected.contains(folder)) {
            currentlySelected - folder
        } else {
            currentlySelected + folder
        }

        val normalized = when {
            updated.isEmpty() -> GalleryFolderSelection(folders = emptySet(), noneSelected = true)
            updated.containsAll(effectiveAvailable) -> GalleryFolderSelection(folders = emptySet(), noneSelected = false)
            else -> GalleryFolderSelection(folders = updated, noneSelected = false)
        }

        GalleryFolderPrefs.write(nonSecretPrefs, normalized)
        _includedFolders.value = normalized.folders
        _noFoldersSelected.value = normalized.noneSelected
    }

    fun setSyncIntervalMinutes(minutes: Int) {
        _syncIntervalMinutes.value = minutes
        nonSecretPrefs.edit().putInt(BranchDamKeys.SYNC_INTERVAL_MINUTES, minutes).apply()
        SyncScheduler.schedulePeriodicSync(getApplication())
    }

    fun setSyncOnlyWhileCharging(enabled: Boolean) {
        _syncOnlyWhileCharging.value = enabled
        val app = getApplication<Application>()
        SyncScheduler.setSyncOnlyWhileCharging(app, enabled)
        SyncScheduler.schedulePeriodicSync(app)
    }

    fun setSyncOnBatteryOnly(enabled: Boolean) {
        _syncOnBatteryOnly.value = enabled
        nonSecretPrefs.edit().putBoolean(BranchDamKeys.SYNC_ON_BATTERY_ONLY, enabled).apply()
        SyncScheduler.schedulePeriodicSync(getApplication())
    }

    fun setUploadBatchSize(size: Int) {
        _uploadBatchSize.value = size
        nonSecretPrefs.edit().putInt(BranchDamKeys.UPLOAD_BATCH_SIZE, size).apply()
    }

    fun setSyncTimeoutSecs(secs: Int) {
        _syncTimeoutSecs.value = secs
        nonSecretPrefs.edit().putInt(BranchDamKeys.SYNC_TIMEOUT_SECS, secs).apply()
    }

    fun setObserverDebounceMs(ms: Long) {
        _observerDebounceMs.value = ms
        nonSecretPrefs.edit().putLong(BranchDamKeys.OBSERVER_DEBOUNCE_MS, ms).apply()
    }

    fun setThemeMode(mode: ThemeMode) {
        themePreferences.setMode(mode)
    }

    fun triggerNavigationReset() {
        _navigationResetTrigger.value += 1
    }

    fun connect() {
        val urlError = urlErrorMessage(_serverUrl.value)
        _pairingAttempted.value = true
        if (urlError != null) {
            // A rejected URL is a failed attempt; the pairing page reads it
            // from urlError, and the connection screen shows it once, on the field.
            _urlError.value = urlError
            _isConnected.value = false
            return
        }
        _urlError.value = null
        _hasUnsavedEdits.value = false
        _isConnecting.value = true
        _connectionError.value = null
        viewModelScope.launch(testIoDispatcher) {
            val saved = persistSettings()
            if (saved != ConnectionSettingsStore.SaveResult.SAVED) {
                // Refuse to connect with a key that isn't stored: the
                // background sync reads it from secure storage and would
                // fail later with no explanation.
                _isConnected.value = false
                _connectionError.value = ConnectionSettingsStore.messageResFor(saved)
                    ?.let { getApplication<Application>().getString(it) }
                _isConnecting.value = false
                return@launch
            }
            val context = getApplication<Application>()
            val dbPath = defaultEngineDbPath(context.filesDir)
            val devHosts = UrlValidator.cleartextHostsCsv(BuildConfig.DEBUG)
            val initSuccess = InstallationGuard.recheckIfBlocked(context, securePrefs != null) && engineInit(
                dbPath,
                _serverUrl.value,
                _apiKey.value,
                _agentId.value,
                BuildConfig.VERSION_NAME,
                devHosts,
            )

            if (initSuccess) {
                val isReachable = withTimeoutOrNull(reachabilityTimeoutMs) {
                    testConnectionFn()
                } ?: false

                _isConnected.value = isReachable
                _repairDeadlineUnix.value = repairDeadlineFn()
                _failedEventsCount.value = failedEventsCountFn()
                _deleteDefault.value = deleteDefaultFn()
                if (isReachable) {
                    confirmPairing(nonSecretPrefs, securePrefs)
                    _connectionError.value = null
                    _isConnecting.value = false
                    EngineHolder.resetFailedUploads()
                    SyncScheduler.restartImmediateSync(context)
                    val template = EngineHolder.fetchNamingTemplate()
                    if (template.isNotBlank()) {
                        _namingTemplate.value = template
                    }
                } else {
                    val rawError = withTimeoutOrNull(reachabilityTimeoutMs) {
                        testConnectionDetailedFn()
                    }
                    _connectionError.value = connectionErrorMessage(rawError)
                    // Only now: until the error is recorded the attempt is
                    // still running, and the pairing page must keep showing
                    // "Connecting" rather than fall back to its idle actions.
                    _isConnecting.value = false
                }
            } else {
                _isConnected.value = false
                _connectionError.value = string(R.string.connection_engine_init_failed)
                _isConnecting.value = false
            }
        }
    }

    fun hasDiagnosticLog(): Boolean =
        SyncLogger.hasLog(getApplication())

    fun shareDiagnosticLog(context: android.content.Context) {
        val logFile = java.io.File(SyncLogger.getLogPath(context))
        if (!logFile.exists()) {
            SyncLogger.log(context, "shareDiagnosticLog: log file does not exist at ${logFile.absolutePath}")
            return
        }
        try {
            val uri = androidx.core.content.FileProvider.getUriForFile(
                context,
                "${context.packageName}.fileprovider",
                logFile
            )
            val intent = android.content.Intent(android.content.Intent.ACTION_SEND).apply {
                type = "text/plain"
                putExtra(android.content.Intent.EXTRA_STREAM, uri)
                clipData = android.content.ClipData.newRawUri(context.getString(R.string.diagnostic_log_clip_label), uri)
                addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            val chooser = android.content.Intent.createChooser(intent, context.getString(R.string.diagnostic_log_chooser_title)).apply {
                addFlags(android.content.Intent.FLAG_GRANT_READ_URI_PERMISSION)
                addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(chooser)
        } catch (e: android.content.ActivityNotFoundException) {
            SyncLogger.log(context, "No app available to handle share intent", e)
            android.widget.Toast.makeText(context, R.string.diagnostic_log_no_share_app, android.widget.Toast.LENGTH_SHORT).show()
        } catch (e: Exception) {
            SyncLogger.log(context, "shareDiagnosticLog failed", e)
        }
    }

    private fun persistSettings(): ConnectionSettingsStore.SaveResult =
        ConnectionSettingsStore.save(
            secure = securePrefs,
            plain = nonSecretPrefs,
            serverUrl = _serverUrl.value,
            apiKey = _apiKey.value,
            agentId = _agentId.value,
        )

    companion object {
        /**
         * Test seam for the Keystore-backed prefs. Defaults to
         * [EncryptedPrefs.get]; Robolectric has no Android Keystore, so
         * tests that need a stored key pass plain prefs here.
         */
        @androidx.annotation.VisibleForTesting
        var securePrefsProvider: (Application) -> SharedPreferences? = { EncryptedPrefs.get(it) }

        /**
         * Default upper bound on the time `checkConnection` will wait
         * for the server handshake before treating it as unreachable.
         * Matches the SyncStatusViewModel timeout so the two screens
         * stay consistent — the Settings screen just runs the same
         * check on demand rather than as a continuous flow.
         */
        @androidx.annotation.VisibleForTesting
        var reachabilityTimeoutMs: Long = 5_000L

        /**
         * Test seam for [checkConnection]. Defaults to the production
         * [EngineHolder.testConnection] call. Tests pass a lambda to
         * drive success / failure / hang paths without loading the
         * gomobile AAR.
         */
        @androidx.annotation.VisibleForTesting
        var testConnectionFn: TestConnectionFn = { testConnectionDetailedFn() == null }

        @androidx.annotation.VisibleForTesting
        var testConnectionDetailedFn: TestConnectionDetailedFn = { EngineHolder.testConnectionDetailed() }

        /**
         * Test seam for [repairDeadlineUnix]. Defaults to the production
         * [EngineHolder.repairDeadlineUnix] call.
         */
        @androidx.annotation.VisibleForTesting
        var repairDeadlineFn: RepairDeadlineFn = { EngineHolder.repairDeadlineUnix() }

        /** Test seam for [failedEventsCount]. */
        @androidx.annotation.VisibleForTesting
        var failedEventsCountFn: FailedEventsCountFn = { EngineHolder.failedEventsCount() }

        /** Test seam for [deleteDefault]. */
        @androidx.annotation.VisibleForTesting
        var deleteDefaultFn: DeleteDefaultFn = { EngineHolder.deleteDefault() }

        /**
         * True while [deadlineUnix] (Unix seconds, 0 = none) is set and
         * still ahead of [nowMillis]: the Settings screen then asks the
         * user to pair this device again before that date.
         */
        fun shouldShowRepairPrompt(deadlineUnix: Long, nowMillis: Long): Boolean =
            deadlineUnix > 0L && deadlineUnix * 1_000L > nowMillis

        /** The Settings screen says nothing while no event has failed. */
        fun shouldShowFailedEvents(count: Long): Boolean = count > 0L

        /**
         * Test seam for the dispatcher used inside `checkConnection`.
         * Defaults to [Dispatchers.IO]; tests substitute the test
         * scheduler so `withTimeoutOrNull` advances on the virtual
         * clock.
         */
        @androidx.annotation.VisibleForTesting
        var testIoDispatcher: kotlinx.coroutines.CoroutineDispatcher = Dispatchers.IO

        /**
         * Test seam: defaults to the production [EngineHolder.initialize]
         * call. Tests pass a lambda to drive success/failure paths
         * without instantiating a real engine.
         */
        @androidx.annotation.VisibleForTesting
        var engineInit: EngineInit = { dbPath, baseURL, apiKey, agentID, version, devCleartextHosts ->
            EngineHolder.initialize(
                dbPath = dbPath,
                baseURL = baseURL,
                apiKey = apiKey,
                agentID = agentID,
                version = version,
                devCleartextHosts = devCleartextHosts,
            )
        }

        /**
         * Pure URL validation. Extracted so unit tests can exercise
         * the rules without instantiating an AndroidViewModel.
         */
        @StringRes
        fun validateUrl(url: String, isDebug: Boolean): Int? {
            if (url.isBlank()) return R.string.connection_url_required
            if (!UrlValidator.isValidServerUrl(url, isDebug)) {
                return if (isDebug) R.string.connection_url_https_or_dev_host else R.string.connection_url_https
            }
            return null
        }

    }
}
