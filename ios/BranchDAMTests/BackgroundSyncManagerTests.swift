import XCTest
@testable import BranchDAM

final class BackgroundSyncManagerTests: XCTestCase {

    /// The `syncOnMobileData` value stored before the test, restored in
    /// tearDown so no test leaks the shared singleton's preference into
    /// the next one (or into the test host's defaults).
    private var savedSyncOnMobileData: Any?
    private var savedScanCameraRoll: (@Sendable (@escaping @Sendable () -> Void) -> Void)?

    override func setUp() {
        super.setUp()
        savedSyncOnMobileData = UserDefaults.standard.object(forKey: BackgroundSyncManager.keySyncOnMobileData)
        UserDefaults.standard.removeObject(forKey: BackgroundSyncManager.keySyncOnMobileData)
        // The real scan reads the photo library; these tests finish it at once.
        savedScanCameraRoll = BackgroundSyncManager.shared.scanCameraRoll
        BackgroundSyncManager.shared.scanCameraRoll = { $0() }
    }

    override func tearDown() {
        if let savedScanCameraRoll {
            BackgroundSyncManager.shared.scanCameraRoll = savedScanCameraRoll
        }
        if let saved = savedSyncOnMobileData {
            UserDefaults.standard.set(saved, forKey: BackgroundSyncManager.keySyncOnMobileData)
        } else {
            UserDefaults.standard.removeObject(forKey: BackgroundSyncManager.keySyncOnMobileData)
        }
        super.tearDown()
    }

    func testSyncTaskIdConstant() {
        XCTAssertEqual(BackgroundSyncManager.syncTaskId, "com.branchdam.mobile.sync")
        XCTAssertEqual(BackgroundSyncManager.keySyncOnMobileData, "branchdam_sync_on_mobile_data")
    }

    func testSyncOnMobileDataPreferencePersistence() {
        let manager = BackgroundSyncManager.shared
        XCTAssertFalse(manager.syncOnMobileData)

        manager.syncOnMobileData = true
        XCTAssertTrue(manager.syncOnMobileData)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: BackgroundSyncManager.keySyncOnMobileData))

        manager.syncOnMobileData = false
        XCTAssertFalse(manager.syncOnMobileData)
    }

    func testShouldAllowImmediateSyncConstraints() {
        let manager = BackgroundSyncManager.shared

        // When syncOnMobileData = false (default)
        manager.syncOnMobileData = false
        XCTAssertTrue(manager.shouldAllowImmediateSync(isOnCellular: false)) // Wi-Fi permitted
        XCTAssertFalse(manager.shouldAllowImmediateSync(isOnCellular: true))  // Cellular blocked

        // When syncOnMobileData = true (opted in)
        manager.syncOnMobileData = true
        XCTAssertTrue(manager.shouldAllowImmediateSync(isOnCellular: false)) // Wi-Fi permitted
        XCTAssertTrue(manager.shouldAllowImmediateSync(isOnCellular: true))  // Cellular permitted
    }

    func testTriggerImmediateSyncBlockedOnCellularWhenDisabled() {
        let manager = BackgroundSyncManager.shared
        manager.syncOnMobileData = false

        let expectation = expectation(description: "Sync skipped on cellular")
        manager.triggerImmediateSync(isOnCellular: true) { allowed in
            XCTAssertFalse(allowed)
            expectation.fulfill()
        }

        waitForRunningTime(for: [expectation], timeout: 15.0)
    }

    // MARK: - Measured network path (NWPathMonitor)

    func testMobileDataDecision() {
        XCTAssertFalse(BackgroundSyncManager.isMobileData(isExpensive: false, usesCellular: false), "Wi-Fi / Ethernet")
        XCTAssertTrue(BackgroundSyncManager.isMobileData(isExpensive: false, usesCellular: true), "cellular")
        XCTAssertTrue(BackgroundSyncManager.isMobileData(isExpensive: true, usesCellular: false), "hotspot from a phone")
        XCTAssertTrue(BackgroundSyncManager.isMobileData(isExpensive: true, usesCellular: true))
    }

    func testTelemetryNetworkType() {
        XCTAssertEqual(BackgroundSyncManager.telemetryNetworkType(offline: true, mobileData: true), "none")
        XCTAssertEqual(BackgroundSyncManager.telemetryNetworkType(offline: false, mobileData: true), "cellular")
        XCTAssertEqual(BackgroundSyncManager.telemetryNetworkType(offline: false, mobileData: false), "wifi")
    }

    func testCellularGateCombinesMeasuredPathAndSetting() {
        let manager = BackgroundSyncManager.shared
        let onCellular = BackgroundSyncManager.isMobileData(isExpensive: true, usesCellular: true)

        manager.syncOnMobileData = false
        XCTAssertFalse(manager.shouldAllowImmediateSync(isOnCellular: onCellular))
        manager.syncOnMobileData = true
        XCTAssertTrue(manager.shouldAllowImmediateSync(isOnCellular: onCellular))
    }

    func testMeasuredPathIsReadable() {
        // The simulator's path depends on the host; the property must
        // just be readable without blocking.
        _ = BackgroundSyncManager.shared.isOnCellular
    }

    // MARK: - Post-batch staging sweep (Hermes on #210)

    func testImmediateSyncSweepsStagingAfterTheBatch() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
        }
        let calls = SyncCallRecorder()
        let batchCount = LockedCounter()
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            return batchCount.next() == 1 ? .success(uploaded: 1, eventsSent: 0) : .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = { calls.record("sweep") }
        // Every batch is announced, so the Sync tab re-reads what a
        // handshake inside it told the core.
        let announced = expectation(forNotification: .branchdamSyncBatchFinished, object: nil)
        announced.assertForOverFulfill = false

        let finished = expectation(description: "immediate sync finished")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished, announced], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["batch", "sweep", "batch", "sweep"], "the sweep runs after every batch")
    }

    func testSkippedSyncDoesNotSweep() {
        let manager = BackgroundSyncManager.shared
        manager.syncOnMobileData = false
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
        }
        let calls = SyncCallRecorder()
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = { calls.record("sweep") }

        let skipped = expectation(description: "sync skipped on cellular")
        manager.triggerImmediateSync(isOnCellular: true) { _ in skipped.fulfill() }
        waitForRunningTime(for: [skipped], timeout: 15.0)

        XCTAssertEqual(calls.calls, [])
    }

    // MARK: - AUTH_FAILED outcome recording (#306)

    func testRecordOutcomeSetsAndClearsAuthFailedTimestamp() {
        let suiteName = "BackgroundSyncManagerTests.recordOutcome.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let key = BranchDamKeys.syncAuthFailedAt.rawValue
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)

        BackgroundSyncManager.recordOutcome(.failed(code: CoreErrorCodes.authFailed), defaults: defaults, now: t1)
        XCTAssertEqual(defaults.double(forKey: key), 1_000)

        // Other failures leave the recorded AUTH_FAILED timestamp untouched.
        BackgroundSyncManager.recordOutcome(.failed(code: "NETWORK_ERROR"), defaults: defaults, now: t2)
        XCTAssertEqual(defaults.double(forKey: key), 1_000)
        BackgroundSyncManager.recordOutcome(.failed(code: nil), defaults: defaults, now: t2)
        XCTAssertEqual(defaults.double(forKey: key), 1_000)

        // A later success clears the key.
        BackgroundSyncManager.recordOutcome(.success(uploaded: 0, eventsSent: 0), defaults: defaults, now: t2)
        XCTAssertNil(defaults.object(forKey: key))

        // Non-auth failures when unset do not set the key.
        BackgroundSyncManager.recordOutcome(.failed(code: "NETWORK_ERROR"), defaults: defaults, now: t2)
        XCTAssertNil(defaults.object(forKey: key))
    }

    func testRecordOutcomeAccountDisabledIsNotAnAuthFailure() {
        let suiteName = "BackgroundSyncManagerTests.accountDisabled.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let authKey = BranchDamKeys.syncAuthFailedAt.rawValue
        let disabledKey = BranchDamKeys.syncAccountDisabledAt.rawValue
        let now = Date(timeIntervalSince1970: 1_000)

        BackgroundSyncManager.recordOutcome(.failed(code: CoreErrorCodes.authFailed), defaults: defaults, now: now)
        BackgroundSyncManager.recordOutcome(.failed(code: CoreErrorCodes.accountDisabled), defaults: defaults, now: now)
        XCTAssertEqual(defaults.double(forKey: disabledKey), 1_000)
        XCTAssertNil(defaults.object(forKey: authKey))

        BackgroundSyncManager.recordOutcome(.success(uploaded: 0, eventsSent: 0), defaults: defaults, now: now)
        XCTAssertNil(defaults.object(forKey: disabledKey))
    }

    // MARK: - Last sync time

    func testRecordOutcomeWritesLastSyncTimeOnlyOnSuccess() {
        let suiteName = "BackgroundSyncManagerTests.lastSync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let key = BranchDamKeys.lastSyncTime.rawValue
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)

        BackgroundSyncManager.recordOutcome(.failed(code: "NETWORK_ERROR"), defaults: defaults, now: t1)
        XCTAssertNil(defaults.object(forKey: key))
        BackgroundSyncManager.recordOutcome(.success(uploaded: 0, eventsSent: 0), defaults: defaults, now: t1)
        XCTAssertEqual(defaults.double(forKey: key), 1_000)
        BackgroundSyncManager.recordOutcome(.failed(code: "NETWORK_ERROR"), defaults: defaults, now: t2)
        BackgroundSyncManager.recordOutcome(.failed(code: CoreErrorCodes.authFailed), defaults: defaults, now: t2)
        BackgroundSyncManager.recordOutcome(.failed(code: nil), defaults: defaults, now: t2)
        XCTAssertEqual(defaults.double(forKey: key), 1_000)
        BackgroundSyncManager.recordOutcome(
            .success(uploaded: 1, eventsSent: 0), defaults: defaults, now: t2, recordsSyncTime: false)
        XCTAssertEqual(defaults.double(forKey: key), 1_000)
    }

    func testBackgroundDrainRecordsTheLastSyncTime() {
        let recorded = lastSyncTimeAfterDrain(outcomes: [
            .success(uploaded: 1, eventsSent: 0), .success(uploaded: 0, eventsSent: 0),
        ], background: true)
        XCTAssertNotNil(recorded)
    }

    func testDrainThatEndsWithANetworkErrorRecordsNoSyncTime() {
        XCTAssertNil(lastSyncTimeAfterDrain(outcomes: [.failed(code: "NETWORK_ERROR")]))
        XCTAssertNil(lastSyncTimeAfterDrain(outcomes: [
            .success(uploaded: 1, eventsSent: 0), .failed(code: "NETWORK_ERROR"),
        ]))
    }

    func testCancelledBatchRecordsNoSyncTime() {
        let manager = BackgroundSyncManager.shared
        // The core answers a cancelled batch with success.
        let recorded = lastSyncTimeAfterDrain(
            outcomes: [.success(uploaded: 0, eventsSent: 0)],
            duringBatch: { manager.cancelSync() })
        XCTAssertNil(recorded)
    }

    func testSkippedBatchRecordsNoSyncTimeWhenTheRecheckIsCancelled() {
        let manager = BackgroundSyncManager.shared
        let savedPending = manager.countPendingUploads
        defer { manager.countPendingUploads = savedPending }
        manager.countPendingUploads = { 3 }

        let batches = LockedCounter()
        let recorded = lastSyncTimeAfterDrain(
            outcomes: [.success(uploaded: 0, eventsSent: 0)],
            duringBatch: {
                if batches.next() == 2 { manager.cancelSync() }
            })
        XCTAssertNil(recorded)
    }

    /// Runs one drain that answers its batches with `outcomes` and returns
    /// the last sync time it stored, starting from none.
    private func lastSyncTimeAfterDrain(
        outcomes: [SyncBatchOutcome],
        background: Bool = false,
        duringBatch: @escaping @Sendable () -> Void = {}
    ) -> Any? {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedCancelFlag = manager.setEngineCancelFlag
        let savedBackfill = manager.continueBackfill
        let savedSchedule = manager.schedule
        let key = BranchDamKeys.lastSyncTime.rawValue
        let savedTime = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.setEngineCancelFlag = savedCancelFlag
            manager.continueBackfill = savedBackfill
            manager.schedule = savedSchedule
            if let savedTime {
                UserDefaults.standard.set(savedTime, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let batchCount = LockedCounter()
        manager.runSyncBatch = { _, _ in
            duringBatch()
            return outcomes[min(batchCount.next(), outcomes.count) - 1]
        }
        manager.afterBatchSweep = {}
        manager.setEngineCancelFlag = {}
        manager.continueBackfill = { completion in
            completion()
            return {}
        }
        manager.schedule = {}

        let finished = expectation(description: "drain finished")
        if background {
            // Not the default .background queue: a loaded runner may not
            // schedule it in time, and the drain then stays active and
            // swallows the triggers of later tests.
            manager.runBackgroundSync(
                isOnCellular: false,
                queue: .global(qos: .userInitiated),
                complete: { _ in finished.fulfill() },
                cancel: {})
        } else {
            manager.triggerImmediateSync(isOnCellular: false) { _ in finished.fulfill() }
        }
        waitForRunningTime(for: [finished], timeout: 15.0)
        return UserDefaults.standard.object(forKey: key)
    }

    func testTriggerImmediateSyncAuthFailedStoresSyncAuthFailedAt() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let key = BranchDamKeys.syncAuthFailedAt.rawValue
        let savedAuthFailedAt = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            if let savedAuthFailedAt {
                UserDefaults.standard.set(savedAuthFailedAt, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        manager.runSyncBatch = { _, _ in .failed(code: CoreErrorCodes.authFailed) }
        manager.afterBatchSweep = {}

        let finished = expectation(description: "auth failed sync finished")
        manager.triggerImmediateSync(isOnCellular: false) { success in
            XCTAssertFalse(success)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertGreaterThan(UserDefaults.standard.double(forKey: key), 0)
    }

    // MARK: - Background sync exit paths (#305)

    func testBackgroundSyncExpiryCancelsCompletesFalseAndSchedulesOnce() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        let key = BranchDamKeys.syncAuthFailedAt.rawValue
        let savedAuthFailedAt = UserDefaults.standard.object(forKey: key)
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
            if let savedAuthFailedAt {
                UserDefaults.standard.set(savedAuthFailedAt, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let batchStarted = expectation(description: "batch started")
        let batchSwept = expectation(description: "batch swept")
        let releaseBatch = DispatchSemaphore(value: 0)
        let calls = SyncCallRecorder()

        manager.runSyncBatch = { _, _ in
            batchStarted.fulfill()
            releaseBatch.wait()
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = { batchSwept.fulfill() }
        manager.schedule = { calls.record("schedule") }

        let expire = manager.runBackgroundSync(
            isOnCellular: false,
            queue: .global(qos: .userInitiated),
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        waitForRunningTime(for: [batchStarted], timeout: 15.0)
        expire()

        XCTAssertEqual(calls.calls, ["cancel", "complete(false)", "schedule"])

        releaseBatch.signal()
        waitForRunningTime(for: [batchSwept], timeout: 15.0)
    }

    func testBackgroundSyncExpiryThenBatchCompletionCompletesAndSchedulesOnce() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        let key = BranchDamKeys.syncAuthFailedAt.rawValue
        let savedAuthFailedAt = UserDefaults.standard.object(forKey: key)
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
            if let savedAuthFailedAt {
                UserDefaults.standard.set(savedAuthFailedAt, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let batchStarted = expectation(description: "batch started")
        let batchSwept = expectation(description: "batch swept")
        let releaseBatch = DispatchSemaphore(value: 0)
        let calls = SyncCallRecorder()

        manager.runSyncBatch = { _, _ in
            batchStarted.fulfill()
            releaseBatch.wait()
            return .success(uploaded: 1, eventsSent: 0)
        }
        manager.afterBatchSweep = { batchSwept.fulfill() }
        manager.schedule = { calls.record("schedule") }

        let queue = DispatchQueue(label: "test.backgroundSync.expiryThenCompletion", qos: .userInitiated)
        let expire = manager.runBackgroundSync(
            isOnCellular: false,
            queue: queue,
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        waitForRunningTime(for: [batchStarted], timeout: 15.0)
        expire()
        releaseBatch.signal()
        waitForRunningTime(for: [batchSwept], timeout: 15.0)
        // Drain the serial queue so tracker.completeOnce finishes before asserting.
        queue.sync {}

        XCTAssertEqual(calls.calls, ["cancel", "complete(false)", "schedule"])
    }

    func testBackgroundSyncMobileDataSkipCompletesTrueAndSchedulesOnce() {
        let manager = BackgroundSyncManager.shared
        manager.syncOnMobileData = false
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
        }

        let calls = SyncCallRecorder()
        manager.runSyncBatch = { _, _ in
            XCTFail("batch should not run when skipped on mobile data")
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = {
            XCTFail("sweep should not run when skipped on mobile data")
        }
        manager.schedule = { calls.record("schedule") }

        manager.runBackgroundSync(
            isOnCellular: true,
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        XCTAssertEqual(calls.calls, ["complete(true)", "schedule"])
    }

    func testBackgroundSyncNormalCompletionCompletesTrueAndSchedulesOnce() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        let key = BranchDamKeys.syncAuthFailedAt.rawValue
        let savedAuthFailedAt = UserDefaults.standard.object(forKey: key)
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
            if let savedAuthFailedAt {
                UserDefaults.standard.set(savedAuthFailedAt, forKey: key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
        }

        let scheduled = expectation(description: "background sync scheduled")
        let calls = SyncCallRecorder()
        let batchCount = LockedCounter()
        manager.runSyncBatch = { _, _ in
            batchCount.next() == 1 ? .success(uploaded: 1, eventsSent: 0) : .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = {}
        manager.schedule = {
            calls.record("schedule")
            scheduled.fulfill()
        }

        manager.runBackgroundSync(
            isOnCellular: false,
            queue: .global(qos: .userInitiated),
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        waitForRunningTime(for: [scheduled], timeout: 15.0)
        XCTAssertEqual(calls.calls, ["complete(true)", "schedule"])
    }

    // MARK: - Camera-roll scan before the drain (#613)

    func testBackgroundSyncScansBeforeDraining() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
        }

        let calls = SyncCallRecorder()
        let finishScan = LockedBox<(@Sendable () -> Void)?>(nil)
        let scheduled = expectation(description: "scheduled")
        manager.scanCameraRoll = { done in
            calls.record("scan")
            finishScan.value = done
        }
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = {}
        manager.schedule = {
            calls.record("schedule")
            scheduled.fulfill()
        }

        let queue = DispatchQueue(label: "test.backgroundSync.scanFirst", qos: .userInitiated)
        manager.runBackgroundSync(
            isOnCellular: false,
            queue: queue,
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )
        queue.sync {}
        XCTAssertEqual(calls.calls, ["scan"], "no batch or completion while the scan runs")

        finishScan.value?()
        waitForRunningTime(for: [scheduled], timeout: 15.0)
        XCTAssertEqual(calls.calls, ["scan", "batch", "complete(true)", "schedule"])
    }

    func testBackgroundSyncExpiryDuringScanCompletesOnceAndDoesNotDrain() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSchedule = manager.scheduleWithWorkRemaining
        defer {
            manager.runSyncBatch = savedBatch
            manager.scheduleWithWorkRemaining = savedSchedule
        }

        let calls = SyncCallRecorder()
        let finishScan = LockedBox<(@Sendable () -> Void)?>(nil)
        manager.scanCameraRoll = { finishScan.value = $0 }
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.scheduleWithWorkRemaining = { calls.record("schedule(\($0))") }

        let queue = DispatchQueue(label: "test.backgroundSync.expiryDuringScan", qos: .userInitiated)
        let expire = manager.runBackgroundSync(
            isOnCellular: false,
            queue: queue,
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        expire()
        finishScan.value?()
        queue.sync {}

        XCTAssertEqual(calls.calls, ["complete(false)", "schedule(true)"])
    }

    /// The real auto-import, with its default `afterImport`: a pass that
    /// ends after the expiry starts no drain, and the next one does.
    func testAutoImportEndingAfterExpiryStartsNoDrain() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.scheduleWithWorkRemaining
        let savedBegin = manager.beginBackgroundTask
        let savedEnd = manager.endBackgroundTask
        let savedActive = manager.isAppActive
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.scheduleWithWorkRemaining = savedSchedule
            manager.beginBackgroundTask = savedBegin
            manager.endBackgroundTask = savedEnd
            manager.isAppActive = savedActive
            manager.resetReportedPathForTesting()
        }
        // The import's sync reads the measured path.
        manager.updatePath(isExpensive: false, usesCellular: false)

        let calls = SyncCallRecorder()
        let batchStarted = expectation(description: "batch started")
        manager.isAppActive = { false }
        manager.beginBackgroundTask = { _ in
            calls.record("beginShortTask")
            return UIBackgroundTaskIdentifier(rawValue: 42)
        }
        manager.endBackgroundTask = { _ in }
        manager.afterBatchSweep = {}
        manager.scheduleWithWorkRemaining = { _ in }
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            batchStarted.fulfill()
            return .success(uploaded: 0, eventsSent: 0)
        }

        let engine = FakePendingImportEngine()
        let notifier = AppleCameraRollImportNotifier(engine: engine, stager: ImmediateStager())
        _ = engine.stagePendingImport(PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 1))
        let finishScan = LockedBox<(@Sendable () -> Void)?>(nil)
        manager.scanCameraRoll = { done in
            finishScan.value = {
                notifier.importAllPending()
                notifier.whenAutoImportIdle(done)
            }
        }

        let queue = DispatchQueue(label: "test.backgroundSync.expiryDuringImport", qos: .userInitiated)
        let expire = manager.runBackgroundSync(
            isOnCellular: false,
            queue: queue,
            complete: { _ in },
            cancel: {}
        )
        expire()
        finishScan.value?()
        let idle = expectation(description: "import finished")
        notifier.whenAutoImportIdle { idle.fulfill() }
        waitForRunningTime(for: [idle], timeout: 15.0)

        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["A/L0/001"])
        XCTAssertEqual(calls.calls, [])

        // The hold is over: a later import syncs as before.
        _ = engine.stagePendingImport(PendingImportItem(localId: "B/L0/001", filename: "b.heic", capturedAtUnix: 2, createdAtUnix: 2))
        notifier.importAllPending()
        waitForRunningTime(for: [batchStarted], timeout: 15.0)
    }

    /// The expiry lands while the import's sync is deciding whether to
    /// start: after the app-state read, before the session exists.
    func testExpiryWhileTheImportSyncIsStartingStartsNoDrain() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSchedule = manager.scheduleWithWorkRemaining
        let savedBegin = manager.beginBackgroundTask
        let savedActive = manager.isAppActive
        defer {
            manager.runSyncBatch = savedBatch
            manager.scheduleWithWorkRemaining = savedSchedule
            manager.beginBackgroundTask = savedBegin
            manager.isAppActive = savedActive
            manager.resetReportedPathForTesting()
        }
        manager.updatePath(isExpensive: false, usesCellular: false)

        let calls = SyncCallRecorder()
        let expiry = LockedBox<(@Sendable () -> Void)?>(nil)
        manager.isAppActive = {
            expiry.value?()
            return false
        }
        manager.beginBackgroundTask = { _ in
            calls.record("beginShortTask")
            return .invalid
        }
        manager.scheduleWithWorkRemaining = { _ in }
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            return .success(uploaded: 0, eventsSent: 0)
        }

        let engine = FakePendingImportEngine()
        let notifier = AppleCameraRollImportNotifier(engine: engine, stager: ImmediateStager())
        _ = engine.stagePendingImport(PendingImportItem(localId: "A/L0/001", filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 1))
        let imported = expectation(description: "import finished")
        // Holds the scan back until the handler is in the hook.
        let installed = DispatchSemaphore(value: 0)
        manager.scanCameraRoll = { done in
            DispatchQueue.global().async {
                installed.wait()
                notifier.importAllPending()
                notifier.whenAutoImportIdle {
                    done()
                    imported.fulfill()
                }
            }
        }
        expiry.value = manager.runBackgroundSync(
            isOnCellular: false,
            complete: { success in calls.record("complete(\(success))") },
            cancel: {}
        )
        installed.signal()
        waitForRunningTime(for: [imported], timeout: 15.0)

        XCTAssertEqual(engine.enqueued.map { $0.localID }, ["A/L0/001"])
        XCTAssertEqual(calls.calls, ["complete(false)"])
    }

    /// The scan's auto-import starts a drain under a short `UIApplication`
    /// task; once the processing task has joined it, that task's expiry
    /// must not cancel it.
    func testDrainStartedDuringScanSurvivesShortTaskExpiryOnceJoined() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        let savedBegin = manager.beginBackgroundTask
        let savedEnd = manager.endBackgroundTask
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
            manager.beginBackgroundTask = savedBegin
            manager.endBackgroundTask = savedEnd
        }

        let calls = SyncCallRecorder()
        let batchCount = LockedCounter()
        let batchStarted = expectation(description: "batch started")
        let releaseBatch = DispatchSemaphore(value: 0)
        let shortTaskExpiry = LockedBox<(@Sendable () -> Void)?>(nil)
        let scheduled = expectation(description: "scheduled")

        manager.beginBackgroundTask = { handler in
            shortTaskExpiry.value = handler
            return UIBackgroundTaskIdentifier(rawValue: 42)
        }
        manager.endBackgroundTask = { _ in calls.record("endShortTask") }
        manager.scanCameraRoll = { done in
            manager.triggerImmediateSync(isOnCellular: false)
            done()
        }
        manager.runSyncBatch = { _, _ in
            let n = batchCount.next()
            calls.record("batch(\(n))")
            if n == 1 {
                batchStarted.fulfill()
                releaseBatch.wait()
                return .success(uploaded: 1, eventsSent: 0)
            }
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = {}
        manager.schedule = { scheduled.fulfill() }

        manager.runBackgroundSync(
            isOnCellular: false,
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        waitForRunningTime(for: [batchStarted], timeout: 15.0)
        shortTaskExpiry.value?()
        releaseBatch.signal()
        waitForRunningTime(for: [scheduled], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["batch(1)", "endShortTask", "batch(2)", "complete(true)"])
    }

    // MARK: - Full queue drain (#371)

    func testTriggerImmediateSyncDrains35ItemsOverMultipleBatches() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
        }

        let remaining = LockedInt(35)
        let calls = SyncCallRecorder()
        manager.runSyncBatch = { _, batchSize in
            let sent = remaining.take(upTo: Int(batchSize))
            calls.record("batch(\(sent))")
            return .success(uploaded: Int32(sent), eventsSent: 0)
        }
        manager.afterBatchSweep = { calls.record("sweep") }

        let finished = expectation(description: "35 items drained")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertEqual(
            calls.calls,
            [
                "batch(10)", "sweep",
                "batch(10)", "sweep",
                "batch(10)", "sweep",
                "batch(5)", "sweep",
                "batch(0)", "sweep",
            ]
        )
    }

    func testRunBackgroundSyncDrains35ItemsOverMultipleBatches() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedSchedule = manager.schedule
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.schedule = savedSchedule
        }

        let remaining = LockedInt(35)
        let calls = SyncCallRecorder()
        let scheduled = expectation(description: "background drain scheduled")
        manager.runSyncBatch = { _, batchSize in
            let sent = remaining.take(upTo: Int(batchSize))
            calls.record("batch(\(sent))")
            return .success(uploaded: Int32(sent), eventsSent: 0)
        }
        manager.afterBatchSweep = { calls.record("sweep") }
        manager.schedule = {
            calls.record("schedule")
            scheduled.fulfill()
        }

        manager.runBackgroundSync(
            isOnCellular: false,
            queue: .global(qos: .userInitiated),
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        waitForRunningTime(for: [scheduled], timeout: 15.0)
        XCTAssertEqual(
            calls.calls,
            [
                "batch(10)", "sweep",
                "batch(10)", "sweep",
                "batch(10)", "sweep",
                "batch(5)", "sweep",
                "batch(0)", "sweep",
                "complete(true)", "schedule",
            ]
        )
    }

    func testBackgroundSyncExpiryMidDrainStopsNoFurtherBatchAndSchedulesImmediate() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedScheduleWithWork = manager.scheduleWithWorkRemaining
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.scheduleWithWorkRemaining = savedScheduleWithWork
        }

        let secondBatchStarted = expectation(description: "second batch started")
        let secondBatchSwept = expectation(description: "second batch swept")
        let releaseSecondBatch = DispatchSemaphore(value: 0)
        let batchCount = LockedCounter()
        let calls = SyncCallRecorder()

        manager.runSyncBatch = { _, _ in
            let n = batchCount.next()
            calls.record("batch(\(n))")
            if n == 2 {
                secondBatchStarted.fulfill()
                releaseSecondBatch.wait()
            }
            return .success(uploaded: 10, eventsSent: 0)
        }
        manager.afterBatchSweep = {
            calls.record("sweep")
            if batchCount.current == 2 {
                secondBatchSwept.fulfill()
            }
        }
        manager.scheduleWithWorkRemaining = { workRemains in
            calls.record("schedule(\(workRemains))")
        }

        let queue = DispatchQueue(label: "test.backgroundSync.expiryMidDrain", qos: .userInitiated)
        let expire = manager.runBackgroundSync(
            isOnCellular: false,
            queue: queue,
            complete: { success in calls.record("complete(\(success))") },
            cancel: { calls.record("cancel") }
        )

        waitForRunningTime(for: [secondBatchStarted], timeout: 15.0)
        expire()
        releaseSecondBatch.signal()
        waitForRunningTime(for: [secondBatchSwept], timeout: 15.0)
        queue.sync {}

        XCTAssertEqual(
            calls.calls,
            ["batch(1)", "sweep", "batch(2)", "cancel", "complete(false)", "schedule(true)", "sweep"]
        )
        XCTAssertNil(manager.makeBackgroundSyncRequest(immediate: true).earliestBeginDate)
        XCTAssertNotNil(manager.makeBackgroundSyncRequest(immediate: false).earliestBeginDate)
    }

    func testCancelBetweenBatchesStopsDrainWithoutEngineFlagAndAllowsNextDrain() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedCancel = manager.setEngineCancelFlag
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.setEngineCancelFlag = savedCancel
        }

        let calls = SyncCallRecorder()
        let firstBatchCount = LockedCounter()
        manager.setEngineCancelFlag = { calls.record("engineCancel") }
        manager.runSyncBatch = { _, _ in
            let n = firstBatchCount.next()
            calls.record("drain1.batch(\(n))")
            return .success(uploaded: 1, eventsSent: 0)
        }
        manager.afterBatchSweep = {
            calls.record("drain1.sweep")
            manager.cancelSync()
        }

        let firstFinished = expectation(description: "first drain cancelled between batches")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            firstFinished.fulfill()
        }
        waitForRunningTime(for: [firstFinished], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["drain1.batch(1)", "drain1.sweep"])

        // A drain started afterwards must still upload normally.
        let secondBatchCount = LockedCounter()
        manager.runSyncBatch = { _, _ in
            let n = secondBatchCount.next()
            calls.record("drain2.batch(\(n))")
            return n == 1 ? .success(uploaded: 1, eventsSent: 0) : .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = { calls.record("drain2.sweep") }

        let secondFinished = expectation(description: "second drain uploads")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            secondFinished.fulfill()
        }
        waitForRunningTime(for: [secondFinished], timeout: 15.0)

        XCTAssertEqual(
            calls.calls,
            [
                "drain1.batch(1)", "drain1.sweep",
                "drain2.batch(1)", "drain2.sweep",
                "drain2.batch(2)", "drain2.sweep",
            ]
        )
    }

    func testSwitchToDisallowedMobileDataStopsDrainLoop() {
        let manager = BackgroundSyncManager.shared
        manager.syncOnMobileData = false
        manager.updatePath(isExpensive: false, usesCellular: false)
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedCancel = manager.setEngineCancelFlag
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.setEngineCancelFlag = savedCancel
            manager.updatePath(isExpensive: false, usesCellular: false)
        }

        let calls = SyncCallRecorder()
        let batchCount = LockedCounter()
        manager.setEngineCancelFlag = { calls.record("engineCancel") }
        manager.runSyncBatch = { _, _ in
            let n = batchCount.next()
            calls.record("batch(\(n))")
            return .success(uploaded: 10, eventsSent: 0)
        }
        manager.afterBatchSweep = {
            calls.record("sweep")
            manager.updatePath(isExpensive: true, usesCellular: true)
        }

        let finished = expectation(description: "drain stopped on mobile data")
        manager.triggerImmediateSync(isOnCellular: nil) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["batch(1)", "sweep"])
    }

    func testTwoTriggersRunOneDrainLoopAndCallBothCompletionsOnce() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
        }

        let firstStarted = expectation(description: "first batch started")
        let releaseFirst = DispatchSemaphore(value: 0)
        let batchCount = LockedCounter()
        let calls = SyncCallRecorder()

        manager.runSyncBatch = { _, _ in
            let n = batchCount.next()
            calls.record("batch(\(n))")
            if n == 1 {
                firstStarted.fulfill()
                releaseFirst.wait()
                return .success(uploaded: 1, eventsSent: 0)
            }
            return .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = { calls.record("sweep") }

        let done1 = expectation(description: "trigger 1 completed")
        let done2 = expectation(description: "trigger 2 completed")

        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            calls.record("completion1")
            done1.fulfill()
        }
        waitForRunningTime(for: [firstStarted], timeout: 15.0)

        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            calls.record("completion2")
            done2.fulfill()
        }

        releaseFirst.signal()
        waitForRunningTime(for: [done1, done2], timeout: 15.0)

        XCTAssertEqual(
            calls.calls,
            ["batch(1)", "sweep", "batch(2)", "sweep", "completion1", "completion2"]
        )
    }

    func testContextCanceledContinuesOnlyWhenPendingCountDrops() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedPending = manager.countPendingUploads
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.countPendingUploads = savedPending
            manager.afterBatchSweep = savedSweep
        }

        let pendingSequence = LockedSequence([5, 3, 3, 3])
        let batchCount = LockedCounter()
        let calls = SyncCallRecorder()
        manager.countPendingUploads = { pendingSequence.next() }
        manager.runSyncBatch = { _, _ in
            let n = batchCount.next()
            calls.record("batch(\(n))")
            return .failed(code: CoreErrorCodes.contextCanceled)
        }
        manager.afterBatchSweep = {}

        let finished = expectation(description: "context canceled loop finished")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["batch(1)", "batch(2)"])
    }

    func testLeftoverCancelFlagDoesNotEndTheDrainBeforeTheQueueUploads() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedPending = manager.countPendingUploads
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.countPendingUploads = savedPending
            manager.afterBatchSweep = savedSweep
        }

        let batchCount = LockedCounter()
        let calls = SyncCallRecorder()
        manager.countPendingUploads = { 3 }
        manager.runSyncBatch = { _, _ in
            let n = batchCount.next()
            calls.record("batch(\(n))")
            // Batch 1 is the one the core skipped on a leftover flag.
            return .success(uploaded: n == 2 ? 3 : 0, eventsSent: 0)
        }
        manager.afterBatchSweep = {}

        let finished = expectation(description: "drain uploaded after the skipped batch")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["batch(1)", "batch(2)", "batch(3)"])
    }

    func testForegroundDrainEndsBackgroundTaskOnExpiration() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedBegin = manager.beginBackgroundTask
        let savedEnd = manager.endBackgroundTask
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.beginBackgroundTask = savedBegin
            manager.endBackgroundTask = savedEnd
        }

        let calls = SyncCallRecorder()
        let batchStarted = expectation(description: "batch started")
        let releaseBatch = DispatchSemaphore(value: 0)
        let capturedExpiration = LockedBox<(@Sendable () -> Void)?>(nil)

        manager.beginBackgroundTask = { handler in
            calls.record("begin")
            capturedExpiration.value = handler
            return UIBackgroundTaskIdentifier(rawValue: 42)
        }
        manager.endBackgroundTask = { id in
            calls.record("end(\(id.rawValue))")
        }
        manager.runSyncBatch = { _, _ in
            batchStarted.fulfill()
            releaseBatch.wait()
            return .success(uploaded: 1, eventsSent: 0)
        }
        manager.afterBatchSweep = {}

        let finished = expectation(description: "expired foreground drain finished")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }

        waitForRunningTime(for: [batchStarted], timeout: 15.0)
        capturedExpiration.value?()
        releaseBatch.signal()
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertEqual(calls.calls, ["begin", "end(42)"])
    }

    func testForegroundDrainEndsBackgroundTaskOnNormalExit() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        let savedBegin = manager.beginBackgroundTask
        let savedEnd = manager.endBackgroundTask
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.beginBackgroundTask = savedBegin
            manager.endBackgroundTask = savedEnd
        }

        let calls = SyncCallRecorder()
        let batchCount = LockedCounter()

        manager.beginBackgroundTask = { _ in
            calls.record("begin")
            return UIBackgroundTaskIdentifier(rawValue: 42)
        }
        manager.endBackgroundTask = { id in
            calls.record("end(\(id.rawValue))")
        }
        manager.runSyncBatch = { _, _ in
            batchCount.next() == 1 ? .success(uploaded: 1, eventsSent: 0) : .success(uploaded: 0, eventsSent: 0)
        }
        manager.afterBatchSweep = {}

        let finished = expectation(description: "normal foreground drain finished")
        manager.triggerImmediateSync(isOnCellular: false) { uploaded in
            XCTAssertTrue(uploaded)
            finished.fulfill()
        }

        waitForRunningTime(for: [finished], timeout: 15.0)
        XCTAssertEqual(calls.calls, ["begin", "end(42)"])
    }

    func testDefaultBackgroundTaskSeamsFromBackgroundQueueDoNotDeadlock() {
        let manager = BackgroundSyncManager.shared
        let done = expectation(description: "default background task begin/end from global queue")

        DispatchQueue.global(qos: .userInitiated).async {
            let taskID = manager.beginBackgroundTask {}
            manager.endBackgroundTask(taskID)
            done.fulfill()
        }

        waitForRunningTime(for: [done], timeout: 15.0)
    }

    func testUnreportedNetworkPathFailsClosedUntilPathUpdate() {
        let manager = BackgroundSyncManager.shared
        let savedBatch = manager.runSyncBatch
        let savedSweep = manager.afterBatchSweep
        defer {
            manager.runSyncBatch = savedBatch
            manager.afterBatchSweep = savedSweep
            manager.updatePath(isExpensive: false, usesCellular: false)
        }

        manager.syncOnMobileData = false
        manager.resetReportedPathForTesting()
        XCTAssertTrue(manager.isOnCellular)

        let calls = SyncCallRecorder()
        manager.runSyncBatch = { _, _ in
            calls.record("batch")
            return .success(uploaded: 1, eventsSent: 0)
        }
        manager.afterBatchSweep = {}

        let finished = expectation(description: "unreported path sync skipped")
        manager.triggerImmediateSync(isOnCellular: nil) { uploaded in
            XCTAssertFalse(uploaded)
            finished.fulfill()
        }
        waitForRunningTime(for: [finished], timeout: 15.0)

        XCTAssertTrue(calls.calls.isEmpty)

        manager.updatePath(isExpensive: false, usesCellular: false)
        XCTAssertFalse(manager.isOnCellular)
    }

    // MARK: - Charging setting

    private func withChargingKeysCleared(_ body: () -> Void) {
        let keys = [
            BranchDamKeys.syncOnlyWhileCharging.rawValue,
            BranchDamKeys.syncOnBatteryOnly.rawValue,
            BranchDamKeys.onboardingStarted.rawValue,
            BranchDamKeys.onboardingCompleted.rawValue,
            BranchDamKeys.serverUrl.rawValue,
            BranchDamKeys.pairedServerUrl.rawValue,
        ]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        keys.forEach { UserDefaults.standard.removeObject(forKey: $0) }
        defer {
            for (key, value) in zip(keys, saved) {
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
        }
        body()
    }

    func testOnlyWhileChargingSetsExternalPowerAndLowBatteryToggleDoesNot() {
        withChargingKeysCleared {
            let manager = BackgroundSyncManager.shared
            XCTAssertFalse(manager.syncOnlyWhileCharging, "default off")
            XCTAssertFalse(manager.makeBackgroundSyncRequest().requiresExternalPower)

            // The legacy low-battery toggle must not move requiresExternalPower either way.
            UserDefaults.standard.set(false, forKey: BranchDamKeys.syncOnBatteryOnly.rawValue)
            XCTAssertFalse(manager.makeBackgroundSyncRequest().requiresExternalPower)
            UserDefaults.standard.set(true, forKey: BranchDamKeys.syncOnBatteryOnly.rawValue)
            XCTAssertFalse(manager.makeBackgroundSyncRequest().requiresExternalPower)

            manager.syncOnlyWhileCharging = true
            XCTAssertTrue(manager.makeBackgroundSyncRequest().requiresExternalPower)
            UserDefaults.standard.set(false, forKey: BranchDamKeys.syncOnBatteryOnly.rawValue)
            XCTAssertTrue(manager.makeBackgroundSyncRequest().requiresExternalPower)
        }
    }

    func testChargingMigrationKeepsEffectiveBehaviour() {
        withChargingKeysCleared {
            let defaults = UserDefaults.standard
            let newKey = BranchDamKeys.syncOnlyWhileCharging.rawValue

            // Fresh install: nothing stored, the new key is written as off.
            BackgroundSyncManager.migrateChargingSettingIfNeeded()
            XCTAssertEqual(defaults.object(forKey: newKey) as? Bool, false)

            // Onboarding stores its own keys; a later launch must not
            // reclassify the fresh install as an existing one.
            defaults.set(true, forKey: BranchDamKeys.onboardingStarted.rawValue)
            BackgroundSyncManager.migrateChargingSettingIfNeeded()
            XCTAssertEqual(defaults.object(forKey: newKey) as? Bool, false)

            // Existing install on the default (low-battery toggle never touched): was charging-only.
            // Model an install that predates the new key.
            defaults.removeObject(forKey: newKey)
            defaults.set(true, forKey: BranchDamKeys.onboardingCompleted.rawValue)
            BackgroundSyncManager.migrateChargingSettingIfNeeded()
            XCTAssertEqual(defaults.object(forKey: newKey) as? Bool, true)

            // Runs once: a later change by the user is not overwritten.
            defaults.set(false, forKey: newKey)
            BackgroundSyncManager.migrateChargingSettingIfNeeded()
            XCTAssertEqual(defaults.object(forKey: newKey) as? Bool, false)

            // Existing user who had turned low-battery sync on: was not charging-only.
            defaults.removeObject(forKey: newKey)
            defaults.set(true, forKey: BranchDamKeys.syncOnBatteryOnly.rawValue)
            BackgroundSyncManager.migrateChargingSettingIfNeeded()
            XCTAssertEqual(defaults.object(forKey: newKey) as? Bool, false)
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int

    init(_ initial: Int) {
        self.value = initial
    }

    func take(upTo maxAmount: Int) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let taken = min(value, maxAmount)
        value -= taken
        return taken
    }
}

private final class LockedSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int64]
    private var index = 0

    init(_ items: [Int64]) {
        self.items = items
    }

    func next() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        guard index < items.count else { return items.last }
        let item = items[index]
        index += 1
        return item
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }
}

/// Records the sync seams' calls in order. A separate Sendable box, because
/// the seams are @Sendable and the XCTestCase itself is not.
private final class SyncCallRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []

    func record(_ call: String) {
        lock.lock()
        _calls.append(call)
        lock.unlock()
    }

    var calls: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }
}

private struct ImmediateStager: AssetStager {
    func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void) {
        completion("/tmp/staged/\(filename)")
    }
}
