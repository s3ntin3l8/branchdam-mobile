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

    /// An iPhone shows five bar items, so the fifth and sixth tabs are
    /// listed under More.
    func testServerTabSitsBeforeSettings() async throws {
        let controller = try host(ContentView(initialTab: 5))
        try await wait {
            self.find(UINavigationBar.self, in: controller.view) { $0.topItem?.title == "Server Gallery" } != nil
        }

        let bar = try XCTUnwrap(find(UITabBar.self, in: controller.view) { _ in true })
        XCTAssertEqual(bar.items?.map { $0.title ?? "" }, ["Lineage", "Gallery", "Sync", "Safe Space", "More"])

        let more = try XCTUnwrap(find(controller) {
            String(describing: type(of: $0)).contains("MoreList") ? $0 : nil
        })
        more.loadViewIfNeeded()
        let table = try XCTUnwrap(find(UITableView.self, in: more.view) { _ in true })
        let dataSource = try XCTUnwrap(table.dataSource)
        let rows = (0..<dataSource.tableView(table, numberOfRowsInSection: 0)).map { row -> String in
            let cell = dataSource.tableView(table, cellForRowAt: IndexPath(row: row, section: 0))
            return (cell.contentConfiguration as? UIListContentConfiguration)?.text ?? cell.textLabel?.text ?? ""
        }
        XCTAssertEqual(rows, ["Server", "Settings"])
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
}
