import XCTest
@testable import BranchDAM

final class CameraRollBackfillTests: XCTestCase {

    private var engine: FakePendingImportEngine!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var store: BackfillJobStore!
    private var directory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        engine = FakePendingImportEngine()
        suiteName = "CameraRollBackfillTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        store = BackfillJobStore(defaults: defaults)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Helpers

    private struct FakeSource: BackfillAssetSource, BackfillAssetList {
        let all: [DiscoveredAsset]
        var requested: RequestedDates? = nil
        var count: Int { all.count }
        func assets(from: Date?) -> BackfillAssetList? {
            requested?.append(from)
            return self
        }
        func assets(in range: Range<Int>) -> [DiscoveredAsset] { Array(all[range]) }
    }

    private func asset(_ n: Int, isVideo: Bool = false, isLivePhoto: Bool = false) -> DiscoveredAsset {
        let prefix = isVideo ? "V" : "A"
        return DiscoveredAsset(
            localIdentifier: "\(prefix)\(n)",
            filename: "IMG_\(prefix)\(n).\(isVideo ? "MOV" : "HEIC")",
            creationDateUnix: Int64(1_000 + n),
            isVideo: isVideo,
            isLivePhoto: isLivePhoto,
            creationDate: Date(timeIntervalSince1970: TimeInterval(1_000 + n))
        )
    }

    private func makeBackfill(
        _ assets: [DiscoveredAsset],
        requested: RequestedDates? = nil,
        stager: FakeAssetStager = FakeAssetStager(),
        limits: BackfillLimits = BackfillLimits(),
        freeSpace: Int64 = 100 * 1024 * 1024 * 1024,
        isNetworkAllowed: @escaping @Sendable () -> Bool = { true },
        isOffline: Bool = false,
        sync: @escaping @Sendable () -> Void = {}
    ) -> CameraRollBackfill {
        CameraRollBackfill(
            store: store,
            engine: engine,
            notifier: AppleCameraRollImportNotifier(
                engine: engine,
                stager: stager,
                budget: .open(),
                approvals: .ephemeral(),
                afterImport: { _, _ in },
                linkPairedVideo: { _, _, _, _ in }
            ),
            source: FakeSource(all: assets, requested: requested),
            stagingDirectory: directory,
            limits: limits,
            freeSpace: { freeSpace },
            isNetworkAllowed: isNetworkAllowed,
            isOffline: { isOffline },
            prepareEngine: {},
            sync: { _, done in
                sync()
                done()
            },
            cancelSync: {},
            detectLineage: { _ in },
            // Not the default utility priority: a freshly booted CI simulator
            // can leave it unscheduled for longer than the wait (#394).
            passPriority: .userInitiated
        )
    }

    /// Runs the current job until it completes or stops to wait.
    private func run(_ backfill: CameraRollBackfill) {
        let done = expectation(description: "backfill pass ended")
        _ = backfill.continueInBackground { done.fulfill() }
        if !waitForRunningTime(for: [done], timeout: 60) {
            // Best effort: asks the abandoned pass to stop. A pass parked in
            // an import or a drain won't notice before tearDown.
            backfill.cancel()
        }
    }

    private var enqueuedIDs: [String] { engine.enqueued.map(\.localID) }

    private func stagedFiles() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    // MARK: - Enumeration and resume

    func testProcessesMoreThan500ImagesAndVideos() {
        let assets = (0..<501).map { asset($0) } + (0..<501).map { asset($0, isVideo: true) }
        let backfill = makeBackfill(assets)
        store.start(from: nil)
        run(backfill)

        XCTAssertEqual(Set(enqueuedIDs).count, 1002)
        XCTAssertEqual(enqueuedIDs.count, 1002)
        XCTAssertEqual(store.state, .completed)
        XCTAssertEqual(store.processed, 1002)
        XCTAssertEqual(store.total, 1002)
        XCTAssertEqual(store.failedCount, 0)
    }

    func testRestartedJobStagesNothingAlreadyQueuedAndASecondRunQueuesNothing() {
        let assets = [asset(1), asset(2, isLivePhoto: true), asset(3)]
        // A1 is queued; the Live Photo's still is, its motion track is not.
        engine.statusOverrides = ["A1": "COMPLETED", "A2": "PENDING"]
        let stager = FakeAssetStager(livePhotos: ["A2"])
        let backfill = makeBackfill(assets, stager: stager)

        store.start(from: nil)
        run(backfill)
        XCTAssertEqual(enqueuedIDs, ["A2/pairedVideo", "A3"])

        store.start(from: nil)
        run(backfill)
        XCTAssertEqual(enqueuedIDs, ["A2/pairedVideo", "A3"])
        XCTAssertEqual(store.state, .completed)
    }

    func testTheFromDateReachesTheSourceAndSurvivesARestart() {
        let from = Date(timeIntervalSince1970: 1_500)
        let requested = RequestedDates()
        store.start(from: from)
        run(makeBackfill([asset(1)], requested: requested, isNetworkAllowed: { false }))
        XCTAssertEqual(store.state, .running)

        // A relaunch reads the job back from the defaults.
        store = BackfillJobStore(defaults: defaults)
        run(makeBackfill([asset(1)], requested: requested))
        XCTAssertEqual(requested.values, [from, from])

        // No date means the whole library.
        store.start(from: nil)
        run(makeBackfill([asset(1)], requested: requested))
        XCTAssertEqual(requested.values, [from, from, nil])
    }

    func testStartCoveringNeverNarrowsARunningJob() {
        let early = Date(timeIntervalSince1970: 1_000)
        let late = Date(timeIntervalSince1970: 2_000)
        let backfill = makeBackfill([asset(1)], isNetworkAllowed: { false })

        backfill.startCovering(from: late)
        XCTAssertEqual(store.runningJob()?.from, late)
        let first = store.runningJob()?.id

        backfill.startCovering(from: early)
        XCTAssertEqual(store.runningJob()?.from, early)
        XCTAssertNotEqual(store.runningJob()?.id, first, "the library is listed again")

        backfill.startCovering(from: late)
        XCTAssertEqual(store.runningJob()?.from, early)

        backfill.startCovering(from: nil)
        backfill.startCovering(from: late)
        XCTAssertEqual(store.state, .running)
        XCTAssertNil(store.runningJob()?.from)
        run(backfill)
    }

    func testUnreadableStatusesPauseTheJob() {
        engine.failStatusReads = true
        store.start(from: nil)
        run(makeBackfill([asset(1)]))

        XCTAssertEqual(enqueuedIDs, [])
        XCTAssertEqual(store.state, .running)
        XCTAssertEqual(store.waitReason, .engineUnavailable)
    }

    func testSuppressedAssetsAreSkipped() {
        engine.suppressPendingImport(localID: "A1")
        store.start(from: nil)
        run(makeBackfill([asset(1), asset(2)]))

        XCTAssertEqual(enqueuedIDs, ["A2"])
        XCTAssertEqual(store.state, .completed)
    }

    func testFailedAssetsAreCountedAndNotRetriedWithinTheJob() {
        let assets = [asset(1), asset(2)]
        let flag = Flag()
        // The network drops after the second asset's page, so the job waits.
        var limits = BackfillLimits()
        limits.pageSize = 2
        let engine = self.engine!
        let backfill = makeBackfill(
            assets + [asset(3)],
            stager: FakeAssetStager(failing: ["A1"]),
            limits: limits,
            isNetworkAllowed: { flag.value || !engine.enqueued.contains { $0.localID == "A2" } }
        )
        store.start(from: nil)
        run(backfill)
        XCTAssertEqual(store.waitReason, .mobileData)
        XCTAssertEqual(store.failedCount, 1)

        // The upload of A2 failed meanwhile; resuming queues it no more.
        engine.statusOverrides["A2"] = "FAILED"
        flag.value = true
        run(backfill)

        XCTAssertEqual(enqueuedIDs, ["A2", "A3"])
        XCTAssertEqual(store.failedCount, 2)
        XCTAssertEqual(store.state, .completed)
    }

    func testACopyThatFailsOfflineIsNotCountedAsFailed() {
        store.start(from: nil)
        run(makeBackfill([asset(1), asset(2)], stager: FakeAssetStager(failing: ["A1"]), isOffline: true))

        XCTAssertEqual(enqueuedIDs, [])
        XCTAssertEqual(store.failedCount, 0)
        XCTAssertEqual(store.state, .running)
        XCTAssertEqual(store.waitReason, .offline)
    }

    func testCancelledJobStopsAndStaysCancelled() {
        let store = self.store!
        var limits = BackfillLimits()
        limits.pageSize = 1
        let backfill = makeBackfill([asset(1), asset(2)], limits: limits, sync: { store.cancel() })
        store.start(from: nil)
        run(backfill)

        XCTAssertEqual(enqueuedIDs, ["A1"])
        XCTAssertEqual(store.state, .cancelled)
        run(backfill)
        XCTAssertEqual(enqueuedIDs, ["A1"])
    }

    // MARK: - Backpressure

    func testStagingStopsAtTheLimitAndContinuesAfterCompletedCopiesAreReaped() {
        var limits = BackfillLimits()
        limits.stagedCopies = 3
        let uploads = Flag()
        let engine = self.engine!
        let backfill = makeBackfill(
            (1...8).map { asset($0) },
            stager: FakeAssetStager(directory: directory),
            limits: limits,
            sync: { if uploads.value { engine.completeUploads() } }
        )
        store.start(from: nil)
        run(backfill)

        XCTAssertEqual(enqueuedIDs, ["A1", "A2", "A3"])
        XCTAssertEqual(stagedFiles().count, 3)
        XCTAssertEqual(store.state, .running)
        XCTAssertEqual(store.waitReason, .uploads)

        uploads.value = true
        run(backfill)

        XCTAssertEqual(enqueuedIDs, (1...8).map { "A\($0)" })
        XCTAssertLessThanOrEqual(stagedFiles().count, 3)
        XCTAssertEqual(store.state, .completed)
    }

    func testStagingStopsAtTheByteLimit() {
        var limits = BackfillLimits()
        limits.stagedBytes = 150
        let backfill = makeBackfill(
            (1...4).map { asset($0) },
            stager: FakeAssetStager(directory: directory, fileBytes: 100),
            limits: limits
        )
        store.start(from: nil)
        run(backfill)

        XCTAssertEqual(enqueuedIDs, ["A1", "A2"])
        XCTAssertEqual(store.waitReason, .uploads)
    }

    func testFailedUploadsInTheWayAreNamedAsTheReason() {
        var limits = BackfillLimits()
        limits.stagedCopies = 1
        let engine = self.engine!
        let backfill = makeBackfill(
            [asset(1), asset(2)],
            stager: FakeAssetStager(directory: directory),
            limits: limits,
            sync: {
                for row in engine.enqueued {
                    engine.statusOverrides[row.localID] = "FAILED"
                    engine.statusOverrides[row.localPath] = "FAILED"
                }
            }
        )
        store.start(from: nil)
        run(backfill)

        XCTAssertEqual(enqueuedIDs, ["A1"])
        XCTAssertEqual(stagedFiles().count, 1)
        XCTAssertEqual(store.waitReason, .failedUploads)
    }

    func testLowFreeSpaceStagesNothing() {
        store.start(from: nil)
        run(makeBackfill([asset(1)], freeSpace: BackfillLimits.minFreeBytes - 1))

        XCTAssertEqual(enqueuedIDs, [])
        XCTAssertEqual(store.waitReason, .lowSpace)
    }

    // MARK: - Mobile data

    func testNothingIsStagedOnDisallowedMobileData() {
        let key = BackgroundSyncManager.keySyncOnMobileData
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(false, forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }

        let backfill = makeBackfill(
            [asset(1)],
            stager: FakeAssetStager(directory: directory),
            isNetworkAllowed: { BackgroundSyncManager.shared.shouldAllowImmediateSync(isOnCellular: true) }
        )
        store.start(from: nil)
        run(backfill)

        XCTAssertEqual(enqueuedIDs, [])
        XCTAssertEqual(stagedFiles(), [])
        XCTAssertEqual(store.waitReason, .mobileData)
    }

    // MARK: - Staged copy cleanup

    func testSweepRemovesOnlyUploadedCopies() {
        let names = ["completed", "offloaded", "pending", "inProgress", "failed", "unknown", "copy.part"]
        var statuses = [String: String]()
        for name in names {
            let path = directory.appendingPathComponent(name).path
            FileManager.default.createFile(atPath: path, contents: Data(count: 1))
            statuses[path] = [
                "completed": "COMPLETED", "offloaded": "OFFLOADED", "pending": "PENDING",
                "inProgress": "IN_PROGRESS", "failed": "FAILED", "copy.part": "COMPLETED",
            ][name]
        }

        XCTAssertEqual(PhotoKitObserver.sweepUploadedCopies(directory: directory, statuses: nil), 0)
        XCTAssertEqual(stagedFiles(), names.sorted())

        XCTAssertEqual(PhotoKitObserver.sweepUploadedCopies(directory: directory, statuses: statuses), 2)
        XCTAssertEqual(stagedFiles(), ["copy.part", "failed", "inProgress", "pending", "unknown"])
    }

    func testOnlyTheDeduplicatedCopyJustStagedIsDeleted() {
        let other = directory.appendingPathComponent("someoneElses.heic").path
        FileManager.default.createFile(atPath: other, contents: Data(count: 1))
        engine.deduplicated = ["A1"]
        store.start(from: nil)
        run(makeBackfill([asset(1), asset(2)], stager: FakeAssetStager(directory: directory)))

        XCTAssertEqual(stagedFiles(), ["A2_IMG_A2.HEIC", "someoneElses.heic"])
    }

    // MARK: - Background task

    func testBackgroundSyncContinuesTheBackfillBeforeCompleting() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedBackfill = manager.continueBackfill
        let savedSchedule = manager.schedule
        let savedScan = manager.scanCameraRoll
        // The real scan reads the photo library.
        manager.scanCameraRoll = { $0() }
        defer {
            manager.scanCameraRoll = savedScan
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.continueBackfill = savedBackfill
            manager.schedule = savedSchedule
        }
        manager.runSyncBatch = { _, _ in .success(uploaded: 0, eventsSent: 0) }
        manager.afterBatchSweep = {}
        manager.schedule = {}
        let finishBackfill = Box()
        let started = expectation(description: "backfill continued")
        manager.continueBackfill = { completion in
            finishBackfill.value = completion
            started.fulfill()
            return {}
        }
        let completed = Flag()
        let done = expectation(description: "task completed")
        manager.runBackgroundSync(
            isOnCellular: false,
            // Not the default background QoS: a loaded CI simulator can
            // leave that queue unscheduled for longer than the wait.
            queue: .global(qos: .userInitiated),
            complete: { _ in
                completed.value = true
                done.fulfill()
            },
            cancel: {}
        )
        waitForRunningTime(for: [started], timeout: 15)
        XCTAssertFalse(completed.value)

        finishBackfill.value?()
        waitForRunningTime(for: [done], timeout: 15)
    }

    func testBackgroundExpiryStopsTheBackfill() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedBackfill = manager.continueBackfill
        let savedSchedule = manager.schedule
        let savedScan = manager.scanCameraRoll
        // The real scan reads the photo library.
        manager.scanCameraRoll = { $0() }
        defer {
            manager.scanCameraRoll = savedScan
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.continueBackfill = savedBackfill
            manager.schedule = savedSchedule
        }
        manager.runSyncBatch = { _, _ in .success(uploaded: 0, eventsSent: 0) }
        manager.afterBatchSweep = {}
        manager.schedule = {}
        let stopped = expectation(description: "backfill stopped")
        let started = expectation(description: "backfill continued")
        manager.continueBackfill = { _ in
            started.fulfill()
            return { stopped.fulfill() }
        }
        let expire = manager.runBackgroundSync(
            isOnCellular: false,
            queue: .global(qos: .userInitiated),
            complete: { _ in },
            cancel: {}
        )
        waitForRunningTime(for: [started], timeout: 15)

        expire()
        waitForRunningTime(for: [stopped], timeout: 15)
    }
}

private final class RequestedDates: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Date?] = []
    var values: [Date?] { lock.lock(); defer { lock.unlock() }; return stored }
    func append(_ date: Date?) { lock.lock(); stored.append(date); lock.unlock() }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (@Sendable () -> Void)?
    var value: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}
