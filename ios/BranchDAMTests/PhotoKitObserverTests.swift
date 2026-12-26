import Photos
import XCTest
@testable import BranchDAM

final class PhotoKitObserverTests: XCTestCase {

    func testUpdatedRenditionIsQueuedOnceAcrossRepeatedChanges() {
        let original = String(repeating: "a", count: 64)
        let hash = String(repeating: "b", count: 64)
        let localID = "P/L0/001"
        let versionID = localID + "/edit/" + hash
        var recorded = [localID: original]
        var uploads = [String]()
        var links = [String]()
        var tokens = 0
        let retries = makeStore()

        for _ in 0..<2 {
            XCTAssertTrue(PhotoKitObserver.commitChange(
                insertionsRecorded: true,
                updatedIDs: [localID],
                retries: retries,
                recordUpdate: { id in
                    PhotoKitObserver.recordEdit(
                        assetID: id, hash: hash, originalHash: original,
                        lookup: { recorded[$0] ?? "" },
                        record: { editID, alreadyRecorded in
                            XCTAssertEqual(alreadyRecorded, recorded[editID] == hash)
                            // Same-content enqueue in Go refreshes the baseline
                            // while retaining the existing upload row.
                            if recorded[editID] == nil { uploads.append(editID) }
                            recorded[editID] = hash
                            return true
                        },
                        link: { links.append($0); return true }
                    )
                },
                recordRemovals: { true },
                advance: { tokens += 1 }
            ))
        }

        XCTAssertEqual(uploads, [versionID])
        XCTAssertEqual(links, [versionID])
        XCTAssertEqual(tokens, 2)
    }

    func testMetadataOnlyUpdateAndRevertDoNotQueueNewRenditions() {
        let original = String(repeating: "a", count: 64)
        let legacy = String(repeating: "b", count: 64)
        var refreshedIDs = [String]()

        for hash in [original, legacy] {
            XCTAssertTrue(PhotoKitObserver.recordEdit(
                assetID: "P/L0/001", hash: hash, originalHash: original,
                lookup: { _ in legacy },
                record: { id, alreadyRecorded in
                    XCTAssertTrue(alreadyRecorded)
                    refreshedIDs.append(id)
                    return true
                },
                link: { _ in XCTFail("Unchanged bytes need no new edge"); return false }
            ))
        }
        XCTAssertEqual(refreshedIDs, ["P/L0/001/edit"])
    }

    func testFailedUpdateDoesNotStopLaterInsertionsAndIsRetried() {
        var time = Date(timeIntervalSince1970: 1_000_000)
        let store = makeStore { time }
        let changes: [(inserted: [String], updated: Set<String>)] = [([], ["edited"]), (["new"], [])]
        var inserted = [String]()
        var attempts = [String]()
        var tokens = 0
        var editRecordable = false
        let record: (String) -> Bool = { attempts.append($0); return editRecordable }

        for change in changes {
            let assets = change.inserted.map {
                DiscoveredAsset(localIdentifier: $0, filename: "IMG.JPG", creationDateUnix: 1)
            }
            let result = CameraRollIntake.commit(assets: assets, startCursor: .distantPast) {
                inserted.append($0.localIdentifier)
                return .persisted
            }
            XCTAssertTrue(PhotoKitObserver.commitChange(
                insertionsRecorded: result.complete,
                updatedIDs: change.updated,
                retries: store,
                recordUpdate: record,
                recordRemovals: { true },
                advance: {
                    // The retry entry is persisted before the token moves.
                    XCTAssertEqual(store.updateRetryCount, 1)
                    tokens += 1
                }
            ))
        }
        XCTAssertEqual(inserted, ["new"])
        XCTAssertEqual(tokens, 2)
        XCTAssertEqual(store.dueUpdateRetryIDs, [])

        time += CameraRollCursorStore.firstRetryDelay
        editRecordable = true
        XCTAssertEqual(store.dueUpdateRetryIDs, ["edited"])
        store.attemptUpdate("edited", record: record)
        XCTAssertEqual(attempts, ["edited", "edited"])
        XCTAssertEqual(store.updateRetryCount, 0)
    }

    func testUpdateRetryBacksOffUpToTheCap() {
        var time = Date(timeIntervalSince1970: 1_000_000)
        let store = makeStore { time }
        var attempts = 0
        let fail: (String) -> Bool = { _ in attempts += 1; return false }

        var delay = CameraRollCursorStore.firstRetryDelay
        for expected in 1...12 {
            store.attemptUpdate("edited", record: fail)
            XCTAssertEqual(attempts, expected)
            time += delay - 1
            store.attemptUpdate("edited", record: fail)
            XCTAssertEqual(attempts, expected, "Not due yet")
            time += 1
            delay = min(delay * 2, CameraRollCursorStore.maxRetryDelay)
        }

        store.removeUpdateRetries(["edited"])
        XCTAssertEqual(store.updateRetryCount, 0)
    }

    func testUpdateIsListedWhileItIsBeingRecorded() {
        let store = makeStore { Date(timeIntervalSince1970: 1_000_000) }
        store.attemptUpdate("edited") { _ in
            XCTAssertEqual(store.updateRetryCount, 1)
            XCTAssertEqual(store.dueUpdateRetryIDs, [])
            return true
        }
        XCTAssertEqual(store.updateRetryCount, 0)
    }

    func testFailedRemovalDoesNotAdvanceToken() {
        XCTAssertFalse(PhotoKitObserver.commitChange(
            insertionsRecorded: true,
            updatedIDs: [],
            retries: makeStore(),
            recordUpdate: { _ in true },
            recordRemovals: { false },
            advance: { XCTFail("A database error must not advance the token") }
        ))
    }

    func testFailedInsertionDoesNotAdvanceToken() {
        XCTAssertFalse(PhotoKitObserver.commitChange(
            insertionsRecorded: false,
            updatedIDs: ["edited"],
            retries: makeStore(),
            recordUpdate: { _ in XCTFail("Stop at the failed insertion"); return true },
            recordRemovals: { XCTFail("Stop at the failed insertion"); return true },
            advance: { XCTFail("A database error must not advance the token") }
        ))
    }

    func testRetriesLetAWaitingScanRunBetweenThem() {
        let store = makeStore { Date(timeIntervalSince1970: 1_000_000) }
        // Listed and due: an attempt that failed long ago.
        let past = CameraRollCursorStore(defaults: store.defaults, now: { .distantPast })
        for id in ["a", "b", "removed"] { past.attemptUpdate(id) { _ in false } }
        let observer = PhotoKitObserver(cursor: store)
        let order = RetryOrder()
        let done = expectation(description: "retries finished")

        observer.scanQueue.sync {
            observer.scheduleUpdateRetries(canRun: { true }, record: { id in
                order.ids.append(id)
                if id == "a" {
                    observer.scanQueue.async {
                        order.ids.append("scan")
                        store.removeUpdateRetries(["removed"])
                        // A scan during the chain must not start a second one.
                        observer.scheduleUpdateRetries(canRun: { true }, record: { _ in
                            XCTFail("A chain is already running")
                            return true
                        })
                    }
                } else {
                    done.fulfill()
                }
                return true
            })
        }
        wait(for: [done], timeout: 5)
        observer.scanQueue.sync {}
        observer.scanQueue.sync {
            XCTAssertEqual(order.ids, ["a", "scan", "b"])
            XCTAssertEqual(store.updateRetryCount, 0)
        }
    }

    func testRecordedRemovalClearsThePendingRetry() {
        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).db").path
        XCTAssertTrue(BranchDamCoreBridge.shared.initialize(
            dbPath: dbPath, baseURL: "http://localhost:8080", devCleartextHosts: "localhost"
        ))
        addTeardownBlock {
            BranchDamCoreBridge.shared.shutdown()
            try? FileManager.default.removeItem(atPath: dbPath)
        }
        let store = makeStore()
        let id = "removed-\(UUID().uuidString)/L0/001"
        store.attemptUpdate(id) { _ in false }
        XCTAssertEqual(store.updateRetryCount, 1)

        XCTAssertTrue(PhotoKitObserver(cursor: store).recordRemovals([id]))
        XCTAssertEqual(store.updateRetryCount, 0)
        XCTAssertEqual(store.removedAssetIDs, [id])
    }

    func testRestoredAssetIsReportedWithItsCompanions() {
        let store = makeStore()
        store.addRemovedAssets(["back/L0/001", "gone/L0/002"])
        let version = AssetResourcePlan.editVersionPrefix(assetID: "back/L0/001") + String(repeating: "a", count: 64)
        let statuses = [version: "COMPLETED", "gone/L0/002": "COMPLETED"]
        let engine = FakeDeleteSyncEngine()

        PhotoKitObserver(cursor: store).recordRestorations(
            statuses: statuses,
            present: { $0.filter { $0.hasPrefix("back/") } },
            engine: engine
        )

        XCTAssertEqual(engine.restoreCalls, [
            "back/L0/001", "back/L0/001/pairedVideo", "back/L0/001/alternatePhoto",
            "back/L0/001/edit", version
        ])
        XCTAssertEqual(store.removedAssetIDs, ["gone/L0/002"])
    }

    func testRestoreIsRetriedUntilItIsRecorded() {
        let store = makeStore()
        store.addRemovedAssets(["a/L0/001"])
        let observer = PhotoKitObserver(cursor: store)
        let engine = FakeDeleteSyncEngine()

        engine.restoreFails = true
        observer.recordRestorations(statuses: [:], present: { $0 }, engine: engine)
        XCTAssertEqual(store.removedAssetIDs, ["a/L0/001"])
        engine.restoreFails = false
        engine.restoreCalls = []
        observer.recordRestorations(statuses: nil, present: { $0 }, engine: engine)
        XCTAssertEqual(engine.restoreCalls, [], "Unreadable statuses must wait")
        observer.recordRestorations(statuses: [:], present: { $0 }, engine: engine)
        XCTAssertEqual(store.removedAssetIDs, [])
    }

    func testRemovedAssetsExpire() {
        let past = makeStore { Date(timeIntervalSince1970: 0) }
        past.addRemovedAssets(["old"])
        XCTAssertEqual(past.removedAssetIDs, ["old"])
        XCTAssertEqual(CameraRollCursorStore(defaults: past.defaults).removedAssetIDs, [])
    }

    private func makeStore(now: @escaping () -> Date = Date.init) -> CameraRollCursorStore {
        let suite = "PhotoKitObserverTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return CameraRollCursorStore(defaults: defaults, now: now)
    }

    func testLookupAndTrackingAlwaysIncludeHiddenPhotosAndAllBurstFrames() {
        for includeHidden in [false, true] {
            let options = PhotoKitAssetFetch.options(for: .lookupOrTracking, includeHidden: includeHidden)
            XCTAssertTrue(options.includeAllBurstAssets)
            XCTAssertTrue(options.includeHiddenAssets)
        }
    }

    func testDiscoveryIncludesAllBurstFramesAndHonorsHiddenPhotosSetting() {
        for includeHidden in [false, true] {
            let options = PhotoKitAssetFetch.options(for: .discovery, includeHidden: includeHidden)
            XCTAssertTrue(options.includeAllBurstAssets)
            XCTAssertEqual(options.includeHiddenAssets, includeHidden)
        }
    }

    func testHiddenPhotosSettingDefaultsToOff() {
        let suite = "PhotoKitObserverTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(PhotoKitAssetFetch.includesHiddenPhotos(defaults: defaults))
        defaults.set(true, forKey: BranchDamKeys.includeHiddenPhotos.rawValue)
        XCTAssertTrue(PhotoKitAssetFetch.includesHiddenPhotos(defaults: defaults))
    }

    func testDiscoveredAssetModel() {
        let asset = DiscoveredAsset(
            localIdentifier: "TEST-UUID-1234",
            filename: "IMG_0042.DNG",
            creationDateUnix: 1724000000,
            isRaw: true,
            isVideo: false,
            pixelWidth: 8064,
            pixelHeight: 6048
        )

        XCTAssertEqual(asset.localIdentifier, "TEST-UUID-1234")
        XCTAssertEqual(asset.filename, "IMG_0042.DNG")
        XCTAssertEqual(asset.isRaw, true)
        XCTAssertEqual(asset.isVideo, false)
        XCTAssertEqual(asset.pixelWidth, 8064)
    }

    func testStagedMediaDirectoryAndPrune() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let partFile = tempDir.appendingPathComponent("test.part")
        let oldFile = tempDir.appendingPathComponent("old.mov")

        try? "part-data".write(to: partFile, atomically: true, encoding: .utf8)
        try? "old-data".write(to: oldFile, atomically: true, encoding: .utf8)

        // statusMap with empty status allows old completed/untracked files to be pruned
        PhotoKitObserver.pruneStagedMediaDirectory(directory: tempDir, maxAgeSeconds: -1, statusMap: [:])

        XCTAssertFalse(FileManager.default.fileExists(atPath: partFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldFile.path))
    }

    func testPruneStagedMediaDirectory_PreservesFreshAndPendingFiles() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let freshFile = tempDir.appendingPathComponent("fresh.mov")
        let partFile = tempDir.appendingPathComponent("test.part")

        try? "fresh-data".write(to: freshFile, atomically: true, encoding: .utf8)
        try? "part-data".write(to: partFile, atomically: true, encoding: .utf8)

        PhotoKitObserver.pruneStagedMediaDirectory(directory: tempDir, maxAgeSeconds: 3600, statusMap: [:])

        XCTAssertTrue(FileManager.default.fileExists(atPath: freshFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: partFile.path))
    }

    func testPruneStagedMediaDirectory_PreservesPendingAndFailedFiles() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pendingFile = tempDir.appendingPathComponent("pending.mov")
        let failedFile = tempDir.appendingPathComponent("failed.mov")
        let completedFile = tempDir.appendingPathComponent("completed.mov")

        try? "pending-data".write(to: pendingFile, atomically: true, encoding: .utf8)
        try? "failed-data".write(to: failedFile, atomically: true, encoding: .utf8)
        try? "completed-data".write(to: completedFile, atomically: true, encoding: .utf8)

        let statusMap: [String: String] = [
            pendingFile.path: "PENDING",
            failedFile.path: "FAILED",
            completedFile.path: "COMPLETED"
        ]

        PhotoKitObserver.pruneStagedMediaDirectory(directory: tempDir, maxAgeSeconds: -1, statusMap: statusMap)

        XCTAssertTrue(FileManager.default.fileExists(atPath: pendingFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: completedFile.path))
    }

    /// The status map as it reads after a container move: rows still name
    /// the old container.
    private func oldContainerPath(_ name: String) -> String {
        "/var/mobile/Containers/Data/Application/OLD-UUID/Library/Application Support/staged_media/\(name)"
    }

    private func makeStagedDirectory(_ names: [String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dir = root.appendingPathComponent("staged_media", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for name in names {
            try Data(name.utf8).write(to: dir.appendingPathComponent(name))
        }
        return dir
    }

    private func remaining(in directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    func testPruneKeepsPendingCopiesKeyedByAnOldContainerPath() throws {
        let dir = try makeStagedDirectory(["pending.mov", "sending.mov", "failed.mov", "done.mov"])
        let statuses = [
            oldContainerPath("pending.mov"): "PENDING",
            oldContainerPath("sending.mov"): "IN_PROGRESS",
            oldContainerPath("failed.mov"): "FAILED",
            oldContainerPath("done.mov"): "COMPLETED"
        ]

        PhotoKitObserver.pruneStagedMediaDirectory(directory: dir, maxAgeSeconds: -1, statusMap: statuses)

        XCTAssertEqual(try remaining(in: dir), ["pending.mov", "sending.mov", "failed.mov"])
    }

    func testSweepDeletesUploadedCopiesKeyedByAnOldContainerPath() throws {
        let dir = try makeStagedDirectory(["pending.mov", "done.mov"])
        let statuses = [
            oldContainerPath("pending.mov"): "PENDING",
            oldContainerPath("done.mov"): "COMPLETED"
        ]

        XCTAssertEqual(PhotoKitObserver.sweepUploadedCopies(directory: dir, statuses: statuses), 1)

        XCTAssertEqual(try remaining(in: dir), ["pending.mov"])
    }

    func testAPendingRowWinsOverAnUploadedRowForTheSameCopy() throws {
        let dir = try makeStagedDirectory(["a.mov", "b.mov"])
        let statuses = [
            dir.appendingPathComponent("a.mov").path: "COMPLETED",
            oldContainerPath("a.mov"): "PENDING",
            dir.appendingPathComponent("b.mov").path: "PENDING",
            oldContainerPath("b.mov"): "COMPLETED"
        ]

        XCTAssertEqual(PhotoKitObserver.sweepUploadedCopies(directory: dir, statuses: statuses), 0)
        PhotoKitObserver.pruneStagedMediaDirectory(directory: dir, maxAgeSeconds: -1, statusMap: statuses)

        XCTAssertEqual(try remaining(in: dir), ["a.mov", "b.mov"])
    }

    /// Opening the engine relocates queued rows before it counts as open,
    /// and so before any prune or sweep can read their statuses.
    func testOpeningTheEngineRelocatesQueuedCopiesBeforeAPrune() throws {
        try XCTSkipUnless(BranchDamCoreBridge.isNativeCoreLinked, "needs the native core")
        let fm = FileManager.default
        let dbPath = fm.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db").path
        let old = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let camera = "relocate-\(UUID().uuidString).jpg"
        let card = "\(UUID().uuidString)/relocate.jpg"
        let oldCamera = old.appendingPathComponent("staged_media/\(camera)")
        let oldCard = old.appendingPathComponent("otg_staging/\(card)")
        let newCamera = PhotoKitObserver.stagedMediaDirectory().appendingPathComponent(camera)
        let newCard = AppleOtgStaging.defaultRoot().appendingPathComponent(card)
        let open = {
            BranchDamCoreBridge.shared.initialize(
                dbPath: dbPath, baseURL: "http://localhost:8080", devCleartextHosts: "localhost"
            )
        }
        addTeardownBlock {
            BranchDamCoreBridge.shared.shutdown()
            for url in [old, newCamera, newCard.deletingLastPathComponent(), URL(fileURLWithPath: dbPath)] {
                try? FileManager.default.removeItem(at: url)
            }
        }
        XCTAssertTrue(open())
        for (from, id) in [(oldCamera, "camera-\(camera)"), (oldCard, "card-\(card)")] {
            try fm.createDirectory(at: from.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(id.utf8).write(to: from)
            XCTAssertGreaterThan(BranchDamCoreBridge.shared.enqueueMedia(
                localPath: from.path, filename: from.lastPathComponent, capturedAtUnix: 1_724_000_000, localID: id
            ), 0)
        }
        BranchDamCoreBridge.shared.shutdown()
        try fm.createDirectory(at: newCard.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = PhotoKitObserver.stagedMediaDirectory()
        try fm.moveItem(at: oldCamera, to: newCamera)
        try fm.moveItem(at: oldCard, to: newCard)

        XCTAssertTrue(open())

        let statuses = try XCTUnwrap(BranchDamCoreBridge.shared.loadAllMediaStatuses())
        XCTAssertEqual(statuses[newCamera.path], "PENDING")
        XCTAssertEqual(statuses[newCard.path], "PENDING")
        XCTAssertNil(statuses[oldCamera.path])
        XCTAssertNil(statuses[oldCard.path])
    }

    func testStagedMediaDirectoryIsInApplicationSupportAndExcludedFromBackup() throws {
        let dir = PhotoKitObserver.stagedMediaDirectory()
        let path = dir.standardizedFileURL.path
        XCTAssertTrue(path.contains("/Library/Application Support/"), path)
        XCTAssertFalse(path.contains("/Library/Caches/"), path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.path))
        let excluded = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        XCTAssertEqual(excluded, true)
    }

    func testPruneStagedMediaDirectories_SweepsNewAndLegacyAndRemovesEmptyLegacy() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let newDir = root.appendingPathComponent("new", isDirectory: true)
        let legacyDir = root.appendingPathComponent("legacy", isDirectory: true)
        try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: legacyDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let newPending = newDir.appendingPathComponent("pending.mov")
        let newCompleted = newDir.appendingPathComponent("completed.mov")
        let legacyPending = legacyDir.appendingPathComponent("legacy_pending.mov")
        let legacyCompleted = legacyDir.appendingPathComponent("legacy_completed.mov")

        for url in [newPending, newCompleted, legacyPending, legacyCompleted] {
            try "data".write(to: url, atomically: true, encoding: .utf8)
        }

        let initialStatuses: [String: String] = [
            newPending.path: "PENDING",
            newCompleted.path: "COMPLETED",
            legacyPending.path: "PENDING",
            legacyCompleted.path: "COMPLETED"
        ]

        PhotoKitObserver.pruneStagedMediaDirectories(
            directory: newDir,
            legacyDirectory: legacyDir,
            maxAgeSeconds: -1,
            statusMap: initialStatuses
        )

        XCTAssertTrue(fm.fileExists(atPath: newPending.path))
        XCTAssertFalse(fm.fileExists(atPath: newCompleted.path))
        XCTAssertTrue(fm.fileExists(atPath: legacyPending.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyCompleted.path))
        XCTAssertTrue(fm.fileExists(atPath: legacyDir.path))

        let finalStatuses: [String: String] = [
            newPending.path: "PENDING",
            legacyPending.path: "COMPLETED"
        ]

        PhotoKitObserver.pruneStagedMediaDirectories(
            directory: newDir,
            legacyDirectory: legacyDir,
            maxAgeSeconds: -1,
            statusMap: finalStatuses
        )

        XCTAssertTrue(fm.fileExists(atPath: newPending.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyPending.path))
        XCTAssertFalse(fm.fileExists(atPath: legacyDir.path))
        XCTAssertTrue(fm.fileExists(atPath: newDir.path))
    }

    func testPersistDiscoveredAssetDropsCompletedDownloadedCopy() {
        let asset = DiscoveredAsset(
            localIdentifier: "SAVED-COPY-1/L0/001",
            filename: "IMG_0001.JPG",
            creationDateUnix: 1_700_000_000
        )
        var staged = false

        let bulkOutcome = PhotoKitObserver.persistDiscoveredAsset(
            asset,
            bulk: [asset.localIdentifier: "COMPLETED"],
            single: { _ in XCTFail("Bulk status should suffice"); return nil },
            stage: { _ in staged = true; return .staged }
        )
        XCTAssertEqual(bulkOutcome, .alreadyDecided)
        XCTAssertFalse(staged)

        let singleOutcome = PhotoKitObserver.persistDiscoveredAsset(
            asset,
            bulk: nil,
            single: { id in id == asset.localIdentifier ? "COMPLETED" : "NOT_ENQUEUED" },
            stage: { _ in staged = true; return .staged }
        )
        XCTAssertEqual(singleOutcome, .alreadyDecided)
        XCTAssertFalse(staged)

        let newOutcome = PhotoKitObserver.persistDiscoveredAsset(
            asset,
            bulk: [:],
            single: { _ in nil },
            stage: { _ in staged = true; return .staged }
        )
        XCTAssertEqual(newOutcome, .persisted)
        XCTAssertTrue(staged)
    }
}

/// Written and read on the observer's scanQueue only.
private final class RetryOrder: @unchecked Sendable {
    var ids = [String]()
}
