import XCTest
@testable import BranchDAM

private final class FakeVerdictChecker: SafeSpaceCandidateChecking {
    var receivedStates: [(localId: String, sizeBytes: Int64, modifiedUnix: Int64)] = []
    private let responder: ([(localId: String, sizeBytes: Int64, modifiedUnix: Int64)]) -> [SafeSpaceVerdict]?

    init(_ responder: @escaping ([(localId: String, sizeBytes: Int64, modifiedUnix: Int64)]) -> [SafeSpaceVerdict]?) {
        self.responder = responder
    }

    func checkSafeSpaceCandidates(
        _ states: [(localId: String, sizeBytes: Int64, modifiedUnix: Int64)]
    ) -> [SafeSpaceVerdict]? {
        receivedStates = states
        return responder(states)
    }
}

final class SafeSpaceCandidatesFetchTests: XCTestCase {
    private let allowAll = FakeVerdictChecker { states in
        states.map { SafeSpaceVerdict(localId: $0.localId, eligible: true) }
    }

    func testFetchCandidatesIncludesBackedUpAndOffloadedAssetsWhenServerApproves() {
        let statuses: [String: String] = [
            "asset-completed": "COMPLETED",
            "ph://asset-offloaded": "OFFLOADED",
            "asset-pending": "PENDING",
            "asset-failed": "FAILED"
        ]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "asset-completed", estimatedSize: 10_000_000),
            SafeSpaceView.MockCandidateAsset(id: "asset-offloaded", estimatedSize: 15_000_000),
            SafeSpaceView.MockCandidateAsset(id: "asset-pending", estimatedSize: 5_000_000),
            SafeSpaceView.MockCandidateAsset(id: "asset-failed", estimatedSize: 5_000_000)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            verdictChecker: allowAll,
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["asset-completed", "asset-offloaded"])
        XCTAssertEqual(verifiedNum, 2)
        XCTAssertEqual(resultMB, Int((10_000_000 + 15_000_000) / (1024 * 1024)))
    }

    func testNoItemIsSafeWithoutAServerVerdict() {
        let statuses: [String: String] = [
            "asset-approved": "COMPLETED",
            "asset-missing-verdict": "COMPLETED",
            "asset-ineligible": "COMPLETED"
        ]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "asset-approved", estimatedSize: 10_000_000, modifiedUnix: 100),
            SafeSpaceView.MockCandidateAsset(id: "asset-missing-verdict", estimatedSize: 20_000_000, modifiedUnix: 200),
            SafeSpaceView.MockCandidateAsset(id: "asset-ineligible", estimatedSize: 30_000_000, modifiedUnix: 300)
        ]

        // 1. Server check fails completely -> nil (no item is safe).
        let failingChecker = FakeVerdictChecker { _ in nil }
        XCTAssertNil(
            SafeSpaceView.checkCandidates(
                statusesProvider: { statuses },
                verdictChecker: failingChecker,
                mockAssets: mockAssets
            ),
            "Failed server check must return nil rather than treating backed-up items as safe"
        )

        // 2. Server omits a verdict for one item and rejects another -> only explicitly approved item is safe.
        let partialChecker = FakeVerdictChecker { _ in
            [
                SafeSpaceVerdict(localId: "asset-approved", eligible: true),
                SafeSpaceVerdict(localId: "asset-ineligible", eligible: false, reason: "VERIFIED_REQUIRED: tier ineligible: TIER1_HOT")
            ]
        }
        let result = SafeSpaceView.checkCandidates(
            statusesProvider: { statuses },
            verdictChecker: partialChecker,
            mockAssets: mockAssets
        )

        XCTAssertEqual(partialChecker.receivedStates.map(\.localId), ["asset-approved", "asset-missing-verdict", "asset-ineligible"])
        XCTAssertEqual(partialChecker.receivedStates.map(\.sizeBytes), [0, 0, 0])
        XCTAssertEqual(partialChecker.receivedStates.map(\.modifiedUnix), [100, 200, 300])
        XCTAssertEqual(result?.summary.eligible.map(\.localId), ["asset-approved"])
        XCTAssertEqual(result?.summary.reclaimableBytes, 10_000_000)
        XCTAssertEqual(result?.summary.checkedCount, 3)
        XCTAssertEqual(result?.summary.ineligibleCount, 2)
        XCTAssertEqual(result?.notYetSafe.count, 2)
        XCTAssertEqual(result?.notYetSafe[0].reason, .notVerified)
        XCTAssertEqual(result?.notYetSafe[0].count, 1)
        XCTAssertEqual(result?.notYetSafe[1].reason, .notArchiveCopy)
        XCTAssertEqual(result?.notYetSafe[1].count, 1)
    }

    func testFetchCandidatesRequiresAllCompanionResourcesToBeCompleted() {
        let altId = AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: "proraw-pair")
        let statuses: [String: String] = [
            "proraw-pair": "COMPLETED",
            altId: "PENDING",
            "proraw-pair-done": "COMPLETED",
            AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: "proraw-pair-done"): "COMPLETED"
        ]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "proraw-pair", estimatedSize: 30_000_000, hasAlternatePhoto: true),
            SafeSpaceView.MockCandidateAsset(id: "proraw-pair-done", estimatedSize: 40_000_000, hasAlternatePhoto: true)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            verdictChecker: allowAll,
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["proraw-pair-done"], "Pair with pending companion must not be listed until all resources are completed")
        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(resultMB, Int(40_000_000 / (1024 * 1024)))
    }

    func testFetchCandidatesKeepsPreviouslyKeptAssetListedForRetry() {
        let statuses: [String: String] = [
            "asset-kept-previously": "COMPLETED"
        ]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "asset-kept-previously", estimatedSize: 20_000_000)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            verdictChecker: allowAll,
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["asset-kept-previously"], "Asset kept by previous reclaim must remain listed to allow retry")
        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(resultMB, Int(20_000_000 / (1024 * 1024)))
    }

    func testFetchCandidatesRequiresLivePhotoPairedVideoToBeCompleted() {
        let pvId = AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: "live-photo-pending")
        let statuses: [String: String] = [
            "live-photo-pending": "COMPLETED",
            pvId: "PENDING",
            "live-photo-done": "COMPLETED",
            AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: "live-photo-done"): "COMPLETED"
        ]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "live-photo-pending", estimatedSize: 25_000_000, hasPairedVideo: true),
            SafeSpaceView.MockCandidateAsset(id: "live-photo-done", estimatedSize: 35_000_000, hasPairedVideo: true)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            verdictChecker: allowAll,
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["live-photo-done"], "Live Photo with pending paired video must not be listed until video is completed")
        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(resultMB, Int(35_000_000 / (1024 * 1024)))
    }

    func testZeroSizeIsNotReplacedWithFiveMegabyteEstimate() {
        let statuses: [String: String] = ["asset-zero": "COMPLETED"]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "asset-zero", estimatedSize: 0)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            verdictChecker: allowAll,
            mockAssets: mockAssets
        )

        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(candidates.first?.sizeBytes, 0)
        XCTAssertEqual(resultMB, 0)
    }
}
