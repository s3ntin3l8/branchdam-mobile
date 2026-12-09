import XCTest
@testable import BranchDAM

final class AppleTrashSyncObserverTests: XCTestCase {

    private var dbPath: String!

    override func setUp() {
        super.setUp()
        dbPath = NSTemporaryDirectory() + "trash_sync_test_\(UUID().uuidString).db"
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

    func testOffloadedDeletionSuppression() {
        let offloadedId = "ph://asset-offloaded-1"
        _ = BranchDamCoreBridge.shared.enqueueMedia(localPath: "/tmp/o1.jpg", filename: "o1.jpg", capturedAtUnix: 1000, localID: offloadedId)
        _ = BranchDamCoreBridge.shared.setMediaOffloaded(localID: offloadedId, isOffloaded: true)

        let event = AppleTrashSyncObserver.processRemovedAsset(
            localId: offloadedId,
            nodeUuid: "node-uuid-1",
            isOffloadedHandler: { _ in true }
        )
        // Offloaded items should suppress delete event dispatch
        XCTAssertNil(event)
    }

    /// PhotoKit removals don't know the server node UUID; the core
    /// resolves the local ID at sync time and drops never-uploaded media,
    /// so a non-offloaded removal always enqueues the event.
    func testRemovalWithoutNodeUuidEnqueuesDeleteEvent() {
        let event = AppleTrashSyncObserver.processRemovedAsset(
            localId: "ED3B7488-86C7-4186-9A16-86F0DC1D0A3D/L0/001",
            isOffloadedHandler: { _ in false }
        )
        XCTAssertNotNil(event)
    }
}
