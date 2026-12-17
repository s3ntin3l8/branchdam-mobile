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
        try await super.setUp()
        suiteName = "ServerGalleryTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        window?.isHidden = true
        window = nil
        defaults.removePersistentDomain(forName: suiteName)
        try await super.tearDown()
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

    func testEmptyErrorAndTruncatedStatesRender() async throws {
        pair()
        let results: [Result<ServerAssetList, Error>] = [
            .success(ServerAssetList()),
            .failure(NSError(
                domain: "Branchdam", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "branchdam: AUTH_FAILED: key rejected"]
            )),
            .success(ServerAssetList(truncated: true, assets: [ServerAssetItem(nodeUuid: "n", filename: "a.jpg")])),
        ]
        for result in results {
            let fake = FakeServerAssetListing()
            fake.result = result
            let model = ServerGalleryViewModel(listing: fake)
            _ = try host(ServerGalleryView(viewModel: model))
            try await wait { model.loadTask != nil && !model.isLoading }
            try await settle()
            XCTAssertEqual(fake.calls, 1)
            window?.isHidden = true
        }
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
