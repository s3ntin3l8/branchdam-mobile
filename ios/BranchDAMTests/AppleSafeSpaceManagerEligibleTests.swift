import Photos
import XCTest
@testable import BranchDAM

/// Tests for AppleSafeSpaceManager.reclaimSafeSpace — covers the
/// ineligible and error paths that the original tests missed.
final class AppleSafeSpaceManagerEligibleTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = BranchDamCoreBridge.shared.initialize(
            dbPath: NSTemporaryDirectory() + "safe_space_test_\(UUID().uuidString).db",
            baseURL: "http://localhost:8080"
        )
    }

    func testUnverifiedCandidateIsSkipped() {
        var deleteCalled = false
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [
                SafeSpaceCandidate(localId: "ph://unverified-1", sizeBytes: Int64(30_000_000), isVerified: false)
            ],
            deletionHandler: { _ in
                deleteCalled = true
                return true
            }
        )

        XCTAssertEqual(report.totalCandidates, 1)
        XCTAssertEqual(report.verifiedCount, 0)
        XCTAssertEqual(report.reclaimedCount, 0)
        XCTAssertEqual(report.estimatedBytesFreed, 0)
        XCTAssertFalse(deleteCalled, "deletion must not be called for unverified candidates")
    }

    func testMixedBatchWithUnverifiedAndVerified() {
        let deleted = NSMutableOrderedSet()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [
                SafeSpaceCandidate(localId: "ph://unverified", sizeBytes: Int64(10_000_000), isVerified: false),
                SafeSpaceCandidate(localId: "ph://verified-1", sizeBytes: Int64(20_000_000), isVerified: true),
                SafeSpaceCandidate(localId: "ph://verified-2", sizeBytes: Int64(30_000_000), isVerified: true),
            ],
            engineReclaimHandler: { _ in (eligible: true, reason: "") },
            deletionHandler: { localId in
                deleted.add(localId)
                return true
            },
            snapshotHandler: { _ in ReclaimAssetSnapshot(modifiedAt: Date(timeIntervalSince1970: 1_000), resourceTypes: [.photo]) }
        )

        XCTAssertEqual(report.totalCandidates, 3)
        XCTAssertEqual(report.verifiedCount, 2)
        XCTAssertEqual(report.reclaimedCount, 2)
        XCTAssertEqual(deleted.count, 2)
    }

    func testDeletionHandlerReturningFalseDoesNotReclaim() {
        var deleteCalled = false
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [
                SafeSpaceCandidate(localId: "ph://delete-fail", sizeBytes: Int64(50_000_000), isVerified: true)
            ],
            engineReclaimHandler: { _ in (eligible: true, reason: "") },
            deletionHandler: { _ in
                deleteCalled = true
                return false
            },
            snapshotHandler: { _ in ReclaimAssetSnapshot(modifiedAt: Date(timeIntervalSince1970: 1_000), resourceTypes: [.photo]) }
        )

        XCTAssertTrue(deleteCalled, "the asset must reach deletion for its failure to be tested")
        XCTAssertEqual(report.reclaimedCount, 0)
        XCTAssertEqual(report.estimatedBytesFreed, 0)
    }

    func testResourceMapping() {
        func ids(_ types: [PHAssetResourceType]) -> [String]? {
            AssetResourcePlan.localIDs(assetID: "A/L0/001", types: types)
        }
        XCTAssertEqual(ids([.photo]), ["A/L0/001"])
        XCTAssertEqual(ids([.video]), ["A/L0/001"])
        XCTAssertEqual(ids([.pairedVideo, .photo]), ["A/L0/001", "A/L0/001/pairedVideo"])
        XCTAssertEqual(ids([.photo, .alternatePhoto]), ["A/L0/001", "A/L0/001/alternatePhoto"])
        XCTAssertEqual(ids([.alternatePhoto, .photo]), ["A/L0/001", "A/L0/001/alternatePhoto"])
        XCTAssertNil(ids([]))
        XCTAssertNil(ids([.pairedVideo]))
        XCTAssertNil(ids([.audio]))
        XCTAssertNil(ids([.photo, .adjustmentData]))
        XCTAssertEqual(ids([.photo, .fullSizePhoto]), ["A/L0/001", "A/L0/001/edit"])
        XCTAssertEqual(ids([.video, .fullSizeVideo]), ["A/L0/001", "A/L0/001/edit"])
        XCTAssertEqual(ids([.photo, .adjustmentData, .fullSizePhoto]), ["A/L0/001", "A/L0/001/edit"])
        XCTAssertEqual(ids([.video, .adjustmentData, .fullSizeVideo]), ["A/L0/001", "A/L0/001/edit"])
        XCTAssertNil(ids([.photo, .fullSizeVideo]))
        XCTAssertNil(ids([.photo, .pairedVideo, .adjustmentData, .fullSizePhoto, .fullSizePairedVideo]))
        XCTAssertNil(ids([.photo, .alternatePhoto, .alternatePhoto]))
        XCTAssertNil(ids([.photo, .pairedVideo, .pairedVideo]))
    }

    func testStagerPrimaryResourceChoice() {
        XCTAssertEqual(AssetResourcePlan.primaryIndex(of: [.adjustmentData, .alternatePhoto, .photo]), 1)
        XCTAssertEqual(AssetResourcePlan.primaryIndex(of: [.adjustmentData]), 0)
        XCTAssertNil(AssetResourcePlan.primaryIndex(of: []))
    }

    func testCompanionIDsResolveToParentAsset() {
        XCTAssertEqual(AssetResourcePlan.parentAssetID(of: "A/L0/001/pairedVideo"), "A/L0/001")
        XCTAssertEqual(AssetResourcePlan.parentAssetID(of: "A/L0/001/alternatePhoto"), "A/L0/001")
        XCTAssertEqual(AssetResourcePlan.parentAssetID(of: "A/L0/001/edit"), "A/L0/001")
        let editHash = String(repeating: "a", count: 64)
        XCTAssertEqual(AssetResourcePlan.parentAssetID(of: "A/L0/001/edit/" + editHash), "A/L0/001")
        XCTAssertEqual(AssetResourcePlan.parentAssetID(of: "A/L0/001/edit/short"), "A/L0/001/edit/short")
        XCTAssertEqual(AssetResourcePlan.parentAssetID(of: "A/L0/001"), "A/L0/001")
    }

    func testUnreadableOrEmptyResourceListKeepsAsset() {
        for listed: [PHAssetResourceType]? in [nil, []] {
            let decision = AppleSafeSpaceManager.decideReclaim(
                localId: "ph://unreadable",
                engineReclaimHandler: { _ in (eligible: true, reason: "") },
                snapshotHandler: { _ in listed.map { ReclaimAssetSnapshot(modifiedAt: Date(timeIntervalSince1970: 1_000), resourceTypes: $0) } }
            )
            guard case .keep(let reason) = decision else { return XCTFail("expected keep, got \(decision)") }
            XCTAssertFalse(reason.isEmpty)
        }
    }

    func testEmptyCandidateList() {
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [],
            deletionHandler: nil
        )

        XCTAssertEqual(report.totalCandidates, 0)
        XCTAssertEqual(report.verifiedCount, 0)
        XCTAssertEqual(report.reclaimedCount, 0)
        XCTAssertEqual(report.estimatedBytesFreed, 0)
    }
}
