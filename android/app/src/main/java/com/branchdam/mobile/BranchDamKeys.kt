package com.branchdam.mobile

/**
 * Canonical SharedPreferences key registry for the Android shell.
 *
 * The `branchdam_` prefix matches the iOS shell's UserDefaults keys
 * (see ios/BranchDAM/Ingest/BackgroundSyncManager.swift and
 * AppleCameraRollImportNotifier.swift) so a future migration tool
 * or shared preferences inspector can target the same string on
 * both platforms without having to learn two spellings.
 *
 * iOS parity:
 *   BackgroundSyncManager.keySyncOnMobileData
 *       == BranchDamKeys.SYNC_ON_MOBILE_DATA
 *   AppleCameraRollImportNotifier.keyAutoImportEnabled
 *       == BranchDamKeys.AUTO_IMPORT_CAMERA_ROLL
 *
 * T2-10 hardening: pre-T2-10 Android keys (`sync_on_mobile_data`,
 * `auto_import_camera_roll`) lacked the `branchdam_` prefix.
 * Adding the prefix required a one-time migration: on first launch
 * after the upgrade, the legacy keys are read, copied into the new
 * keys, and removed. See [PrefKeyMigration] for the migration
 * helper and the unit test that covers the silent, idempotent
 * copy-and-delete.
 */
object BranchDamKeys {

    /** SharedPreferences file name for non-sensitive preferences. */
    const val PREFS_NAME = "branchdam_prefs"

    /**
     * Sync scheduler: whether to use mobile (cellular) data for
     * one-off sync requests. Read by [com.branchdam.mobile.service.SyncScheduler]
     * when computing WorkManager network constraints.
     */
    const val SYNC_ON_MOBILE_DATA = "branchdam_sync_on_mobile_data"

    /**
     * Sync scheduler: whether scheduled background syncs run only while
     * the device is charging (WorkManager `requiresCharging`). Default
     * off. Same string as iOS `BranchDamKeys.syncOnlyWhileCharging`.
     */
    const val SYNC_ONLY_WHILE_CHARGING = "branchdam_sync_only_while_charging"

    /**
     * Camera roll import: whether to auto-enqueue newly-detected
     * photos for upload. Read by
     * [com.branchdam.mobile.service.ImportConfirmationNotifier] when
     * deciding whether to show a confirmation notification.
     */
    const val AUTO_IMPORT_CAMERA_ROLL = "branchdam_auto_import_camera_roll"

    /**
     * Sync status: timestamp (ms since epoch) of the last completed
     * sync cycle. Written by [com.branchdam.mobile.service.SyncWorker]
     * when a sync batch succeeds; read (never written) by
     * [com.branchdam.mobile.ui.sync.SyncStatusViewModel].
     */
    const val LAST_SYNC_TIME = "branchdam_last_sync_time"

    /**
     * Sync status: timestamp (ms since epoch) of the last sync the
     * server refused because it rejected this device's credentials
     * (core error AUTH_FAILED), or absent/0 when the last sync did not
     * fail that way. Written by [com.branchdam.mobile.service.SyncWorker]
     * (set on AUTH_FAILED, cleared on success) so the Sync screen can
     * ask the user to re-pair the device.
     */
    const val SYNC_AUTH_FAILED_AT = "branchdam_sync_auth_failed_at"

    /**
     * When the last sync was refused because the account that paired this
     * device is disabled (core error ACCOUNT_DISABLED), or absent/0. Cleared
     * by a successful sync or connection check.
     */
    const val SYNC_ACCOUNT_DISABLED_AT = "branchdam_sync_account_disabled_at"

    /**
     * Trash sync: newline-separated content URIs of recycle-bin items
     * whose delete event was already handled. Read and written by
     * [com.branchdam.mobile.triage.ProcessedTrashStore].
     */
    const val TRASH_PROCESSED_URIS = "branchdam_trash_processed_uris"

    /**
     * Trash sync with deleteDefault `ask`: newline-separated `uri<TAB>name`
     * lines of photos deleted in another app that still wait for "Also trash
     * on server?". Read and written by
     * [com.branchdam.mobile.triage.PendingServerTrashStore].
     */
    const val TRASH_PENDING_SERVER = "branchdam_trash_pending_server"

    /**
     * Gallery deletes whose event is not recorded yet, one
     * `uri<TAB>scope<TAB>version<TAB>volumes` line each. Read and written by
     * [com.branchdam.mobile.triage.GalleryDeleteJournal].
     */
    const val GALLERY_DELETE_JOURNAL = "branchdam_gallery_delete_journal"

    /**
     * The last non-empty `deleteDefault` (`ignore`, `trash`, `ask` or
     * `hide_and_review`) a
     * handshake reported. The engine keeps it in memory only, so this lets a
     * system-gallery delete right after a process start still follow it.
     */
    const val DELETE_DEFAULT_LAST = "branchdam_delete_default_last"

    /**
     * Set once the one-time snackbar offering Android 12+ Media management
     * access has been shown after an approved system delete dialog.
     */
    const val MEDIA_MANAGE_HINT_SHOWN = "branchdam_media_manage_hint_shown"

    /**
     * The pending-import local IDs the confirmation notification currently
     * announces (it is replaced, never stacked). Its actions apply to
     * exactly these rows, so a row staged in the same second the
     * notification went up is never swept by a Skip the user tapped
     * without seeing it.
     */
    const val IMPORT_ANNOUNCED_IDS = "branchdam_import_announced_ids"

    /**
     * Background sync interval in minutes. Read by [com.branchdam.mobile.service.SyncScheduler]
     * when scheduling periodic WorkManager jobs.
     */
    const val SYNC_INTERVAL_MINUTES = "branchdam_sync_interval_minutes"

    /**
     * Whether to allow background sync when battery is low. When true,
     * the battery-not-low constraint is removed from periodic WorkManager jobs.
     * Read by [com.branchdam.mobile.service.SyncScheduler].
     */
    const val SYNC_ON_BATTERY_ONLY = "branchdam_sync_on_battery_only"

    /**
     * Number of items to process per sync batch. Passed to
     * [EngineHolder.syncBatch] by [com.branchdam.mobile.service.SyncWorker].
     */
    const val UPLOAD_BATCH_SIZE = "branchdam_upload_batch_size"

    /**
     * Maximum seconds to wait for a sync batch to complete. Passed to
     * [EngineHolder.syncBatch] by [com.branchdam.mobile.service.SyncWorker].
     */
    const val SYNC_TIMEOUT_SECS = "branchdam_sync_timeout_secs"

    /**
     * Debounce window (milliseconds) for MediaStore change callbacks.
     * Read by [com.branchdam.mobile.observer.MediaStoreObserver].
     */
    const val OBSERVER_DEBOUNCE_MS = "branchdam_observer_debounce_ms"

    /**
     * Legacy timestamp (seconds since epoch, DATE_TAKEN) of the last
     * completed MediaStore scan. Used only as the initial seed when
     * migrating to [OBSERVER_LAST_ADDED_CURSOR].
     */
    const val OBSERVER_LAST_SCANNED_TIMESTAMP = "branchdam_observer_last_scanned_timestamp"

    /**
     * Legacy single `DATE_ADDED` cursor (seconds since epoch). No longer
     * written; [com.branchdam.mobile.observer.MediaIntakeScanner] only
     * reads it as the fallback seed for [OBSERVER_IMAGES_ADDED_CURSOR] and
     * [OBSERVER_VIDEOS_ADDED_CURSOR].
     */
    const val OBSERVER_LAST_ADDED_CURSOR = "branchdam_observer_last_added_cursor"

    /**
     * Per-collection `DATE_ADDED` cursors (seconds), each seeded from
     * [OBSERVER_LAST_ADDED_CURSOR] and moved only while the app has full
     * read access to that collection.
     */
    const val OBSERVER_IMAGES_ADDED_CURSOR = "branchdam_observer_images_added_cursor"
    const val OBSERVER_VIDEOS_ADDED_CURSOR = "branchdam_observer_videos_added_cursor"

    /**
     * User-selected color-scheme mode (System / Light / Dark).
     * Stored as the lowercase [com.branchdam.mobile.ui.theme.ThemeMode]
     * name (`"system"` / `"light"` / `"dark"`).
     *
     * iOS parity: the iOS shell will use this exact spelling for
     * the matching `UserDefaults` key when its theme selector is
     * implemented in a follow-up PR, so a future cross-platform
     * sync tool can target one string.
     */
    const val THEME_MODE = "branchdam_theme_mode"

    /**
     * Set of folder names configured by the user to display in Gallery view.
     */
    const val INCLUDED_GALLERY_FOLDERS = "branchdam_included_gallery_folders"

    /**
     * True when the user has unchecked every folder, so Gallery shows
     * nothing. Kept apart from [INCLUDED_GALLERY_FOLDERS] (which is then
     * empty) so no folder name, however spelled, can mean "none".
     */
    const val NO_GALLERY_FOLDERS_SELECTED = "branchdam_no_gallery_folders_selected"

    /** Gallery filter: selected media types (enum names). Empty or absent = all. */
    const val GALLERY_FILTER_MEDIA_TYPES = "branchdam_gallery_filter_media_types"

    /** Gallery filter: selected folder names. Empty or absent = all allowed folders. */
    const val GALLERY_FILTER_FOLDERS = "branchdam_gallery_filter_folders"

    /** Gallery filter: selected backup-status chips (enum names). Empty or absent = all. */
    const val GALLERY_FILTER_STATUSES = "branchdam_gallery_filter_statuses"

    /** Gallery filter: favorites only (API 30+). */
    const val GALLERY_FILTER_FAVORITES = "branchdam_gallery_filter_favorites"

    /** Gallery grouping under date sort: GalleryGrouping enum name (DAY or MONTH). Absent = DAY. */
    const val GALLERY_GROUPING = "branchdam_gallery_grouping"

    /** Gallery filter: RAW+JPEG pairs only. */
    const val GALLERY_FILTER_PAIRS = "branchdam_gallery_filter_pairs"

    /** Gallery filter: date range start, epoch ms (inclusive). Absent = any date. */
    const val GALLERY_FILTER_DATE_FROM = "branchdam_gallery_filter_date_from"

    /** Gallery filter: date range end, epoch ms (exclusive). Absent = any date. */
    const val GALLERY_FILTER_DATE_TO = "branchdam_gallery_filter_date_to"

    /** Gallery filter: the server collection that set the date range (id). Absent = none. */
    const val GALLERY_FILTER_COLLECTION_ID = "branchdam_gallery_filter_collection_id"

    /** Gallery filter: the selected collection's name, for the chip. */
    const val GALLERY_FILTER_COLLECTION_NAME = "branchdam_gallery_filter_collection_name"

    /** Gallery filter: true when the selected collection has filters the phone cannot apply. */
    const val GALLERY_FILTER_COLLECTION_DATES_ONLY = "branchdam_gallery_filter_collection_dates_only"

    /**
     * Legacy interim "backed up only" toggle. Read once to migrate to
     * [GALLERY_FILTER_STATUSES] and then removed; never written.
     */
    const val GALLERY_FILTER_BACKED_UP = "branchdam_gallery_filter_backed_up"

    /** Selected backup folders and their activation times, stored as a JSON object. */
    const val BACKUP_FOLDERS = "branchdam_backup_folders"

    /** Camera roll backfill: lifecycle state (`IDLE`, `RUNNING`, `WAITING`, `COMPLETED`, `CANCELLED`). */
    const val BACKFILL_STATE = "branchdam_backfill_state"

    /** Camera roll backfill: reason the worker is waiting (`STAGING_CAP`, `LOW_SPACE`, `MISSING_MEDIA_LOCATION`, `ENGINE_NOT_READY`, or empty). */
    const val BACKFILL_WAIT_REASON = "branchdam_backfill_wait_reason"

    /** Camera roll backfill: optional "from date" filter in unix seconds (0 = all time). */
    const val BACKFILL_FROM_DATE_UNIX = "branchdam_backfill_from_date_unix"

    /** Camera roll backfill: last persisted MediaStore image `_ID`. */
    const val BACKFILL_IMAGE_LAST_ID = "branchdam_backfill_image_last_id"

    /** Camera roll backfill: snapshotted highest MediaStore image `_ID` at job start (-1 = unset). */
    const val BACKFILL_IMAGE_MAX_ID = "branchdam_backfill_image_max_id"

    /** Camera roll backfill: last persisted MediaStore video `_ID`. */
    const val BACKFILL_VIDEO_LAST_ID = "branchdam_backfill_video_last_id"

    /** Camera roll backfill: snapshotted highest MediaStore video `_ID` at job start (-1 = unset). */
    const val BACKFILL_VIDEO_MAX_ID = "branchdam_backfill_video_max_id"

    /** Camera roll backfill: number of eligible items processed so far. */
    const val BACKFILL_PROCESSED_COUNT = "branchdam_backfill_processed_count"

    /** Camera roll backfill: total eligible items snapshotted at job start. */
    const val BACKFILL_TOTAL_COUNT = "branchdam_backfill_total_count"

    /** Camera roll backfill: number of items that failed to stage/enqueue. */
    const val BACKFILL_FAILED_COUNT = "branchdam_backfill_failed_count"

    /** Camera roll backfill: waits in a row without progress, for the retry backoff. */
    const val BACKFILL_WAIT_ATTEMPTS = "branchdam_backfill_wait_attempts"

    /**
     * Whether the user has completed the onboarding flow.
     */
    const val ONBOARDING_COMPLETED = "branchdam_onboarding_completed"

    /**
     * The server URL a handshake has succeeded against: the device is
     * "paired" ([isPaired]) while this is set. Kept in the plain prefs
     * (the URL is not a secret) because [PrefKeyMigration] moves the
     * stored `server_url` into the encrypted prefs and removes the plain
     * copy. Cleared when the device is pointed at a different server
     * ([invalidatePairingIfServerChanged]).
     */
    const val PAIRED_SERVER_URL = "branchdam_paired_server_url"

    /** Set once [migratePairingConfirmed] has run, so it only ever runs on the first launch of the version that added [PAIRED_SERVER_URL]. */
    const val PAIRED_CONFIRMED_MIGRATED = "branchdam_paired_confirmed_migrated"

    /**
     * Set when nothing shows that an ownerless queue.db is this phone's: its
     * encrypted prefs were missing, or unreadable and deleted. Cleared by
     * [InstallationGuard] once it has dealt with the queue.
     */
    const val UNOWNED_QUEUE_IS_FOREIGN = "branchdam_unowned_queue_is_foreign"

    /** Default background sync interval in minutes. */
    const val DEFAULT_SYNC_INTERVAL_MINUTES = 15

    /** Default number of items per sync batch. */
    const val DEFAULT_UPLOAD_BATCH_SIZE = 10

    /** Default maximum seconds to wait for a sync batch to complete. */
    const val DEFAULT_SYNC_TIMEOUT_SECS = 120

    /** Default debounce window for MediaStore observer (ms). */
    const val DEFAULT_OBSERVER_DEBOUNCE_MS = 500L
}
