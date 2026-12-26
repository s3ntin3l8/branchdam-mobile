import Photos
import XCTest
@testable import BranchDAM

final class AppleSafeSpaceManagerTests: XCTestCase {

    private var original: ReclaimAssetSnapshot { snapshot([.photo]) }

    private func snapshot(_ types: [PHAssetResourceType]) -> ReclaimAssetSnapshot {
        ReclaimAssetSnapshot(modifiedAt: Date(timeIntervalSince1970: 1_000), resourceTypes: types)
    }

    private var dbPath: String!

    override func setUp() {
        super.setUp()
        dbPath = NSTemporaryDirectory() + "safe_space_test_\(UUID().uuidString).db"
        _ = BranchDamCoreBridge.shared.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            devCleartextHosts: "localhost"
        )
    }

    override func tearDown() {
        BranchDamCoreBridge.shared.shutdown()
        try? FileManager.default.removeItem(atPath: dbPath)
        super.tearDown()
    }

    func testReclaimSafeSpace() {
        let candidates = [
            SafeSpaceCandidate(localId: "ph://verified-1", sizeBytes: Int64(45_000_000), isVerified: true),
            SafeSpaceCandidate(localId: "ph://unverified-2", sizeBytes: Int64(30_000_000), isVerified: false)
        ]
        var deletedIDs = [String]()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: candidates,
            engineReclaimHandler: { id in
                _ = BranchDamCoreBridge.shared.setMediaOffloaded(localID: id, isOffloaded: true)
                return (eligible: true, reason: "")
            },
            deletionHandler: { ids in
                deletedIDs.append(contentsOf: ids)
                return true
            },
            snapshotHandler: { id in
                XCTAssertEqual(id, "verified-1")
                return id == "verified-1" ? self.original : nil
            }
        )
        XCTAssertEqual(deletedIDs, ["ph://verified-1"])
        XCTAssertTrue(report.keptReasons.isEmpty)
        XCTAssertEqual(report.totalCandidates, 2)
        XCTAssertEqual(report.verifiedCount, 1)
        XCTAssertEqual(report.reclaimedCount, 1)
        XCTAssertEqual(report.estimatedBytesFreed, 45_000_000)

        // Verify offloaded flag was set on successful deletion
        XCTAssertTrue(BranchDamCoreBridge.shared.isMediaOffloaded(localID: "verified-1"))
    }

    func testReclaimRequiresCurrentEditEvenWhenOlderEditIsVerified() {
        let id = "P/L0/001"
        let oldHash = String(repeating: "a", count: 64)
        let currentHash = String(repeating: "b", count: 64)
        let currentID = id + "/edit/" + currentHash
        let edited = snapshot([.photo, .adjustmentData, .fullSizePhoto])
        var verified = Set([id, id + "/edit/" + oldHash])
        var recordedCurrentHash = currentHash

        func decide(_ state: ReclaimAssetSnapshot) -> AssetReclaimDecision {
            AppleSafeSpaceManager.decideReclaim(
                localId: "ph://" + id,
                engineReclaimHandler: { (verified.contains($0), "branchdam: VERIFIED_REQUIRED: missing") },
                snapshotHandler: { _ in state },
                editHashHandler: { _, _ in currentHash },
                recordedHashHandler: { localID in
                    if localID == currentID { return recordedCurrentHash }
                    return localID == id + "/edit" ? oldHash : ""
                }
            )
        }

        guard case .keep = decide(edited) else { return XCTFail("Approved an unverified edit") }
        guard case .delete = decide(original) else { return XCTFail("Kept a reverted original") }
        verified.insert(currentID)
        recordedCurrentHash = oldHash
        guard case .keep = decide(edited) else { return XCTFail("Approved an edit ID mapped to different bytes") }
        recordedCurrentHash = currentHash
        guard case .delete = decide(edited) else { return XCTFail("Kept a verified edit") }
    }

    func testReclaimKeepsAssetWithNewModificationDate() {
        assertAssetKept(afterApproval: ReclaimAssetSnapshot(
            modifiedAt: original.modifiedAt.addingTimeInterval(0.25), resourceTypes: original.resourceTypes
        ))
    }

    func testReclaimKeepsAssetWithNewResourceType() {
        assertAssetKept(afterApproval: ReclaimAssetSnapshot(
            modifiedAt: original.modifiedAt, resourceTypes: [.photo, .fullSizePhoto]
        ))
    }

    func testReclaimKeepsAssetThatBecomesUnreadable() {
        assertAssetKept(afterApproval: nil)
    }

    func testDeleteApprovedKeepsChangedAssetAndDeletesRestOfBatch() {
        let changedID = "changed-live-photo"
        let unchangedIDs = ["first", "last"]
        let livePhoto = snapshot([.photo, .pairedVideo])
        let approvals = [unchangedIDs[0], changedID, unchangedIDs[1]].compactMap { id -> ReclaimAssetApproval? in
            let decision = AppleSafeSpaceManager.decideReclaim(
                localId: id,
                engineReclaimHandler: passingGate,
                snapshotHandler: { _ in id == changedID ? livePhoto : self.original }
            )
            guard case .delete(let approval) = decision else {
                XCTFail("Expected approval for \(id)")
                return nil
            }
            return approval
        }
        let keptResourceIDs = [changedID, changedID + AssetResourcePlan.pairedVideoSuffix]
        var deletedIDs = [String]()
        var changeCount = 0
        let result = AppleSafeSpaceManager.deleteApproved(
            approvals,
            performChanges: { changes in
                changeCount += 1
                changes()
                for id in keptResourceIDs {
                    XCTAssertTrue(self.isOffloaded(id), "Rollback must wait until the change block returns")
                }
            },
            readAsset: { id -> (String, ReclaimAssetSnapshot)? in
                XCTAssertEqual(changeCount, 1)
                return (id, self.original)
            },
            deleteAssets: { deletedIDs = $0 }
        )

        XCTAssertEqual(changeCount, 1)
        XCTAssertEqual(result.deleted, 2)
        XCTAssertEqual(result.kept, 1)
        XCTAssertNil(result.failure)
        XCTAssertEqual(deletedIDs, unchangedIDs)
        for id in keptResourceIDs {
            XCTAssertFalse(isOffloaded(id))
        }
        for id in unchangedIDs {
            XCTAssertTrue(isOffloaded(id))
        }
    }

    private func assertAssetKept(afterApproval current: ReclaimAssetSnapshot?, file: StaticString = #filePath, line: UInt = #line) {
        let id = "changed-asset"
        var snapshot: ReclaimAssetSnapshot? = original
        var approved = false
        var deleted = false
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: [SafeSpaceCandidate(localId: id, sizeBytes: 100, isVerified: true)],
            engineReclaimHandler: { approvedID in
                XCTAssertTrue(BranchDamCoreBridge.shared.setMediaOffloaded(localID: approvedID, isOffloaded: true))
                approved = true
                snapshot = current
                return (eligible: true, reason: "")
            },
            deletionHandler: { _ in
                deleted = true
                return true
            },
            snapshotHandler: { _ in snapshot }
        )

        XCTAssertTrue(approved, file: file, line: line)
        XCTAssertFalse(deleted, file: file, line: line)
        XCTAssertEqual(report.keptReasons, [AppleSafeSpaceManager.assetChangedReason], file: file, line: line)
        XCTAssertEqual(report.reclaimedCount, 0, file: file, line: line)
        XCTAssertEqual(report.estimatedBytesFreed, 0, file: file, line: line)
        XCTAssertFalse(BranchDamCoreBridge.shared.isMediaOffloaded(localID: id), file: file, line: line)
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
            snapshotHandler: { _ in self.snapshot([.photo]) }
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
            snapshotHandler: { _ in self.snapshot(types) },
            editHashHandler: { _, _ in "legacy-edit-hash" },
            recordedHashHandler: { $0.hasSuffix("/edit") ? "legacy-edit-hash" : "" }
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
            snapshotHandler: { _ in self.snapshot([.photo, .pairedVideo]) }
        )
        XCTAssertTrue(BranchDamCoreBridge.isNativeCoreLinked)
        XCTAssertFalse(deleteCalled)
        XCTAssertFalse(isOffloaded("live-unqueued"))
        XCTAssertFalse(isOffloaded("live-unqueued/pairedVideo"))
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

    func testSecondStillWithIneligibleCompanionIsKept() {
        let second = reclaim("raw-jpeg", types: [.photo, .alternatePhoto], failing: "raw-jpeg/alternatePhoto")
        XCTAssertFalse(second.deleteCalled)
        XCTAssertFalse(isOffloaded("raw-jpeg"))
    }

    func testEditedAssetIsKeptUntilBothPassAndFlagsBothWhenReclaimed() {
        let kept = reclaim("edited-kept", types: [.photo, .adjustmentData, .fullSizePhoto], failing: "edited-kept/edit")
        XCTAssertFalse(kept.deleteCalled)
        XCTAssertEqual(kept.report.reclaimedCount, 0)
        XCTAssertEqual(kept.report.keptReasons.count, 1)
        XCTAssertFalse(isOffloaded("edited-kept"))
        XCTAssertFalse(isOffloaded("edited-kept/edit"))

        let ok = reclaim("edited-ok", types: [.photo, .adjustmentData, .fullSizePhoto])
        XCTAssertTrue(ok.deleteCalled)
        XCTAssertEqual(ok.report.reclaimedCount, 1)
        XCTAssertTrue(isOffloaded("edited-ok"))
        XCTAssertTrue(isOffloaded("edited-ok/edit"))
        XCTAssertNil(AppleTrashSyncObserver.processRemovedAsset(localId: "edited-ok"))
        XCTAssertNil(AppleTrashSyncObserver.processRemovedAsset(localId: "edited-ok/edit"))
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
                snapshotHandler: { _ in self.snapshot([.photo]) }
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

    func testBatchReclaimDeletesEveryEligibleAssetInOneCall() {
        let ids = (1...3).map { "one-prompt-\($0)" }
        var calls = [[String]]()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: ids.map { SafeSpaceCandidate(localId: $0, sizeBytes: 10, isVerified: true) },
            engineReclaimHandler: passingGate,
            deletionHandler: {
                calls.append($0)
                return true
            },
            snapshotHandler: { _ in self.original }
        )
        XCTAssertEqual(calls, [ids])
        XCTAssertEqual(report.reclaimedCount, 3)
        XCTAssertEqual(report.estimatedBytesFreed, 30)
        for id in ids {
            XCTAssertTrue(isOffloaded(id))
        }
    }

    func testCancelledBatchLeavesNoFlagAndKeepsEachReason() {
        let ids = ["cancel-live", "cancel-changed", "cancel-photo"]
        var changedSnapshot = original
        var calls = 0
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: ids.map { SafeSpaceCandidate(localId: $0, sizeBytes: 10, isVerified: true) },
            engineReclaimHandler: { id in
                // The second asset changes after it was approved.
                if id == "cancel-photo" { changedSnapshot = self.snapshot([.photo, .fullSizePhoto]) }
                return self.passingGate(id)
            },
            deletionHandler: { _ in
                calls += 1
                return false
            },
            snapshotHandler: { id in
                switch id {
                case "cancel-live": return self.snapshot([.photo, .pairedVideo])
                case "cancel-changed": return changedSnapshot
                default: return self.original
                }
            }
        )
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(report.reclaimedCount, 0)
        XCTAssertEqual(report.estimatedBytesFreed, 0)
        let cancelled = String(localized: "Deletion was cancelled or failed")
        XCTAssertEqual(report.keptReasons, [cancelled, AppleSafeSpaceManager.assetChangedReason, cancelled])
        for id in ids + ["cancel-live" + AssetResourcePlan.pairedVideoSuffix] {
            XCTAssertFalse(isOffloaded(id))
        }
    }

    func testChangedAssetIsLeftOutOfAnOtherwiseSuccessfulBatch() {
        let ids = ["mixed-first", "mixed-changed", "mixed-last"]
        var changedSnapshot = snapshot([.photo, .pairedVideo])
        var calls = [[String]]()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: zip(ids, [1, 10, 100]).map {
                SafeSpaceCandidate(localId: $0, sizeBytes: Int64($1), isVerified: true)
            },
            engineReclaimHandler: { id in
                // The second asset changes after it was approved.
                if id == "mixed-last" { changedSnapshot = self.original }
                return self.passingGate(id)
            },
            deletionHandler: {
                calls.append($0)
                return true
            },
            snapshotHandler: { $0 == "mixed-changed" ? changedSnapshot : self.original }
        )
        XCTAssertEqual(calls, [["mixed-first", "mixed-last"]])
        XCTAssertEqual(report.reclaimedCount, 2)
        XCTAssertEqual(report.estimatedBytesFreed, 101)
        XCTAssertEqual(report.keptReasons, [AppleSafeSpaceManager.assetChangedReason])
        XCTAssertTrue(isOffloaded("mixed-first"))
        XCTAssertTrue(isOffloaded("mixed-last"))
        XCTAssertFalse(isOffloaded("mixed-changed"))
        XCTAssertFalse(isOffloaded("mixed-changed" + AssetResourcePlan.pairedVideoSuffix))
    }

    func testKeptAssetDoesNotBlockOthersInBatch() {
        var deleted = [String]()
        let report = AppleSafeSpaceManager.reclaimSafeSpace(
            candidates: ["batch-kept", "batch-ok"].map {
                SafeSpaceCandidate(localId: $0, sizeBytes: 1, isVerified: true)
            },
            engineReclaimHandler: passingGate,
            deletionHandler: {
                deleted.append(contentsOf: $0)
                return true
            },
            snapshotHandler: { self.snapshot($0 == "batch-kept" ? [.photo, .adjustmentData] : [.photo]) }
        )
        XCTAssertEqual(deleted, ["batch-ok"])
        XCTAssertEqual(report.reclaimedCount, 1)
        XCTAssertEqual(report.keptReasons.count, 1)
    }
}
