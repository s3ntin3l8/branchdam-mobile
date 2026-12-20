import XCTest
import Photos
@testable import BranchDAM

final class GalleryViewModelTests: XCTestCase {

    func testDateOrderInterleavesPhotosAndVideosAndPlacesUndatedLast() {
        let assets = [
            GalleryViewModel.AssetMetadata(id: "undated", date: nil, isVideo: true),
            GalleryViewModel.AssetMetadata(id: "older-photo", date: Date(timeIntervalSince1970: -1), isVideo: false),
            GalleryViewModel.AssetMetadata(id: "video", date: Date(timeIntervalSince1970: 10.1), isVideo: true),
            GalleryViewModel.AssetMetadata(id: "newest-photo", date: Date(timeIntervalSince1970: 10.2), isVideo: false)
        ]

        XCTAssertEqual(GalleryViewModel.dateOrdered(assets).map(\.id),
                       ["newest-photo", "video", "older-photo", "undated"])
    }

    func testPairAnnotationsMarkBothSeparateAssets() {
        let assets = [
            GalleryViewModel.AssetMetadata(id: "raw", date: Date(timeIntervalSince1970: 20), isVideo: false,
                                           resources: [.init(filename: "IMG_1234.DNG", type: .photo)]),
            GalleryViewModel.AssetMetadata(id: "video", date: Date(timeIntervalSince1970: 20), isVideo: true,
                                           resources: [.init(filename: "IMG_1234.MOV", type: .video)]),
            GalleryViewModel.AssetMetadata(id: "other-photo", date: Date(timeIntervalSince1970: 19), isVideo: false,
                                           resources: [.init(filename: "IMG_9999.JPG", type: .photo)]),
            GalleryViewModel.AssetMetadata(id: "jpeg", date: Date(timeIntervalSince1970: 10), isVideo: false,
                                           resources: [.init(filename: "IMG_1234.JPG", type: .photo)])
        ]

        XCTAssertEqual(GalleryViewModel.pairAnnotations(for: assets), [
            "raw": .init(badge: "Paired", derivativeLocalId: "jpeg"),
            "jpeg": .init(badge: "RAW+JPEG")
        ])
    }

    @MainActor
    func testSelectionModeToggles() {
        let vm = GalleryViewModel()
        XCTAssertFalse(vm.isSelectionMode)
        XCTAssertTrue(vm.selectedIds.isEmpty)

        vm.toggleSelection(id: "asset-1")
        XCTAssertTrue(vm.selectedIds.contains("asset-1"))

        vm.toggleSelection(id: "asset-1")
        XCTAssertFalse(vm.selectedIds.contains("asset-1"))
    }

    @MainActor
    func testClearSelection() {
        let vm = GalleryViewModel()
        vm.toggleSelection(id: "asset-1")
        vm.toggleSelection(id: "asset-2")
        XCTAssertEqual(vm.selectedIds.count, 2)

        vm.clearSelection()
        XCTAssertTrue(vm.selectedIds.isEmpty)
    }

    // MARK: - Filters

    private func item(_ id: String, status: String = "NOT_ENQUEUED", lineage: String = "Unpaired",
                      isRaw: Bool = false, isVideo: Bool = false, isFavorite: Bool = false,
                      isLivePhoto: Bool = false, date: Date? = nil, serverState: String = "") -> GalleryItem {
        GalleryItem(id: id, asset: PHAsset(), lineageStatus: lineage, isRaw: isRaw,
                    isOffloaded: status == "OFFLOADED", backupStatus: status,
                    isVideo: isVideo, isFavorite: isFavorite, isLivePhoto: isLivePhoto, creationDate: date,
                    serverState: serverState)
    }

    private var filterFixture: [GalleryItem] {
        [
            item("photo"),
            item("video", status: "PENDING", isVideo: true),
            item("raw", status: "IN_PROGRESS", lineage: "RAW", isRaw: true),
            item("live", status: "FAILED", isLivePhoto: true),
            item("favorite", status: "COMPLETED", isFavorite: true),
            item("paired", status: "OFFLOADED", lineage: "Paired", isRaw: true),
            item("jpeg", status: "COMPLETED", lineage: "RAW+JPEG")
        ]
    }

    private func filtered(_ filters: GalleryFilters) -> [String] {
        GalleryViewModel.applyFilters(filterFixture, filters).map(\.id)
    }

    @MainActor
    private func makeDefaults() -> UserDefaults {
        let suiteName = "GalleryViewModelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suiteName) }
        return defaults
    }

    func testNoFiltersKeepsEverything() {
        XCTAssertEqual(filtered(GalleryFilters()), filterFixture.map(\.id))
    }

    func testPhotosFilter() {
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.photos])),
                       ["photo", "raw", "live", "favorite", "paired", "jpeg"])
    }

    func testVideosFilter() {
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.videos])), ["video"])
    }

    func testRawFilter() {
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.raw])), ["raw", "paired", "jpeg"])
    }

    func testLivePhotosFilter() {
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.livePhotos])), ["live"])
    }

    func testNotBackedUpFilter() {
        XCTAssertEqual(filtered(GalleryFilters(statuses: [.notBackedUp])), ["photo"])
    }

    func testUploadingFilter() {
        XCTAssertEqual(filtered(GalleryFilters(statuses: [.uploading])), ["video", "raw"])
    }

    func testFailedFilter() {
        XCTAssertEqual(filtered(GalleryFilters(statuses: [.failed])), ["live"])
    }

    func testBackedUpFilter() {
        XCTAssertEqual(filtered(GalleryFilters(statuses: [.backedUp])), ["favorite", "jpeg"])
    }

    // MARK: - Trashed on server

    func testUploadedThenTrashedShowsTrashedInsteadOfBackedUp() {
        let trashed = item("t", status: "COMPLETED", serverState: "trashed")
        XCTAssertTrue(trashed.isTrashedOnServer)
        XCTAssertFalse(trashed.isBackedUp)
        let live = item("l", status: "COMPLETED", serverState: "live")
        XCTAssertFalse(live.isTrashedOnServer)
        XCTAssertTrue(live.isBackedUp)
        // Never asked: reads as backed up, as before.
        XCTAssertTrue(item("u", status: "COMPLETED").isBackedUp)
        // An item that is not uploaded is never "trashed on server".
        XCTAssertFalse(item("n", status: "NOT_ENQUEUED", serverState: "trashed").isTrashedOnServer)
    }

    func testTrashedItemsMatchTheirOwnFilterNotBackedUp() {
        let items = [item("t", status: "COMPLETED", serverState: "trashed"),
                     item("b", status: "COMPLETED", serverState: "live")]
        var backedUp = GalleryFilters()
        backedUp.statuses = [.backedUp]
        XCTAssertEqual(GalleryViewModel.applyFilters(items, backedUp).map(\.id), ["b"])
        var trashed = GalleryFilters()
        trashed.statuses = [.trashedOnServer]
        XCTAssertEqual(GalleryViewModel.applyFilters(items, trashed).map(\.id), ["t"])
    }

    func testUploadSkipsTrashedItemsUnlessConfirmed() {
        let items = [item("new"), item("done", status: "COMPLETED", serverState: "live"),
                     item("trashed", status: "COMPLETED", serverState: "trashed")]
        XCTAssertEqual(GalleryViewModel.uploadTargets(items, includeTrashed: false).map(\.id), ["new"])
        XCTAssertEqual(GalleryViewModel.uploadTargets(items, includeTrashed: true).map(\.id), ["new", "trashed"])
    }

    func testRestoredItemIsBackedUpAgainAndNotOffered() {
        let before = item("a", status: "COMPLETED", serverState: "trashed")
        let restored = item("a", status: "COMPLETED", serverState: "live")
        XCTAssertNotEqual(before, restored)
        XCTAssertTrue(restored.isBackedUp)
        XCTAssertFalse(restored.isTrashedOnServer)
        XCTAssertTrue(GalleryViewModel.uploadTargets([restored], includeTrashed: true).isEmpty)
    }

    func testEffectiveServerStateReadsCompanionsAndMissingAsUnknown() {
        XCTAssertEqual(GalleryViewModel.effectiveServerState(id: "a", states: ["a": "live"]), "live")
        XCTAssertEqual(GalleryViewModel.effectiveServerState(id: "a", states: ["a": "live", "a/alternatePhoto": "trashed"]), "trashed")
        XCTAssertEqual(GalleryViewModel.effectiveServerState(id: "a", states: [:]), "")
    }

    func testReuploadCoversTheAssetAndItsCompanions() {
        XCTAssertEqual(GalleryViewModel.uploadLocalIDs(forAssetID: "a"),
                       ["a", "a/pairedVideo", "a/alternatePhoto", "a/edit"])
    }

    func testVersionedEditRenditionsCountForTrashedAndReupload() {
        let hash = String(repeating: "a", count: 64)
        let states = ["a/edit/\(hash)": "trashed", "ab/edit/\(hash)": "trashed"]
        XCTAssertEqual(GalleryViewModel.effectiveServerState(id: "a", states: states), "trashed")
        XCTAssertEqual(GalleryViewModel.effectiveServerState(id: "b", states: states), "")
        XCTAssertEqual(GalleryViewModel.reuploadLocalIDs(forAssetID: "a", states: states),
                       GalleryViewModel.uploadLocalIDs(forAssetID: "a") + ["a/edit/\(hash)"])
    }

    func testServerStatesCacheKeepsLastGoodMapOnFailure() {
        _ = ServerStatesCache.resolve(["a": "trashed"])
        XCTAssertEqual(ServerStatesCache.resolve(nil), ["a": "trashed"])
        XCTAssertEqual(ServerStatesCache.resolve([:]), [:])
    }

    func testCloudOnlyFilter() {
        XCTAssertEqual(filtered(GalleryFilters(statuses: [.cloudOnly])), ["paired"])
    }

    func testFavoritesOnlyFilter() {
        XCTAssertEqual(filtered(GalleryFilters(favoritesOnly: true)), ["favorite"])
    }

    func testPairsOnlyFilter() {
        XCTAssertEqual(filtered(GalleryFilters(pairsOnly: true)), ["paired", "jpeg"])
    }

    func testValuesWithinASectionAreORed() {
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.videos, .livePhotos])), ["video", "live"])
        XCTAssertEqual(filtered(GalleryFilters(statuses: [.failed, .cloudOnly])), ["live", "paired"])
    }

    func testSectionsAreANDed() {
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.raw], statuses: [.uploading, .cloudOnly],
                                               pairsOnly: true)), ["paired"])
        XCTAssertEqual(filtered(GalleryFilters(mediaTypes: [.videos], favoritesOnly: true)), [])
    }

    func testUnresolvedItemsMatchNoStatusFilter() {
        let placeholder = item("loading", lineage: "")
        XCTAssertTrue(GalleryViewModel.applyFilters([placeholder], GalleryFilters(statuses: [.notBackedUp])).isEmpty)
    }

    private var berlin: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }

    private func date(_ iso: String) -> Date {
        ISO8601DateFormatter().date(from: iso)!
    }

    @MainActor
    func testDateRangeIncludesFirstAndLastDayOnlyAndClearingRestoresAll() {
        let vm = GalleryViewModel(defaults: makeDefaults())
        vm.items = [
            item("before", date: date("2026-03-09T23:59:59+01:00")),
            item("first", date: date("2026-03-10T00:00:00+01:00")),
            item("last", date: date("2026-03-12T23:59:59+01:00")),
            item("after", date: date("2026-03-13T00:00:00+01:00")),
            item("undated")
        ]
        vm.filters.dateRange = .ofLocalDays(first: date("2026-03-10T15:00:00+01:00"),
                                            last: date("2026-03-12T08:00:00+01:00"), calendar: berlin)

        XCTAssertEqual(vm.visibleItems.map(\.id), ["first", "last"])

        vm.filters.dateRange = nil
        XCTAssertEqual(vm.visibleItems.map(\.id), vm.items.map(\.id))
    }

    func testOfLocalDaysAcrossDaylightSavingChanges() {
        // Clocks go forward on 29 March 2026 and back on 25 October 2026.
        let spring = GalleryDateRange.ofLocalDays(first: date("2026-03-29T12:00:00+02:00"),
                                                  last: date("2026-03-29T12:00:00+02:00"), calendar: berlin)
        XCTAssertEqual(spring, GalleryDateRange(from: date("2026-03-29T00:00:00+01:00"),
                                                toExclusive: date("2026-03-30T00:00:00+02:00")))

        let autumn = GalleryDateRange.ofLocalDays(first: date("2026-10-24T12:00:00+02:00"),
                                                  last: date("2026-10-25T12:00:00+01:00"), calendar: berlin)
        XCTAssertEqual(autumn, GalleryDateRange(from: date("2026-10-24T00:00:00+02:00"),
                                                toExclusive: date("2026-10-26T00:00:00+01:00")))
    }

    func testDateRangeLabel() {
        let now = date("2026-06-15T12:00:00+02:00")
        func day(_ iso: String, year: Bool = false) -> String {
            var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
            style.timeZone = berlin.timeZone
            return date(iso).formatted(year ? style.year() : style)
        }
        func label(_ first: String, _ last: String) -> String {
            GalleryDateRange.ofLocalDays(first: date(first), last: date(last), calendar: berlin)
                .label(now: now, calendar: berlin)
        }

        XCTAssertEqual(label("2026-03-10T09:00:00+01:00", "2026-03-10T18:00:00+01:00"),
                       day("2026-03-10T12:00:00+01:00"))
        XCTAssertEqual(label("2026-03-10T12:00:00+01:00", "2026-03-12T12:00:00+01:00"),
                       "\(day("2026-03-10T12:00:00+01:00")) – \(day("2026-03-12T12:00:00+01:00"))")
        // Midnight in Berlin on 1 January is still the previous year in UTC.
        XCTAssertEqual(label("2026-01-01T00:30:00+01:00", "2026-01-01T00:30:00+01:00"),
                       day("2026-01-01T12:00:00+01:00"))
        XCTAssertEqual(label("2025-03-10T12:00:00+01:00", "2025-03-10T12:00:00+01:00"),
                       day("2025-03-10T12:00:00+01:00", year: true))
    }

    @MainActor
    func testClearedDateRangeStaysCleared() {
        let defaults = makeDefaults()
        let vm = GalleryViewModel(defaults: defaults)
        vm.filters.dateRange = .ofLocalDays(first: Date(), last: Date(), calendar: berlin)
        vm.filters.dateRange = nil

        XCTAssertNil(GalleryViewModel(defaults: defaults).filters.dateRange)
    }

    @MainActor
    func testFiltersPersist() {
        let defaults = makeDefaults()
        let filters = GalleryFilters(mediaTypes: [.raw, .videos], statuses: [.failed],
                                     favoritesOnly: true, pairsOnly: true,
                                     dateRange: GalleryDateRange(from: Date(timeIntervalSince1970: 0),
                                                                 toExclusive: Date(timeIntervalSince1970: 86_400)),
                                     albumIds: ["trips", "screenshots"])
        GalleryViewModel(defaults: defaults).filters = filters

        XCTAssertEqual(GalleryViewModel(defaults: defaults).filters, filters)
    }

    @MainActor
    func testSelectAllSelectsOnlyVisibleItems() {
        let vm = GalleryViewModel(defaults: makeDefaults())
        vm.items = filterFixture
        vm.filters = GalleryFilters(statuses: [.uploading])
        vm.selectAll()

        XCTAssertEqual(vm.selectedIds, ["video", "raw"])
        XCTAssertTrue(vm.isAllVisibleSelected)
    }

    @MainActor
    func testChangingFiltersDeselectsHiddenItems() {
        let vm = GalleryViewModel(defaults: makeDefaults())
        vm.items = filterFixture
        vm.selectAll()
        vm.filters = GalleryFilters(mediaTypes: [.videos])

        XCTAssertEqual(vm.selectedIds, ["video"])
    }

    // MARK: - Albums

    private func albumSource(_ albums: [String: Set<String>], isComplete: Bool = true) -> GalleryAlbumSource {
        GalleryAlbumSource { selected in
            GalleryAlbumSnapshot(
                albums: albums.keys.sorted().map { GalleryAlbum(id: $0, title: $0) },
                members: selected.reduce(into: Set<String>()) { $0.formUnion(albums[$1] ?? []) },
                isComplete: isComplete
            )
        }
    }

    @MainActor
    private func albumViewModel(_ defaults: UserDefaults, isComplete: Bool = true) -> GalleryViewModel {
        let vm = GalleryViewModel(defaults: defaults, albumSource: albumSource(
            ["trips": ["photo", "video"], "screenshots": ["video", "raw"], "empty": []], isComplete: isComplete
        ))
        vm.items = filterFixture
        return vm
    }

    func testOnlyAlbumMembersPass() {
        let result = GalleryViewModel.applyFilters(filterFixture, GalleryFilters(albumIds: ["trips"]),
                                                   albumMembers: ["photo", "live"])
        XCTAssertEqual(result.map(\.id), ["photo", "live"])
    }

    @MainActor
    func testTwoAlbumsAreORedAndEmptySelectionShowsAll() async {
        let vm = albumViewModel(makeDefaults())

        vm.filters.albumIds = ["trips", "screenshots"]
        await vm.waitForAlbums()
        XCTAssertEqual(vm.visibleItems.map(\.id), ["photo", "video", "raw"])

        vm.filters.albumIds = []
        XCTAssertEqual(vm.visibleItems.map(\.id), filterFixture.map(\.id))
    }

    @MainActor
    func testNothingIsShownUntilSelectedAlbumsAreRead() async {
        let vm = albumViewModel(makeDefaults())
        vm.selectAll()

        vm.filters.albumIds = ["trips"]
        XCTAssertTrue(vm.visibleItems.isEmpty)
        XCTAssertTrue(vm.selectedItems.isEmpty)

        await vm.waitForAlbums()
        XCTAssertEqual(vm.selectedIds, ["photo", "video"])
    }

    @MainActor
    func testEmptyAlbumShowsNothing() async {
        let vm = albumViewModel(makeDefaults())
        vm.filters.albumIds = ["empty"]
        await vm.waitForAlbums()

        XCTAssertTrue(vm.visibleItems.isEmpty)
        XCTAssertFalse(vm.isReadingAlbums)
    }

    @MainActor
    func testStalePersistedAlbumIsDropped() async {
        let defaults = makeDefaults()
        GalleryFilters(albumIds: ["trips", "deleted"]).save(to: defaults)
        let vm = albumViewModel(defaults)

        vm.refreshAlbums()
        await vm.waitForAlbums()

        XCTAssertEqual(vm.visibleItems.map(\.id), ["photo", "video"])
        XCTAssertEqual(GalleryFilters.load(from: defaults).albumIds, ["trips"])
    }

    @MainActor
    func testUnreadableAlbumIsIgnoredButKeptWithPartialAccess() async {
        let defaults = makeDefaults()
        GalleryFilters(albumIds: ["hidden"]).save(to: defaults)
        let vm = albumViewModel(defaults, isComplete: false)

        vm.refreshAlbums()
        await vm.waitForAlbums()

        XCTAssertEqual(vm.visibleItems.map(\.id), filterFixture.map(\.id))
        XCTAssertEqual(GalleryFilters.load(from: defaults).albumIds, ["hidden"])
        XCTAssertEqual(vm.unavailableAlbumIds, ["hidden"])

        vm.filters.albumIds.remove("hidden")
        XCTAssertEqual(vm.unavailableAlbumIds, [])
    }

    @MainActor
    func testSupersededAlbumReadIsCancelled() async {
        let started = expectation(description: "read started")
        let finished = expectation(description: "read finished")
        let release = DispatchSemaphore(value: 0)
        let vm = GalleryViewModel(defaults: makeDefaults(), albumSource: GalleryAlbumSource { _ in
            started.fulfill()
            release.wait()
            XCTAssertTrue(Task.isCancelled)
            finished.fulfill()
            return GalleryAlbumSnapshot(albums: [], members: [], isComplete: false)
        })

        vm.filters.albumIds = ["trips"]
        await fulfillment(of: [started], timeout: 5)
        vm.filters.albumIds = []
        release.signal()
        await fulfillment(of: [finished], timeout: 5)
    }

    private func candidate(_ id: String, title: String? = nil, assets: [String]) -> GalleryAlbumCandidate {
        GalleryAlbumCandidate(id: id, title: title ?? id,
                              isEmpty: { assets.isEmpty },
                              forEachAssetID: { body in assets.forEach(body) })
    }

    func testSnapshotListsUserAlbumsByTitleThenNonEmptySmartAlbums() {
        let snapshot = GalleryAlbumSource.makeSnapshot(
            userAlbums: [candidate("b", title: "Trip 10", assets: []), candidate("a", title: "Trip 2", assets: ["1"])],
            smartAlbums: [candidate("empty", assets: []), candidate("selfies", assets: ["2"]),
                          candidate("selectedEmpty", assets: [])],
            selected: ["a", "selfies", "selectedEmpty"],
            authorization: .authorized
        )

        XCTAssertEqual(snapshot.albums.map(\.id), ["a", "b", "selfies", "selectedEmpty"])
        XCTAssertEqual(snapshot.members, ["1", "2"])
        XCTAssertTrue(snapshot.isComplete)
    }

    func testSnapshotIsIncompleteWithoutFullAccess() {
        for status: PHAuthorizationStatus in [.limited, .denied, .restricted, .notDetermined] {
            let snapshot = GalleryAlbumSource.makeSnapshot(userAlbums: [], smartAlbums: [], selected: [],
                                                           authorization: status)
            XCTAssertFalse(snapshot.isComplete)
        }
    }
}
