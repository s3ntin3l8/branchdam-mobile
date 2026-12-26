# AGENTS.md — ios/

iOS shell (Swift, SwiftUI, PhotoKit, `BGProcessingTask`) over the gomobile-bound Go core. Read with the root
[`AGENTS.md`](../AGENTS.md) and `.claude/skills/branchdam-mobile/SKILL.md`; this file adds only what is specific to
`ios/`.

## Build and test

- **macOS only.** `make ios-test` (XCTests on a simulator) and `make mobile-build-ios` (`Frameworks/branchdam.xcframework`,
  gitignored) need Xcode 16+. On Linux, Swift changes cannot be compiled or tested locally: say so in the PR and rely on
  CI's "Mobile CI (iOS)" check (and, on a PR labelled `mobile-bind`, `mobile-bind.yml`'s macOS xcframework job). On a PR, the CI check
  is skipped unless the paths in `ci-ios.yml`'s `changes` job were touched; add a new iOS build input to that list.
- `make ios-test` picks an available iPhone simulator via `scripts/ios-sim-dest.sh`; `IOS_DEST=id=<udid>` overrides it.
- Missing `BranchdamCore` fails the Swift build with `#error` unless `BRANCHDAM_ALLOW_MOCK_CORE` is defined in
  `SWIFT_ACTIVE_COMPILATION_CONDITIONS`. `make ios-compile-mock` compiles the app and test targets with
  `BRANCHDAM_ALLOW_MOCK_CORE` so the `#else` mock branches stay build-verified (runtime tests in
  `BranchDamCoreBridgeTests` assert `isNativeCoreLinked` and require a native build).
- `make check` on Linux still runs the root Go tests that read `ios/`: `Info.plist` version
  (`TestIOSBundleVersionMatchesReleaseManifest`), `Localizable.strings` and `.stringsdict` well-formedness.
- Never bump `CFBundleShortVersionString` by hand; release-please owns it.

## Rules

- **Reclaim deletes** have three paths: `Triage/AppleSafeSpaceManager.reclaimSafeSpace`, `UI/GalleryView.batchReclaim`
  and `UI/GalleryDetailView.performDelete`. Each calls `AppleSafeSpaceManager.decideReclaim` then `deleteApproved`,
  which re-fetches each approved asset inside the PhotoKit change block and keeps it if the read fails or its ordered
  resource types or timestamp differ from approval. After the block, `finishReclaim` sets `is_offloaded` back to
  `false` for every ID of an asset that wasn't deleted. Deleting a `PHAsset` deletes every resource, so
  `decideReclaim` approves it only if the bare ID **and** every companion (`<id>/pairedVideo`, `<id>/alternatePhoto`,
  `<id>/edit` or `<id>/edit/<64-hex BLAKE3>`) pass `BranchDamCoreBridge.reclaimSafeSpace` (skill §1);
  `.adjustmentData` does not block reclaim once the original and current edited rendition are verified, while any other resource (including `.fullSizePairedVideo`
  or an unrendered `.adjustmentData`) or an unreadable list keeps the asset. `AssetResourcePlan` is the only place that maps
  resources to IDs, including the stager's choice for the bare ID. PhotoKit has no file size, so size is always passed
  as 0; the timestamp is `PHAsset.modificationDate`, or `creationDate` when that is nil (#232), read from the parent
  asset for a companion. Read the baseline before staging bytes for enqueue, or drop it if the asset changed after
  staging.
- **Deletes outside the app** (`PhotoKitObserver.recordRemovals` → `Triage/AppleTrashSyncObserver.processRemoval`)
  follow the pairing's delete action (`BindingDeleteAction`), remembered across launches: `trash` → `everywhere`,
  `ignore` → `here`, `hide_and_review` → `review`, `ask` → `PendingServerTrashStore` and the Gallery banner. With
  limited photo access no removal is recorded, because a deselected asset cannot be told apart from a deleted one.
  Removed IDs are kept 40 days; one that is visible again goes to `BindingEnqueueRestoreEvent`
  (`PhotoKitObserver.recordRestorations`). **Server removals** (`Triage/AppleServerRemovals`) are deleted with
  one system prompt, offered only when the asset's own ID is named (a companion-only removal of a present asset is
  answered `declined`), and answered under `AppleSafeSpaceManager.deletionLock` so the scan never reports them back
  (`ServerRemovalDeletes` covers a lost answer). `declined` for a companion-only removal and `not_found` need full photo
  access.
- **Rotated keys:** `KeychainRotatedKeyStore` (`Core/BranchDamCoreBridge.swift`) → `PairingCredentialStore.saveRotatedAPIKey`
  (`Core/AppleKeychain.swift`) must throw unless the Keychain write really happened. It runs on a Go thread; never
  block on the engine's own queue. `QrPairingView` shows the "Re-pair this device before <date>" deadline.
- **Errors:** `coreErrorCode(_:)` (`Core/BranchDamCoreBridge.swift`) parses the error code from `branchdam: <CODE>: ...`
  messages (skill §5) with the same pattern and meanings as Android; never infer anything from other message text.
  `syncBatchOutcome` returns `SyncBatchOutcome` (`.success` / `.failed(code:)`); `BackgroundSyncManager.recordOutcome`
  writes `BranchDamKeys.syncAuthFailedAt` on `AUTH_FAILED` and clears it on `.success`, `PairingPostConnect.run` (`UI/ConnectionForm.swift`)
  also clears it after a successful re-pair (mirroring Android's connect-triggered immediate sync), and `SyncStatusViewModel`
  surfaces `needsRepair` as a "Re-pair this device" prompt linking to Settings (`QrPairingView`). `ACCOUNT_DISABLED` is kept apart
  in `syncAccountDisabledAt` and shows an "Account disabled" banner, never the re-pair prompt. `recordOutcome` is also the only
  writer of `BranchDamKeys.lastSyncTime`: once per drain, only if the last batch that wasn't cancelled succeeded.
- **Paired** (`Core/PairingStatus.swift`, mirroring Android's `PairingStatus.kt`) means a handshake succeeded against the
  configured URL: `isPaired` is true only while `BranchDamKeys.pairedServerUrl` is non-blank and equals
  `BranchDamKeys.serverUrl`, which only `PairingController.pair` writes (the form's URL field is a `@State` draft), so a
  newly connected URL reads as unpaired until it answers. The engine and the form take `PairingStatus.engineServerUrl`
  (the confirmed URL first), because older versions saved unconnected edits to `serverUrl`.
  `PairingController.pair` (`UI/ConnectionForm.swift`, which Settings and the onboarding Pair page share) calls
  `invalidateIfServerChanged` first and `confirmPairing` only when
  `testConnectionDetailedAsync()` returns nil after `initializeAsync` (`PairingResult.from`; an open engine alone is not
  a pairing), as does the Sync tab's successful **Test Connection**; both confirm only the URL that was tested
  (`confirmPairing(testedServerUrl:)`, the Sync tab passing `BranchDamCoreBridge.configuredBaseURL`, the URL the open
  engine reaches, read before the check starts and confirmed only if the engine is still on it afterwards, so a concurrent re-open cannot swap it), so only the
  tested URL is confirmed. Settings' Connection page shows Connected only while the engine is open and `isPaired`
  holds. `BranchDAMApp.init` runs `migrateIfNeeded` once, so an install that already had a URL counts as paired. While unpaired, the Sync tab shows a "Pair this device" card and
  the Lineage tab a not-paired prompt, both observing the keys with `@AppStorage` and linking to Settings.
- **Local IDs** are the bare `PHAsset.localIdentifier` (no `ph://`); a paired video child is `<id>/pairedVideo`, a
  second still `<id>/alternatePhoto` (staged, queued, linked with `ios_apple_proraw_pair` RAW → JPEG/HEIC, checked by
  reclaim, and deleted on removal), and an import-time edited rendition `<id>/edit` (staged with
  `<original_stem>_edit.<rendition_ext>`, queued, linked with `ios_apple_edit` original → edit, checked by reclaim, and
  deleted on removal). Further edited renditions use `<id>/edit/<64-hex BLAKE3>`. Reclaim derives the current ID from
  the rendition bytes, and removal includes all recorded versions.
- **Background sync** is a `BGProcessingTask` (`com.branchdam.mobile.sync`) scheduled on entering the background and
  after pairing, and rescheduled on every exit of `runBackgroundSync` (without the interval delay on `earliestBeginDate`
  when work remains after expiry, #371); any new exit path must call `scheduleBackgroundSync()`. Before draining it
  runs a camera-roll scan and, with auto-import on, waits for the pending import to finish (#613); expiry during that
  wait completes the task and no drain is started for it, neither by the task nor by the import's own sync (unless the
  app is in the foreground by then). A drain the processing task joins is no longer cancelled by
  the expiry of the `UIApplication` task it started under. Both
  `triggerImmediateSync` and `runBackgroundSync` share one serialized drain loop that runs batches until zero progress
  (except the first batch of a drain while uploads are pending, which gets one more batch), non-progress failure, cancellation, or disallowed mobile data (`pathMonitor` cancels an active drain on switch to
  disallowed mobile data, and turning Sync on Mobile Data off in `SyncSettingsView` in `UI/QrPairingView.swift` calls
  `cancelSync()` when `isOnCellular` is true). `isOnCellular` fails closed (`true`) before the first `NWPathMonitor`
  report so a cold-launch `BGProcessingTask` or notification-action import cannot upload on cellular before the path is
  known; if triggered in that window while Sync on Mobile Data is off, it skips and reschedules with the interval delay
  even on Wi-Fi until the monitor reports. `triggerImmediateSync` holds a `UIApplication` background task whose
  expiration handler cancels the drain. `BackgroundSyncManager.cancelSync()` sets the loop's cancel state and only sets
  the Go engine's cancel flag while a batch is in flight. Uploads run in the Go core's HTTP client; don't add a
  `URLSession` background uploader.
- **Staged media** lives in `Application Support/staged_media` (`PhotoKitObserver.stagedMediaDirectory`) with
  `isExcludedFromBackup = true` (#309); `PhotoKitObserver.pruneStagedMediaDirectories` also sweeps the legacy
  `Caches/staged_media` directory and removes it once empty. Upload rows store absolute paths and the app container
  moves across app updates, so `BranchDamCoreBridge.initialize` calls `BindingRerootStagedPaths` before the engine
  counts as open, and the cleanups and import budget look copies up through `StagedCopyStatuses` (path below
  `staged_media`), never by full path alone.
- **Camera-roll backfill** ("Back up everything", `Ingest/CameraRollBackfill.swift`, job state in
  `BranchDamKeys.backfill*`) imports the library oldest first through `AppleCameraRollImportNotifier` and only reads
  PhotoKit. Before copying it checks the mobile-data setting and `BackfillLimits` through `ImportBudget` (staged copies
  awaiting upload, free space); an unreadable status map pauses it. It runs in the foreground and, after the drain, inside the same
  `BGProcessingTask`. `PhotoKitObserver.sweepUploadedCopies` runs after every sync batch and deletes only staged copies
  whose upload row is `COMPLETED`/`OFFLOADED`; an import deletes the copy it just staged when the core deduplicated it.
  Never delete other unreferenced staged files outside the 7-day prune: another import may not have enqueued yet.
- **Import budget** (`Ingest/ImportBudget.swift`): every camera-roll import (auto-import, gallery upload, "Import now",
  "Later") stops copying when mobile data is disallowed, free space is under the floor or the staged copies are at
  their limit. The rest stays in `pending_import`; what the user asked for is listed in `ImportApprovals`, hidden from
  the undecided list and never skipped, and `resumeDeferred` imports it after a drain, on a usable network, when the
  app is active. The background task alternates import and drain (`continueInBackground`) before the backfill. A
  resumed pass starts a sync only for what it newly queued, and any pass blocked on staged copies starts one. `FAILED`
  copies don't count against the importer's limit.
- **Card import** (`Ingest/AppleOtgIngestManager.swift`) checks the whole card against free space first, starts an immediate sync after the first queued file and at
  the end, and holds a `UIApplication` background task while copying. It stores total/done/failed in
  `BranchDamKeys.otgImportSession`; a session still there when the manager is created is shown as "Import
  interrupted". `AppleOtgStaging.sweep` skips the session directory being copied into (a staged file keeps the card's
  old mtime, so before its row exists it would look orphaned).
- **Pending imports** are also listed on the Sync tab while auto-import is off (`SyncStatusView`), with Import and Skip
  applied only to the rows shown (`handleAction(_:shownIDs:)`), plus a hint when notifications are denied.
- **Camera-roll observation** advances its persisted position (PhotoKit change token, else a creation-date cursor)
  only after new assets are staged in the core's `pending_import` table and deletions are recorded. An edit that cannot be
  recorded does not hold it back: its asset ID is persisted first (`BranchDamKeys.cameraRollUpdateRetries`), retried on
  later scans with backoff and counted on the Sync tab.
- **Limited access gap:** `CameraRollCursorStore.observeAccess` (launch, activation, every scan) persists the access
  level and, on entering `.limited`, when it began. PhotoKit's history omits insertions the app can't see and adds
  none when access widens (checked on the iOS 26.5 simulator), so under full access `ContentView` offers a backfill
  from that date (`CameraRollBackfill.startCovering`, which never narrows a running job).

## First run

`BranchDAMApp` shows `WelcomeView` until onboarding is done (`OnboardingState.shouldSkipWelcome`). It skips it once
`BranchDamKeys.onboardingCompleted` is set, or for an existing install, one that never started this onboarding, with an
already `.authorized`/`.limited` photo status or a stored server URL. `WelcomeView` writes
`BranchDamKeys.onboardingStarted` when it appears, so a grant (or a URL typed on the Pair page) during onboarding never
swaps it for the tabs early. On `.denied`/`.restricted` the photo step shows the banner's wording and an **Open
Settings** button instead of the grant button. The banner's Grant action reports the re-read status to `ContentView` so
the banner clears at once.

After the photo step (granted, limited, or **Set Up Later**) `OnboardingFlow` shows the Pair page, mirroring Android's
`PairPage`: **Scan QR Code** (`QrScanSheet`), **Enter Manually** (the `ConnectionForm` Settings uses, in a sheet) and
**Pair Later**. A `PairingController` drives it: Idle (the actions) → Connecting (spinner) → Connected ("Connected to
<server>", **Continue**) or Failed (the message, **Retry**, and the actions again with Scan no longer primary).
`OnboardingState.markCompleted()` runs only when the user leaves the Pair page (Continue or Pair Later), never from the
photo step.
