import XCTest

/// One poll of a running-time wait budget: 750 of them make up the 15 s
/// default, and a passing wait still returns as soon as its completion arrives.
private let runningTimeWaitSlice: TimeInterval = 0.02

/// Waits that spend their budget in *running* time, not wall-clock seconds.
///
/// CI (#284) left the test host unscheduled between 17.3 s and 24.8 s on the
/// two runs `AppleCameraRollImportNotifierTests` failed, while a sibling test
/// in the same process that waits for nothing at all recorded 29.7 s and
/// 35.2 s -- so a wall-clock deadline expired on the stall itself, not because
/// the code under test was slow: the work ran as soon as the host was
/// scheduled again. These helpers spend the budget in slices the waiting
/// thread actually runs in, so time the process is not running costs at most
/// one slice, while a completion that never comes still spends the whole
/// budget and fails.
extension XCTestCase {

    private static func runningTimeSlices(_ timeout: TimeInterval) -> Int {
        max(1, Int((timeout / runningTimeWaitSlice).rounded()))
    }

    /// Waits up to `timeout` of running time for `start` to call its
    /// completion, and reports whether it arrived (failing the test when the
    /// budget is spent). It blocks the calling thread on a semaphore, so use
    /// it only where the completion is delivered off that thread: on the main
    /// thread, a completion dispatched to the main queue could never run. Use
    /// `waitForRunningTime(for:timeout:)` there.
    @discardableResult
    func waitForRunningTime(
        _ what: String,
        timeout: TimeInterval = 15.0,
        _ start: (@escaping @Sendable () -> Void) -> Void
    ) -> Bool {
        let done = DispatchSemaphore(value: 0)
        start { done.signal() }
        for _ in 0..<Self.runningTimeSlices(timeout) {
            // A signal that lands while this thread is descheduled is kept by
            // the semaphore, so it cannot be missed on the way out of a stall.
            if done.wait(timeout: .now() + runningTimeWaitSlice) == .success {
                return true
            }
        }
        XCTFail("\(what) did not complete within \(timeout)s of running time")
        return false
    }

    /// Waits up to `timeout` of running time for `expectations` to be
    /// fulfilled, and reports whether they were (failing the test when the
    /// budget is spent, or when the wait ends any other way than completed).
    /// The wait is one `XCTWaiter`, which turns the run loop while it waits,
    /// so expectations fulfilled on the main queue from a main-thread test
    /// still arrive, and which does not fail the test on its own.
    ///
    /// The budget cannot be spent as a loop of short `XCTWaiter` waits: XCTest
    /// raises "expectations can only be waited on once" on the second one, and
    /// only a waiter can see whether an expectation was fulfilled. Instead a
    /// repeating timer on the waiting run loop counts the slices: a stall
    /// coalesces its missed fires into one, so it costs at most one slice.
    /// When the budget is spent the timer fulfils whatever is still pending,
    /// only to end the wait, and the wait is reported as failed. Inverted
    /// expectations are not supported.
    @discardableResult
    func waitForRunningTime(
        for expectations: [XCTestExpectation],
        timeout: TimeInterval = 15.0
    ) -> Bool {
        let what = expectations.map(\.expectationDescription).joined(separator: ", ")
        if expectations.contains(where: \.isInverted) {
            XCTFail("waitForRunningTime(for:) cannot wait on inverted expectations: \(what)")
            return false
        }
        let budget = RunningTimeBudget(
            waiter: XCTWaiter(),
            expectations: expectations,
            slices: Self.runningTimeSlices(timeout)
        )
        let timer = Timer(timeInterval: runningTimeWaitSlice, repeats: true) { timer in
            if budget.tick() { timer.invalidate() }
        }
        RunLoop.current.add(timer, forMode: .common)
        defer { timer.invalidate() }

        // Only a backstop should the timer never fire: the budget above is
        // what ends a wait for a completion that never comes.
        let result = budget.waiter.wait(for: expectations, timeout: timeout + 120)
        if budget.spent {
            XCTFail("\(what) did not complete within \(timeout)s of running time")
            return false
        }
        guard result == .completed else {
            XCTFail("\(what) ended with XCTWaiter result \(result.rawValue) instead of completing")
            return false
        }
        return true
    }
}

/// The running-time slice count of one `waitForRunningTime(for:timeout:)`.
/// Touched only on the waiting thread (its timer runs on that thread's run
/// loop), hence the unchecked conformance the timer's @Sendable block needs.
private final class RunningTimeBudget: @unchecked Sendable {
    let waiter: XCTWaiter
    private let expectations: [XCTestExpectation]
    private let slices: Int
    private var ticks = 0
    private(set) var spent = false

    init(waiter: XCTWaiter, expectations: [XCTestExpectation], slices: Int) {
        self.waiter = waiter
        self.expectations = expectations
        self.slices = slices
    }

    /// Counts one slice; once the budget is spent, ends the wait by
    /// fulfilling every expectation the waiter has not seen fulfilled, and
    /// returns true so the timer stops.
    func tick() -> Bool {
        ticks += 1
        guard ticks >= slices else { return false }
        spent = true
        let fulfilled = waiter.fulfilledExpectations
        for expectation in expectations where !fulfilled.contains(expectation) {
            // The real completion may still arrive; a second fulfil must not
            // raise, which would take the whole test process down (#394). The
            // flag stays off, so later double fulfils go unreported too; the
            // test has already failed by then.
            expectation.assertForOverFulfill = false
            expectation.fulfill()
        }
        return true
    }
}
