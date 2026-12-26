import XCTest
import os
@testable import BranchDAM

/// The budget every camera-roll import shares, and the card's space check.
final class ImportBudgetTests: XCTestCase {

    private var engine: FakePendingImportEngine!
    private var directory: URL!
    private var approvals: ImportApprovals!
    private let free = OSAllocatedUnfairLock<Int64?>(initialState: .max)
    private let network = OSAllocatedUnfairLock<Bool>(initialState: true)

    override func setUp() {
        super.setUp()
        engine = FakePendingImportEngine()
        approvals = .ephemeral()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private let syncs = OSAllocatedUnfairLock<Int>(initialState: 0)

    private func makeNotifier(stagedCopies: Int = 20, stagingDirectory: URL? = nil) -> AppleCameraRollImportNotifier {
        var limits = BackfillLimits()
        limits.stagedCopies = stagedCopies
        let budget = ImportBudget(
            stagingDirectory: stagingDirectory ?? directory, limits: limits,
            freeSpace: { [free] in free.withLock { $0 } },
            isNetworkAllowed: { [network] in network.withLock { $0 } },
            isOffline: { false }
        )
        return AppleCameraRollImportNotifier(
            engine: engine, stager: FileStager(directory: directory),
            budget: budget, approvals: approvals, afterImport: { _, _ in },
            syncStaged: { [syncs] in syncs.withLock { $0 += 1 } },
            drain: { [engine = engine!, directory = directory!] done in
                engine.completeUploads()
                PhotoKitObserver.sweepUploadedCopies(directory: directory, statuses: engine.allMediaStatuses())
                done(true)
            },
            cancelDrain: {}
        )
    }

    private func items(_ count: Int) -> [PendingImportItem] {
        (1...count).map {
            PendingImportItem(localId: "A\($0)", filename: "IMG_\($0).HEIC", capturedAtUnix: Int64($0), createdAtUnix: 0)
        }
    }

    private func resume(_ notifier: AppleCameraRollImportNotifier) {
        waitForRunningTime("resume") { complete in
            notifier.resumeDeferred()
            notifier.whenAutoImportIdle { complete() }
        }
    }

    func testMobileDataKeepsAGallerySelectionPendingAndResumeImportsIt() async {
        network.withLock { $0 = false }
        let notifier = makeNotifier()

        let outcome = await notifier.importAssets(items(3))

        XCTAssertEqual(outcome, ImportOutcome(queued: 0, waiting: 3, waitReason: .mobileData))
        XCTAssertTrue(engine.enqueued.isEmpty)
        XCTAssertEqual(engine.listPendingImports()?.count, 3, "the selection must be persisted")
        XCTAssertEqual(notifier.waitingImportCount(), 3)
        XCTAssertTrue(notifier.getPendingAssets().isEmpty, "they are not awaiting a decision")

        network.withLock { $0 = true }
        resume(notifier)

        XCTAssertEqual(engine.enqueued.map(\.localID).sorted(), ["A1", "A2", "A3"])
        XCTAssertEqual(engine.listPendingImports(), [])
        XCTAssertTrue(approvals.ids.isEmpty)
    }

    func testLowOrUnknownFreeSpaceStagesNothing() async {
        for space in [BackfillLimits.minFreeBytes - 1, nil] as [Int64?] {
            free.withLock { $0 = space }
            let outcome = await makeNotifier().importAssets(items(2))
            XCTAssertEqual(outcome, ImportOutcome(queued: 0, waiting: 2, waitReason: .lowSpace))
        }
        XCTAssertTrue(engine.enqueued.isEmpty)
    }

    func testStagedCopyLimitLeavesTheRestUntilUploadsFinish() async {
        let notifier = makeNotifier(stagedCopies: 2)

        let outcome = await notifier.importAssets(items(5))

        XCTAssertEqual(outcome, ImportOutcome(queued: 2, waiting: 3, waitReason: .uploads))
        XCTAssertEqual(notifier.waitingImportCount(), 3)

        engine.completeUploads()
        PhotoKitObserver.sweepUploadedCopies(directory: directory, statuses: engine.allMediaStatuses())
        resume(notifier)

        XCTAssertEqual(engine.enqueued.count, 4)
        XCTAssertEqual(notifier.waitingImportCount(), 1)
    }

    func testFailedCopiesDoNotBlockLaterImports() async {
        let notifier = makeNotifier(stagedCopies: 2)
        _ = await notifier.importAssets(items(2))
        for row in engine.enqueued {
            engine.statusOverrides[row.localPath] = "FAILED"
        }

        let outcome = await notifier.importAssets([items(3)[2]])

        XCTAssertEqual(outcome, ImportOutcome(queued: 1))
    }

    /// Upload rows keep the staged path of the container they were written in.
    func testStagedCopiesKeyedByAnOldContainerPathCountOnlyWhilePending() async throws {
        let staging = directory.appendingPathComponent(PhotoKitObserver.stagedMediaDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.createFile(
            atPath: staging.appendingPathComponent("old.heic").path, contents: Data(count: 16)))
        let oldPath = "/old-container/\(PhotoKitObserver.stagedMediaDirectoryName)/old.heic"
        let notifier = makeNotifier(stagedCopies: 1, stagingDirectory: staging)

        engine.statusOverrides[oldPath] = "PENDING"
        let blocked = await notifier.importAssets(items(1))
        XCTAssertEqual(blocked, ImportOutcome(queued: 0, waiting: 1, waitReason: .uploads))

        engine.statusOverrides[oldPath] = "FAILED"
        let afterFailure = await notifier.importAssets(items(1))
        XCTAssertEqual(afterFailure, ImportOutcome(queued: 1))
    }

    func testAPassBlockedOnStagedCopiesStartsASync() async {
        let notifier = makeNotifier(stagedCopies: 2)
        _ = await notifier.importAssets(items(3))
        XCTAssertEqual(syncs.withLock { $0 }, 0, "the gallery syncs for itself")

        resume(notifier)

        XCTAssertEqual(syncs.withLock { $0 }, 1)
    }

    func testTheBackgroundTaskImportsAndDrainsUntilNothingWaits() async {
        let notifier = makeNotifier(stagedCopies: 2)
        _ = await notifier.importAssets(items(7))

        waitForRunningTime("background") { complete in
            _ = notifier.continueInBackground { complete() }
        }

        XCTAssertEqual(engine.enqueued.count, 7)
        XCTAssertEqual(notifier.waitingImportCount(), 0)
    }

    func testSkipNeverDropsWhatWaitsForTheBudget() async {
        network.withLock { $0 = false }
        let notifier = makeNotifier()
        _ = await notifier.importAssets(items(1))
        _ = engine.stagePendingImport(PendingImportItem(localId: "B1", filename: "b.heic", capturedAtUnix: 9, createdAtUnix: 0))

        waitForRunningTime("skip") { complete in
            notifier.handleAction(.skip) { _ in complete() }
        }

        XCTAssertEqual(engine.listPendingImports()?.map(\.localId), ["A1"])
        XCTAssertTrue(engine.isImportSuppressed(localID: "B1"))
    }

    func testStagedCopiesStillCountWhenStatusesAreUnreadable() async {
        engine.failStatusReads = true
        let notifier = makeNotifier(stagedCopies: 2)

        let outcome = await notifier.importAssets(items(5))

        XCTAssertEqual(outcome, ImportOutcome(queued: 2, waiting: 3, waitReason: .uploads))
    }

    func testAFailedCompanionKeepsTheApprovalAndIsRetried() async {
        var stager = FakeAssetStager(directory: directory)
        stager.livePhotos = ["A1"]
        stager.failingVideos = ["A1"]
        let notifier = AppleCameraRollImportNotifier(
            engine: engine, stager: stager, budget: .open(), approvals: approvals,
            afterImport: { _, _ in }, linkPairedVideo: { _, _, _, _ in }, syncStaged: {}
        )

        let outcome = await notifier.importAssets(items(1))

        XCTAssertEqual(outcome, ImportOutcome(queued: 1))
        XCTAssertEqual(approvals.ids, ["A1"])
        XCTAssertTrue(notifier.getPendingAssets().isEmpty, "it is not awaiting a decision again")
    }

    func testImportingOneAssetToTheEndForgetsItsApproval() async {
        approvals.approve(["A1"], forced: ["A1"])

        let result = await makeNotifier().importAsset(items(1)[0])

        XCTAssertEqual(result, .queued)
        XCTAssertTrue(approvals.ids.isEmpty)
        XCTAssertTrue(approvals.forcedIDs.isEmpty)
    }

    func testExpiryBeforeTheDrainExistsStillCancelsIt() {
        let stop = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let stored = DispatchSemaphore(value: 0)
        let session = OSAllocatedUnfairLock(initialState: (exists: false, cancelled: false))
        let drained = expectation(description: "drain called")
        let notifier = AppleCameraRollImportNotifier(
            engine: engine, stager: FileStager(directory: directory), budget: .open(), approvals: approvals,
            afterImport: { _, _ in }, syncStaged: {},
            drain: { _ in
                stored.wait()
                stop.withLock { $0 }?()
                session.withLock { $0.exists = true }
                drained.fulfill()
            },
            cancelDrain: { session.withLock { if $0.exists { $0.cancelled = true } } }
        )
        approvals.approve(["A1"])
        _ = engine.stagePendingImport(items(1)[0])

        let stopper = notifier.continueInBackground {}
        stop.withLock { $0 = stopper }
        stored.signal()
        waitForRunningTime(for: [drained], timeout: 15)
        // Runs on the notifier's queue after what called the drain.
        waitForRunningTime("idle") { complete in
            notifier.whenAutoImportIdle { complete() }
        }

        XCTAssertTrue(session.withLock { $0.cancelled })
    }

    /// With auto-import off, an asset the user has not decided on stays put.
    func testResumeWithAutoImportOffLeavesUndecidedAssets() {
        UserDefaults.standard.removeObject(forKey: BranchDamKeys.autoImportCameraRoll.rawValue)
        _ = engine.stagePendingImport(items(1)[0])

        resume(makeNotifier())

        XCTAssertTrue(engine.enqueued.isEmpty)
    }

    func testAForcedReuploadIsRememberedWhileItWaits() async {
        network.withLock { $0 = false }
        engine.statusOverrides["A1"] = "COMPLETED"
        let notifier = makeNotifier()
        _ = await notifier.importAssets(items(1), forceReupload: ["A1"])
        XCTAssertEqual(approvals.forcedIDs, ["A1"])

        network.withLock { $0 = true }
        resume(notifier)

        XCTAssertEqual(engine.enqueued.map(\.localID), ["A1"])
        XCTAssertTrue(approvals.forcedIDs.isEmpty)
    }

    @MainActor func testCardImportIsRefusedWhenTheCardDoesNotFit() throws {
        let card = directory.appendingPathComponent("card/DCIM", isDirectory: true)
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 2048).write(to: card.appendingPathComponent("IMG_0001.CR3"))
        let scan = AppleOtgCardScanner.scanDirectory(at: card, deviceLabel: "card")
        let store = FakeOtgSessionStore()
        let cardEngine = FakeOtgEngine()
        let root = directory.appendingPathComponent("otg_staging", isDirectory: true)
        let manager = AppleOtgIngestManager(
            engine: cardEngine, stagingRoot: root, sessionStore: store,
            backgroundTask: FakeOtgHost().backgroundTask, triggerSync: {},
            freeSpace: { BackfillLimits.minFreeBytes + 2047 }
        )

        manager.confirmImport(scanResult: scan)

        guard case .error = manager.state else { return XCTFail("expected an error, got \(manager.state)") }
        XCTAssertTrue(cardEngine.enqueuedPaths.isEmpty)
        XCTAssertTrue(store.saved.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}

/// Writes a small real file per asset, so the budget sees the staged copies.
private struct FileStager: AssetStager {
    let directory: URL

    func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void) {
        let url = directory.appendingPathComponent("\(localIdentifier)_\(filename)")
        try? Data([1]).write(to: url)
        completion(url.path)
    }
}
