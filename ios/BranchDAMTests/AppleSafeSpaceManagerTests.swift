import Photos
import XCTest
@testable import BranchDAM

final class AppleSafeSpaceManagerTests: XCTestCase {

    override func setUp() {
        super.setUp()
        _ = BranchDamCoreBridge.shared.initialize(
            dbPath: NSTemporaryDirectory() + "safe_space_test_\(UUID().uuidString).db",
            baseURL: "http://localhost:8080"
        )
    }

    func testReclaimSafeSpace() {
        let candidates = [
            SafeSpaceCandidate(localId: "ph://verified-1", sizeBytes: Int64(45_000_000), isVerified: true),
            SafeSpaceCandidate(localId: "ph://unverified-2", sizeBytes: Int64(30_000_000), isVerified: false)
        ]
        _ = BranchDamCoreBridge.shared.enqueueMedia(localPath: "/tmp/v1.jpg", filename: "v1.jpg", capturedAtUnix: 1000, localID: "ph://verified-1")
        _ = BranchDamCoreBridge.shared.enqueueMedia(localPath: "/tmp/u2.jpg", filename: "u2.jpg", capturedAtUnix: 1000, localID: "ph://unverified-2")

        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: candidates,
            engineReclaimHandler: { id in
                _ = BranchDamCoreBridge.shared.setMediaOffloaded(localID: id, isOffloaded: true)
                return (eligible: true, reason: "")
            },
            deletionHandler: { _ in true },
            resourceTypesHandler: { _ in [.photo] }
        )
        XCTAssertEqual(report.totalCandidates, 2)
        XCTAssertEqual(report.verifiedCount, 1)
        XCTAssertEqual(report.reclaimedCount, 1)
        XCTAssertEqual(report.estimatedBytesFreed, 45_000_000)

        // Verify offloaded flag was set on successful deletion
        XCTAssertTrue(BranchDamCoreBridge.shared.isMediaOffloaded(localID: "ph://verified-1"))
    }

    func testReclaimSafeSpace_DeletionFailure() {
        let candidates = [
            SafeSpaceCandidate(localId: "ph://verified-fail", sizeBytes: Int64(50_000_000), isVerified: true)
        ]

        // When deletion fails, reclaimedCount should not increment and offloaded should not be set
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: candidates,
            engineReclaimHandler: passingGate,
            deletionHandler: { _ in false },
            resourceTypesHandler: { _ in [.photo] }
        )
        XCTAssertEqual(report.totalCandidates, 1)
        XCTAssertEqual(report.verifiedCount, 1)
        XCTAssertEqual(report.reclaimedCount, 0)
        XCTAssertEqual(report.estimatedBytesFreed, 0)

        XCTAssertFalse(BranchDamCoreBridge.shared.isMediaOffloaded(localID: "ph://verified-fail"))
    }

    /// Like the engine gate, flags an ID offloaded as it passes it.
    private func passingGate(_ id: String) -> (eligible: Bool, reason: String) {
        _ = BranchDamCoreBridge.shared.setMediaOffloaded(localID: id, isOffloaded: true)
        return (eligible: true, reason: "")
    }

    private func isOffloaded(_ id: String) -> Bool {
        BranchDamCoreBridge.shared.isMediaOffloaded(localID: id)
    }

    private func reclaim(
        _ id: String,
        types: [PHAssetResourceType],
        failing: String? = nil,
        deletes: Bool = true
    ) -> (report: AppleSafeSpaceReport, deleteCalled: Bool) {
        var deleteCalled = false
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [SafeSpaceCandidate(localId: id, sizeBytes: 1, isVerified: true)],
            engineReclaimHandler: { localId in
                localId == failing ? (eligible: false, reason: "no copy") : self.passingGate(localId)
            },
            deletionHandler: { _ in
                deleteCalled = true
                return deletes
            },
            resourceTypesHandler: { _ in types }
        )
        return (report, deleteCalled)
    }

    func testLivePhotoWithIneligibleVideoIsKept() {
        let result = reclaim("live-kept", types: [.photo, .pairedVideo], failing: "live-kept/pairedVideo")
        XCTAssertFalse(result.deleteCalled)
        XCTAssertEqual(result.report.reclaimedCount, 0)
        XCTAssertEqual(result.report.keptReasons.count, 1)
        XCTAssertFalse(isOffloaded("live-kept"))
        XCTAssertFalse(isOffloaded("live-kept/pairedVideo"))
    }

    /// The real gate, with nothing queued for the video (or the still).
    func testLivePhotoWithUnqueuedVideoIsKept() {
        var deleteCalled = false
        _ = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [SafeSpaceCandidate(localId: "live-unqueued", sizeBytes: 1, isVerified: true)],
            engineReclaimHandler: { id in
                id == "live-unqueued" ? self.passingGate(id) : BranchDamCoreBridge.shared.reclaimSafeSpace(localID: id)
            },
            deletionHandler: { _ in
                deleteCalled = true
                return true
            },
            resourceTypesHandler: { _ in [.photo, .pairedVideo] }
        )
        #if canImport(branchdam)
        XCTAssertFalse(deleteCalled)
        XCTAssertFalse(isOffloaded("live-unqueued"))
        XCTAssertFalse(isOffloaded("live-unqueued/pairedVideo"))
        #endif
    }

    func testReclaimedLivePhotoFlagsBothIDsAndQueuesNoDelete() {
        let result = reclaim("live-ok", types: [.photo, .pairedVideo])
        XCTAssertTrue(result.deleteCalled)
        XCTAssertEqual(result.report.reclaimedCount, 1)
        XCTAssertTrue(isOffloaded("live-ok"))
        XCTAssertTrue(isOffloaded("live-ok/pairedVideo"))
        XCTAssertNil(AppleTrashSyncObserver.processRemovedAsset(localId: "live-ok"))
        XCTAssertNil(AppleTrashSyncObserver.processRemovedAsset(localId: "live-ok/pairedVideo"))
    }

    func testSecondStillOrEditedRenditionIsKept() {
        let second = reclaim("raw-jpeg", types: [.photo, .alternatePhoto], failing: "raw-jpeg/alternatePhoto")
        XCTAssertFalse(second.deleteCalled)
        XCTAssertFalse(isOffloaded("raw-jpeg"))

        let edited = reclaim("edited", types: [.photo, .adjustmentData, .fullSizePhoto])
        XCTAssertFalse(edited.deleteCalled)
        XCTAssertEqual(edited.report.keptReasons.count, 1)
        XCTAssertFalse(isOffloaded("edited"))
    }

    func testDeletionFailureRollsBackEveryFlag() {
        let result = reclaim("live-cancel", types: [.photo, .pairedVideo], deletes: false)
        XCTAssertTrue(result.deleteCalled)
        XCTAssertEqual(result.report.reclaimedCount, 0)
        XCTAssertFalse(isOffloaded("live-cancel"))
        XCTAssertFalse(isOffloaded("live-cancel/pairedVideo"))
    }

    func testKeptReasonTellsTransientFailureFromMissingCopy() {
        func reason(_ engineReason: String) -> AssetReclaimDecision {
            AppleSafeSpaceManager.decideReclaim(
                localId: "reason",
                engineReclaimHandler: { _ in (eligible: false, reason: engineReason) },
                resourceTypesHandler: { _ in [.photo] }
            )
        }
        XCTAssertEqual(
            reason("branchdam: INTERNAL: reclaim transient: timeout"),
            .keep(reason: "It could not be checked. Try again later")
        )
        XCTAssertEqual(
            reason("branchdam: VERIFIED_REQUIRED: reclaim ineligible: no-local-hash"),
            .keep(reason: "It has no verified copy on the server, or changed since its backup")
        )
    }

    func testKeptAssetDoesNotBlockOthersInBatch() {
        var deleted = [String]()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: ["batch-kept", "batch-ok"].map {
                SafeSpaceCandidate(localId: $0, sizeBytes: 1, isVerified: true)
            },
            engineReclaimHandler: passingGate,
            deletionHandler: {
                deleted.append($0)
                return true
            },
            resourceTypesHandler: { $0 == "batch-kept" ? [.photo, .fullSizePhoto] : [.photo] }
        )
        XCTAssertEqual(deleted, ["batch-ok"])
        XCTAssertEqual(report.reclaimedCount, 1)
        XCTAssertEqual(report.keptReasons.count, 1)
    }
}
