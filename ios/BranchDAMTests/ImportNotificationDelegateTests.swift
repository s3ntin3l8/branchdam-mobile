import XCTest
import UserNotifications
@testable import BranchDAM

final class ImportNotificationDelegateTests: XCTestCase {

    private let category = AppleCameraRollImportNotifier.categoryIdentifier

    func testRoutesTheThreeActionButtons() {
        XCTAssertEqual(
            ImportNotificationDelegate.route(categoryIdentifier: category, actionIdentifier: AppleCameraRollImportNotifier.actionImportNow),
            .importNow
        )
        XCTAssertEqual(
            ImportNotificationDelegate.route(categoryIdentifier: category, actionIdentifier: AppleCameraRollImportNotifier.actionLater),
            .later
        )
        XCTAssertEqual(
            ImportNotificationDelegate.route(categoryIdentifier: category, actionIdentifier: AppleCameraRollImportNotifier.actionSkip),
            .skip
        )
    }

    func testTappingTheBodyOrAnotherCategoryIsNotAnImportAction() {
        XCTAssertNil(ImportNotificationDelegate.route(categoryIdentifier: category, actionIdentifier: "com.apple.UNNotificationDefaultActionIdentifier"))
        XCTAssertNil(ImportNotificationDelegate.route(categoryIdentifier: category, actionIdentifier: "com.apple.UNNotificationDismissActionIdentifier"))
        XCTAssertNil(ImportNotificationDelegate.route(categoryIdentifier: "other", actionIdentifier: AppleCameraRollImportNotifier.actionSkip))
    }

    func testHandleDeliversTheActionAndPostingTimeToTheHandler() {
        let received = Received()
        let delegate = ImportNotificationDelegate { action, stagedBefore, done in
            received.set(action, stagedBefore)
            done()
        }
        let finished = expectation(description: "completion called")

        let routed = delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: AppleCameraRollImportNotifier.actionImportNow,
            userInfo: [AppleCameraRollImportNotifier.userInfoStagedBeforeKey: NSNumber(value: Int64(1_724_000_000))],
            completion: { finished.fulfill() }
        )

        XCTAssertTrue(routed)
        waitForRunningTime(for: [finished], timeout: 15.0)
        XCTAssertEqual(received.action, .importNow)
        XCTAssertEqual(received.stagedBefore, 1_724_000_000)
    }

    func testUnroutedResponseDoesNotReachTheHandler() {
        let received = Received()
        let nav = AppNavigationRequest()
        let delegate = ImportNotificationDelegate(
            handler: { action, stagedBefore, done in
                received.set(action, stagedBefore)
                done()
            },
            navigationRequest: nav
        )

        let routed = delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: UNNotificationDismissActionIdentifier,
            userInfo: [:],
            completion: {}
        )

        XCTAssertFalse(routed)
        XCTAssertNil(received.action)
        XCTAssertNil(nav.pendingTab)
    }

    func testTappingNotificationBodySwitchesToSyncAndCallsCompletionOnce() {
        let received = Received()
        let nav = AppNavigationRequest()
        let delegate = ImportNotificationDelegate(
            handler: { action, stagedBefore, done in
                received.set(action, stagedBefore)
                done()
            },
            navigationRequest: nav
        )
        let posted = expectation(forNotification: .branchdamSwitchToSync, object: nil)
        let finished = expectation(description: "completion called once")
        finished.assertForOverFulfill = true

        let routed = delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            userInfo: [:],
            completion: { finished.fulfill() }
        )

        XCTAssertTrue(routed)
        XCTAssertEqual(nav.pendingTab, .sync)
        waitForRunningTime(for: [posted, finished], timeout: 15.0)
        XCTAssertNil(received.action)
    }

    func testImportActionDoesNotSwitchTabs() {
        let nav = AppNavigationRequest()
        let delegate = ImportNotificationDelegate(
            handler: { _, _, done in done() },
            navigationRequest: nav
        )
        let switched = expectation(forNotification: .branchdamSwitchToSync, object: nil)
        switched.isInverted = true
        let finished = expectation(description: "completion called")

        let routed = delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: AppleCameraRollImportNotifier.actionImportNow,
            userInfo: [:],
            completion: { finished.fulfill() }
        )

        XCTAssertTrue(routed)
        waitForRunningTime(for: [finished], timeout: 15.0)
        // Inverted expectations are not supported by waitForRunningTime(for:).
        wait(for: [switched], timeout: 0.2)
        XCTAssertNil(nav.pendingTab)
    }

    func testPendingTabIsConsumedExactlyOnce() {
        let nav = AppNavigationRequest()
        XCTAssertNil(nav.consumePendingTab())

        nav.pendingTab = .sync
        XCTAssertEqual(nav.consumePendingTab(), .sync)
        XCTAssertNil(nav.consumePendingTab())
        XCTAssertNil(nav.pendingTab)
    }

    func testCompletionIsReleasedAtTheDeadlineWhileTheImportRuns() {
        // A handler that has not finished (a long import) must not hold
        // the system's completion handler past the deadline.
        let delegate = ImportNotificationDelegate(handler: { _, _, _ in }, completionDeadline: 0.1)
        let finished = expectation(description: "completion released")

        let routed = delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: AppleCameraRollImportNotifier.actionImportNow,
            userInfo: [:],
            completion: { finished.fulfill() }
        )

        XCTAssertTrue(routed)
        // The deadline is 0.1s. The assertion is that the completion is
        // released, not how quickly, so wait generously: a loaded CI
        // simulator was seen firing it ~12s late on a utility-QoS queue
        // (the timer is userInitiated now). A passing run returns at ~0.1s.
        waitForRunningTime(for: [finished], timeout: 30.0)
    }

    func testCompletionRunsOnceWhenTheHandlerFinishesFirst() {
        let delegate = ImportNotificationDelegate(handler: { _, _, done in done() }, completionDeadline: 0.1)
        let finished = expectation(description: "completion called once")
        finished.assertForOverFulfill = true

        delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: AppleCameraRollImportNotifier.actionLater,
            userInfo: [:],
            completion: { finished.fulfill() }
        )

        waitForRunningTime(for: [finished], timeout: 15.0)
        // Let the deadline pass; an over-fulfil would fail the test.
        let settle = expectation(description: "deadline passed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { settle.fulfill() }
        waitForRunningTime(for: [settle], timeout: 15.0)
    }

    func testNotificationWithoutAPostingTimeAppliesToEverything() {
        XCTAssertEqual(ImportNotificationDelegate.stagedBefore(userInfo: [:]), .max)
    }

    func testDelegateRoutesIntoTheNotifier() {
        let engine = FakePendingImportEngine()
        let notifier = AppleCameraRollImportNotifier(engine: engine, stager: FakeAssetStager(), budget: .open(), approvals: .ephemeral(), afterImport: { _, _ in })
        _ = notifier.stagePendingAsset(DiscoveredAsset(localIdentifier: "A/L0/001", filename: "a.heic", creationDateUnix: 1))
        let delegate = ImportNotificationDelegate { action, stagedBefore, done in
            notifier.handleAction(action, stagedBeforeUnix: stagedBefore) { _ in done() }
        }
        let finished = expectation(description: "skip applied")

        delegate.handle(
            categoryIdentifier: category,
            actionIdentifier: AppleCameraRollImportNotifier.actionSkip,
            userInfo: [:],
            completion: { finished.fulfill() }
        )

        waitForRunningTime(for: [finished], timeout: 15.0)
        XCTAssertTrue(engine.isImportSuppressed(localID: "A/L0/001"))
    }

    func testAppInstallsTheDelegate() {
        // BranchDAMApp sets it at launch; the hosted test bundle runs
        // inside the app.
        XCTAssertTrue(UNUserNotificationCenter.current().delegate === ImportNotificationDelegate.shared)
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var action: AppleCameraRollImportNotifier.Action?
    private(set) var stagedBefore: Int64 = 0

    func set(_ action: AppleCameraRollImportNotifier.Action, _ stagedBefore: Int64) {
        lock.lock()
        self.action = action
        self.stagedBefore = stagedBefore
        lock.unlock()
    }
}
