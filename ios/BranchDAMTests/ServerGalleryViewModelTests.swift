import Photos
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

// MARK: - Save to iPhone

private final class FakeServerAssetSaving: ServerAssetSaving, @unchecked Sendable {
    private let lock = NSLock()
    var events = [String]()
    var pendingImports = Set<String>()
    var downloadError: Error?
    var recordError: Error?
    /// When set, only the nth `recordDownloadedMedia` call (1-based) throws.
    var failingRecordCall: (number: Int, error: Error)?
    private var recordCalls = 0
    var cancelCalled = false
    var downloadCalls = 0
    var progress: ServerDownloadProgress?
    var onDownload: (@Sendable (String) throws -> Void)?
    var gatedDownload = false
    private var downloadWaiters = [CheckedContinuation<Void, Error>]()

    func snapshotEvents() -> [String] { lock.withLock { events } }
    func hasPendingImport(_ id: String) -> Bool { lock.withLock { pendingImports.contains(id) } }
    func didCancel() -> Bool { lock.withLock { cancelCalled } }
    func totalDownloads() -> Int { lock.withLock { downloadCalls } }
    func waitingDownloadCount() -> Int { lock.withLock { downloadWaiters.count } }
    func setRecordError(_ error: Error?) { lock.withLock { recordError = error } }
    func setProgress(_ value: ServerDownloadProgress?) { lock.withLock { progress = value } }

    func releaseDownload(_ index: Int = 0, with result: Result<Void, Error>) {
        let waiter: CheckedContinuation<Void, Error> = lock.withLock {
            downloadWaiters[index]
        }
        waiter.resume(with: result)
    }

    func downloadServerAsset(nodeUuid: String, expectedBlake3: String, destPath: String) async throws {
        let (isGated, err, handler) = lock.withLock {
            downloadCalls += 1
            events.append("download:\(nodeUuid)")
            return (gatedDownload, downloadError, onDownload)
        }
        if isGated {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                lock.withLock { downloadWaiters.append(cont) }
            }
            lock.withLock { events.append("downloadFinished:\(nodeUuid)") }
        }
        if let err { throw err }
        if let handler {
            try handler(destPath)
        } else {
            try Data("test-bytes".utf8).write(to: URL(fileURLWithPath: destPath))
        }
    }

    func cancelServerDownload() {
        lock.withLock {
            cancelCalled = true
            events.append("cancel")
        }
    }

    func serverDownloadProgress() -> ServerDownloadProgress? {
        lock.withLock { progress }
    }

    func recordDownloadedMedia(
        localID: String,
        nodeUuid: String,
        blake3: String,
        sizeBytes: Int64,
        modifiedUnix: Int64
    ) throws {
        let err: Error? = lock.withLock {
            events.append("record:\(localID):\(sizeBytes):\(modifiedUnix)")
            recordCalls += 1
            if let failing = failingRecordCall, failing.number == recordCalls { return failing.error }
            return recordError
        }
        if let err { throw err }
    }

    @discardableResult
    func deletePendingImport(localID: String) -> Bool {
        lock.withLock {
            events.append("deletePending:\(localID)")
            return pendingImports.remove(localID) != nil
        }
    }
}

@MainActor
final class ServerAssetSaveViewModelTests: XCTestCase {
    private var cacheDir: URL!

    override func setUp() async throws {
        cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ServerAssetSaveTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: cacheDir)
    }

    private func makeItem(
        nodeUuid: String = "11111111-1111-4111-8111-111111111111",
        mimeType: String = "image/jpeg",
        serverOnly: Bool = true,
        isOffloaded: Bool = true
    ) -> ServerAssetItem {
        ServerAssetItem(
            localId: serverOnly ? "" : "existing-id",
            nodeUuid: nodeUuid,
            blake3Hash: String(repeating: "a", count: 64),
            filename: "IMG_0001.JPG",
            sizeBytes: 10,
            capturedAtUnix: 1_700_000_000,
            isOffloaded: isOffloaded,
            lifecycleState: "ACTIVE",
            mimeType: mimeType,
            serverOnly: serverOnly
        )
    }

    func testCanSaveOnlyForServerOnlyAndCloudOnly() {
        XCTAssertTrue(ServerAssetSaveViewModel.canSave(item: makeItem(serverOnly: true, isOffloaded: true)))
        XCTAssertTrue(ServerAssetSaveViewModel.canSave(item: makeItem(serverOnly: false, isOffloaded: true)))
        XCTAssertFalse(ServerAssetSaveViewModel.canSave(item: makeItem(serverOnly: false, isOffloaded: false)))
        XCTAssertFalse(ServerAssetSaveViewModel.canSave(item: ServerAssetItem(nodeUuid: "", serverOnly: true)))
        XCTAssertFalse(ServerAssetSaveViewModel.canSave(item: ServerAssetItem(localId: "L1", nodeUuid: "n")))
    }

    func testOrderIsDownloadCreateRecordZeroDeletePendingRecordBaseline() async {
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        let createdID = "NEW-ASSET-ID/L0/001"
        let baselineUnix: Int64 = 1_700_000_123
        let eventLock = NSLock()
        let sharedEvents = fake

        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .authorized },
            createAsset: { fileURL, resourceType, originalFilename, creationDate, completion in
                XCTAssertEqual(resourceType, .photo)
                XCTAssertEqual(originalFilename, "IMG_0001.JPG")
                XCTAssertEqual(creationDate, Date(timeIntervalSince1970: 1_700_000_000))
                XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
                eventLock.withLock {
                    // Simulate PhotoKit change observer firing before completion.
                    sharedEvents.pendingImports.insert(createdID)
                    sharedEvents.events.append("create:\(createdID)")
                }
                completion(.success(createdID))
            },
            fetchModifiedUnix: { localID in
                XCTAssertEqual(localID, createdID)
                return baselineUnix
            }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        await viewModel.saveTask?.value

        XCTAssertEqual(viewModel.state, .saved(localID: createdID))
        XCTAssertEqual(fake.snapshotEvents(), [
            "download:\(item.nodeUuid)",
            "create:\(createdID)",
            "record:\(createdID):0:0",
            "deletePending:\(createdID)",
            "record:\(createdID):0:\(baselineUnix)",
        ])
        XCTAssertFalse(fake.hasPendingImport(createdID))
        let cacheURL = ServerAssetSaveViewModel.downloadCacheURL(nodeUuid: item.nodeUuid, baseDirectory: cacheDir)!
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    private func makeSavingViewModel(_ fake: FakeServerAssetSaving) -> ServerAssetSaveViewModel {
        ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: ServerAssetPhotoSaver(
                authorizationStatus: { .authorized },
                createAsset: { _, _, _, _, completion in completion(.success("NEW-ID")) },
                fetchModifiedUnix: { _ in 1_700_000_123 }
            ),
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )
    }

    private func pendingImportsChanged(count: Int) -> XCTNSNotificationExpectation {
        let expectation = XCTNSNotificationExpectation(
            name: .branchdamPendingImportsChanged, object: nil, notificationCenter: .default
        )
        expectation.expectedFulfillmentCount = count
        return expectation
    }

    func testSavePostsPendingImportsChanged() async {
        let viewModel = makeSavingViewModel(FakeServerAssetSaving())
        let posted = pendingImportsChanged(count: 1)

        viewModel.requestSave(item: makeItem())
        await viewModel.saveTask?.value

        XCTAssertEqual(viewModel.state, .saved(localID: "NEW-ID"))
        await fulfillment(of: [posted], timeout: 2)
    }

    func testFailedBaselineRecordPostsPendingImportsChangedForBothDeletes() async {
        let fake = FakeServerAssetSaving()
        fake.failingRecordCall = (2, NSError(domain: "t", code: 1))
        let viewModel = makeSavingViewModel(fake)
        // One post per delete: the one before the baseline record, and the catch path's.
        let posted = pendingImportsChanged(count: 2)

        viewModel.requestSave(item: makeItem())
        await viewModel.saveTask?.value

        XCTAssertEqual(fake.snapshotEvents().filter { $0 == "deletePending:NEW-ID" }.count, 2)
        guard case .failed = viewModel.state else {
            return XCTFail("expected .failed, got \(viewModel.state)")
        }
        await fulfillment(of: [posted], timeout: 2)
    }

    func testFailedPerformChangesRecordsNothingAndKeepsCacheFile() async {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = true
            func get() -> Bool { lock.withLock { value } }
            func set(_ newValue: Bool) { lock.withLock { value = newValue } }
        }
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        let failCreate = Flag()

        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .limited },
            createAsset: { _, _, _, _, completion in
                if failCreate.get() {
                    completion(.failure(NSError(domain: "PHPhotosErrorDomain", code: -1)))
                } else {
                    completion(.success("RETRIED-ID"))
                }
            },
            fetchModifiedUnix: { _ in 1_700_000_500 }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        await viewModel.saveTask?.value

        if case .failed = viewModel.state {
            // expected
        } else {
            XCTFail("Expected .failed state, got \(viewModel.state)")
        }
        XCTAssertEqual(fake.snapshotEvents(), ["download:\(item.nodeUuid)"])
        let cacheURL = ServerAssetSaveViewModel.downloadCacheURL(nodeUuid: item.nodeUuid, baseDirectory: cacheDir)!
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        // Retry reuses the kept cache file without re-downloading.
        failCreate.set(false)
        viewModel.requestSave(item: item)
        await viewModel.saveTask?.value

        XCTAssertEqual(viewModel.state, .saved(localID: "RETRIED-ID"))
        XCTAssertEqual(fake.totalDownloads(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
    }

    func testCellularConfirmationRequiredWhenMobileDataOff() async {
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .authorized },
            createAsset: { _, _, _, _, completion in completion(.success("ID-1")) },
            fetchModifiedUnix: { _ in 1_700_000_000 }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { true },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        XCTAssertTrue(viewModel.showCellularConfirm)
        XCTAssertEqual(fake.totalDownloads(), 0)

        viewModel.confirmCellularSave(item: item)
        await viewModel.saveTask?.value
        XCTAssertFalse(viewModel.showCellularConfirm)
        XCTAssertEqual(fake.totalDownloads(), 1)
        XCTAssertEqual(viewModel.state, .saved(localID: "ID-1"))
    }

    func testDeniedAuthorizationShowsPermissionPromptAndSkipsDownload() {
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .denied },
            createAsset: { _, _, _, _, completion in completion(.success("ID-1")) },
            fetchModifiedUnix: { _ in 0 }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        XCTAssertEqual(viewModel.permissionPromptStatus, .denied)
        XCTAssertEqual(fake.totalDownloads(), 0)
        XCTAssertEqual(viewModel.state, .idle)
    }

    func testCancelCallsCoreCancelAndSetsCancelledState() {
        let fake = FakeServerAssetSaving()
        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .authorized },
            createAsset: { _, _, _, _, completion in completion(.success("ID-1")) },
            fetchModifiedUnix: { _ in 0 }
        )
        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )
        viewModel.cancel()
        XCTAssertTrue(fake.didCancel())
        XCTAssertEqual(viewModel.state, .cancelled)
    }

    func testFailedRecordAfterCreateDeletesPendingAndRetriesWithoutDuplicateAsset() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func next() -> Int { lock.withLock { value += 1; return value } }
            func get() -> Int { lock.withLock { value } }
        }
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        fake.setRecordError(ServerAssetsEngineNotReady())
        let createdID = "CREATED-ONCE-ID"
        let createCount = Counter()
        let baselineUnix: Int64 = 1_700_000_789
        let eventLock = NSLock()

        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .authorized },
            createAsset: { _, _, _, _, completion in
                _ = createCount.next()
                eventLock.withLock {
                    fake.pendingImports.insert(createdID)
                    fake.events.append("create:\(createdID)")
                }
                completion(.success(createdID))
            },
            fetchModifiedUnix: { _ in baselineUnix }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        await viewModel.saveTask?.value

        if case .failed = viewModel.state {
            // expected
        } else {
            XCTFail("Expected .failed state, got \(viewModel.state)")
        }
        XCTAssertEqual(createCount.get(), 1)
        XCTAssertFalse(fake.hasPendingImport(createdID))
        let cacheURL = ServerAssetSaveViewModel.downloadCacheURL(nodeUuid: item.nodeUuid, baseDirectory: cacheDir)!
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertEqual(fake.snapshotEvents(), [
            "download:\(item.nodeUuid)",
            "create:\(createdID)",
            "record:\(createdID):0:0",
            "deletePending:\(createdID)",
        ])

        // Retry after recording failure resumes at record without re-downloading
        // or calling createAsset again.
        fake.setRecordError(nil)
        viewModel.requestSave(item: item)
        await viewModel.saveTask?.value

        XCTAssertEqual(viewModel.state, .saved(localID: createdID))
        XCTAssertEqual(fake.totalDownloads(), 1)
        XCTAssertEqual(createCount.get(), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheURL.path))
        XCTAssertEqual(fake.snapshotEvents(), [
            "download:\(item.nodeUuid)",
            "create:\(createdID)",
            "record:\(createdID):0:0",
            "deletePending:\(createdID)",
            "record:\(createdID):0:0",
            "deletePending:\(createdID)",
            "record:\(createdID):0:\(baselineUnix)",
        ])
    }

    func testCancelInFlightDownloadSetsCancelledAndSkipsCreateAndRecord() async {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.withLock { value += 1 } }
            func get() -> Int { lock.withLock { value } }
        }
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        fake.gatedDownload = true
        fake.setProgress(ServerDownloadProgress(nodeUuid: item.nodeUuid, bytes: 5, total: 10))
        let createCount = Counter()

        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .authorized },
            createAsset: { _, _, _, _, completion in
                createCount.increment()
                completion(.success("SHOULD-NOT-CREATE"))
            },
            fetchModifiedUnix: { _ in 0 }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        let inFlight = viewModel.saveTask
        for _ in 0..<500 where fake.waitingDownloadCount() < 1 {
            await Task.yield()
        }
        XCTAssertEqual(fake.waitingDownloadCount(), 1)

        viewModel.cancel()
        XCTAssertTrue(fake.didCancel())
        XCTAssertEqual(viewModel.state, .cancelled)

        // Even if the unwinding download finishes with success, generation check
        // drops it and nothing is created or recorded.
        fake.releaseDownload(0, with: .success(()))
        await inFlight?.value

        XCTAssertEqual(viewModel.state, .cancelled)
        XCTAssertEqual(createCount.get(), 0)
        XCTAssertEqual(fake.snapshotEvents(), [
            "download:\(item.nodeUuid)",
            "cancel",
            "downloadFinished:\(item.nodeUuid)",
        ])
    }

    func testCancelThenImmediateRetryWaitsForPreviousDownloadToFinish() async {
        let item = makeItem()
        let fake = FakeServerAssetSaving()
        fake.gatedDownload = true
        let createdID = "RETRY-AFTER-CANCEL-ID"

        let photoSaver = ServerAssetPhotoSaver(
            authorizationStatus: { .authorized },
            createAsset: { _, _, _, _, completion in
                completion(.success(createdID))
            },
            fetchModifiedUnix: { _ in 1_700_000_999 }
        )

        let viewModel = ServerAssetSaveViewModel(
            saving: fake,
            photoSaver: photoSaver,
            cacheDirectory: cacheDir,
            isOnCellular: { false },
            allowMobileData: { false }
        )

        viewModel.requestSave(item: item)
        for _ in 0..<500 where fake.waitingDownloadCount() < 1 {
            await Task.yield()
        }
        XCTAssertEqual(fake.totalDownloads(), 1)

        viewModel.cancel()
        viewModel.requestSave(item: item)
        let retryTask = viewModel.saveTask

        // Give the retry task a chance to run; it must wait for the first
        // download to unwind before starting the second one.
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(fake.totalDownloads(), 1)

        fake.releaseDownload(0, with: .failure(NSError(
            domain: "Branchdam",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "branchdam: \(CoreErrorCodes.contextCanceled): cancelled"]
        )))
        for _ in 0..<500 where fake.waitingDownloadCount() < 2 {
            await Task.yield()
        }
        XCTAssertEqual(fake.totalDownloads(), 2)

        fake.releaseDownload(1, with: .success(()))
        await retryTask?.value

        XCTAssertEqual(viewModel.state, .saved(localID: createdID))
    }
}
