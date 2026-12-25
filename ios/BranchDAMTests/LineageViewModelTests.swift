import XCTest
@testable import BranchDAM

/// Records review decisions in memory, standing in for the Go core.
final class FakeLineageReviewEngine: LineageReviewEngine, @unchecked Sendable {
    struct Call: Equatable {
        let parent: String
        let child: String
        let resolver: String
        let confidence: Double
    }

    var confirmed: [Call] = []
    var rejected: [Call] = []
    var decided: Set<String>? = []
    var failWrites = false

    func confirm(parentLocalId: String, childLocalId: String, relationshipType: String,
                 resolver: String, confidence: Double) -> String? {
        if failWrites { return nil }
        confirmed.append(Call(parent: parentLocalId, child: childLocalId, resolver: resolver, confidence: confidence))
        return UUID().uuidString
    }

    func reject(parentLocalId: String, childLocalId: String, relationshipType: String,
                resolver: String, confidence: Double) -> Bool {
        if failWrites { return false }
        rejected.append(Call(parent: parentLocalId, child: childLocalId, resolver: resolver, confidence: confidence))
        return true
    }

    func decidedPairKeys() -> Set<String>? { decided }
}

/// Holds a scan back until the test lets it finish.
private actor ScanGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// Counts the full scans a test has started.
private actor ScanCounter {
    private(set) var count = 0

    func next() -> Int {
        count += 1
        return count
    }
}

final class LineageViewModelTests: XCTestCase {

    private func candidate(_ n: Int, confidence: Double = 0.95) -> AppleAuditCandidate {
        AppleAuditCandidate(
            id: "cand-\(n)",
            masterLocalId: "ph://master-\(n)",
            derivativeLocalId: "ph://deriv-\(n)",
            masterFilename: "IMG_000\(n).DNG",
            derivativeFilename: "IMG_000\(n).JPG",
            confidence: confidence,
            resolver: "ios_apple_proraw_pair"
        )
    }

    @MainActor
    func testRejectPersistsTheDecisionAndAdvances() {
        let engine = FakeLineageReviewEngine()
        let vm = LineageViewModel(engine: engine)
        vm.candidates = [candidate(1), candidate(2)]

        vm.rejectCandidate(vm.candidates[0])
        XCTAssertEqual(vm.currentIndex, 1)
        vm.rejectCandidate(vm.candidates[1])
        XCTAssertEqual(vm.currentIndex, 2)

        XCTAssertEqual(engine.rejected.map(\.parent), ["ph://master-1", "ph://master-2"])
        XCTAssertTrue(engine.confirmed.isEmpty)
    }

    @MainActor
    func testConfirmKeepsTheResolverConfidence() {
        let engine = FakeLineageReviewEngine()
        let vm = LineageViewModel(engine: engine)
        vm.candidates = [candidate(1, confidence: 0.95)]

        vm.confirmCandidate(vm.candidates[0])

        XCTAssertEqual(vm.currentIndex, 1)
        XCTAssertEqual(engine.confirmed, [
            FakeLineageReviewEngine.Call(parent: "ph://master-1", child: "ph://deriv-1",
                                         resolver: "ios_apple_proraw_pair", confidence: 0.95)
        ], "Confirm must send the pair at its own confidence, never bumped to 1.00")
    }

    @MainActor
    func testFailedDecisionKeepsTheCandidate() {
        let engine = FakeLineageReviewEngine()
        engine.failWrites = true
        let vm = LineageViewModel(engine: engine)
        vm.candidates = [candidate(1)]

        vm.rejectCandidate(vm.candidates[0])
        XCTAssertEqual(vm.currentIndex, 0, "an unsaved rejection must not drop the candidate")
        XCTAssertEqual(vm.actionError, String(localized: "Failed to reject lineage pair (engine unavailable)"))

        vm.confirmCandidate(vm.candidates[0])
        XCTAssertEqual(vm.currentIndex, 0)
        XCTAssertEqual(vm.actionError, String(localized: "Failed to confirm lineage pair (engine unavailable)"))
        XCTAssertNil(vm.loadError, "a failed save is not a failed load")

        engine.failWrites = false
        vm.confirmCandidate(vm.candidates[0])
        XCTAssertEqual(vm.currentIndex, 1)
        XCTAssertNil(vm.actionError)
    }

    private func pair(_ n: Int) -> AppleLineagePair {
        AppleLineagePair(masterLocalId: "m\(n)", derivativeLocalId: "d\(n)",
                         masterFilename: "IMG_\(n).DNG", derivativeFilename: "IMG_\(n).JPG", confidence: 0.95)
    }

    @MainActor
    func testFullScanAddsOlderCandidates() async {
        let recent = LineageScan(pairs: [pair(1)])
        let full = LineageScan(pairs: [pair(1), pair(2)])
        let vm = LineageViewModel(engine: FakeLineageReviewEngine()) { $0 == .recent ? recent : full }

        await vm.loadCandidates()

        XCTAssertEqual(vm.candidates.map(\.masterLocalId), ["m1", "m2"])
        XCTAssertFalse(vm.isLoading)
        XCTAssertFalse(vm.isScanningOlder)
    }

    @MainActor
    func testFullScanKeepsTheUsersPlace() async {
        let engine = FakeLineageReviewEngine()
        let recent = LineageScan(pairs: [pair(1), pair(2)])
        // A newer asset sorts before the card on screen.
        let full = LineageScan(pairs: [pair(0), pair(1), pair(2), pair(3)])
        let gate = ScanGate()
        let vm = LineageViewModel(engine: engine) { depth in
            if depth == .recent { return recent }
            await gate.wait()
            return full
        }

        let load = Task { await vm.loadCandidates() }
        while !vm.isScanningOlder { await Task.yield() }
        vm.confirmCandidate(vm.candidates[0])
        // The core now reports the decided pair.
        engine.decided = [LineageReviewPolicy.pairKey(parent: "m1", child: "d1")]
        await gate.open()
        await load.value

        XCTAssertEqual(vm.currentIndex, 1)
        XCTAssertEqual(vm.candidates.map(\.masterLocalId), ["m1", "m2", "m0", "m3"])
    }

    @MainActor
    func testFailedFullScanKeepsTheFirstPageAndRecordsTheError() async {
        let recent = LineageScan(pairs: [pair(1)])
        let vm = LineageViewModel(engine: FakeLineageReviewEngine()) { depth in
            if depth == .full { throw LineageReviewError.decisionsUnavailable }
            return recent
        }

        await vm.loadCandidates()

        XCTAssertEqual(vm.candidates.map(\.masterLocalId), ["m1"])
        XCTAssertNotNil(vm.loadError, "the screen must not claim the triage is complete")
        XCTAssertFalse(vm.isScanningOlder)
    }

    @MainActor
    func testLoadCandidatesClearsLoadErrorWhenEngineReopens() async {
        let engine = FakeLineageReviewEngine()
        engine.decided = nil // Simulates engine not open
        let vm = LineageViewModel(engine: engine)

        await vm.loadCandidates()
        XCTAssertNotNil(vm.loadError, "decisionsUnavailable must populate loadError")

        engine.decided = [] // Engine reopens / pairing confirmed
        await vm.loadCandidates()
        XCTAssertNil(vm.loadError, "re-running loadCandidates after engine opens must clear loadError")
    }

    @MainActor
    func testOverlappingLoadCandidatesDiscardsStaleOlderLoadResult() async {
        let engine = FakeLineageReviewEngine()
        engine.decided = []
        let vm = LineageViewModel(engine: engine)

        let task1 = Task { await vm.loadCandidates() }
        engine.decided = nil
        let task2 = Task { await vm.loadCandidates() }

        await task1.value
        await task2.value

        XCTAssertNotNil(vm.loadError, "The newer load result (generation 2) must win")
    }

    @MainActor
    func testStaleFullScanDoesNotOverwriteANewerLoad() async {
        let recent = LineageScan(pairs: [pair(1)])
        let stale = LineageScan(pairs: [pair(1), pair(2)])
        let fresh = LineageScan(pairs: [pair(1), pair(3)])
        let gate = ScanGate()
        let fullScans = ScanCounter()
        let vm = LineageViewModel(engine: FakeLineageReviewEngine()) { depth in
            if depth == .recent { return recent }
            if await fullScans.next() > 1 { return fresh }
            await gate.wait()
            return stale
        }

        let older = Task { await vm.loadCandidates() }
        while await fullScans.count == 0 { await Task.yield() }
        await vm.loadCandidates()
        await gate.open()
        await older.value

        XCTAssertEqual(vm.candidates.map(\.masterLocalId), ["m1", "m3"])
        XCTAssertNil(vm.loadError)
        XCTAssertFalse(vm.isScanningOlder)
    }

    func testPendingReviewOffersOnlyUndecidedGuesses() {
        let exact = AppleLineagePair(masterLocalId: "m1", derivativeLocalId: "d1",
                                     masterFilename: "IMG_1.DNG", derivativeFilename: "IMG_1.HEIC", confidence: 1.00)
        let guess = AppleLineagePair(masterLocalId: "m2", derivativeLocalId: "d2",
                                     masterFilename: "IMG_2.DNG", derivativeFilename: "IMG_9.HEIC", confidence: 0.95)
        let rejected = AppleLineagePair(masterLocalId: "m3", derivativeLocalId: "d3",
                                        masterFilename: "IMG_3.DNG", derivativeFilename: "IMG_8.HEIC", confidence: 0.95)

        let pending = LineageViewModel.pendingReview(
            pairs: [exact, guess, rejected],
            decided: [LineageReviewPolicy.pairKey(parent: "m3", child: "d3")]
        )
        XCTAssertEqual(pending.map(\.masterLocalId), ["m2"])
        XCTAssertEqual(pending.first?.confidence, 0.95)
    }

    func testInPhoneEditsAreOfferedForReview() {
        // findAppEdits reports every filename-matched edit at 0.95; with no
        // automatic path left for it, the review screen is the only way
        // such an edge can reach the server.
        let edits = AppleEditCorrelator.findEdits(in: [
            (id: "m1", filename: "IMG_0001.HEIC"),
            (id: "e1", filename: "IMG_0001_edited.JPG"),
            (id: "m2", filename: "IMG_0002.HEIC"),
            (id: "e2", filename: "IMG_0002_edited.JPG"),
        ])
        XCTAssertEqual(edits.count, 2)

        let pending = LineageViewModel.pendingReview(
            pairs: [],
            edits: edits,
            filenames: ["m1": "IMG_0001.HEIC", "e1": "IMG_0001_edited.JPG"],
            decided: [LineageReviewPolicy.pairKey(parent: "m2", child: "e2")]
        )
        XCTAssertEqual(pending.map(\.id), [LineageReviewPolicy.pairKey(parent: "m1", child: "e1")])
        XCTAssertEqual(pending.first?.masterFilename, "IMG_0001.HEIC")
        XCTAssertEqual(pending.first?.derivativeFilename, "IMG_0001_edited.JPG")
        XCTAssertEqual(pending.first?.confidence, 0.95)
        XCTAssertEqual(pending.first?.resolver, "in_phone_ios_editor")
    }

    func testParseDecidedKeys() {
        let json = """
        [{"parentLocalId":"a","childLocalId":"b","decision":"REJECTED","confidence":0.95,"decidedAtUnix":1},
         {"parentLocalId":"c","childLocalId":"d","decision":"CONFIRMED","confidence":0.95,"eventUuid":"e","decidedAtUnix":2}]
        """
        XCTAssertEqual(LineageReviewPolicy.parseDecidedKeys(json), Set(["a|b", "c|d"]))
        XCTAssertEqual(LineageReviewPolicy.parseDecidedKeys("[]"), Set<String>())
        XCTAssertNil(LineageReviewPolicy.parseDecidedKeys("not json"))
    }
}
