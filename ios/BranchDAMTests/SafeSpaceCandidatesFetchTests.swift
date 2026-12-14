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
        let mockAssets: [(id: String, estimatedSize: Int64)] = [
            (id: "asset-completed", estimatedSize: 10_000_000),
            (id: "asset-offloaded", estimatedSize: 15_000_000),
            (id: "asset-pending", estimatedSize: 5_000_000),
            (id: "asset-failed", estimatedSize: 5_000_000)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            offloadedChecker: { _ in false },
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["asset-completed", "asset-offloaded"])
        XCTAssertEqual(verifiedNum, 2)
        XCTAssertEqual(resultMB, Int((10_000_000 + 15_000_000) / (1024 * 1024)))
    }

    func testFetchCandidatesKeepsPreviouslyKeptAssetListedForRetry() {
        // A kept asset has status COMPLETED in queue.db, but is_offloaded is false
        // because its previous reclaim attempt kept the asset.
        let statuses: [String: String] = [
            "asset-kept-previously": "COMPLETED"
        ]
        let mockAssets: [(id: String, estimatedSize: Int64)] = [
            (id: "asset-kept-previously", estimatedSize: 20_000_000)
        ]

        let (candidates, verifiedNum, resultMB) = SafeSpaceView.fetchCandidates(
            statusesProvider: { statuses },
            offloadedChecker: { _ in false }, // isMediaOffloaded is false after finishReclaim(deleted: false)
            mockAssets: mockAssets
        )

        XCTAssertEqual(candidates.map(\.localId), ["asset-kept-previously"], "Asset kept by previous reclaim must remain listed to allow retry")
        XCTAssertEqual(verifiedNum, 1)
        XCTAssertEqual(resultMB, Int(20_000_000 / (1024 * 1024)))
    }
}
