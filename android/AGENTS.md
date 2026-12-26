# AGENTS.md — android/

Android shell (Kotlin, Jetpack Compose, WorkManager) over the gomobile-bound Go core. Read with the root
[`AGENTS.md`](../AGENTS.md) and `.claude/skills/branchdam-mobile/SKILL.md`; this file adds only what is specific to
`android/`.

## Build and test

- A fresh worktree has no `app/libs/branchdam.aar` (gitignored), and `EngineHolder` imports
  `io.branchdam.core.branchdam.Branchdam`, so Kotlin won't compile without it. Run `make mobile-build-android` (needs
  an NDK under `$ANDROID_HOME/ndk`) first, and again after any change to the root Go package or `core/`.
- `make android-test` (`testDebugUnitTest` + `compileReleaseKotlin`) is the Android gate; `make check` does not run
  it. `make android` assembles a debug APK.
- CI also runs `./gradlew lintDebug` (the `lint-android` job), with no baseline: any lint error fails it.
- CI additionally checks 16 KB ELF alignment of the `.so` files inside the AAR (`verify-elf-alignment`). The NDK
  version (`25.1.8937393`) is pinned in `ci.yml`, `mobile-bind.yml` and `release-please.yml`; change all of them together.

## Rules

- **Reclaim deletes** go only through `triage/SafeSpaceManager.reclaimWithCurrentState` → `EngineHolder.reclaimSafeSpace`
  → the MediaStore delete, and only on `Eligible=true` (skill §1). The current size/mtime passed in are MediaStore
  `SIZE`/`DATE_MODIFIED` (`triage/LocalFileState.kt`). Read the baseline before staging bytes for enqueue. The
  gallery's user-initiated delete is a separate flow; never reuse it for reclaim.
- **Rotated keys:** `EngineKeyStore` → `RotatedApiKeyStore` must write with `commit()` and read the value back, never
  `apply()`, with no plaintext fallback. `StoreAPIKey` is called on a Go thread and must not block on the engine
  executor (deadlock). Credentials live in EncryptedSharedPreferences; `PrefKeyMigration` moves plain prefs into it.
- **Errors:** gomobile hands Kotlin only the message, so the code is parsed from `branchdam: <CODE>: ...` by
  `EngineHolder.coreErrorCode` (skill §5). `DB_ERROR`/`INTERNAL` are transient (retry), `AUTH_FAILED` means re-pair, `ACCOUNT_DISABLED` means wait for an admin (no retry, no re-pair), `SERVER_UNSUPPORTED` means the server is too old for the asset list, collections, the thumbnail route, the asset detail route or the content download (update it; `BindingListServerCollections` returns it for a 404 or non-JSON 200, `BindingFetchServerThumbnail` returns it for a non-image 200, and `false` for a plain 404; `BindingDownloadServerAsset` returns it for a non-JSON 404 or an HTML 200, and `NOT_FOUND` for a 404 with the JSON error envelope; `BindingGetServerAssetDetail` returns it for a non-JSON 404 or 200, and `INVALID_INPUT` `asset not found` for a JSON-envelope 404),
  `VERIFIED_REQUIRED` is an ineligible verdict. The one other part read is a failed handshake's trailing `http error <status>` (`coreHttpStatus`, pinned by `TestHandshakeErrorMessageEndsWithTheHTTPStatus`); don't match on anything else.
- **`EngineHolder` mocks only when `!nativeAvailable`.** When the native library is loaded but the engine isn't open
  yet, return the failure value (0 / `""` / `false`), as `enqueueMedia` does. Returning a fake UUID or `true` makes
  callers (e.g. `TrashSyncObserver`) mark the item processed and the event is lost.
- **Local IDs** are `ContentUris.withAppendedId(<collection the row came from>, id)` (Images or Video); a motion
  photo's video child is `<stillLocalId>/microvideo` (`<uri>/microvideo` for MediaStore items,
  `<uri>#<size>-<mtime>/microvideo` for OTG items). Trash, lineage, reclaim and status all join on them.
- **MediaStore rebuild** (`InstallationGuard`): `MediaStoreQueuePruner` removes only what is keyed by
  `content://media/` IDs from `queue.db`, so card imports still upload. A queue from another installation is deleted
  whole. A new `queue.db` table that holds local IDs must be pruned there.
- **Staged files must survive a restart:** the engine reopens the enqueued path at sync time, possibly after process
  death. Enqueue a real file under `noBackupFilesDir` (`UploadStaging`, `OtgStaging`), never a content URI, a
  `/proc/self/fd` path or `cacheDir`. Motion-photo videos use `UploadStaging` (#308) or, for OTG, `OtgStaging`
  extracted from the verified copy. Delete a staged file referenced by an upload row only once the row is
  COMPLETED/OFFLOADED.
- **Upload source:** when the original can't be staged, `UploadStaging.pathForUpload` falls back to a location-redacted
  copy. Such an upload must not carry a reclaim baseline (skill §1; not yet enforced, #303).
- **Camera-roll cursor** (`MediaIntakeScanner` / `NewMediaIntake`): discovery queries `DATE_ADDED` ascending with
  keyset pagination (`(DATE_ADDED, _ID)`) from `cursor - 24 h`, one cursor per collection
  (`OBSERVER_IMAGES_ADDED_CURSOR`, `OBSERVER_VIDEOS_ADDED_CURSOR`; each seeded from the former single
  `OBSERVER_LAST_ADDED_CURSOR`, else `OBSERVER_LAST_SCANNED_TIMESTAMP` clamped to now, or `now - 24 h`). A cursor moves
  only while its collection's read permission is granted; under "Select photos" the query has no date floor, so picked
  older items are offered and the known-item check alone filters. Scans are serialized process-wide across
  `MediaStoreObserver` (`onChange` and startup after `EngineHolder.awaitInitialized`) and periodic `SyncWorker` runs
  (one pass, no `triggerImmediateSync`). Eligibility uses folder membership (`BackupFolderPrefs.includes`), so
  enabling a folder also admits items added to it within the 24 h overlap. Known items (from a per-pass
  `getAllMediaStatusesOrNull()` snapshot `!= "NOT_ENQUEUED"`, pending-import row, or suppressed) are dropped before
  staging, notifying, or lineage detection and don't count against the 200-unknown-item pass cap. Lineage detection
  de-duplicates candidates and pairs by `contentUri` (not collection-scoped `_ID`). Advance past eligible items after
  persisting their upload or `pending_import` row, or if already decided; advance past ineligible items without
  recording intent or marking them skipped; stop at the first persistence failure or when auto-import staging hits the
  2 GiB / 1 GiB-free budget (leaving the cursor below the first unstaged item, without looping until uploads free room
  or falling back to the redacted DATA path). Import-notification actions apply only to rows staged before
  `stagedBeforeUnix` and announced (the Sync screen's pending-imports card passes the rows it shows instead), and run as a unique WorkManager chain, not inside the broadcast receiver.
- **Sync scheduling:** every sync goes through `service/SyncScheduler` (periodic syncs are always UNMETERED; immediate
  ones follow the mobile-data setting; "Sync now" once bypassed this). `triggerImmediateSync` uses `KEEP` so automatic
  and import triggers don't abort a running drain; explicit restarts ("Sync now", connect/re-pair, and toggling mobile
  data while immediate work is active) use `restartImmediateSync` (`REPLACE`). `SyncWorker` loops batches until a batch
  makes zero progress (except the first batch of a run while uploads are pending, which gets one more batch), fails, is cancelled, or spends the run's time budget (8 minutes in background, 60 minutes when
  foreground-promoted), appending one `APPEND_OR_REPLACE` continuation on budget exhaustion after progress with the
  originating run's constraints. `SyncWorker` must rethrow `CancellationException` and run the engine through
  `runCancellingEngine`, so losing the Wi-Fi constraint stops the Go upload.
- **Deletes:** only the gallery's user delete and `TrashSyncObserver` (a delete in another app) queue `EVENT_NODE_DELETED`, each with a scope (`here` keeps the server master, `everywhere` trashes it, `review` hides it from Immich for review; a copy saved from the server, `downloaded=1`, only ever loses the local file). The gallery dialog asks each time; the observer follows the pairing's delete setting (`bindingDeleteAction`; iOS reads `bindingDeleteDefault`, where `hide_and_review` is `ask`) (`trash` -> `everywhere`, `ignore` -> `here`, `hide_and_review` -> `review`, which the core sends as `here` to a server without `deleteAction`; `ask` -> `PendingServerTrashStore` + gallery banner, never-uploaded items are not asked about; the last known value is kept in prefs for a cold start); reclaim
  never does. An item that leaves the system bin and is still in MediaStore is reported with
  `BindingEnqueueRestoreEvent`; the core queues `EVENT_NODE_RESTORED` only when an `everywhere` or `review` delete it
  sent hid the node. The gallery delete is written to `triage/GalleryDeleteJournal` before the system dialog; `MainActivity`
  settles what a dead process left on resume (never while the dialog is up), and only with both media permissions is a
  missing row a deletion. After a reclaim, reset `is_offloaded` to `false` for every approved item that wasn't deleted.
- **Strings:** all `values*/strings*.xml` merge into one table, so a name must be unique across files, and a string
  with more than one format argument must use positional forms (`%1$s`). `TestAndroidStringResourcesAreWellFormed`
  (root `repo_resources_test.go`, run by `make check`) enforces this. A new Compose screen goes into
  `HardcodedUiStringsTest`'s `extractedScreens`.
- **Lineage:** only `confidence: 1.00` pairs are sent automatically; anything lower waits in the lineage review
  screen (`lineage/LineageReview.kt`, root invariant 4).
