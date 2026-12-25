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
            deletionHandler: { localIds in
                deleted.addObjects(from: localIds)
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

    // MARK: - Free up modes

    private static let gb: Int64 = 1024 * 1024 * 1024
    private static let now = Date(timeIntervalSince1970: 1_781_524_800) // 2026-06-15
    private static func date(_ y: Int, _ m: Int) -> Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: y, month: m, day: 15, hour: 12))!
    }
    private static func cand(
        _ id: String, _ size: Int64, _ y: Int, _ m: Int, video: Bool = false, name: String = ""
    ) -> SafeSpaceCandidate {
        SafeSpaceCandidate(
            localId: id, sizeBytes: size, isVerified: true,
            creationDate: date(y, m), isVideo: video, duration: 61, filename: name
        )
    }
    private var library: [SafeSpaceCandidate] {
        [
            Self.cand("a", Self.gb, 2022, 1),
            Self.cand("b", Self.gb, 2023, 1),
            Self.cand("c", 2 * Self.gb, 2024, 1, video: true),
            Self.cand("d", 3 * Self.gb, 2025, 1, video: true),
            Self.cand("e", Self.gb, 2026, 5),
        ]
    }

    func testOldestFirstStopsAtTarget() {
        let picked = FreeUpSelection.select(mode: .oldestByBytes(2 * Self.gb), from: library, now: Self.now)
        XCTAssertEqual(picked.map(\.localId), ["a", "b"])
        XCTAssertEqual(FreeUpSelection.select(mode: .oldestByBytes(Self.gb + 1), from: library).map(\.localId), ["a", "b"])
        XCTAssertTrue(FreeUpSelection.select(mode: .oldestByBytes(0), from: library).isEmpty)
    }

    func testOlderThanMonths() {
        let picked = FreeUpSelection.select(mode: .olderThanMonths(12), from: library, now: Self.now)
        XCTAssertEqual(picked.map(\.localId), ["a", "b", "c", "d"])
        XCTAssertTrue(FreeUpSelection.select(mode: .olderThanMonths(0), from: library, now: Self.now).isEmpty)
    }

    func testLargestVideosOnlyVideosBiggestFirst() {
        XCTAssertEqual(FreeUpSelection.select(mode: .largestVideosByBytes(3 * Self.gb), from: library).map(\.localId), ["d"])
        XCTAssertEqual(FreeUpSelection.select(mode: .largestVideosByBytes(4 * Self.gb), from: library).map(\.localId), ["d", "c"])
        XCTAssertEqual(FreeUpSelection.select(mode: .largestVideosByCount(1), from: library).map(\.localId), ["d"])
    }

    func testRawModePicksOnlyPairedRaws() {
        let items = [
            Self.cand("raw1", 10, 2024, 1, name: "IMG_1.DNG"),
            Self.cand("raw2", 10, 2024, 1, name: "IMG_2.DNG"),
        ]
        XCTAssertEqual(FreeUpSelection.select(mode: .rawOfPairs, from: items, rawIdsWithJpeg: ["raw1"]).map(\.localId), ["raw1"])
        XCTAssertTrue(FreeUpSelection.select(mode: .rawOfPairs, from: items).isEmpty)
    }

    func testPreviewEqualsWhatIsSentAndAFailingGateIsSkipped() {
        let preview = FreeUpSelection.select(mode: .largestVideosByCount(2), from: library)
        var deleted = [String]()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: preview,
            engineReclaimHandler: { id in id == "c" ? (eligible: false, reason: "no-local-hash") : (eligible: true, reason: "") },
            deletionHandler: { ids in deleted.append(contentsOf: ids); return true },
            snapshotHandler: { _ in ReclaimAssetSnapshot(modifiedAt: Date(timeIntervalSince1970: 1_000), resourceTypes: [.video]) }
        )
        XCTAssertEqual(report.totalCandidates, preview.count)
        XCTAssertEqual(deleted, ["d"], "the item the gate refused is never deleted")
        XCTAssertEqual(report.estimatedBytesFreed, 3 * Self.gb)

        let all = FreeUpSelection.select(mode: .largestVideosByCount(2), from: library)
        var sent = [String]()
        _ = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: all,
            engineReclaimHandler: { _ in (eligible: true, reason: "") },
            deletionHandler: { ids in sent.append(contentsOf: ids); return true },
            snapshotHandler: { _ in ReclaimAssetSnapshot(modifiedAt: Date(timeIntervalSince1970: 1_000), resourceTypes: [.video]) }
        )
        XCTAssertEqual(sent.sorted(), all.map(\.localId).sorted())
        XCTAssertEqual(FreeUpSelection.totalBytes(all), 5 * Self.gb)
    }

    func testAmountsBuildModesAndNeverTrapOnNonsense() {
        XCTAssertEqual(FreeUpKind.mode(kind: .oldest, target: .gigabytes, amount: "2"), .oldestByBytes(2 * Self.gb))
        XCTAssertEqual(FreeUpKind.mode(kind: .oldest, target: .gigabytes, amount: "1,5"), .oldestByBytes(Int64(1.5 * Double(Self.gb))))
        XCTAssertEqual(FreeUpKind.mode(kind: .oldest, target: .months, amount: "6"), .olderThanMonths(6))
        XCTAssertEqual(FreeUpKind.mode(kind: .largestVideos, target: .count, amount: "3"), .largestVideosByCount(3))
        XCTAssertEqual(FreeUpKind.mode(kind: .everything, target: .gigabytes, amount: "x"), .everything)
        XCTAssertEqual(FreeUpKind.mode(kind: .rawPairs, target: .gigabytes, amount: ""), .rawOfPairs)
        for kindTarget in [(FreeUpKind.oldest, FreeUpTarget.gigabytes), (.oldest, .months),
                           (.largestVideos, .gigabytes), (.largestVideos, .count)] {
            for bad in ["", "0", "-3", "abc", "nan", "inf"] {
                XCTAssertNil(FreeUpKind.mode(kind: kindTarget.0, target: kindTarget.1, amount: bad), "\(bad)")
            }
            // Huge numbers are clamped, not a crash.
            XCTAssertNotNil(FreeUpKind.mode(kind: kindTarget.0, target: kindTarget.1, amount: "9999999999"))
            XCTAssertNotNil(FreeUpKind.mode(kind: kindTarget.0, target: kindTarget.1, amount: String(repeating: "9", count: 30)))
        }
    }
}
