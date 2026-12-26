import XCTest
import Photos
@testable import BranchDAM

/// Removals injected the way PhotoKit changes deliver them, against a fake
/// engine. Mirrors Android's `TrashSyncObserverTest`.
final class AppleDeleteSyncTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var engine: FakeDeleteSyncEngine!
    private var pending: PendingServerTrashStore!
    private var cursor: CameraRollCursorStore!
    private var observer: PhotoKitObserver!
    private var serverDeletes: ServerRemovalDeletes!

    override func setUp() {
        super.setUp()
        suiteName = "delete_sync_\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        engine = FakeDeleteSyncEngine()
        pending = PendingServerTrashStore(defaults: defaults)
        cursor = CameraRollCursorStore(defaults: defaults)
        observer = PhotoKitObserver(cursor: cursor)
        serverDeletes = ServerRemovalDeletes(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func remove(_ ids: [String], access: PHAuthorizationStatus = .authorized) -> Bool {
        observer.recordRemovals(ids, engine: engine, pending: pending,
                                defaults: defaults, serverDeletes: serverDeletes, access: access)
    }

    func testDeleteDefaultSetsTheScope() {
        for (value, scope) in [("trash", "everywhere"), ("ignore", "here"),
                               ("hide_and_review", "review"), ("", "")] {
            engine.events = []
            defaults.removeObject(forKey: BranchDamKeys.deleteDefaultLast.rawValue)
            engine.defaultValue = value
            XCTAssertTrue(remove(["A"]))
            XCTAssertEqual(engine.events, [.init(localID: "A", scope: scope)])
        }
        XCTAssertEqual(pending.items(), [])
    }

    func testAskQueuesTheQuestionInsteadOfAnEvent() {
        engine.defaultValue = "ask"
        engine.statuses = ["A": "COMPLETED", "A/pairedVideo": "PENDING", "B": "FAILED"]
        engine.info["A"] = LocalMediaInfo(fileName: "IMG_1.HEIC", nodeUuid: "node-a")

        XCTAssertTrue(remove(["A", "B"]))

        XCTAssertEqual(engine.events, [])
        XCTAssertEqual(pending.items(), [PendingServerTrash(
            assetID: "A", localIDs: ["A", "A/pairedVideo"], fileName: "IMG_1.HEIC", nodeUuid: "node-a"
        )])
        // Persisted, and a replay of the same change adds nothing.
        XCTAssertTrue(remove(["A"]))
        XCTAssertEqual(PendingServerTrashStore(defaults: defaults).items().count, 1)
    }

    func testTheLastKnownDefaultIsUsedBeforeAHandshake() {
        engine.statuses = ["A": "COMPLETED"]
        AppleTrashSyncObserver.rememberDeleteDefault("ask", defaults: defaults)
        engine.defaultValue = ""
        XCTAssertTrue(remove(["A"]))
        XCTAssertEqual(engine.events, [])
        XCTAssertEqual(pending.items().map(\.assetID), ["A"])
    }

    func testReclaimedDownloadedAndServerRemovedAreNotAskedAbout() {
        engine.defaultValue = "ask"
        engine.statuses = ["offloaded": "OFFLOADED", "saved": "COMPLETED", "gone": "COMPLETED",
                           "gone/pairedVideo": "COMPLETED"]
        engine.downloaded = ["saved"]
        engine.removedByServer = ["gone"]

        XCTAssertTrue(remove(["offloaded", "saved", "gone", "never-uploaded"]))

        XCTAssertEqual(pending.items(), [])
        XCTAssertEqual(engine.events, [])
    }

    func testServerRemovalIsNotReportedBack() {
        engine.defaultValue = "trash"
        engine.removedByServer = ["A"]
        engine.statuses = ["A/pairedVideo": "COMPLETED"]
        XCTAssertTrue(remove(["A"]))
        XCTAssertEqual(engine.events, [])
    }

    func testEngineFailuresLeaveTheRemovalForNextTime() {
        engine.defaultValue = "ask"
        engine.statuses = ["A": "COMPLETED"]
        engine.downloadedCheckFails = true
        XCTAssertFalse(remove(["A"]))
        XCTAssertEqual(pending.items(), [])

        engine.defaultValue = "trash"
        engine.enqueueFails = true
        XCTAssertFalse(remove(["A"]))
    }

    func testAnsweringSendsTheChosenScope() {
        pending.add(PendingServerTrash(assetID: "A", localIDs: ["A", "A/pairedVideo"]))
        pending.add(PendingServerTrash(assetID: "B", localIDs: ["B"]))
        pending.add(PendingServerTrash(assetID: "C", localIDs: ["C"]))

        XCTAssertEqual(answer(["A"], alsoOnServer: true), 1)
        XCTAssertEqual(answer(["B"], alsoOnServer: false), 1)

        XCTAssertEqual(engine.events, [
            .init(localID: "A", scope: "everywhere"),
            .init(localID: "A/pairedVideo", scope: "everywhere"),
            .init(localID: "B", scope: "here")
        ])
        XCTAssertEqual(pending.items().map(\.assetID), ["C"])

        engine.enqueueFails = true
        XCTAssertEqual(answer(["C"], alsoOnServer: true), 0)
        XCTAssertEqual(pending.items().map(\.assetID), ["C"])
    }

    func testRestoredPhotoNeedsNoAnswer() {
        pending.add(PendingServerTrash(assetID: "A", localIDs: ["A"]))
        cursor.addRemovedAssets(["A"])
        restore(present: ["A"])
        XCTAssertEqual(pending.items(), [])
    }

    // MARK: - Restores

    func testDeleteThenRecoverSendsOneRestore() {
        for value in ["trash", "hide_and_review"] {
            engine.events = []
            engine.restoreEvents = []
            engine.restoreCalls = []
            engine.defaultValue = value
            XCTAssertTrue(remove(["A"]))

            restore(present: ["A"])
            let firstPassCalls = engine.restoreCalls
            XCTAssertFalse(firstPassCalls.isEmpty)
            restore(present: ["A"])
            // The id is forgotten, so the engine is not asked again.
            XCTAssertEqual(engine.restoreCalls, firstPassCalls)

            XCTAssertEqual(engine.restoreEvents, ["A"])
            XCTAssertEqual(cursor.removedAssetIDs, [])
        }
    }

    func testDeleteAndNeverRecoverSendsNoRestore() {
        engine.defaultValue = "hide_and_review"
        XCTAssertTrue(remove(["A"]))

        restore(present: [])

        XCTAssertEqual(engine.restoreCalls, [])
        XCTAssertEqual(cursor.removedAssetIDs, ["A"])
    }

    func testOffloadSendsNothing() {
        engine.defaultValue = "hide_and_review"
        engine.statuses = ["A": "OFFLOADED"]
        XCTAssertTrue(remove(["A"]))

        restore(present: ["A"])

        XCTAssertEqual(engine.events, [])
        XCTAssertEqual(engine.restoreCalls, [])
    }

    func testLimitedAccessSelectionChangeSendsNothing() {
        for value in ["trash", "ask", "hide_and_review"] {
            engine.defaultValue = value
            engine.statuses = ["A": "COMPLETED"]

            // Deselected, then selected again.
            XCTAssertTrue(remove(["A"], access: .limited))
            restore(present: ["A"])
        }
        XCTAssertEqual(engine.events, [])
        XCTAssertEqual(engine.restoreCalls, [])
        XCTAssertEqual(pending.items(), [])
    }

    func testRemovedIDsSurviveARestart() {
        engine.defaultValue = "hide_and_review"
        XCTAssertTrue(remove(["A"]))

        cursor = CameraRollCursorStore(defaults: defaults)
        observer = PhotoKitObserver(cursor: cursor)
        restore(present: ["A"])

        XCTAssertEqual(engine.restoreEvents, ["A"])
    }

    func testRemovedIDsAreForgottenAfterFortyDays() {
        let day: TimeInterval = 24 * 3600
        for (age, remembered) in [(39 * day, ["A"]), (41 * day, [])] {
            CameraRollCursorStore(defaults: defaults, now: { Date().addingTimeInterval(-age) })
                .addRemovedAssets(["A"])
            XCTAssertEqual(cursor.removedAssetIDs, remembered)
        }
    }

    private func restore(present: [String]) {
        observer.recordRestorations(statuses: [:], present: { $0.filter(present.contains) },
                                    engine: engine, pending: pending, serverDeletes: serverDeletes)
    }

    // MARK: - Server removals

    private func removals(
        present: [String],
        status: PHAuthorizationStatus = .authorized,
        delete: @escaping @Sendable ([String]) throws -> [String] = { $0 }
    ) -> AppleServerRemovals {
        AppleServerRemovals(
            engine: engine,
            deletes: serverDeletes,
            presentAssetIDs: { ids in ids.filter(present.contains) },
            authorization: { status },
            deleteAssets: delete
        )
    }

    func testOffersOneItemPerAssetAndAnswersGoneOnesNotFound() {
        engine.removals = [
            PendingRemoval(id: 1, localId: "A", fileName: "a.heic"),
            PendingRemoval(id: 2, localId: "A/pairedVideo", fileName: "a.mov"),
            PendingRemoval(id: 3, localId: "gone", fileName: "g.jpg"),
            PendingRemoval(id: 4, localId: "B/edit", fileName: "b_edit.jpg")
        ]
        let items = removals(present: ["A", "B"]).pendingItems()

        // B's own file was not trashed, so B is kept and its removal declined.
        XCTAssertEqual(items, [ServerRemovalItem(assetID: "A", fileName: "a.heic", removalIDs: [1, 2])])
        XCTAssertEqual(engine.recorded, [[3: "not_found", 4: "declined"]])
    }

    func testCompanionOnlyRemovalsAreDeclinedWithoutDeleting() {
        let version = "A/edit/" + String(repeating: "a", count: 64)
        engine.removals = [
            PendingRemoval(id: 1, localId: "A/pairedVideo", fileName: "a.mov"),
            PendingRemoval(id: 2, localId: "A/alternatePhoto", fileName: "a.dng"),
            PendingRemoval(id: 3, localId: "A/edit", fileName: "a_edit.jpg"),
            PendingRemoval(id: 4, localId: version, fileName: "a_edit_2.jpg")
        ]
        let server = removals(present: ["A"]) { _ in XCTFail("Nothing to delete"); return [] }

        XCTAssertEqual(server.pendingItems(), [])
        XCTAssertEqual(engine.recorded, [[1: "declined", 2: "declined", 3: "declined", 4: "declined"]])
    }

    /// Recording also sends the answers, so it must not hold the lock.
    func testPendingItemsRecordsOutsideTheDeletionLock() {
        engine.removals = [PendingRemoval(id: 1, localId: "gone", fileName: "g.jpg")]
        var lockWasFree = false
        engine.onRecord = {
            lockWasFree = AppleSafeSpaceManager.deletionLock.try()
            if lockWasFree { AppleSafeSpaceManager.deletionLock.unlock() }
        }
        _ = removals(present: []).pendingItems()
        XCTAssertEqual(engine.recorded, [[1: "not_found"]])
        XCTAssertTrue(lockWasFree)
    }

    func testDownloadedCopyIsNotReportedUnderAFixedDeleteSetting() {
        engine.statuses = ["A": "COMPLETED"]
        engine.downloaded = ["A"]
        for setting in ["trash", "ignore", "hide_and_review"] {
            engine.defaultValue = setting
            XCTAssertTrue(remove(["A"]))
        }
        XCTAssertEqual(engine.events, [])

        engine.downloadedCheckFails = true
        XCTAssertFalse(remove(["A"]), "An unreadable answer is retried")
        XCTAssertEqual(engine.events, [])
    }

    func testLimitedAccessDoesNotAnswerForUnseenPhotos() {
        engine.removals = [
            PendingRemoval(id: 1, localId: "unseen", fileName: "u.jpg"),
            PendingRemoval(id: 2, localId: "seen/edit", fileName: "s_edit.jpg")
        ]
        XCTAssertEqual(removals(present: ["seen"], status: .limited).pendingItems(), [])
        XCTAssertEqual(engine.recorded, [])
    }

    func testRemovalAnswersRemovedAndDeclined() {
        let items = [
            ServerRemovalItem(assetID: "A", fileName: "a", removalIDs: [1, 2]),
            ServerRemovalItem(assetID: "B", fileName: "b", removalIDs: [3])
        ]
        list(items)
        let outcome = removals(present: []).apply(items: items, removeAssetIDs: ["A"])
        XCTAssertEqual(outcome, .done(removed: 1))
        XCTAssertEqual(engine.recorded, [[1: "removed", 2: "removed", 3: "declined"]])
    }

    func testCancelledDialogRecordsNothing() {
        let items = [
            ServerRemovalItem(assetID: "A", fileName: "a", removalIDs: [1]),
            ServerRemovalItem(assetID: "B", fileName: "b", removalIDs: [2])
        ]
        list(items)
        let server = removals(present: []) { _ in throw NSError(domain: "PHPhotosErrorDomain", code: 3072) }
        XCTAssertEqual(server.apply(items: items, removeAssetIDs: ["A"]), .cancelled)
        XCTAssertEqual(engine.recorded, [])
        XCTAssertEqual(serverDeletes.assetIDs(), [])
    }

    func testCancelledOnTheServerIsNotDeleted() {
        let items = [ServerRemovalItem(assetID: "A", fileName: "a", removalIDs: [1])]
        engine.removals = []
        let server = removals(present: []) { _ in XCTFail("Nothing to delete"); return [] }
        XCTAssertEqual(server.apply(items: items, removeAssetIDs: ["A"]), .done(removed: 0))
        XCTAssertEqual(engine.recorded, [])
    }

    /// The answer is lost (write failed, app killed, or the server cancelled
    /// while the dialog was open): the delete still is not reported back.
    func testDeleteForTheServerIsNotReportedBackWithoutAStoredAnswer() {
        let items = [ServerRemovalItem(assetID: "A", fileName: "a", removalIDs: [1])]
        list(items)
        engine.recordFails = true
        _ = removals(present: []).apply(items: items, removeAssetIDs: ["A"])

        // The next refresh answers `removed`, not `not_found`.
        engine.recordFails = false
        engine.recorded = []
        _ = removals(present: []).pendingItems()
        XCTAssertEqual(engine.recorded, [[1: "removed"]])

        engine.defaultValue = "trash"
        XCTAssertTrue(remove(["A"]))
        XCTAssertEqual(engine.events, [])
        XCTAssertEqual(serverDeletes.assetIDs(), [])
    }

    private func list(_ items: [ServerRemovalItem]) {
        engine.removals = items.flatMap { item in
            item.removalIDs.enumerated().map { index, id in
                PendingRemoval(id: id, localId: index == 0 ? item.assetID : item.assetID + "/pairedVideo",
                               fileName: item.fileName)
            }
        }
    }

    private func answer(_ ids: Set<String>, alsoOnServer: Bool) -> Int {
        AppleTrashSyncObserver.answerPending(
            assetIDs: ids, alsoOnServer: alsoOnServer, engine: engine, pending: pending
        )
    }
}

final class FakeDeleteSyncEngine: DeleteSyncEngine, @unchecked Sendable {
    struct Event: Equatable {
        let localID: String
        let scope: String
    }

    var statuses = [String: String]()
    var defaultValue = ""
    var downloaded = Set<String>()
    var downloadedCheckFails = false
    var removedByServer = Set<String>()
    var enqueueFails = false
    var recordFails = false
    var onRecord: (() -> Void)?
    var info = [String: LocalMediaInfo]()
    var removals = [PendingRemoval]()
    var events = [Event]()
    var restoreCalls = [String]()
    var restoreEvents = [String]()
    var restoreFails = false
    var recorded = [[Int64: String]]()

    func allMediaStatuses() -> [String: String]? { statuses }
    func loadMediaStatus(localID: String) -> String? { statuses[localID] ?? "NOT_ENQUEUED" }
    func isMediaOffloaded(localID: String) -> Bool { statuses[localID] == "OFFLOADED" }
    func isDownloadedCopy(localID: String) -> Bool? {
        downloadedCheckFails ? nil : downloaded.contains(localID)
    }
    func isRemovedByServer(localID: String) -> Bool? { removedByServer.contains(localID) }
    func enqueueDeleteEvent(localID: String, scope: String) -> String {
        guard !enqueueFails else { return "" }
        events.append(Event(localID: localID, scope: scope))
        return "event-\(events.count)"
    }
    /// Answers like the core: only a delete sent with `everywhere` or
    /// `review` hid the item, and it is restored once.
    func enqueueRestoreEvent(localID: String) -> String? {
        guard !restoreFails else { return nil }
        restoreCalls.append(localID)
        let hidden = events.contains { $0.localID == localID && ["everywhere", "review"].contains($0.scope) }
        guard hidden, !restoreEvents.contains(localID) else { return "" }
        restoreEvents.append(localID)
        return "restore-\(restoreEvents.count)"
    }
    func deleteAction() -> String { defaultValue }
    func localMediaInfo(localID: String) -> LocalMediaInfo? { info[localID] }
    func pendingRemovals() -> [PendingRemoval]? { removals }
    func recordRemovalResults(_ results: [Int64: String]) -> Bool {
        onRecord?()
        guard !recordFails else { return false }
        recorded.append(results)
        return true
    }
}
