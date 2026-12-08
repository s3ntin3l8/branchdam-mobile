import XCTest

final class RunningTimeWaitTests: XCTestCase {

    // MARK: - Semaphore form

    func testCompletionArrivingAfterAFewSlicesReturnsTrue() {
        let arrived = waitForRunningTime("delayed completion", timeout: 15.0) { complete in
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { complete() }
        }
        XCTAssertTrue(arrived)
    }

    func testCompletionThatNeverArrivesFailsAfterItsBudget() {
        XCTExpectFailure("a completion that never arrives must fail the wait")
        let arrived = waitForRunningTime("missing completion", timeout: 0.2) { _ in }
        XCTAssertFalse(arrived)
    }

    // MARK: - Expectation form

    func testExpectationFulfilledAfterAFewSlicesReturnsTrue() {
        let fulfilled = expectation(description: "delayed fulfilment")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { fulfilled.fulfill() }
        XCTAssertTrue(waitForRunningTime(for: [fulfilled], timeout: 15.0))
    }

    @MainActor func testMainQueueFulfilmentCompletesFromAMainActorTest() {
        let viaMainQueue = expectation(description: "main queue fulfilment")
        let viaMainActor = expectation(description: "main actor fulfilment")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { viaMainQueue.fulfill() }
        Task { @MainActor in viaMainActor.fulfill() }
        XCTAssertTrue(waitForRunningTime(for: [viaMainQueue, viaMainActor], timeout: 15.0))
    }

    func testExpectationThatIsNeverFulfilledFailsAfterItsBudget() {
        XCTExpectFailure("an expectation that is never fulfilled must fail the wait")
        let never = expectation(description: "never fulfilled")
        XCTAssertFalse(waitForRunningTime(for: [never], timeout: 0.2))
    }

    func testACompletionArrivingAfterTheBudgetIsHarmless() {
        XCTExpectFailure("the wait must fail before the late completion")
        let late = expectation(description: "fulfilled too late")
        XCTAssertFalse(waitForRunningTime(for: [late], timeout: 0.2))
        // Off the test thread, as a real completion arrives: there an
        // over-fulfil raises instead of recording an (expected) failure.
        waitForRunningTime("late fulfilment") { done in
            DispatchQueue.global().async {
                late.fulfill()
                done()
            }
        }
    }

    @MainActor func testAStallLongerThanTheBudgetCostsOneSlice() {
        // The main thread is held for 0.5 s, more than the whole 0.2 s budget
        // in wall-clock time, before the fulfilment is queued behind it. The
        // stall counts as one slice of running time, so the wait still passes.
        let fulfilled = expectation(description: "fulfilment after a stall")
        DispatchQueue.main.async {
            Thread.sleep(forTimeInterval: 0.5)
            DispatchQueue.main.async { fulfilled.fulfill() }
        }
        XCTAssertTrue(waitForRunningTime(for: [fulfilled], timeout: 0.2))
    }
}
