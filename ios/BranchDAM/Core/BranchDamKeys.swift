import Foundation

/// Canonical preference-key registry for the iOS shell.
///
/// The `branchdam_` prefix matches the Android shell's SharedPreferences
/// keys (see `android/app/src/main/java/com/branchdam/mobile/BranchDamKeys.kt`)
/// so a future migration tool or shared preferences inspector can
/// target the same string on both platforms without having to learn
/// two spellings.
///
/// iOS parity:
///   `BranchDamKeys.syncOnMobileData.rawValue` ==
///   `BranchDamKeys.Android.SYNC_ON_MOBILE_DATA`
///   `BranchDamKeys.autoImportCameraRoll.rawValue` ==
///   `BranchDamKeys.Android.AUTO_IMPORT_CAMERA_ROLL`
///
/// T2-10b hardening: pre-T2-10 iOS keys lacked the `branchdam_` prefix
/// in some callers and were defined as scattered string literals in
/// `BackgroundSyncManager` and `AppleCameraRollImportNotifier`. This
/// file collects the canonical keys so the iOS shell matches the
/// Android canonical keys object added in PR #89.
///
/// The constant names use Swift lowerCamelCase for the public
/// platform-facing API; the `rawValue` is the snake_case string that
/// must remain byte-identical to the Android value (any divergence
/// will surface in the `BranchDamKeysTests` suite).
public enum BranchDamKeys: String {
    /// Sync scheduler: whether to use mobile (cellular) data for
    /// one-off sync requests. Read by `BackgroundSyncManager` when
    /// deciding whether a sync may run on a cellular connection.
    case syncOnMobileData = "branchdam_sync_on_mobile_data"

    /// Local IDs of pending imports the user asked for that wait for the
    /// import budget (`ImportApprovals`). iOS only.
    case importApprovedIds = "branchdam_import_approved_ids"

    /// Those of them whose completed uploads are to be sent again. iOS only.
    case importForcedIds = "branchdam_import_forced_ids"

    /// Camera roll import: whether to auto-enqueue newly-detected
    /// photos for upload. Read by `AppleCameraRollImportNotifier`
    /// when deciding whether to show a confirmation notification.
    case autoImportCameraRoll = "branchdam_auto_import_camera_roll"

    /// Gallery filter: selected media types (`GalleryMediaTypeFilter` raw
    /// values). Empty or absent = all. The stored values of this key and
    /// `galleryFilterStatuses` are platform-specific: Android writes its
    /// Kotlin enum names, so only the key strings are shared.
    case galleryFilterMediaTypes = "branchdam_gallery_filter_media_types"

    /// Gallery filter: selected backup statuses (`GalleryBackupStatusFilter`
    /// raw values). Empty or absent = all.
    case galleryFilterStatuses = "branchdam_gallery_filter_statuses"

    /// Gallery filter: favorites only.
    case galleryFilterFavorites = "branchdam_gallery_filter_favorites"

    /// Gallery filter: RAW+JPEG pairs only.
    case galleryFilterPairs = "branchdam_gallery_filter_pairs"

    /// Gallery filter: date range start (`Date`, inclusive). Absent with
    /// `galleryFilterDateToExclusive` = no date filter.
    case galleryFilterDateFrom = "branchdam_gallery_filter_date_from"

    /// Gallery filter: date range end (`Date`, exclusive).
    case galleryFilterDateToExclusive = "branchdam_gallery_filter_date_to_exclusive"

    /// Gallery filter: the server collection that set the date range (id).
    /// Absent = none.
    case galleryFilterCollectionId = "branchdam_gallery_filter_collection_id"

    /// Gallery filter: the selected collection's name, for the chip.
    case galleryFilterCollectionName = "branchdam_gallery_filter_collection_name"

    /// Gallery filter: true when the selected collection has filters the
    /// phone cannot apply.
    case galleryFilterCollectionDatesOnly = "branchdam_gallery_filter_collection_dates_only"

    /// Gallery filter: selected albums (`PHAssetCollection.localIdentifier`s).
    /// Empty or absent = all.
    case galleryFilterAlbums = "branchdam_gallery_filter_albums"

    /// Gallery grid grouping: `"day"` or `"month"`. Same key as Android's
    /// `BranchDamKeys.GALLERY_GROUPING`.
    case galleryGrouping = "branchdam_gallery_grouping"

    /// Whether camera-roll imports may include hidden photos. Defaults to off.
    case includeHiddenPhotos = "branchdam_include_hidden_photos"

    /// Keychain service identifier for production storage of the
    /// branchDAM API key. The companion keychain account identifier
    /// lives at `apiKeyAccount`.
    case keychainService = "com.branchdam.mobile"

    /// Keychain account identifier under which the branchDAM API key
    /// is stored. The companion service identifier lives at
    /// `keychainService`.
    case apiKeyAccount = "branchdam_api_key" // pragma: allowlist secret

    /// Keychain account identifier under which the agent ID from pairing
    /// is stored, next to the API key: the server binds the key to that
    /// agent, so the engine must reopen with the same ID on every launch.
    case agentIdAccount = "branchdam_agent_id"

    /// Background sync interval in minutes. Read by `BackgroundSyncManager`
    /// when scheduling background processing tasks.
    case syncIntervalMinutes = "branchdam_sync_interval_minutes"

    /// Legacy "Sync on Low Battery" toggle. It no longer changes any
    /// scheduling constraint (iOS decides when the battery is too low for
    /// a processing task); it is only read once, by
    /// `BackgroundSyncManager.migrateChargingSettingIfNeeded`, to carry an
    /// existing user's old behaviour over to `syncOnlyWhileCharging`.
    case syncOnBatteryOnly = "branchdam_sync_on_battery_only"

    /// Whether background sync runs only while the device is charging
    /// (`BGProcessingTaskRequest.requiresExternalPower`). Default off.
    /// Same string as Android's `BranchDamKeys.SYNC_ONLY_WHILE_CHARGING`.
    case syncOnlyWhileCharging = "branchdam_sync_only_while_charging"

    /// Number of items to process per sync batch. Passed to
    /// `BranchDamCoreBridge.syncBatchOutcome` by `BackgroundSyncManager`.
    case uploadBatchSize = "branchdam_upload_batch_size"

    /// Maximum seconds to wait for a sync batch to complete. Passed to
    /// `BranchDamCoreBridge.syncBatchOutcome` by `BackgroundSyncManager`.
    case syncTimeoutSecs = "branchdam_sync_timeout_secs"

    /// Camera-roll scan date cursor (seconds since epoch, a Double):
    /// assets created after it are new. Read and written by
    /// `CameraRollCursorStore`. Same key and unit as the Android
    /// observer's `OBSERVER_LAST_SCANNED_TIMESTAMP`.
    case cameraRollLastScannedTimestamp = "branchdam_observer_last_scanned_timestamp"

    /// Archived PhotoKit `PHPersistentChangeToken` marking how far the
    /// camera-roll scan has read the library's change history. iOS only.
    /// Read and written by `CameraRollCursorStore`.
    case cameraRollChangeToken = "branchdam_photokit_change_token"

    /// Asset IDs whose edits could not be recorded yet, with their backoff.
    /// iOS only. Written by `CameraRollCursorStore`, counted by
    /// `SyncStatusViewModel`.
    case cameraRollUpdateRetries = "branchdam_photokit_update_retries"

    /// Removed asset IDs still watched for a restore from "Recently
    /// Deleted", with their removal time. iOS only.
    case cameraRollRemovedAssets = "branchdam_photokit_removed_assets"

    /// The photo access last seen: "none", "limited" or "full". iOS only.
    /// Written by `CameraRollCursorStore`.
    case photoAccessLevel = "branchdam_photo_access_level"

    /// When full photo access was last seen (seconds since epoch, a
    /// Double). iOS only. Written by `CameraRollCursorStore`.
    case photoAccessLastFull = "branchdam_photo_access_last_full_unix"

    /// Photos taken from this moment (seconds since epoch, a Double; 0 when
    /// unknown) may have been missed under limited access; absent when
    /// there is nothing to offer. iOS only. Written by
    /// `CameraRollCursorStore`, read by `ContentView`.
    case photoAccessGapSince = "branchdam_photo_access_gap_since_unix"

    /// Photos deleted outside the app that wait for "Also trash on
    /// server?" (`PendingServerTrashStore`), JSON. iOS only.
    case pendingServerTrash = "branchdam_pending_server_trash"

    /// Assets deleted for a server removal that the library scan has not
    /// seen yet (`ServerRemovalDeletes`). iOS only.
    case serverRemovalDeletes = "branchdam_server_removal_deletes"

    /// The last known pairing `deleteDefault`, for a delete seen before this
    /// process has handshaken.
    case deleteDefaultLast = "branchdam_delete_default_last"

    /// User-selected color-scheme mode. Stored as "system", "light", or
    /// "dark" to match the Android `ThemeMode` enum name convention so a
    /// cross-platform inspection tool can target one key string.
    case themeMode = "branchdam_theme_mode"

    /// Timestamp (seconds since epoch) of the last successful sync.
    /// Written only by `BackgroundSyncManager.recordOutcome`: once per drain,
    /// and only if the last batch that wasn't cancelled succeeded.
    /// `SyncStatusView` reads it.
    case lastSyncTime = "branchdam_last_sync_time"

    /// Whether the user has finished the first-run Welcome screen, by
    /// leaving its Pair page (Continue after connecting, or "Pair Later").
    /// Written by `WelcomeView`, read by `BranchDAMApp` to skip the screen
    /// on launch. iOS only: Android's onboarding is a separate flow.
    case onboardingCompleted = "branchdam_onboarding_completed"

    /// Set when the Welcome screen first appears and removed once
    /// onboarding completes, so a camera-roll grant or a server URL made
    /// during onboarding does not skip the Pair page the way an existing
    /// install's grant or URL does (`OnboardingState.shouldSkipWelcome`).
    /// iOS only.
    case onboardingStarted = "branchdam_onboarding_started"

    /// Timestamp (seconds since epoch) when a sync batch failed with
    /// `AUTH_FAILED`. Written by `BackgroundSyncManager.recordOutcome`,
    /// removed on the next successful batch, and read by
    /// `SyncStatusViewModel` to prompt the user to re-pair.
    case syncAuthFailedAt = "branchdam_sync_auth_failed_at"
    case syncAccountDisabledAt = "branchdam_sync_account_disabled_at"

    /// The server URL the device is configured with. Written only by
    /// `PairingController.pair`, read by `PairingStatus`.
    /// iOS only: Android keeps its URL under `server_url`.
    case serverUrl = "branchdam_server_url"

    /// The server URL a handshake last succeeded against. Written by
    /// `PairingStatus.confirmPairing` (Settings' connect, the Sync tab's
    /// Test Connection) and `PairingStatus.migrateIfNeeded`, removed by
    /// `PairingStatus.invalidateIfServerChanged`. The device counts as
    /// paired only while it equals `serverUrl`.
    case pairedServerUrl = "branchdam_paired_server_url"

    /// Set once `PairingStatus.migrateIfNeeded` has run, so an install that
    /// predates `pairedServerUrl` is confirmed only on its first launch of
    /// the version that added it.
    case pairedConfirmedMigrated = "branchdam_paired_confirmed_migrated"

    /// The card import in progress (`AppleOtgImportSession` as JSON);
    /// present at launch only if that import was interrupted. Written by
    /// `AppleOtgIngestManager` through `DefaultsOtgSessionStore`. iOS only.
    case otgImportSession = "branchdam_otg_import_session"

    // "Back up everything" (iOS). Written by `ImportSettingsView` (start,
    // cancel) and `CameraRollBackfill` through `BackfillJobStore`, read by
    // both.

    /// "running", "completed" or "cancelled"; absent before the first job.
    case backfillState = "branchdam_backfill_state"
    /// Identifies the current job, so a run left over from an earlier one
    /// cannot write into it.
    case backfillJobId = "branchdam_backfill_job_id"
    /// Only assets created from this moment on (seconds since epoch, a
    /// Double); 0 for the whole library.
    case backfillFromDate = "branchdam_backfill_from_date_unix"
    /// Assets gone through, of `backfillTotal`.
    case backfillProcessed = "branchdam_backfill_processed_count"
    case backfillTotal = "branchdam_backfill_total_count"
    /// Assets that failed in this job and are not retried by it.
    case backfillFailedCount = "branchdam_backfill_failed_count"
    case backfillFailedIds = "branchdam_backfill_failed_ids"
    /// A `BackfillWaitReason` raw value; empty while working.
    case backfillWaitReason = "branchdam_backfill_wait_reason"
    /// Creation date (seconds since epoch, a Double) of the newest asset
    /// this job has dealt with.
    case backfillAttemptedThrough = "branchdam_backfill_attempted_through_unix"
}

extension BranchDamKeys {
    /// Mirror of the Android `BranchDamKeys` string constants, kept
    /// here so the cross-platform assertion test can compare the two
    /// surfaces side-by-side without round-tripping through JSON.
    public enum Android {
        public static let SYNC_ON_MOBILE_DATA = "branchdam_sync_on_mobile_data"
        public static let AUTO_IMPORT_CAMERA_ROLL = "branchdam_auto_import_camera_roll"
        public static let SYNC_INTERVAL_MINUTES = "branchdam_sync_interval_minutes"
        public static let SYNC_ON_BATTERY_ONLY = "branchdam_sync_on_battery_only"
        public static let SYNC_ONLY_WHILE_CHARGING = "branchdam_sync_only_while_charging"
        public static let UPLOAD_BATCH_SIZE = "branchdam_upload_batch_size"
        public static let SYNC_TIMEOUT_SECS = "branchdam_sync_timeout_secs"
        public static let OBSERVER_LAST_SCANNED_TIMESTAMP = "branchdam_observer_last_scanned_timestamp"
        public static let THEME_MODE = "branchdam_theme_mode"
        public static let LAST_SYNC_TIME = "branchdam_last_sync_time"
        public static let SYNC_AUTH_FAILED_AT = "branchdam_sync_auth_failed_at"
        public static let PAIRED_SERVER_URL = "branchdam_paired_server_url"
        public static let PAIRED_CONFIRMED_MIGRATED = "branchdam_paired_confirmed_migrated"
    }
}
