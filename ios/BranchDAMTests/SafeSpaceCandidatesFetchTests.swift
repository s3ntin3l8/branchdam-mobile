import XCTest
@testable import BranchDAM

final class SafeSpaceCandidatesFetchTests: XCTestCase {
    func testFetchCandidatesIncludesBackedUpAndOffloadedAssets() {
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
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["asset-completed", "asset-offloaded"])
        XCTAssertEqual(verifiedNum, 2)
        XCTAssertEqual(resultMB, Int((10_000_000 + 15_000_000) / (1024 * 1024)))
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
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["proraw-pair-done"], "Pair with pending companion must not be listed until all resources are completed")
        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(resultMB, Int(40_000_000 / (1024 * 1024)))
    }

    func testFetchCandidatesKeepsPreviouslyKeptAssetListedForRetry() {
        // A kept asset has status COMPLETED in queue.db, but is_offloaded is false
        // because its previous reclaim attempt kept the asset (e.g. deletion cancelled or failed).
        let statuses: [String: String] = [
            "asset-kept-previously": "COMPLETED"
        ]
        let mockAssets: [SafeSpaceView.MockCandidateAsset] = [
            SafeSpaceView.MockCandidateAsset(id: "asset-kept-previously", estimatedSize: 20_000_000)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["asset-kept-previously"], "Asset kept by previous reclaim must remain listed to allow retry")
        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(resultMB, Int(20_000_000 / (1024 * 1024)))
    }
}
