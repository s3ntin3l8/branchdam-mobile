import XCTest
@testable import BranchDAM

/// In-memory `ServerAssetListing`: each call either answers from `script`
/// at once or, when `gated`, waits until the test releases it, so a test
/// can finish a slow earlier load after a newer one.
final class FakeServerAssetListing: ServerAssetListing, @unchecked Sendable {
    private let lock = NSLock()
    private var waiting = [CheckedContinuation<ServerAssetList, Error>]()
    private(set) var calls = 0

    var result: Result<ServerAssetList, Error> = .success(ServerAssetList())
    var gated = false

    func listServerAssets() async throws -> ServerAssetList {
        let (isGated, answer) = begin()
        if !isGated { return try answer.get() }
        return try await withCheckedThrowingContinuation { cont in
            lock.withLock { waiting.append(cont) }
        }
    }

    private func begin() -> (Bool, Result<ServerAssetList, Error>) {
        lock.withLock {
            calls += 1
            return (gated, result)
        }
    }

    var waitingCount: Int {
        lock.lock(); defer { lock.unlock() }
        return waiting.count
    }

    /// Answers the `index`th gated call (in call order).
    func release(_ index: Int, with result: Result<ServerAssetList, Error>) {
        lock.lock()
        let cont = waiting[index]
        lock.unlock()
        cont.resume(with: result)
    }
}

private func asset(
    _ name: String,
    localId: String = "",
    offloaded: Bool = false,
    hash: String? = nil,
    serverOnly: Bool = false
) -> ServerAssetItem {
    ServerAssetItem(
        localId: localId,
        nodeUuid: "node-\(name)",
        blake3Hash: hash ?? "hash-\(name)",
        filename: name,
        sizeBytes: 10,
        capturedAtUnix: 1,
        isOffloaded: offloaded,
        lifecycleState: "ACTIVE",
        serverOnly: serverOnly
    )
}

@MainActor
final class ServerGalleryViewModelTests: XCTestCase {

    private func makeModel(_ fake: FakeServerAssetListing) -> ServerGalleryViewModel {
        ServerGalleryViewModel(listing: fake)
    }

    private func refresh(_ model: ServerGalleryViewModel) async {
        model.refresh()
        await model.loadTask?.value
    }

    private func spin(until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { await Task.yield() }
    }

    func testOffloadedAssetsAreCloudOnly() async {
        let fake = FakeServerAssetListing()
        fake.result = .success(ServerAssetList(assets: [asset("a.jpg", offloaded: true)]))
        let model = makeModel(fake)
        await refresh(model)
        XCTAssertEqual(model.items.map(\.storageStatus), [.cloudOnly])
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.loadError)
    }

    func testStorageStatusRule() {
        XCTAssertEqual(asset("a", localId: "L1", offloaded: true).storageStatus, .cloudOnly)
        XCTAssertEqual(asset("b", localId: "L1").storageStatus, .onDevice)
        // No local row and not offloaded: backed up, never on device.
        XCTAssertEqual(asset("c").storageStatus, .backedUp)
    }

    func testServerOnlyIsSeparateFromCloudOnly() {
        XCTAssertEqual(asset("a", offloaded: true, serverOnly: true).storageStatus, .serverOnly)
        XCTAssertEqual(asset("b", offloaded: true).storageStatus, .cloudOnly)
    }

    func testDecodesTypeVerificationTierAndServerOnly() throws {
        let json = Data("""
        {"nodeUuid":"n","isOffloaded":true,"mimeType":"video/mp4","verified":true,
         "tier":"TIER3_MASTER_ARCHIVE","serverOnly":true}
        """.utf8)
        let item = try JSONDecoder().decode(ServerAssetItem.self, from: json)
        XCTAssertEqual(item.mimeType, "video/mp4")
        XCTAssertEqual(item.verified, true)
        XCTAssertEqual(item.tier, "TIER3_MASTER_ARCHIVE")
        XCTAssertTrue(item.serverOnly)
        XCTAssertEqual(item.storageStatus, .serverOnly)
    }

    /// An older core sends none of the newer keys.
    func testDecodesWithoutTheNewerKeys() throws {
        let json = Data(#"{"nodeUuid":"n","isOffloaded":true}"#.utf8)
        let item = try JSONDecoder().decode(ServerAssetItem.self, from: json)
        XCTAssertEqual(item.mimeType, "")
        XCTAssertNil(item.verified)
        XCTAssertEqual(item.tier, "")
        XCTAssertFalse(item.serverOnly)
        XCTAssertEqual(item.storageStatus, .cloudOnly)
    }

    func testFailedRefreshKeepsPreviousListAndSetsLoadError() async {
        let fake = FakeServerAssetListing()
        fake.result = .success(ServerAssetList(truncated: true, assets: [asset("a.jpg", offloaded: true)]))
        let model = makeModel(fake)
        await refresh(model)
        fake.result = .failure(NSError(domain: "t", code: 1, userInfo: [NSLocalizedDescriptionKey: "boom"]))
        await refresh(model)
        XCTAssertEqual(model.items.count, 1)
        XCTAssertTrue(model.truncated)
        XCTAssertEqual(model.loadError, "boom")
        XCTAssertFalse(model.isLoading)
        XCTAssertFalse(model.needsRepair)
    }

    func testAuthFailedGivesRepairMessage() async {
        let fake = FakeServerAssetListing()
        fake.result = .failure(NSError(
            domain: "Branchdam", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "branchdam: AUTH_FAILED: key rejected"]
        ))
        let model = makeModel(fake)
        await refresh(model)
        XCTAssertEqual(model.loadError, "Device not authorised — re-pair it in Settings")
        XCTAssertTrue(model.needsRepair)
    }

    func testEngineNotReadyGivesNotReadyMessage() async {
        let fake = FakeServerAssetListing()
        fake.result = .failure(ServerAssetsEngineNotReady())
        let model = makeModel(fake)
        await refresh(model)
        XCTAssertEqual(model.loadError, "branchDAM is not ready yet. Try again in a moment.")
        XCTAssertFalse(model.needsRepair)
    }

    func testSecondRefreshSupersedesSlowFirst() async {
        let fake = FakeServerAssetListing()
        fake.gated = true
        let model = makeModel(fake)
        model.refresh()
        let first = model.loadTask
        await spin { fake.waitingCount == 1 }
        model.refresh()
        let second = model.loadTask
        await spin { fake.waitingCount == 2 }

        fake.release(1, with: .success(ServerAssetList(assets: [asset("new.jpg", offloaded: true)])))
        await second?.value
        XCTAssertEqual(model.items.map(\.filename), ["new.jpg"])
        XCTAssertFalse(model.isLoading)

        // The slow first load finishing late must not overwrite the newer one,
        // nor fail over it.
        fake.release(0, with: .success(ServerAssetList(assets: [asset("old.jpg", offloaded: true)])))
        await first?.value
        XCTAssertEqual(model.items.map(\.filename), ["new.jpg"])
        XCTAssertNil(model.loadError)
    }

    func testSupersededFailureDoesNotSetLoadError() async {
        let fake = FakeServerAssetListing()
        fake.gated = true
        let model = makeModel(fake)
        model.refresh()
        let first = model.loadTask
        await spin { fake.waitingCount == 1 }
        model.refresh()
        let second = model.loadTask
        await spin { fake.waitingCount == 2 }
        fake.release(0, with: .failure(NSError(domain: "t", code: 1)))
        await first?.value
        XCTAssertNil(model.loadError)
        XCTAssertTrue(model.isLoading)
        fake.release(1, with: .success(ServerAssetList()))
        await second?.value
        XCTAssertFalse(model.isLoading)
    }

    func testFiltersSelectByStorageStatus() async {
        let fake = FakeServerAssetListing()
        fake.result = .success(ServerAssetList(assets: [
            asset("cloud.jpg", offloaded: true),
            asset("device.jpg", localId: "L1"),
            asset("backed.jpg"),
            asset("server.jpg", offloaded: true, serverOnly: true),
        ]))
        let model = makeModel(fake)
        await refresh(model)
        XCTAssertEqual(model.filteredItems.count, 4)
        model.filter = .cloudOnly
        XCTAssertEqual(model.filteredItems.map(\.filename), ["cloud.jpg"])
        model.filter = .onDevice
        XCTAssertEqual(model.filteredItems.map(\.filename), ["device.jpg"])
        model.filter = .serverOnly
        XCTAssertEqual(model.filteredItems.map(\.filename), ["server.jpg"])
        model.filter = .all
        XCTAssertEqual(model.filteredItems.count, 4)
    }

    func testSearchMatchesFilenameNodeAndHashCaseInsensitively() async {
        let fake = FakeServerAssetListing()
        fake.result = .success(ServerAssetList(assets: [
            asset("Beach.JPG", offloaded: true, hash: "AAAA1111"),
            asset("city.jpg", offloaded: true, hash: "BBBB2222"),
        ]))
        let model = makeModel(fake)
        await refresh(model)
        model.searchQuery = "beach"
        XCTAssertEqual(model.filteredItems.map(\.filename), ["Beach.JPG"])
        model.searchQuery = "  bbbb2222 "
        XCTAssertEqual(model.filteredItems.map(\.filename), ["city.jpg"])
        model.searchQuery = "node-city"
        XCTAssertEqual(model.filteredItems.map(\.filename), ["city.jpg"])
        model.searchQuery = "nope"
        XCTAssertTrue(model.filteredItems.isEmpty)
        model.searchQuery = "beach"
        model.filter = .onDevice
        XCTAssertTrue(model.filteredItems.isEmpty)
    }

    func testTruncatedIsExposed() async {
        let fake = FakeServerAssetListing()
        fake.result = .success(ServerAssetList(truncated: true, assets: []))
        let model = makeModel(fake)
        XCTAssertFalse(model.truncated)
        await refresh(model)
        XCTAssertTrue(model.truncated)
    }
}
