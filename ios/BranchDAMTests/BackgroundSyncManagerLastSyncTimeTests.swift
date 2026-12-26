import XCTest
@testable import BranchDAM

/// Last sync time tests. An extension, so they share the setUp and tearDown
/// that restore the shared manager.
extension BackgroundSyncManagerTests {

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
}
