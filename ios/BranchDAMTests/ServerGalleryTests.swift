import SwiftUI
import UIKit
import XCTest
@testable import BranchDAM

/// View-level tests for the Server tab, the states it shows and its reload
/// on pairing. The list itself is covered by `ServerGalleryViewModelTests`.
@MainActor
final class ServerGalleryTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var window: UIWindow?

    override func setUp() async throws {
        suiteName = "ServerGalleryTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func host<V: View>(_ view: V) throws -> UIViewController {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = UIHostingController(rootView: view.defaultAppStorage(defaults))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        return controller
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        XCTAssertTrue(condition())
    }

    /// Long enough for a wrong extra refresh to show up.
    private func settle() async throws {
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    private func pair(_ url: String = "https://dam.example.com") {
        defaults.set(url, forKey: BranchDamKeys.serverUrl.rawValue)
        PairingStatus.confirmPairing(defaults: defaults)
    }

    private func find<T>(_ root: UIViewController, _ match: @escaping (UIViewController) -> T?) -> T? {
        if let found = match(root) { return found }
        return root.children.lazy.compactMap { self.find($0, match) }.first
    }

    private func find<T: UIView>(_ type: T.Type, in view: UIView, where match: @escaping (T) -> Bool) -> T? {
        if let found = view as? T, match(found) { return found }
        return view.subviews.lazy.compactMap { self.find(type, in: $0, where: match) }.first
    }

    private func content(of model: ServerGalleryViewModel) -> ServerGalleryContent {
        ServerGalleryContent.of(
            hasLoadStarted: model.loadTask != nil,
            isLoading: model.isLoading,
            hasError: model.loadError != nil,
            itemCount: model.items.count,
            filteredCount: model.filteredItems.count
        )
    }

    private func loaded(_ result: Result<ServerAssetList, Error>) async -> ServerGalleryViewModel {
        let fake = FakeServerAssetListing()
        fake.result = result
        let model = ServerGalleryViewModel(listing: fake)
        model.refresh()
        await model.loadTask?.value
        return model
    }

    // MARK: - Tab

    /// An iPhone shows five bar items; a sixth tab would turn the fifth
    /// into More.
    func testTabBarShowsAllFiveTabsWithoutMore() async throws {
        let controller = try host(ContentView(initialTab: .server))
        try await wait {
            self.find(UINavigationBar.self, in: controller.view) { $0.topItem?.title == "Server Gallery" } != nil
        }

        let bar = try XCTUnwrap(find(UITabBar.self, in: controller.view) { _ in true })
        XCTAssertEqual(bar.items?.map { $0.title ?? "" }, ["Lineage", "Gallery", "Server", "Sync", "Settings"])
    }

    func testSafeSpaceOpensFromGalleryAndCloses() async throws {
        try await assertSafeSpaceOpensAndCloses(from: .gallery, title: "Gallery")
    }

    func testSafeSpaceOpensFromLineageAndCloses() async throws {
        try await assertSafeSpaceOpensAndCloses(from: .lineage, title: "Lineage Audit")
    }

    func testSwitchToSettingsNotificationSelectsSettingsTab() async throws {
        let controller = try host(ContentView(initialTab: .lineage))
        try await wait { self.showsTitle("Lineage Audit", in: controller) }

        NotificationCenter.default.post(name: .branchdamSwitchToSettings, object: nil)
        try await wait { self.showsTitle("Settings", in: controller) }
    }

    /// Both requests can arrive while Safe Space covers the tabs.
    func testTabSwitchClosesSafeSpace() async throws {
        addTeardownBlock { _ = AppNavigationRequest.shared.consumePendingTab() }
        let requests: [(Notification.Name, String)] = [
            (.branchdamSwitchToSettings, "Settings"),
            (.branchdamSwitchToSync, "Sync Status")
        ]
        for (name, title) in requests {
            let controller = try await openSafeSpace(from: .gallery, title: "Gallery")
            NotificationCenter.default.post(name: name, object: nil)
            try await wait { controller.presentedViewController == nil && self.showsTitle(title, in: controller) }
            window?.isHidden = true
        }
    }

    /// Closing then would lose the result and allow a second reclaim.
    func testTabSwitchKeepsSafeSpaceOpenMidReclaim() async throws {
        let controller = try host(MidReclaimSheetHarness())
        try await wait {
            controller.presentedViewController.map { self.showsTitle("Safe Space", in: $0) } ?? false
        }
        try await settle()

        for name in [Notification.Name.branchdamSwitchToSettings, .branchdamSwitchToSync] {
            NotificationCenter.default.post(name: name, object: nil)
            // Outlasts the dismissal animation, during which the sheet is still presented.
            try await Task.sleep(nanoseconds: 1_500_000_000)
            XCTAssertNotNil(controller.presentedViewController, name.rawValue)
        }
    }

    /// The bar item's host view carries the same label and, on iOS 26.5,
    /// comes first but cannot be activated; only the button node can.
    private func button(labelled label: String, in controller: UIViewController) throws -> NSObject {
        try XCTUnwrap(
            accessibilityNodes(controller.view).first {
                $0.accessibilityLabel == label && $0.accessibilityTraits.contains(.button)
            },
            "\(labels(controller))"
        )
    }

    private func showsTitle(_ title: String, in controller: UIViewController) -> Bool {
        find(UINavigationBar.self, in: controller.view) { $0.topItem?.title == title } != nil
    }

    private func openSafeSpace(from tab: AppTab, title: String) async throws -> UIViewController {
        try enableAccessibilityAutomation()
        let controller = try host(ContentView(initialTab: tab))
        try await wait { self.showsTitle(title, in: controller) }
        try await settle()

        let open = try button(labelled: "Safe Space", in: controller)
        XCTAssertTrue(open.accessibilityActivate())
        try await wait {
            controller.presentedViewController.map { self.showsTitle("Safe Space", in: $0) } ?? false
        }
        try await settle()
        return controller
    }

    private func assertSafeSpaceOpensAndCloses(from tab: AppTab, title: String) async throws {
        let controller = try await openSafeSpace(from: tab, title: title)
        let sheet = try XCTUnwrap(controller.presentedViewController)
        let done = try button(labelled: "Done", in: sheet)
        XCTAssertTrue(done.accessibilityActivate())
        try await wait { controller.presentedViewController == nil }
        XCTAssertTrue(showsTitle(title, in: controller))
    }

    func testSwitchToSyncNotificationSelectsSyncTab() async throws {
        addTeardownBlock { _ = AppNavigationRequest.shared.consumePendingTab() }
        let controller = try host(ContentView(initialTab: .lineage))
        try await wait {
            self.find(UINavigationBar.self, in: controller.view) { $0.topItem?.title == "Lineage Audit" } != nil
        }

        NotificationCenter.default.post(name: .branchdamSwitchToSync, object: nil)
        try await wait {
            self.find(UINavigationBar.self, in: controller.view) { $0.topItem?.title == "Sync Status" } != nil
        }
    }

    func testPendingSyncTabIsConsumedOnAppear() async throws {
        addTeardownBlock { _ = AppNavigationRequest.shared.consumePendingTab() }
        AppNavigationRequest.shared.pendingTab = .sync
        let controller = try host(ContentView(initialTab: .lineage))
        try await wait {
            self.find(UINavigationBar.self, in: controller.view) { $0.topItem?.title == "Sync Status" } != nil
        }
        XCTAssertNil(AppNavigationRequest.shared.pendingTab)
    }

    // MARK: - States

    func testSuccessfulEmptyListShowsEmptyState() async {
        let model = await loaded(.success(ServerAssetList()))
        XCTAssertEqual(content(of: model), .empty)
    }

    func testBeforeTheFirstLoadIsLoadingNotEmpty() {
        let model = ServerGalleryViewModel(listing: FakeServerAssetListing())
        XCTAssertEqual(content(of: model), .loading)
    }

    func testFailedFirstLoadIsNotShownAsEmpty() async {
        let model = await loaded(.failure(NSError(domain: "t", code: 1)))
        XCTAssertNotNil(model.loadError)
        XCTAssertEqual(content(of: model), .nothing)
    }

    func testFilteredOutListShowsNoMatches() async {
        let model = await loaded(.success(ServerAssetList(assets: [ServerAssetItem(filename: "a.jpg")])))
        XCTAssertEqual(content(of: model), .grid)
        model.searchQuery = "nope"
        XCTAssertEqual(content(of: model), .noMatches)
    }

    func testTruncatedSummaryReadsAsLowerBound() {
        let size = ServerGalleryFormat.size(2_000_000_000)
        XCTAssertEqual(
            ServerGalleryFormat.summary(count: 500, totalBytes: 2_000_000_000, truncated: true),
            "500+ assets • \(size)+ stored on server"
        )
        XCTAssertEqual(
            ServerGalleryFormat.summary(count: 2, totalBytes: 2_000_000_000, truncated: false),
            "2 assets • \(size) stored on server"
        )
        XCTAssertEqual(
            ServerGalleryFormat.summary(count: 1, totalBytes: 2_000_000_000, truncated: false),
            "1 asset • \(size) stored on server"
        )
    }

    /// Hosts the paired view over one listing result and waits for the load.
    private func render(_ result: Result<ServerAssetList, Error>) async throws -> (UIViewController, FakeServerAssetListing) {
        try enableAccessibilityAutomation()
        pair()
        let fake = FakeServerAssetListing()
        fake.result = result
        let model = ServerGalleryViewModel(listing: fake)
        let controller = try host(ServerGalleryView(viewModel: model))
        try await wait { model.loadTask != nil && !model.isLoading }
        try await settle()
        return (controller, fake)
    }

    /// SwiftUI builds its accessibility tree only while an assistive client
    /// is on; this is the switch UI automation uses.
    private func enableAccessibilityAutomation() throws {
        let root = ProcessInfo.processInfo.environment["IPHONE_SIMULATOR_ROOT"] ?? ""
        let library = try XCTUnwrap(dlopen(root + "/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let symbol = try XCTUnwrap(dlsym(library, "_AXSSetAutomationEnabled"))
        typealias SetEnabled = @convention(c) (Int32) -> Void
        unsafeBitCast(symbol, to: SetEnabled.self)(1)
    }

    private func accessibilityNodes(_ node: NSObject) -> [NSObject] {
        var children = (node.accessibilityElements as? [NSObject]) ?? []
        if children.isEmpty {
            let count = node.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                children = (0..<count).compactMap { node.accessibilityElement(at: $0) as? NSObject }
            }
        }
        if children.isEmpty, let view = node as? UIView {
            children = view.subviews
        }
        return [node] + children.flatMap { accessibilityNodes($0) }
    }

    private func labels(_ controller: UIViewController) -> [String] {
        accessibilityNodes(controller.view).compactMap { $0.accessibilityLabel }
    }

    private var authFailed: Result<ServerAssetList, Error> {
        .failure(NSError(
            domain: "Branchdam", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "branchdam: AUTH_FAILED: key rejected"]
        ))
    }

    func testEmptyStateRenders() async throws {
        let (controller, fake) = try await render(.success(ServerAssetList()))
        XCTAssertEqual(fake.calls, 1)
        let shown = labels(controller)
        XCTAssertTrue(shown.contains("No assets stored on branchDAM server yet"), "\(shown)")
        XCTAssertFalse(shown.contains("Retry"), "\(shown)")
    }

    func testAuthFailedStateRendersAndLinksToSettings() async throws {
        let (controller, _) = try await render(authFailed)
        let shown = labels(controller)
        XCTAssertTrue(shown.contains { $0.contains("Device not authorised") }, "\(shown)")
        XCTAssertTrue(shown.contains("Retry"), "\(shown)")
        XCTAssertFalse(shown.contains("No assets stored on branchDAM server yet"), "\(shown)")

        let button = try XCTUnwrap(
            accessibilityNodes(controller.view).first { $0.accessibilityLabel == "Go to Settings" },
            "\(shown)"
        )
        let posted = expectation(forNotification: .branchdamSwitchToSettings, object: nil)
        XCTAssertTrue(button.accessibilityActivate())
        await fulfillment(of: [posted], timeout: 2)
    }

    func testTruncatedStateRendersLowerBound() async throws {
        let asset = ServerAssetItem(nodeUuid: "n", filename: "a.jpg", sizeBytes: 2_000_000_000)
        let (controller, _) = try await render(.success(ServerAssetList(truncated: true, assets: [asset])))
        let shown = labels(controller)
        let size = ServerGalleryFormat.size(2_000_000_000)
        XCTAssertTrue(shown.contains("1+ assets • \(size)+ stored on server"), "\(shown)")
        XCTAssertTrue(shown.contains("Showing the newest 1 assets"), "\(shown)")
    }

    // MARK: - Pairing

    func testPairingTransitionTriggersOneRefresh() async throws {
        let fake = FakeServerAssetListing()
        fake.result = .success(ServerAssetList(assets: [ServerAssetItem(filename: "a.jpg")]))
        _ = try host(ServerGalleryView(viewModel: ServerGalleryViewModel(listing: fake)))
        try await settle()
        XCTAssertEqual(fake.calls, 0)

        pair()
        try await wait { fake.calls == 1 }
        try await settle()
        XCTAssertEqual(fake.calls, 1)
    }

    func testRepairAtTheSameUrlClearsTheAuthError() async throws {
        let (_, fake) = try await render(authFailed)
        XCTAssertEqual(fake.calls, 1)

        fake.result = .success(ServerAssetList())
        pair()
        PairingPostConnect.run(defaults: defaults, scheduleSync: {}, triggerSync: {}, scanChanges: {})
        try await wait { fake.calls == 2 }
        try await settle()

        // A healthy list is left alone.
        PairingPostConnect.run(defaults: defaults, scheduleSync: {}, triggerSync: {}, scanChanges: {})
        try await settle()
        XCTAssertEqual(fake.calls, 2)
    }

    func testRefreshGate() {
        var gate = PairedRefreshGate()
        XCTAssertFalse(gate.shouldRefresh(pairedUrl: "", stale: true))
        XCTAssertTrue(gate.shouldRefresh(pairedUrl: "a", stale: false))
        // Reappearing with a healthy list leaves it alone; a stale one reloads.
        XCTAssertFalse(gate.shouldRefresh(pairedUrl: "a", stale: false))
        XCTAssertTrue(gate.shouldRefresh(pairedUrl: "a", stale: true))
        XCTAssertTrue(gate.shouldRefresh(pairedUrl: "b", stale: false))

        var alreadyPaired = PairedRefreshGate()
        XCTAssertFalse(alreadyPaired.shouldRefresh(pairedUrl: "a", stale: false))
    }

    // MARK: - Thumbnails

    func testOnlyAnOnDeviceAssetHasAThumbnail() {
        XCTAssertNil(ServerAssetItem(localId: "A/L0/001", isOffloaded: true).thumbnailAssetID)
        XCTAssertNil(ServerAssetItem().thumbnailAssetID)
        XCTAssertEqual(ServerAssetItem(localId: "A/L0/001").thumbnailAssetID, "A/L0/001")
        XCTAssertEqual(ServerAssetItem(localId: "ph://A/L0/001/pairedVideo").thumbnailAssetID, "A/L0/001")
    }

    // MARK: - Server thumbnails

    /// The core's download, faked: counts calls and writes a real JPEG.
    private final class FakeThumbnailCore: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var running = 0
        private var peak = 0
        var found = true
        /// Thrown by every download when set.
        var error: Error?
        /// Holds every download until signalled.
        var gate: DispatchSemaphore?

        var calls: Int { lock.withLock { count } }
        var maxRunning: Int { lock.withLock { peak } }

        func download(_ path: String) throws -> Bool {
            lock.withLock {
                count += 1
                running += 1
                peak = max(peak, running)
            }
            defer { lock.withLock { running -= 1 } }
            gate?.wait()
            if let error { throw error }
            guard found else { return false }
            let image = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300)).image {
                UIColor.red.setFill()
                $0.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            }
            try XCTUnwrap(image.jpegData(compressionQuality: 0.8)).write(to: URL(fileURLWithPath: path))
            return true
        }
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values = [String]()
        var all: [String] { lock.withLock { values } }
        func add(_ value: String) { lock.withLock { values.append(value) } }
    }

    private func thumbnailStore(
        _ core: FakeThumbnailCore,
        missTTL: TimeInterval = ServerThumbnailStore.defaultMissTTL
    ) -> ServerThumbnailStore {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("thumbs-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return ServerThumbnailStore(directory: directory, missTTL: missTTL) { _, path in try core.download(path) }
    }

    private func preview(_ item: ServerAssetItem, _ images: ServerAssetImages) throws -> UIViewController {
        window?.isHidden = true
        return try host(
            ServerAssetPreview(item: item)
                .frame(width: 120, height: 120)
                .environment(\.serverAssetImages, images)
        )
    }

    private func serverOnlyItem() -> ServerAssetItem {
        ServerAssetItem(nodeUuid: UUID().uuidString, filename: "a.jpg", serverOnly: true)
    }

    func testServerOnlyItemFetchesOnceAndThenUsesTheCache() async throws {
        try enableAccessibilityAutomation()
        let core = FakeThumbnailCore()
        let images = ServerAssetImages(server: thumbnailStore(core))
        let item = serverOnlyItem()

        for _ in 0..<2 {
            let controller = try preview(item, images)
            // The placeholder's filename goes once the image is up.
            try await settle()
            try await wait { !self.labels(controller).contains("a.jpg") }
            XCTAssertEqual(core.calls, 1)
        }
    }

    func testNoServerThumbnailShowsThePlaceholder() async throws {
        try enableAccessibilityAutomation()
        let core = FakeThumbnailCore()
        core.found = false
        let controller = try preview(serverOnlyItem(), ServerAssetImages(server: thumbnailStore(core)))
        try await wait { core.calls == 1 }
        try await settle()
        XCTAssertTrue(labels(controller).contains("a.jpg"), "\(labels(controller))")
    }

    func testAFailedThumbnailFetchThrowsAndShowsThePlaceholder() async throws {
        try enableAccessibilityAutomation()
        let core = FakeThumbnailCore()
        let failure = NSError(domain: "Branchdam", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "branchdam: AUTH_FAILED: rejected",
        ])
        core.error = failure
        do {
            _ = try await thumbnailStore(core).fetchServerThumbnail(nodeUuid: UUID().uuidString)
            XCTFail("expected the core's error")
        } catch {
            XCTAssertEqual(error as NSError, failure)
        }

        let controller = try preview(serverOnlyItem(), ServerAssetImages(server: thumbnailStore(core)))
        try await wait { core.calls == 2 }
        try await settle()
        XCTAssertTrue(labels(controller).contains("a.jpg"), "\(labels(controller))")
    }

    func testAMissOrFailureIsNotAskedAgainUntilForgottenOrExpired() async throws {
        let core = FakeThumbnailCore()
        core.found = false
        let store = thumbnailStore(core)
        let node = UUID().uuidString
        for _ in 0..<2 {
            let url = try await store.fetchServerThumbnail(nodeUuid: node)
            XCTAssertNil(url)
        }
        XCTAssertEqual(core.calls, 1)

        store.forgetMisses()
        core.error = URLError(.cannotConnectToHost)
        do {
            _ = try await store.fetchServerThumbnail(nodeUuid: node)
            XCTFail("expected the core's error")
        } catch is URLError {}
        let backedOff = try await store.fetchServerThumbnail(nodeUuid: node)
        XCTAssertNil(backedOff)
        XCTAssertEqual(core.calls, 2)

        let expiring = thumbnailStore(core, missTTL: 0)
        core.error = nil
        for _ in 0..<2 {
            _ = try await expiring.fetchServerThumbnail(nodeUuid: node)
        }
        XCTAssertEqual(core.calls, 4)
    }

    func testOnDeviceItemUsesPhotoKitAndNotTheServer() async throws {
        let core = FakeThumbnailCore()
        let requested = Recorder()
        let images = ServerAssetImages(server: thumbnailStore(core), local: {
            requested.add($0)
            return nil
        })
        _ = try preview(ServerAssetItem(localId: "A/L0/001", nodeUuid: UUID().uuidString), images)
        try await wait { !requested.all.isEmpty }
        try await settle()
        XCTAssertEqual(requested.all, ["A/L0/001"])
        XCTAssertEqual(core.calls, 0)
    }

    func testConcurrentThumbnailFetchesAreLimitedAndSharedPerNode() async throws {
        let core = FakeThumbnailCore()
        let gate = DispatchSemaphore(value: 0)
        core.gate = gate
        let store = thumbnailStore(core)
        let repeated = UUID().uuidString
        let nodes = [repeated, repeated] + (0..<6).map { _ in UUID().uuidString }
        let fetches = nodes.map { node in Task { try await store.fetchServerThumbnail(nodeUuid: node) } }

        try await wait { core.calls == ServerThumbnailStore.maxConcurrent }
        try await settle()
        XCTAssertEqual(core.calls, ServerThumbnailStore.maxConcurrent)
        nodes.forEach { _ in gate.signal() }
        for fetch in fetches {
            let url = try await fetch.value
            XCTAssertNotNil(url)
        }
        XCTAssertEqual(core.calls, 7)
        XCTAssertLessThanOrEqual(core.maxRunning, ServerThumbnailStore.maxConcurrent)
    }

    func testCancelledQueuedThumbnailFetchNeverCallsTheCore() async throws {
        let core = FakeThumbnailCore()
        let gate = DispatchSemaphore(value: 0)
        core.gate = gate
        let store = thumbnailStore(core)
        let node = UUID().uuidString
        let first = Task { try await store.fetchServerThumbnail(nodeUuid: node) }
        try await wait { core.calls == 1 }
        // Queued behind the running fetch of the same node.
        let second = Task { try await store.fetchServerThumbnail(nodeUuid: node) }
        try await settle()
        second.cancel()
        gate.signal()
        _ = try await first.value
        do {
            _ = try await second.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(core.calls, 1)
    }

    func testAMalformedNodeUuidNeverReachesTheCore() async throws {
        let core = FakeThumbnailCore()
        let url = try await thumbnailStore(core).fetchServerThumbnail(nodeUuid: "../../x")
        XCTAssertNil(url)
        XCTAssertEqual(core.calls, 0)
    }

    func testThumbnailIsDownsampledToTheCell() async throws {
        let core = FakeThumbnailCore()
        let fetched = try await thumbnailStore(core).fetchServerThumbnail(nodeUuid: UUID().uuidString)
        let url = try XCTUnwrap(fetched)
        let cell = CGSize(width: 60, height: 60)
        let filled = await ServerAssetImages.downsample(url, to: cell, contentMode: .fill)
        let fitted = await ServerAssetImages.downsample(url, to: cell, contentMode: .fit)
        // UIGraphicsImageRenderer writes at screen scale, still 4:3.
        XCTAssertEqual(filled?.cgImage?.height, 60)
        XCTAssertEqual(filled?.cgImage?.width, 80)
        XCTAssertEqual(fitted?.cgImage?.width, 60)
        XCTAssertEqual(fitted?.cgImage?.height, 45)
    }

    // MARK: - Asset detail

    /// The shape of `core/client/testdata/contract/asset_detail_response.json`.
    private static let detailJSON = """
    {
      "nodeUuid": "11111111-1111-4111-8111-111111111111",
      "fullHash": "abababababababababababababababababababababababababababababababab",
      "fileName": "A001_C002.MOV",
      "sizeBytes": 1048576,
      "mimeType": "video/quicktime",
      "capturedAtUnix": 1759990000,
      "indexedAtUnix": 1760000000,
      "lifecycleState": "ACTIVE",
      "verified": true,
      "tier": "TIER3_MASTER_ARCHIVE",
      "capturedAt": "2025-10-09T08:06:40+02:00",
      "captureTimeSource": "exif_local",
      "cameraMake": "Canon",
      "cameraModel": "EOS R5",
      "lensModel": "RF24-70mm F2.8 L IS USM",
      "width": 1920,
      "height": 1080,
      "durationMs": 12500,
      "thumbState": "READY",
      "tags": ["holiday", "sunset"]
    }
    """

    private final class FakeDetailCore: ServerAssetDetailing, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var result: Result<ServerAssetDetail, Error> = .success(ServerAssetDetail())
        var calls: Int { lock.withLock { count } }

        func serverAssetDetail(nodeUuid: String) async throws -> ServerAssetDetail {
            lock.withLock { count += 1 }
            return try result.get()
        }
    }

    private func sampleDetail() throws -> ServerAssetDetail {
        try JSONDecoder().decode(ServerAssetDetail.self, from: Data(Self.detailJSON.utf8))
    }

    private func coreError(_ code: String) -> Error {
        NSError(domain: "Branchdam", code: 1, userInfo: [NSLocalizedDescriptionKey: "branchdam: \(code): no"])
    }

    func testDetailDecodes() throws {
        let detail = try sampleDetail()
        XCTAssertEqual(detail.capturedAt, "2025-10-09T08:06:40+02:00")
        XCTAssertEqual(detail.captureTimeSource, "exif_local")
        XCTAssertEqual(detail.cameraMake, "Canon")
        XCTAssertEqual(detail.cameraModel, "EOS R5")
        XCTAssertEqual(detail.lensModel, "RF24-70mm F2.8 L IS USM")
        XCTAssertEqual(detail.width, 1920)
        XCTAssertEqual(detail.height, 1080)
        XCTAssertEqual(detail.durationMs, 12500)
        XCTAssertEqual(detail.thumbState, "READY")
        XCTAssertEqual(detail.tags, ["holiday", "sunset"])
        XCTAssertEqual(try JSONDecoder().decode(ServerAssetDetail.self, from: Data("{}".utf8)), ServerAssetDetail())
    }

    func testDetailFormatting() {
        let english = Locale(identifier: "en_US")
        // The recorded offset's wall clock, whatever zone the simulator is in.
        let captured = ServerAssetDetailFormat.capturedAt("2025-10-09T08:06:40+02:00", locale: english)
        XCTAssertTrue(captured?.contains("8:06:40") == true, "\(captured ?? "nil")")
        XCTAssertTrue(captured?.hasSuffix(" UTC+02:00") == true, "\(captured ?? "nil")")
        let utc = ServerAssetDetailFormat.capturedAt("2025-10-09T08:06:40.5Z", locale: english)
        XCTAssertTrue(utc?.contains("8:06:40") == true && utc?.hasSuffix(" UTC+00:00") == true, "\(utc ?? "nil")")
        XCTAssertEqual(ServerAssetDetailFormat.capturedAt("yesterday"), "yesterday")
        XCTAssertNil(ServerAssetDetailFormat.capturedAt(""))

        XCTAssertEqual(ServerAssetDetailFormat.camera(make: "Canon", model: "EOS R5"), "Canon EOS R5")
        XCTAssertEqual(ServerAssetDetailFormat.camera(make: "Canon", model: "Canon EOS R5"), "Canon EOS R5")
        XCTAssertNil(ServerAssetDetailFormat.camera(make: "", model: nil))
        XCTAssertEqual(ServerAssetDetailFormat.dimensions(width: 1920, height: 1080, locale: english), "1920 × 1080 (2.1 MP)")
        XCTAssertNil(ServerAssetDetailFormat.dimensions(width: 0, height: 1080))
        XCTAssertEqual(ServerAssetDetailFormat.duration(12500), "0:12")
        XCTAssertEqual(ServerAssetDetailFormat.duration(3_723_000), "1:02:03")
        XCTAssertNil(ServerAssetDetailFormat.duration(0))
    }

    func testDetailStates() async throws {
        let core = FakeDetailCore()
        let model = ServerAssetDetailViewModel(detailing: core)
        XCTAssertEqual(model.state, .loading)

        core.result = .failure(coreError("SERVER_UNSUPPORTED"))
        await model.load(nodeUuid: "n")
        XCTAssertEqual(model.state, .failed("Update the branchDAM server to see more details"))

        core.result = .failure(coreError("NETWORK_ERROR"))
        await model.load(nodeUuid: "n")
        XCTAssertEqual(model.state, .failed("Couldn't load more details from the server."))

        core.result = .failure(coreError("AUTH_FAILED"))
        await model.load(nodeUuid: "n")
        XCTAssertEqual(model.state, .failed("Device not authorised — re-pair it in Settings"))

        core.result = .failure(ServerAssetsEngineNotReady())
        await model.load(nodeUuid: "n")
        XCTAssertEqual(model.state, .failed("branchDAM is not ready yet. Try again in a moment."))

        let detail = try sampleDetail()
        core.result = .success(detail)
        await model.load(nodeUuid: "n")
        XCTAssertEqual(model.state, .loaded(detail))
        await model.load(nodeUuid: "n")
        XCTAssertEqual(core.calls, 5)
    }

    private func renderDetail(_ core: FakeDetailCore) async throws -> [String] {
        try enableAccessibilityAutomation()
        let item = ServerAssetItem(nodeUuid: "n", filename: "a.mov", tier: "TIER3_MASTER_ARCHIVE")
        // Tall enough for the List to build the rows below the preview.
        let controller = try host(NavigationStack {
            ServerGalleryDetailView(item: item, detailing: core)
        })
        window?.frame = CGRect(x: 0, y: 0, width: 400, height: 2400)
        try await wait { core.calls == 1 }
        try await settle()
        return labels(controller)
    }

    func testDetailSectionRendersTheLoadedDetail() async throws {
        let core = FakeDetailCore()
        core.result = .success(try sampleDetail())
        let shown = try await renderDetail(core).joined(separator: "\n")
        let captured = try XCTUnwrap(ServerAssetDetailFormat.capturedAt("2025-10-09T08:06:40+02:00"))
        for text in [captured, "Canon EOS R5", "RF24-70mm F2.8 L IS USM", ServerAssetDetailFormat.dimensions(width: 1920, height: 1080) ?? "-", "0:12", "holiday, sunset"] {
            XCTAssertTrue(shown.contains(text), "\(text) missing: \(shown)")
        }
    }

    func testUnsupportedServerKeepsTheListRows() async throws {
        let core = FakeDetailCore()
        core.result = .failure(coreError("SERVER_UNSUPPORTED"))
        let shown = try await renderDetail(core).joined(separator: "\n")
        XCTAssertTrue(shown.contains("Update the branchDAM server to see more details"), shown)
        XCTAssertTrue(shown.contains("TIER3_MASTER_ARCHIVE"), shown)
    }
}

/// Safe Space over a tab that a switch request leaves, as under ContentView.
private struct MidReclaimSheetHarness: View {
    @State private var tab = 0
    @State private var isShowingSafeSpace = false

    var body: some View {
        TabView(selection: $tab) {
            Color.clear
                .sheet(isPresented: $isShowingSafeSpace) { SafeSpaceView(isProcessing: true) }
                .onAppear { isShowingSafeSpace = true }
                .tabItem { Text("First") }
                .tag(0)
            Color.clear
                .tabItem { Text("Second") }
                .tag(1)
        }
        .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSettings)) { _ in tab = 1 }
        .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSync)) { _ in tab = 1 }
    }
}
