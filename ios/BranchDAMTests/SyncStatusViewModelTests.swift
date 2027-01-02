import os
import XCTest
@testable import BranchDAM

final class SyncStatusViewModelTests: XCTestCase {

    @MainActor
    func testSpeedFormatting() {
        let vm = SyncStatusViewModel()
        XCTAssertEqual(vm.formatSpeed(0), "0 KB/s")
        XCTAssertEqual(vm.formatSpeed(512 * 1024), "512.0 KB/s")
        XCTAssertEqual(vm.formatSpeed(2.5 * 1024 * 1024), "2.5 MB/s")
    }

    @MainActor
    func testBytesFormatting() {
        let vm = SyncStatusViewModel()
        XCTAssertEqual(vm.formatBytes(0), "0 MB")
        XCTAssertEqual(vm.formatBytes(1024 * 1024 * 15), "15.0 MB")
    }

    @MainActor
    func testCancelSyncFlipsState() {
        let vm = SyncStatusViewModel()
        vm.isSyncing = true
        vm.cancelSync()

        XCTAssertFalse(vm.isSyncing)
        XCTAssertNil(vm.activeProgress)
        XCTAssertEqual(vm.syncResultMessage, "Sync cancelled by user")
    }

    func testProgressLabelUsesTheOneBasedIndexAsIs() {
        // engine.go reports itemIndex as i+1: the first item is 1.
        XCTAssertEqual(SyncStatusViewModel.progressItemLabel(itemIndex: 1, totalItems: 3), "Item 1 of 3")
        XCTAssertEqual(SyncStatusViewModel.progressItemLabel(itemIndex: 3, totalItems: 3), "Item 3 of 3")
    }

    func testProgressLabelIsHiddenWithoutATotal() {
        XCTAssertNil(SyncStatusViewModel.progressItemLabel(itemIndex: 0, totalItems: 0))
    }

    func testProgressLabelNeverLeavesTheRange() {
        XCTAssertEqual(SyncStatusViewModel.progressItemLabel(itemIndex: 0, totalItems: 2), "Item 1 of 2")
        XCTAssertEqual(SyncStatusViewModel.progressItemLabel(itemIndex: 5, totalItems: 2), "Item 2 of 2")
    }

    @MainActor
    func testNeedsRepairReflectsSyncAuthFailedAt() {
        let suiteName = "SyncStatusViewModelTests.needsRepair.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm = SyncStatusViewModel(defaults: defaults)
        XCTAssertFalse(vm.needsRepair)

        defaults.set(1_700_000_000.0, forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
        vm.refresh()
        XCTAssertTrue(vm.needsRepair)

        defaults.removeObject(forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
        vm.refresh()
        XCTAssertFalse(vm.needsRepair)
    }

    @MainActor
    func testAccountDisabledDiagnosticDoesNotAskToRepair() {
        let suiteName = "SyncStatusViewModelTests.accountDisabled.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // A sync before this change recorded the refusal as an auth failure.
        defaults.set(1_700_000_000.0, forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
        let vm = SyncStatusViewModel(defaults: defaults)
        vm.applyConnectionDiagnostic("branchdam: ACCOUNT_DISABLED: http error 403")
        XCTAssertTrue(vm.accountDisabled)
        XCTAssertFalse(vm.needsRepair)

        vm.refresh()
        XCTAssertTrue(vm.accountDisabled)
        XCTAssertFalse(vm.needsRepair)

        vm.applyConnectionDiagnostic(nil)
        vm.refresh()
        XCTAssertFalse(vm.accountDisabled)
    }

    func testFreeSpaceLabelShowsOnlyWhenKnown() {
        let known = ServerSpaceStatus(known: true, freeBytes: 1_200_000_000_000, totalBytes: 2_000_000_000_000, lowSpace: false, paused: false)
        let label = SyncStatusViewModel.serverFreeSpaceLabel(known)
        XCTAssertNotNil(label)
        XCTAssertTrue(label?.hasPrefix("Server: ") == true)
        XCTAssertTrue(label?.hasSuffix(" free") == true)
        XCTAssertTrue(label?.contains("TB") == true, "1.2 TB should read in terabytes: \(label ?? "nil")")

        XCTAssertNil(SyncStatusViewModel.serverFreeSpaceLabel(.unknown))
    }

    func testFullBannerShowsOnlyWhilePaused() {
        let paused = ServerSpaceStatus(known: true, freeBytes: 0, totalBytes: 1_000, lowSpace: true, paused: true)
        let lowButRunning = ServerSpaceStatus(known: true, freeBytes: 10, totalBytes: 1_000, lowSpace: true, paused: false)
        XCTAssertTrue(SyncStatusViewModel.showsServerFullBanner(paused))
        XCTAssertFalse(SyncStatusViewModel.showsServerFullBanner(lowButRunning))
        XCTAssertFalse(SyncStatusViewModel.showsServerFullBanner(.unknown))
    }

    func testUpdateRequiredBannerShowsOnlyWhenAVersionIsRequired() {
        XCTAssertEqual(SyncStatusViewModel.updateRequiredMessage("2.3.0"), "Update required: server needs v2.3.0")
        XCTAssertNil(SyncStatusViewModel.updateRequiredMessage(""))
    }

    @MainActor
    func testRequiredClientVersionFollowsTheCore() async {
        var required = "2.3.0"
        let vm = SyncStatusViewModel(readRequiredClientVersion: { required })
        vm.isEngineReady = true
        await vm.reloadQueueMetrics()
        XCTAssertEqual(vm.requiredClientVersion, "2.3.0")

        required = ""
        await vm.reloadQueueMetrics()
        XCTAssertEqual(vm.requiredClientVersion, "")

        // A closed engine has no handshake to report.
        required = "2.3.0"
        vm.isEngineReady = false
        await vm.reloadQueueMetrics()
        XCTAssertEqual(vm.requiredClientVersion, "")
    }

    @MainActor
    func testRequiredClientVersionIsReReadAfterOtherSyncsAndOnForeground() async {
        let center = NotificationCenter()
        var required = ""
        let vm = SyncStatusViewModel(notificationCenter: center, readRequiredClientVersion: { required })

        func waitForVersion(_ version: String) async {
            let published = expectation(description: "version \(version)")
            let observer = vm.$requiredClientVersion.first { $0 == version }.sink { _ in published.fulfill() }
            await fulfillment(of: [published], timeout: 5)
            observer.cancel()
        }

        required = "2.3.0"
        center.post(name: .branchdamSyncBatchFinished, object: nil)
        await waitForVersion("2.3.0")

        required = "2.4.0"
        center.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await waitForVersion("2.4.0")
    }

    func testServerSpaceStatusDecodesTheCoreJSON() throws {
        let json = #"{"known":true,"freeBytes":412316860416,"totalBytes":1000204886016,"lowSpace":true,"paused":true}"#
        let decoded = try JSONDecoder().decode(ServerSpaceStatus.self, from: Data(json.utf8))
        XCTAssertEqual(decoded, ServerSpaceStatus(known: true, freeBytes: 412316860416, totalBytes: 1000204886016, lowSpace: true, paused: true))
    }

    @MainActor
    func testViewModelStartsWithUnknownStorage() {
        let vm = SyncStatusViewModel()
        XCTAssertEqual(vm.serverStorage, .unknown)
    }

    @MainActor
    func testFailedCountIsTheCoresRowCount() async {
        let vm = SyncStatusViewModel(countFailedUploads: { 1 })
        vm.isEngineReady = true
        await vm.reloadQueueMetrics()
        XCTAssertEqual(vm.failedCount, 1)
    }

    @MainActor
    func testLastSyncTimeIsReadFromTheRecordedOutcome() {
        let suiteName = "SyncStatusViewModelTests.lastSync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let vm = SyncStatusViewModel(defaults: defaults)
        XCTAssertNil(vm.lastSyncTime)

        BackgroundSyncManager.recordOutcome(
            .success(uploaded: 0, eventsSent: 0), defaults: defaults, now: Date(timeIntervalSince1970: 1_000))
        vm.refresh()
        XCTAssertEqual(vm.lastSyncTime, Date(timeIntervalSince1970: 1_000))
    }

    // MARK: - Pending imports

    @MainActor
    private func makeImportViewModel(
        engine: FakePendingImportEngine,
        autoImport: Bool = false,
        notificationsDenied: Bool = false
    ) -> SyncStatusViewModel {
        let suiteName = "SyncStatusViewModelTests.imports.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suiteName) }
        defaults.set(autoImport, forKey: BranchDamKeys.autoImportCameraRoll.rawValue)
        return SyncStatusViewModel(
            defaults: defaults,
            importer: AppleCameraRollImportNotifier(engine: engine, stager: FakeAssetStager(), budget: .open(), approvals: .ephemeral(), afterImport: { _, _ in }),
            notificationsDenied: { notificationsDenied }
        )
    }

    private func stage(_ id: String, in engine: FakePendingImportEngine) {
        _ = engine.stagePendingImport(PendingImportItem(localId: id, filename: "a.heic", capturedAtUnix: 1, createdAtUnix: 0))
    }

    @MainActor
    func testPendingImportsAreListed() async {
        let engine = FakePendingImportEngine()
        stage("A", in: engine)
        stage("B", in: engine)
        let vm = makeImportViewModel(engine: engine)

        await vm.reloadPendingImports()

        XCTAssertEqual(vm.pendingImports.map(\.localId), ["A", "B"])
    }

    @MainActor
    func testAutoImportHidesPendingImportsAndTheHint() async {
        let engine = FakePendingImportEngine()
        stage("A", in: engine)
        let vm = makeImportViewModel(engine: engine, autoImport: true, notificationsDenied: true)

        await vm.reloadPendingImports()

        XCTAssertTrue(vm.pendingImports.isEmpty)
        XCTAssertFalse(vm.showsNotificationsDeniedHint)
    }

    @MainActor
    func testDeniedNotificationsShowTheHint() async {
        let denied = makeImportViewModel(engine: FakePendingImportEngine(), notificationsDenied: true)
        let allowed = makeImportViewModel(engine: FakePendingImportEngine())

        await denied.reloadPendingImports()
        await allowed.reloadPendingImports()

        XCTAssertTrue(denied.showsNotificationsDeniedHint)
        XCTAssertFalse(allowed.showsNotificationsDeniedHint)
    }

    @MainActor
    func testUnreadableListKeepsTheShownImports() async {
        let engine = FakePendingImportEngine()
        stage("A", in: engine)
        let vm = makeImportViewModel(engine: engine)
        await vm.reloadPendingImports()

        engine.failListing = true
        await vm.reloadPendingImports()

        XCTAssertEqual(vm.pendingImports.map(\.localId), ["A"])
    }

    @MainActor
    func testFailedImportActionIsReportedUntilTheListReadsAgain() async {
        let engine = FakePendingImportEngine()
        stage("A", in: engine)
        let vm = makeImportViewModel(engine: engine)
        await vm.reloadPendingImports()

        engine.failListing = true
        await vm.applyImportAction(.importNow)

        XCTAssertTrue(vm.importActionFailed)
        XCTAssertFalse(vm.isApplyingImportAction)
        XCTAssertTrue(engine.enqueued.isEmpty)

        engine.failListing = false
        await vm.reloadPendingImports()

        XCTAssertFalse(vm.importActionFailed)
    }

    @MainActor
    func testImportQueuesOnlyTheShownAssets() async {
        let engine = FakePendingImportEngine()
        stage("A", in: engine)
        let vm = makeImportViewModel(engine: engine)
        await vm.reloadPendingImports()
        stage("B", in: engine) // arrives after the card was drawn

        await vm.applyImportAction(.importNow)

        XCTAssertEqual(engine.enqueued.map(\.localID), ["A"])
        XCTAssertEqual(vm.pendingImports.map(\.localId), ["B"])
        XCTAssertFalse(vm.isApplyingImportAction)
    }

    @MainActor
    func testSkipSuppressesOnlyTheShownAssets() async {
        let engine = FakePendingImportEngine()
        stage("A", in: engine)
        let vm = makeImportViewModel(engine: engine)
        await vm.reloadPendingImports()
        stage("B", in: engine)

        await vm.applyImportAction(.skip)

        XCTAssertTrue(engine.isImportSuppressed(localID: "A"))
        XCTAssertFalse(engine.isImportSuppressed(localID: "B"))
        XCTAssertTrue(engine.enqueued.isEmpty)
        XCTAssertEqual(vm.pendingImports.map(\.localId), ["B"])
    }

    @MainActor
    func testDeallocatingViewModelStopsProgressPolling() async {
        let polls = OSAllocatedUnfairLock<Int>(initialState: 0)
        let firstPoll = expectation(description: "polling started")
        let engine = FakePendingImportEngine()
        var vm: SyncStatusViewModel? = SyncStatusViewModel(
            importer: AppleCameraRollImportNotifier(
                engine: engine,
                stager: FakeAssetStager(),
                budget: .open(),
                approvals: .ephemeral(),
                afterImport: { _, _ in }
            ),
            notificationsDenied: { false },
            pollProgress: {
                let count = polls.withLock { n -> Int in
                    n += 1
                    return n
                }
                if count == 1 {
                    firstPoll.fulfill()
                }
                return SyncStatusViewModel.ProgressPollSnapshot(
                    progress: nil,
                    pending: 0,
                    storage: .unknown
                )
            },
            pollIntervalNanoseconds: 5_000_000
        )
        await vm?.reloadPendingImports()
        vm?.startProgressPolling()
        await fulfillment(of: [firstPoll], timeout: 5)

        let task = vm?.currentPollingTask
        XCTAssertNotNil(task)
        weak var weakVM = vm
        vm = nil

        await task?.value
        XCTAssertNil(weakVM)
        XCTAssertTrue(task?.isCancelled == true)
    }
}
