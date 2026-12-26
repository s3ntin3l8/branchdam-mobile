import Foundation
import Photos

enum PhotoKitAssetFetch {
    enum Purpose {
        case discovery
        case lookupOrTracking
    }

    static func options(for purpose: Purpose, includeHidden: Bool = false) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.includeHiddenAssets = purpose == .lookupOrTracking || includeHidden
        return options
    }

    static func includesHiddenPhotos(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: BranchDamKeys.includeHiddenPhotos.rawValue)
    }
}

extension PhotoAccessLevel {
    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .authorized: self = .full
        case .limited: self = .limited
        default: self = .none
        }
    }

    public static var current: PhotoAccessLevel {
        PhotoAccessLevel(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }
}

public struct DiscoveredAsset: Equatable, Sendable {
    public let localIdentifier: String
    public let filename: String
    public let creationDateUnix: Int64
    public let isRaw: Bool?
    public let isVideo: Bool?
    public let isLivePhoto: Bool?
    public let hasAlternatePhoto: Bool
    public let hasEdit: Bool
    public let pixelWidth: Int
    public let pixelHeight: Int
    /// The exact PhotoKit creation date, when known (the scan cursor
    /// compares against it; `creationDateUnix` drops sub-second precision).
    public let creationDate: Date?

    public init(
        localIdentifier: String,
        filename: String,
        creationDateUnix: Int64,
        isRaw: Bool = false,
        isVideo: Bool = false,
        isLivePhoto: Bool = false,
        hasAlternatePhoto: Bool = false,
        hasEdit: Bool = false,
        pixelWidth: Int = 0,
        pixelHeight: Int = 0,
        creationDate: Date? = nil
    ) {
        self.localIdentifier = localIdentifier
        self.filename = filename
        self.creationDateUnix = creationDateUnix
        self.isRaw = isRaw
        self.isVideo = isVideo
        self.isLivePhoto = isLivePhoto
        self.hasAlternatePhoto = hasAlternatePhoto
        self.hasEdit = hasEdit
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.creationDate = creationDate
    }
}

public class PhotoKitObserver: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    public static let shared = PhotoKitObserver()

    /// The persisted scan position (change token, else a creation-date
    /// cursor). It used to be an in-memory date reset to "one hour ago"
    /// on every launch.
    private let cursor: CameraRollCursorStore
    private let notifier: AppleCameraRollImportNotifier
    private let accessLevel: @Sendable () -> PhotoAccessLevel
    @objc private dynamic var isObserving = false
    private let lineageQueue = DispatchQueue(label: "com.branchdam.mobile.lineage", qos: .utility)

    /// Serialises scans: PhotoKit delivers change callbacks on arbitrary
    /// queues, and two overlapping scans would race on the cursor.
    let scanQueue = DispatchQueue(label: "com.branchdam.mobile.photokit-scan", qos: .utility)

    /// Every asset, kept current from each PHChange so assets removed
    /// during this session can be read from `changeDetails(for:)` when
    /// the persistent change history is unavailable. scanQueue only.
    private var allAssets: PHFetchResult<PHAsset>?
    /// The engine's upload statuses by local ID, read once per scan, or
    /// nil when that read failed (persistIntent then asks per asset);
    /// scanQueue only.
    private var queuedStatuses: [String: String]?
    /// True while a chain of edit retries is running; scanQueue only.
    private var retryingUpdates = false

    public init(
        cursor: CameraRollCursorStore = CameraRollCursorStore(),
        notifier: AppleCameraRollImportNotifier = .shared,
        accessLevel: @escaping @Sendable () -> PhotoAccessLevel = { .current }
    ) {
        self.cursor = cursor
        self.notifier = notifier
        self.accessLevel = accessLevel
        super.init()
    }

    public func startObserving() {
        guard !isObserving else { return }
        PHPhotoLibrary.shared().register(self)
        isObserving = true
        scanQueue.async {
            guard Self.libraryReadable else { return }
            self.allAssets = PHAsset.fetchAssets(with: PhotoKitAssetFetch.options(for: .lookupOrTracking))
            // Catch up on everything since the last scan, including what
            // was captured or deleted while the app was not running.
            self.scan(sessionRemovals: [])
        }
        lineageQueue.async {
            Self.pruneStagedMediaDirectories()
        }
    }

    public func stopObserving() {
        guard isObserving else { return }
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
        isObserving = false
    }

    public func photoLibraryDidChange(_ changeInstance: PHChange) {
        scanQueue.async {
            var removed = [String]()
            if let fetch = self.allAssets, let details = changeInstance.changeDetails(for: fetch) {
                self.allAssets = details.fetchResultAfterChanges
                // Leaving a fetch result is not proof of deletion. PhotoKit
                // can also stop exposing an asset, for example on an access change.
                removed = details.removedObjects.compactMap { asset in
                    guard changeInstance.changeDetails(for: asset)?.objectWasDeleted == true else { return nil }
                    return asset.localIdentifier
                }
            }
            self.scan(sessionRemovals: removed)
        }
    }

    /// Runs a scan now (asynchronously, serialised with change callbacks).
    public func scanForChanges() {
        scanQueue.async {
            self.scan(sessionRemovals: [])
        }
    }

    /// Scans, then, with auto-import on, waits until the pending assets
    /// have been imported (the background task drains the queue after).
    func scanAndImport(completion: @escaping @Sendable () -> Void) {
        scanQueue.async {
            self.scan(sessionRemovals: [])
            // With auto-import off, what the user asked for and the budget
            // held back still gets imported.
            if !self.notifier.autoImportEnabled {
                self.notifier.resumeDeferred()
            }
            self.notifier.whenAutoImportIdle(completion)
        }
    }

    // MARK: - Scanning (scanQueue only)

    /// Finds what changed since the persisted position, records the
    /// intent for every new asset (a pending_import row) before moving
    /// the position past it, and turns removals into delete events.
    ///
    /// Prefers the persistent change history (iOS 16+), which also
    /// reports assets that arrive late from iCloud and deletions made
    /// while the app was closed. Falls back to the creation-date cursor
    /// (and to this session's PHChange removals) when there is no usable
    /// token.
    private func scan(sessionRemovals: [String]) {
        // Before the token can move past photos a limited grant hides.
        cursor.observeAccess(accessLevel())
        guard Self.libraryReadable else { return }
        guard BranchDamCoreBridge.shared.isInitialized else {
            NSLog("PhotoKitObserver: engine bridge uninitialized, skipping asset discovery")
            return
        }
        // One engine call for the whole scan instead of one per asset. A
        // failed read is nil, not "nothing queued": persistIntent then
        // asks per asset rather than re-staging the whole library.
        queuedStatuses = BranchDamCoreBridge.shared.loadAllMediaStatuses()
        // Kept for a delete made while no handshake has happened yet.
        AppleTrashSyncObserver.rememberDeleteDefault(BranchDamCoreBridge.shared.deleteAction())
        // After the new assets, whichever way they are found.
        defer { scheduleUpdateRetries() }
        // Runs before the retries, after this scan's removals are recorded.
        defer { recordRestorations(statuses: queuedStatuses) }

        let includeHidden = PhotoKitAssetFetch.includesHiddenPhotos()
        if let token = loadToken() {
            do {
                let persisted = try scanPersistentChanges(since: token, includeHidden: includeHidden)
                finishScan(persisted: persisted)
                return
            } catch {
                // Expired or unavailable history: start over from the
                // date cursor.
                NSLog("PhotoKitObserver: persistent change history unavailable (%@); using the date cursor", String(describing: error))
                cursor.clearChangeToken()
            }
        }

        // Captured before the fetch, so changes made during this scan
        // are seen again by the next token-based scan.
        let tokenBefore = PHPhotoLibrary.shared().currentChangeToken
        let removalsRecorded = recordRemovals(sessionRemovals)

        let since = cursor.lastScannedDate
        let options = PhotoKitAssetFetch.options(for: .discovery, includeHidden: includeHidden)
        options.predicate = NSPredicate(format: "creationDate > %@", since as NSDate)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        let assets = Self.discoveredAssets(
            in: PHAsset.fetchAssets(with: options), includeHidden: includeHidden
        )

        let result = CameraRollIntake.commit(assets: assets, startCursor: since, persist: persistIntent)
        if let advanced = result.advancedTo {
            cursor.advanceDate(to: advanced)
        }
        if result.complete && removalsRecorded {
            saveToken(tokenBefore)
        }
        finishScan(persisted: result.persisted)
    }

    /// Retries the listed edits whose backoff is over, one block at a
    /// time. The next one is queued only when the last has finished, so a
    /// scan that arrived meanwhile runs between them.
    func scheduleUpdateRetries(
        canRun: @escaping @Sendable () -> Bool = {
            PhotoKitObserver.libraryReadable && BranchDamCoreBridge.shared.isInitialized
        },
        record: (@Sendable (String) -> Bool)? = nil
    ) {
        guard !retryingUpdates else { return }
        retryingUpdates = true
        retryUpdates(
            cursor.dueUpdateRetryIDs[...], canRun: canRun,
            record: record ?? { [self] in recordUpdatedAsset($0) }
        )
    }

    private func retryUpdates(
        _ ids: ArraySlice<String>,
        canRun: @escaping @Sendable () -> Bool,
        record: @escaping @Sendable (String) -> Bool
    ) {
        scanQueue.async {
            guard let id = ids.first, canRun() else {
                self.retryingUpdates = false
                return
            }
            // A scan in between may have attempted or removed this entry.
            if self.cursor.dueUpdateRetryIDs.contains(id) {
                self.cursor.attemptUpdate(id, record: record)
            }
            self.retryUpdates(ids.dropFirst(), canRun: canRun, record: record)
        }
    }

    /// Walks the persistent change history one change at a time. A
    /// change's token is saved only after its insertions and deletions were
    /// recorded, and each updated rendition was recorded or listed for retry;
    /// the walk stops at the first insertion or deletion that could not be
    /// recorded, so it is retried.
    private func scanPersistentChanges(
        since token: PHPersistentChangeToken,
        includeHidden: Bool
    ) throws -> [DiscoveredAsset] {
        let options = PhotoKitAssetFetch.options(for: .discovery, includeHidden: includeHidden)
        let changes = try PHPhotoLibrary.shared().fetchPersistentChanges(since: token)
        var persisted = [DiscoveredAsset]()
        for change in changes {
            let details = try change.changeDetails(for: .asset)
            let inserted = Array(details.insertedLocalIdentifiers)
            let assets = inserted.isEmpty
                ? []
                : Self.discoveredAssets(
                    in: PHAsset.fetchAssets(withLocalIdentifiers: inserted, options: options),
                    includeHidden: includeHidden
                )
            let result = CameraRollIntake.commit(assets: assets, startCursor: .distantPast, persist: persistIntent)
            persisted += result.persisted
            guard Self.commitChange(
                insertionsRecorded: result.complete,
                updatedIDs: details.updatedLocalIdentifiers.subtracting(details.deletedLocalIdentifiers),
                retries: cursor,
                recordUpdate: recordUpdatedAsset,
                recordRemovals: { recordRemovals(Array(details.deletedLocalIdentifiers)) },
                advance: {
                    if let newest = assets.map({ $0.effectiveCreationDate }).max() {
                        cursor.advanceDate(to: newest)
                    }
                    saveToken(change.changeToken)
                }
            ) else { break }
        }
        return persisted
    }

    static func commitChange(
        insertionsRecorded: Bool,
        updatedIDs: Set<String>,
        retries: CameraRollCursorStore,
        recordUpdate: (String) -> Bool,
        recordRemovals: () -> Bool,
        advance: () -> Void
    ) -> Bool {
        guard insertionsRecorded else { return false }
        // A failed update is listed in [retries] before the token can move.
        for id in updatedIDs.sorted() {
            retries.attemptUpdate(id, record: recordUpdate)
        }
        guard recordRemovals() else { return false }
        advance()
        return true
    }

    /// The original and its companions keep their IDs. Re-record matching
    /// bytes to refresh the reclaim baseline after an edit or a revert.
    /// The core deduplicates the upload by hash before updating that mapping.
    private func recordUpdatedAsset(_ id: String) -> Bool {
        guard let status = notifier.uploadStatus(localID: id) else { return false }
        guard UploadStatus.isQueued(status) else { return true }
        func fetch() -> PHAsset? {
            PHAsset.fetchAssets(
                withLocalIdentifiers: [id], options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
            ).firstObject
        }
        // A later deletion can already have removed the asset from the
        // live fetch, even when replaying an earlier update in the history.
        guard let asset = fetch() else { return true }
        let resources = PHAssetResource.assetResources(for: asset)
        let types = resources.map(\.type)
        guard let primary = AssetResourcePlan.primaryIndex(of: types) else { return false }
        let modifiedAt = asset.modificationDate ?? asset.creationDate
        let modifiedUnix = Int64(modifiedAt?.timeIntervalSince1970 ?? 0)
        let bridge = BranchDamCoreBridge.shared
        guard let originalHash = bridge.recordedBlake3(localID: id), !originalHash.isEmpty else { return false }

        func record(path: String, filename: String, localID: String, hash: String) -> Bool {
            AppleSafeSpaceManager.deletionLock.withLock {
                // If reclaim finished while staging, there is no longer an
                // asset whose baseline may be recorded.
                guard let current = fetch(),
                      (current.modificationDate ?? current.creationDate) == modifiedAt else { return false }
                let queued = bridge.enqueueMedia(
                    localPath: path, filename: filename,
                    capturedAtUnix: BranchDamCoreBridge.captureUnix(creationDate: asset.creationDate, filename: filename),
                    localID: localID, modifiedUnix: modifiedUnix
                )
                // Also check the mapping: the upload row and local state are
                // separate writes in the core.
                return queued > 0 && bridge.recordedBlake3(localID: localID) == hash
            }
        }

        func withStagedResource(
            _ index: Int, allowNetwork: Bool, cloudOnlyIsDone: Bool, _ use: (String, String) -> Bool
        ) -> Bool {
            let path: String
            switch Self.stageFreshResource(resources[index], allowNetwork: allowNetwork) {
            case .staged(let staged): path = staged
            case .cloudOnly:
                // Original and companion refresh stays local-only. Until
                // those bytes are available, a stale reclaim baseline can
                // keep the asset even after an edit or revert.
                return cloudOnlyIsDone
            case .failed: return false
            }
            defer {
                if bridge.loadMediaStatus(localID: path) == "NOT_ENQUEUED" {
                    try? FileManager.default.removeItem(atPath: path)
                }
            }
            let hash = bridge.computeHashes(localPath: path)
            return !hash.isEmpty && use(path, hash)
        }

        if let index = AssetResourcePlan.editIndex(of: types) {
            let resource = resources[index]
            let filename = AssetResourcePlan.editFilename(
                originalFilename: resources[primary].originalFilename,
                renditionFilename: resource.originalFilename, renditionUTI: resource.uniformTypeIdentifier
            )
            guard withStagedResource(
                index, allowNetwork: ImportBudget.systemNetworkAllowed(), cloudOnlyIsDone: false, { path, hash in
                Self.recordEdit(
                    assetID: id, hash: hash, originalHash: originalHash,
                    lookup: bridge.recordedBlake3(localID:),
                    record: { editID, alreadyRecorded in
                        // A metadata change should not reset an exhausted upload.
                        if alreadyRecorded {
                            guard let status = notifier.uploadStatus(localID: editID) else { return false }
                            if status == "FAILED" { return true }
                        }
                        let success = record(path: path, filename: filename, localID: editID, hash: hash)
                        if success && !alreadyRecorded {
                            BackgroundSyncManager.shared.scheduleBackgroundSync()
                        }
                        return success
                    },
                    link: { editID in
                        let eventID = bridge.enqueueLineageEvent(
                            parentUUID: id, childUUID: editID,
                            relationshipType: "DERIVED_FROM", resolver: "ios_apple_edit", confidence: 1.00
                        )
                        return !eventID.isEmpty
                    }
                )
            }) else { return false }
        }

        var originals = [(primary, id, originalHash)]
        let companions = [
            (types.firstIndex(of: .pairedVideo), AssetResourcePlan.pairedVideoSuffix),
            (AssetResourcePlan.alternatePhotoIndex(of: types), AssetResourcePlan.alternatePhotoSuffix)
        ]
        for (index, suffix) in companions {
            guard let index else { continue }
            let localID = id + suffix
            guard let status = notifier.uploadStatus(localID: localID) else { return false }
            guard UploadStatus.isQueued(status), status != "OFFLOADED" else { continue }
            guard let hash = bridge.recordedBlake3(localID: localID), !hash.isEmpty else { return false }
            originals.append((index, localID, hash))
        }
        for (index, localID, recordedHash) in originals {
            // A different original/companion cannot inherit a baseline
            // from these bytes. Its existing backup stays as it was.
            guard withStagedResource(index, allowNetwork: false, cloudOnlyIsDone: true, { path, hash in
                hash != recordedHash || record(
                    path: path, filename: resources[index].originalFilename, localID: localID, hash: hash
                )
            }) else { return false }
        }

        guard let current = fetch() else { return false }
        return (current.modificationDate ?? current.creationDate) == modifiedAt
            && PHAssetResource.assetResources(for: current).map(\.type) == types
    }

    static func recordEdit(
        assetID: String, hash: String, originalHash: String,
        lookup: (String) -> String?, record: (String, Bool) -> Bool, link: (String) -> Bool
    ) -> Bool {
        guard hash != originalHash else { return true }
        guard let legacyHash = lookup(assetID + AssetResourcePlan.editSuffix) else { return false }
        let id = AssetResourcePlan.editLocalID(assetID: assetID, hash: hash, legacyHash: legacyHash)
        guard let recorded = hash == legacyHash ? legacyHash : lookup(id) else { return false }
        let alreadyRecorded = recorded == hash
        // Persist the edge before its version mapping: a replay seeing the
        // mapping can rely on the edge already being queued. The core defers
        // the edge until both endpoints have uploaded.
        return (alreadyRecorded || link(id)) && record(id, alreadyRecorded)
    }

    /// Records one asset's import intent. An asset already in the upload
    /// queue was imported before and is not offered again (a FAILED upload
    /// is: importing it again is what retries it); one the user skipped
    /// stays skipped. An unreadable status fails the asset, so the cursor
    /// stays below it and a later scan offers it again.
    private func persistIntent(_ asset: DiscoveredAsset) -> CameraRollIntake.Outcome {
        Self.persistDiscoveredAsset(
            asset,
            bulk: queuedStatuses,
            single: notifier.uploadStatus(localID:),
            stage: notifier.stagePendingAsset
        )
    }

    /// Pure discovery decision for one asset: skips any asset whose core
    /// status is already queued (`PENDING`, `IN_PROGRESS`, `COMPLETED`,
    /// `OFFLOADED`) so neither uploaded originals nor downloaded copies are
    /// staged into `pending_import`.
    static func persistDiscoveredAsset(
        _ asset: DiscoveredAsset,
        bulk: [String: String]?,
        single: (String) -> String?,
        stage: (DiscoveredAsset) -> PendingImportStageResult
    ) -> CameraRollIntake.Outcome {
        guard let status = CameraRollIntake.uploadStatus(
            localID: asset.localIdentifier,
            bulk: bulk,
            single: single
        ) else {
            return .failed
        }
        if UploadStatus.isQueued(status) {
            return .alreadyDecided
        }
        switch stage(asset) {
        case .staged: return .persisted
        case .suppressed: return .alreadyDecided
        case .failed: return .failed
        }
    }

    private func finishScan(persisted: [DiscoveredAsset]) {
        if notifier.autoImportEnabled {
            // Also picks up assets a killed process left pending.
            notifier.importAllPending()
        } else if !persisted.isEmpty {
            let pendingCount = max(notifier.getPendingAssets().count, persisted.count)
            notifier.postImportNotification(count: pendingCount)
            AppleCameraRollImportNotifier.postPendingImportsChanged()
        }

        // E.6: Lineage pipeline runs for BOTH auto-import and
        // confirmation-based import. Recording edges before
        // confirmation is safe — the engine deduplicates by local ID.
        if !persisted.isEmpty {
            runLineageDetection(persisted)
        }
    }

    /// Passes on the local IDs owed a delete for assets removed from the
    /// library: the IDs they were uploaded under, including companions and
    /// historical edits. Reclaimed assets keep all their server copies.
    func processRemovals(
        _ localIdentifiers: [String],
        statuses: [String: String]? = nil,
        enqueueDelete: (String) -> Void
    ) {
        for group in removalGroups(localIdentifiers, statuses: statuses, single: notifier.uploadStatus(localID:)) {
            group.localIDs.forEach(enqueueDelete)
        }
    }

    /// Records removals from the library: each becomes delete events, or a
    /// question for the user, per the pairing's delete default (see
    /// `AppleTrashSyncObserver.processRemoval`).
    ///
    /// With limited access nothing is recorded: an asset the user took out of
    /// the selection cannot be told apart from a deleted one, so the server
    /// keeps its copy.
    func recordRemovals(
        _ localIdentifiers: [String],
        engine: DeleteSyncEngine = BranchDamCoreBridge.shared,
        pending: PendingServerTrashStore = .shared,
        defaults: UserDefaults = .standard,
        serverDeletes: ServerRemovalDeletes = .shared,
        access: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    ) -> Bool {
        guard !localIdentifiers.isEmpty, access != .limited else { return true }
        return AppleSafeSpaceManager.deletionLock.withLock {
            guard let statuses = engine.allMediaStatuses() else { return false }
            var removed = [String]()
            for id in localIdentifiers {
                // A failed bulk-state row can look absent. Read the parent
                // directly before releasing deletes for its older versions.
                guard let status = engine.loadMediaStatus(localID: id) else { return false }
                if status != "OFFLOADED" { removed.append(id) }
            }
            // Before the deletes: one already queued must be undone if
            // the asset comes back, even when a later one fails.
            cursor.addRemovedAssets(removed)
            let deleteDefault = AppleTrashSyncObserver.rememberDeleteDefault(
                engine.deleteAction(), defaults: defaults
            )
            let groups = removalGroups(removed, statuses: statuses, single: engine.loadMediaStatus(localID:))
            let forServer = serverDeletes.assetIDs()
            let recorded = groups.filter { !forServer.contains($0.assetID) }.allSatisfy {
                AppleTrashSyncObserver.processRemoval(
                    assetID: $0.assetID, localIDs: $0.localIDs,
                    deleteDefault: deleteDefault, engine: engine, pending: pending
                )
            }
            // A deleted asset has no edit left to back up.
            if recorded {
                serverDeletes.remove(localIdentifiers)
                cursor.removeUpdateRetries(localIdentifiers)
            }
            return recorded
        }
    }

    /// Reports removed assets that are in the library again (restored from
    /// "Recently Deleted"), with their companions and historical edits. The
    /// core queues a restore for the server only where a delete sent with
    /// `everywhere` or `review` hid the item. An asset stays listed until all
    /// of its IDs are recorded, and is then forgotten.
    func recordRestorations(
        statuses: [String: String]?,
        present: ([String]) -> [String] = PhotoKitObserver.presentAssetIDs,
        engine: DeleteSyncEngine = BranchDamCoreBridge.shared,
        pending: PendingServerTrashStore = .shared,
        serverDeletes: ServerRemovalDeletes = .shared
    ) {
        let removed = cursor.removedAssetIDs
        // Without the statuses the historical edit IDs are unknown.
        guard !removed.isEmpty, let statuses else { return }
        let restored = present(removed)
        // Back on the phone: there is nothing left to ask about.
        pending.remove(assetIDs: restored)
        serverDeletes.remove(restored)
        for id in restored {
            let versionPrefix = AssetResourcePlan.editVersionPrefix(assetID: id)
            let ids = [
                id,
                AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id),
                AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: id),
                AppleCameraRollImportNotifier.editLocalID(stillLocalID: id)
            ] + statuses.keys.filter { $0.hasPrefix(versionPrefix) }.sorted()
            let answers = ids.map { engine.enqueueRestoreEvent(localID: $0) }
            if answers.allSatisfy({ $0 != nil }) {
                cursor.forgetRemovedAssets([id])
            }
        }
    }

    /// Which of [ids] the library shows. Assets in "Recently Deleted" are
    /// not fetched.
    static func presentAssetIDs(_ ids: [String]) -> [String] {
        let fetch = PHAsset.fetchAssets(
            withLocalIdentifiers: ids, options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
        )
        var present = [String]()
        fetch.enumerateObjects { asset, _, _ in present.append(asset.localIdentifier) }
        return present
    }

    private func removalGroups(
        _ localIdentifiers: [String],
        statuses: [String: String]?,
        single: (String) -> String?
    ) -> [(assetID: String, localIDs: [String])] {
        let versionIDs = (statuses ?? [:]).keys.filter { id in
            AssetResourcePlan.parentAssetID(of: id) != id && id.contains(AssetResourcePlan.editSuffix + "/")
        }
        return localIdentifiers.compactMap { id in
            // Reclaim marks the primary before removing the asset. This
            // also protects historical edits no longer present on device.
            guard CameraRollIntake.uploadStatus(
                localID: id, bulk: statuses, single: single
            ) != "OFFLOADED" else { return nil }
            let companionIDs = [
                AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id),
                AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: id),
                AppleCameraRollImportNotifier.editLocalID(stillLocalID: id)
            ].filter {
                let status = CameraRollIntake.uploadStatus(localID: $0, bulk: statuses, single: single)
                return status != "NOT_ENQUEUED" && status != "OFFLOADED"
            }
            let versions = versionIDs.filter {
                $0.hasPrefix(AssetResourcePlan.editVersionPrefix(assetID: id)) && statuses?[$0] != "OFFLOADED"
            }
            return (id, [id] + companionIDs + versions)
        }
    }

    static var libraryReadable: Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return status == .authorized || status == .limited
    }

    private func loadToken() -> PHPersistentChangeToken? {
        guard let data = cursor.changeTokenData else { return nil }
        return try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data)
    }

    private func saveToken(_ token: PHPersistentChangeToken) {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true) else { return }
        cursor.saveChangeTokenData(data)
    }

    private static func discoveredAssets(
        in fetchResult: PHFetchResult<PHAsset>,
        includeHidden: Bool
    ) -> [DiscoveredAsset] {
        var out = [DiscoveredAsset]()
        fetchResult.enumerateObjects { asset, _, _ in
            // PHAsset.h documents that identifier fetches include hidden
            // assets by default. Enforce the discovery setting on the result.
            guard includeHidden || !asset.isHidden else { return }
            out.append(Self.discoveredAsset(from: asset))
        }
        return out
    }

    static func discoveredAsset(from asset: PHAsset) -> DiscoveredAsset {
        let resources = PHAssetResource.assetResources(for: asset)
        let types = resources.map(\.type)
        let primaryResource = AssetResourcePlan.primaryIndex(of: types).map { resources[$0] } ?? resources.first
        let filename = primaryResource?.originalFilename ?? "IMG_\(asset.localIdentifier.prefix(8)).JPG"
        let creationUnix = Int64(asset.creationDate?.timeIntervalSince1970 ?? 0)
        let isRaw = filename.uppercased().hasSuffix(".DNG") || resources.contains(where: { $0.originalFilename.uppercased().hasSuffix(".DNG") })
        let hasAlternatePhoto = AssetResourcePlan.alternatePhotoIndex(of: types) != nil
        let hasEdit = AssetResourcePlan.editIndex(of: types) != nil
        return DiscoveredAsset(
            localIdentifier: asset.localIdentifier,
            filename: filename,
            creationDateUnix: creationUnix,
            isRaw: isRaw,
            isVideo: asset.mediaType == .video,
            isLivePhoto: asset.mediaSubtypes.contains(.photoLive),
            hasAlternatePhoto: hasAlternatePhoto,
            hasEdit: hasEdit,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            creationDate: asset.creationDate
        )
    }

    private func fetchRecentContextAssets() -> [DiscoveredAsset] {
        let includeHidden = PhotoKitAssetFetch.includesHiddenPhotos()
        let options = PhotoKitAssetFetch.options(for: .discovery, includeHidden: includeHidden)
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 100

        return Self.discoveredAssets(in: PHAsset.fetchAssets(with: options), includeHidden: includeHidden)
    }

    /// Filters cross-asset ProRAW pairing candidates. A single asset holding
    /// both halves already links them at import and must not be paired with
    /// another asset.
    static func crossAssetProRawCandidates(
        from assets: [DiscoveredAsset]
    ) -> (raws: [DiscoveredAsset], jpegs: [DiscoveredAsset]) {
        let raws = assets.filter { $0.isRaw == true && !$0.hasAlternatePhoto }
        let jpegs = assets.filter { $0.isRaw == false && $0.isVideo == false && !$0.hasAlternatePhoto }
        return (raws, jpegs)
    }

    // Lineage events use the same local ID as the upload enqueue: the bare
    // PHAsset localIdentifier (no "ph://" prefix), so the core can resolve
    // both endpoints to their server node UUIDs.
    //
    // [includeRecentContext] adds the newest library assets as pairing
    // candidates, which suits a scan of new captures. The backfill passes
    // false: against years-old assets, an equal filename among today's
    // photos (the camera's counter wraps) would read as an exact pair.
    func runLineageDetection(_ assets: [DiscoveredAsset], includeRecentContext: Bool = true) {
        lineageQueue.async {
            let contextAssets = includeRecentContext ? self.fetchRecentContextAssets() : []
            var combinedMap = [String: DiscoveredAsset]()
            for a in contextAssets { combinedMap[a.localIdentifier] = a }
            for a in assets { combinedMap[a.localIdentifier] = a }
            let candidateAssets = Array(combinedMap.values)

            // ProRAW pair detection (DNG + HEIC/JPEG companions).
            let (raws, jpegs) = Self.crossAssetProRawCandidates(from: candidateAssets)
            if !raws.isEmpty && !jpegs.isEmpty {
                let pairs = ApplePairDetector.findProRawPairs(
                    masters: raws.map { (id: $0.localIdentifier, filename: $0.filename, dateUnix: $0.creationDateUnix) },
                    derivatives: jpegs.map { (id: $0.localIdentifier, filename: $0.filename, dateUnix: $0.creationDateUnix) }
                )
                _ = ApplePairDetector.registerPairs(pairs: pairs)
            }

            // Edit correlation (in-phone editor exports -> camera roll master).
            let edits = AppleEditCorrelator.findEdits(
                in: assets.map { (id: $0.localIdentifier, filename: $0.filename) }
            )
            if !edits.isEmpty {
                _ = AppleEditCorrelator.registerEditLineage(edits: edits)
            }

            // A Live Photo's motion track is queued and linked by
            // AppleCameraRollImportNotifier when the still is imported, in
            // every import mode.
        }
    }

    // MARK: - Resource Staging Helpers

    static let stagedMediaDirectoryName = "staged_media"

    public static func stagedMediaDirectory(customDir: URL? = nil) -> URL {
        if let customDir = customDir { return customDir }
        let dir: URL
        do {
            let base = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            dir = base.appendingPathComponent(stagedMediaDirectoryName, isDirectory: true)
        } catch {
            NSLog("PhotoKitObserver: failed to resolve Application Support directory, falling back to legacy Caches path: %@", String(describing: error))
            dir = legacyStagedMediaDirectory()
        }
        if !FileManager.default.fileExists(atPath: dir.path) {
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                NSLog("PhotoKitObserver: failed to create stagedMediaDirectory %@: %@", dir.path, String(describing: error))
            }
        }
        var dirURL = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)
        return dir
    }

    public static func legacyStagedMediaDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent(stagedMediaDirectoryName, isDirectory: true)
    }

    /**
     * Sweeps both the current staged_media directory and the legacy Caches/staged_media
     * directory, removing the legacy directory once it is empty.
     * Fails closed when the media status map cannot be loaded.
     */
    public static func pruneStagedMediaDirectories(
        directory: URL = stagedMediaDirectory(),
        legacyDirectory: URL = legacyStagedMediaDirectory(),
        maxAgeSeconds: TimeInterval = 86400 * 7,
        statusMap: [String: String]? = nil
    ) {
        guard let resolvedStatuses = statusMap ?? BranchDamCoreBridge.shared.loadAllMediaStatuses() else {
            return
        }
        pruneStagedMediaDirectory(directory: directory, maxAgeSeconds: maxAgeSeconds, statusMap: resolvedStatuses)
        let fm = FileManager.default
        guard legacyDirectory.standardizedFileURL != directory.standardizedFileURL,
              fm.fileExists(atPath: legacyDirectory.path) else {
            return
        }
        pruneStagedMediaDirectory(directory: legacyDirectory, maxAgeSeconds: maxAgeSeconds, statusMap: resolvedStatuses)
        if (try? fm.contentsOfDirectory(atPath: legacyDirectory.path))?.isEmpty == true {
            try? fm.removeItem(at: legacyDirectory)
        }
    }

    /**
     * Reaps orphaned .part files and staged media older than maxAgeSeconds,
     * provided the staged file path is not currently tracked as PENDING, IN_PROGRESS, or FAILED.
     * Fails closed if the engine bridge is not yet initialized unless custom statusMap is provided.
     */
    public static func pruneStagedMediaDirectory(
        directory: URL = stagedMediaDirectory(),
        maxAgeSeconds: TimeInterval = 86400 * 7,
        statusMap: [String: String]? = nil
    ) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey]) else { return }

        // Fail closed if bridge is uninitialized or status map cannot be loaded unless custom statusMap is supplied
        guard let activeStatuses = statusMap ?? BranchDamCoreBridge.shared.loadAllMediaStatuses() else {
            // Still reap orphaned .part files even if bridge is uninitialized
            for file in files where file.pathExtension == "part" {
                try? fm.removeItem(at: file)
            }
            return
        }

        let now = Date()
        let staged = StagedCopyStatuses(activeStatuses)

        for file in files {
            if file.pathExtension == "part" {
                try? fm.removeItem(at: file)
            } else if let attrs = try? fm.attributesOfItem(atPath: file.path),
                      let creationDate = attrs[.creationDate] as? Date,
                      now.timeIntervalSince(creationDate) > maxAgeSeconds {
                // Core maps upload_queue.LocalPath as well as localID/filename/blake3;
                // suppress deletion if tracked as PENDING, IN_PROGRESS, or FAILED.
                let status = staged[file.path] ?? "NOT_ENQUEUED"
                if status == "COMPLETED" || status == "OFFLOADED" || status == "NOT_ENQUEUED" {
                    try? fm.removeItem(at: file)
                }
            }
        }
    }

    /**
     * Deletes the staged camera-roll copies in [directory] whose upload row
     * (matched by staging-relative path) is COMPLETED or OFFLOADED, and
     * nothing else.
     * Runs after every sync batch, so a large backfill does not keep a second
     * copy of the library. An unreadable status map deletes nothing.
     * Returns the number of files removed.
     */
    @discardableResult
    public static func sweepUploadedCopies(
        directory: URL = stagedMediaDirectory(),
        statuses: [String: String]?
    ) -> Int {
        guard let statuses else { return 0 }
        let staged = StagedCopyStatuses(statuses)
        var removed = 0
        for path in stagedCopyPaths(in: directory) {
            let status = staged[path]
            guard status == "COMPLETED" || status == "OFFLOADED" else { continue }
            if (try? FileManager.default.removeItem(atPath: path)) != nil {
                removed += 1
            }
        }
        return removed
    }

    /// The finished staged copies in [directory] (not the in-flight `.part`
    /// files), spelled as `stageResourceAtomically` hands them to the engine.
    static func stagedCopyPaths(in directory: URL) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names
            .filter { !$0.hasSuffix(".part") }
            .map { directory.appendingPathComponent($0).path }
    }

    enum ResourceCopy: Sendable {
        case staged(String)
        case cloudOnly
        case failed
    }

    /// Reads a fresh copy on a background queue, without the import stager's
    /// filename cache. Existing queue rows may still own earlier copies.
    static func stageFreshResource(_ resource: PHAssetResource, allowNetwork: Bool) -> ResourceCopy {
        let done = DispatchSemaphore(value: 0)
        let pending = PendingResourceCopy()
        copyResourceAtomically(
            resource: resource, filename: "\(UUID().uuidString)_\(resource.originalFilename)",
            directory: stagedMediaDirectory(), allowNetwork: allowNetwork
        ) { result in
            let accepted = pending.accept(result)
            // PhotoKit may finish after the caller has moved on. This
            // unique staged file was never handed to the queue.
            if !accepted, case .staged(let path) = result {
                try? FileManager.default.removeItem(atPath: path)
            }
            done.signal()
        }
        // A cloud-only edited video may take several minutes to download.
        // Local baseline and reclaim reads still use the short deadline.
        let timeoutSeconds = allowNetwork ? 15 * 60 : 60
        if done.wait(timeout: .now() + .seconds(timeoutSeconds)) == .timedOut {
            NSLog("PhotoKitObserver: timed out staging an asset resource")
        }
        return pending.expire() ?? .failed
    }

    /**
     * Stages a PhotoKit asset resource to a local POSIX path inside Application Support/staged_media/.
     * Writes to an atomic .part file first and renames upon completion to ensure
     * incomplete/interrupted writes are never enqueued. Non-blocking async callback.
     */
    public static func stageResourceAtomically(
        resource: PHAssetResource,
        filename: String,
        directory: URL = stagedMediaDirectory(),
        completion: @escaping @Sendable (String?) -> Void
    ) {
        copyResourceAtomically(resource: resource, filename: filename, directory: directory, allowNetwork: true) {
            if case .staged(let path) = $0 {
                completion(path)
            } else {
                completion(nil)
            }
        }
    }

    private static func copyResourceAtomically(
        resource: PHAssetResource, filename: String, directory: URL, allowNetwork: Bool,
        completion: @escaping @Sendable (ResourceCopy) -> Void
    ) {
        let targetURL = directory.appendingPathComponent(filename)
        if FileManager.default.fileExists(atPath: targetURL.path),
           let attr = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
           (attr[.size] as? Int64 ?? 0) > 0 {
            completion(.staged(targetURL.path))
            return
        }

        let partURL = directory.appendingPathComponent("\(filename).\(UUID().uuidString).part")
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = allowNetwork

        PHAssetResourceManager.default().writeData(for: resource, toFile: partURL, options: options) { error in
            if let error = error {
                NSLog("stageResourceAtomically failed for %@: %@", filename, String(describing: error))
                try? FileManager.default.removeItem(at: partURL)
                let cloudOnly = !allowNetwork && (error as? PHPhotosError)?.code == .networkAccessRequired
                completion(cloudOnly ? .cloudOnly : .failed)
                return
            }

            guard FileManager.default.fileExists(atPath: partURL.path),
                  let attr = try? FileManager.default.attributesOfItem(atPath: partURL.path),
                  (attr[.size] as? Int64 ?? 0) > 0 else {
                NSLog("stageResourceAtomically wrote zero bytes for %@", filename)
                try? FileManager.default.removeItem(at: partURL)
                completion(.failed)
                return
            }

            do {
                if FileManager.default.fileExists(atPath: targetURL.path) {
                    try? FileManager.default.removeItem(at: targetURL)
                }
                try FileManager.default.moveItem(at: partURL, to: targetURL)
                completion(.staged(targetURL.path))
            } catch {
                NSLog("stageResourceAtomically moveItem failed: %@", String(describing: error))
                try? FileManager.default.removeItem(at: partURL)
                completion(.failed)
            }
        }
    }
}

/// Hands a staged copy from PhotoKit's completion to the waiting caller, and
/// refuses one that arrives after the caller gave up. Unchecked: every access
/// holds the lock.
private final class PendingResourceCopy: @unchecked Sendable {
    private let lock = NSLock()
    private var copy: PhotoKitObserver.ResourceCopy?
    private var expired = false

    func accept(_ result: PhotoKitObserver.ResourceCopy) -> Bool {
        lock.withLock {
            guard !expired else { return false }
            copy = result
            return true
        }
    }

    func expire() -> PhotoKitObserver.ResourceCopy? {
        lock.withLock {
            expired = true
            return copy
        }
    }
}

/// The upload status of a staged camera-roll copy. An upload row stores an
/// absolute path, and the app container part of it changes across app
/// updates, so a copy is also matched by its path below `staged_media`.
struct StagedCopyStatuses {
    private let statuses: [String: String]
    private var byKey: [String: String] = [:]

    init(_ statuses: [String: String]) {
        self.statuses = statuses
        for (path, status) in statuses {
            guard let key = Self.key(path) else { continue }
            byKey[key] = Self.moreProtective(status, byKey[key])
        }
    }

    /// The status of the copy at `path`, or nil when no row names it. Where
    /// several rows do, the one that still needs the bytes wins.
    subscript(path: String) -> String? {
        let relative = Self.key(path).flatMap { byKey[$0] }
        guard let exact = statuses[path] else { return relative }
        return Self.moreProtective(exact, relative)
    }

    private static func key(_ path: String) -> String? {
        AppleOtgStaging.stagingKey(path, directoryName: PhotoKitObserver.stagedMediaDirectoryName)
    }

    private static func moreProtective(_ status: String, _ other: String?) -> String {
        guard let other else { return status }
        return rank(other) > rank(status) ? other : status
    }

    private static func rank(_ status: String) -> Int {
        switch status {
        case "COMPLETED": return 0
        case "OFFLOADED": return 1
        case "NOT_ENQUEUED": return 2
        case "FAILED": return 3
        default: return 4
        }
    }
}
