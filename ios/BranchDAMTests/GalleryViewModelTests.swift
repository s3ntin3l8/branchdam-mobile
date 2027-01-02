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

    func testEffectiveBackupStatus() {
        func status(hasPairedVideo: Bool = true, still: String, video: String?) -> String {
            var statuses = ["L/L0/001": still]
            statuses["L/L0/001/pairedVideo"] = video
            return GalleryViewModel.effectiveBackupStatus(
                id: "L/L0/001",
                hasPairedVideo: hasPairedVideo,
                hasAlternatePhoto: false,
                hasEdit: false,
                primaryStatus: still,
                allStatuses: statuses
            )
        }

        XCTAssertEqual(status(still: "COMPLETED", video: "FAILED"), "FAILED")
        XCTAssertEqual(status(still: "COMPLETED", video: nil), "NOT_ENQUEUED")
        XCTAssertEqual(status(still: "COMPLETED", video: "PENDING"), "PENDING")
        XCTAssertEqual(status(still: "COMPLETED", video: "IN_PROGRESS"), "IN_PROGRESS")
        XCTAssertEqual(status(still: "COMPLETED", video: "COMPLETED"), "COMPLETED")
        XCTAssertEqual(status(still: "OFFLOADED", video: "OFFLOADED"), "OFFLOADED")
        XCTAssertEqual(status(hasPairedVideo: false, still: "COMPLETED", video: nil), "COMPLETED")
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

    func testHistoricalVersionedEditRowsDoNotDecideTheAssetState() {
        let states = ["a/edit/\(String(repeating: "a", count: 64))": "trashed"]
        XCTAssertEqual(GalleryViewModel.effectiveServerState(id: "a", states: states), "")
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

    // MARK: - Grouping & Scrubber

    private var berlinEnglish: Calendar {
        var calendar = berlin
        calendar.locale = Locale(identifier: "en_US")
        return calendar
    }

    func testGroupItemsByDayAcrossMidnightMonthAndDSTInBerlin() {
        let cal = berlinEnglish
        let now = date("2026-10-26T12:00:00+01:00")
        let items = [
            // Fall-back DST day in Europe/Berlin: 2026-10-25 has 25 hours.
            // 23:30 UTC on 2026-10-25 is 00:30 CET on 2026-10-26 (Today in Berlin).
            item("today-after-midnight", date: date("2026-10-25T23:30:00Z")),
            // 22:30 UTC on 2026-10-25 is 23:30 CET on 2026-10-25 (Yesterday in Berlin).
            item("yesterday-late", date: date("2026-10-25T22:30:00Z")),
            // 00:30 CEST on 2026-10-25 (same day, before clocks fell back).
            item("yesterday-early", date: date("2026-10-25T00:30:00+02:00")),
            // Spring-forward DST day in Europe/Berlin: 2026-03-29 has 23 hours.
            item("spring-dst", date: date("2026-03-29T12:00:00+02:00")),
            // Month boundary: 2026-08-31T23:30Z is 2026-09-01 01:30 CEST in Berlin.
            item("sept-first", date: date("2026-08-31T23:30:00Z")),
            item("aug-last", date: date("2026-08-31T21:30:00Z")),
            // Other year: 2025-12-31T23:30Z is 2026-01-01 in Berlin, while 2025-08-10 is 2025.
            item("new-year-berlin", date: date("2025-12-31T23:30:00Z")),
            item("prev-year", date: date("2025-08-10T12:00:00+02:00")),
            item("undated-1", date: nil),
            item("undated-2", date: nil)
        ]

        let sections = GalleryViewModel.groupItems(items, by: .day, calendar: cal, now: now)

        XCTAssertEqual(sections.map(\.id), [
            "d-2026-10-26",
            "d-2026-10-25",
            "d-2026-09-01",
            "d-2026-08-31",
            "d-2026-03-29",
            "d-2026-01-01",
            "d-2025-08-10",
            "unknown"
        ])
        XCTAssertEqual(sections[0].title, "Today")
        XCTAssertEqual(sections[0].items.map(\.id), ["today-after-midnight"])

        XCTAssertEqual(sections[1].title, "Yesterday")
        XCTAssertEqual(sections[1].items.map(\.id), ["yesterday-late", "yesterday-early"])

        XCTAssertEqual(sections[2].items.map(\.id), ["sept-first"])
        XCTAssertEqual(sections[2].monthLabel, "September 2026")
        XCTAssertEqual(sections[3].items.map(\.id), ["aug-last"])
        XCTAssertEqual(sections[3].monthLabel, "August 2026")

        // Same year label omits the year; previous year label includes it.
        XCTAssertFalse(sections[5].title.contains("2026"))
        XCTAssertEqual(sections[6].year, 2025)
        XCTAssertTrue(sections[6].title.contains("2025"))

        // Nil dates are grouped last in "Unknown date".
        XCTAssertEqual(sections.last?.title, "Unknown date")
        XCTAssertNil(sections.last?.year)
        XCTAssertEqual(sections.last?.items.map(\.id), ["undated-1", "undated-2"])
    }

    func testGroupItemsByMonth() {
        let cal = berlinEnglish
        let now = date("2026-10-26T12:00:00+01:00")
        let items = [
            item("oct-2", date: date("2026-10-26T09:00:00+01:00")),
            item("oct-1", date: date("2026-10-01T00:05:00+02:00")),
            item("aug-1", date: date("2026-08-15T12:00:00+02:00")),
            item("prev-aug", date: date("2025-08-15T12:00:00+02:00")),
            item("undated", date: nil)
        ]

        let sections = GalleryViewModel.groupItems(items, by: .month, calendar: cal, now: now)

        XCTAssertEqual(sections.map(\.id), ["m-2026-10", "m-2026-08", "m-2025-08", "unknown"])
        XCTAssertEqual(sections[0].title, "October 2026")
        XCTAssertEqual(sections[0].monthLabel, "October 2026")
        XCTAssertEqual(sections[0].items.map(\.id), ["oct-2", "oct-1"])
        XCTAssertEqual(sections[1].title, "August 2026")
        XCTAssertEqual(sections[2].title, "August 2025")
        XCTAssertEqual(sections[3].title, "Unknown date")
    }

    func testGroupItemsEmptyReturnsEmpty() {
        XCTAssertTrue(GalleryViewModel.groupItems([], by: .day, calendar: berlin).isEmpty)
        XCTAssertTrue(GalleryViewModel.groupItems([], by: .month, calendar: berlin).isEmpty)
    }

    @MainActor
    func testGroupingPersistsAndAppliesAfterFilters() {
        let defaults = makeDefaults()
        let vm = GalleryViewModel(defaults: defaults)
        vm.items = [
            item("v1", isVideo: true, date: date("2026-08-20T12:00:00+02:00")),
            item("p1", isVideo: false, date: date("2026-08-19T12:00:00+02:00")),
            item("p2", isVideo: false, date: date("2026-08-10T12:00:00+02:00"))
        ]
        XCTAssertEqual(vm.grouping, .day)
        XCTAssertEqual(vm.sections.count, 3)

        vm.filters.mediaTypes = [.videos]
        XCTAssertEqual(vm.sections.map { $0.items.map(\.id) }, [["v1"]])

        vm.filters.mediaTypes = []
        vm.grouping = .month
        XCTAssertEqual(vm.sections.count, 1)
        XCTAssertEqual(vm.sections[0].items.map(\.id), ["v1", "p1", "p2"])

        let reloaded = GalleryViewModel(defaults: defaults)
        XCTAssertEqual(reloaded.grouping, .month)
    }

    func testSectionSelectionState() {
        let a = item("a", date: date("2026-08-20T12:00:00+02:00"))
        let b = item("b", date: date("2026-08-20T10:00:00+02:00"))
        let section = GallerySection(id: "d-2026-08-20", title: "Thu, Aug 20", monthLabel: "August 2026", year: 2026, items: [a, b])
        let empty = GallerySection(id: "empty", title: "Empty", monthLabel: "Empty", year: nil, items: [])

        XCTAssertEqual(sectionSelectionState(section: empty, selectedIds: ["a"]), .none)
        XCTAssertEqual(sectionSelectionState(section: section, selectedIds: []), .none)
        XCTAssertEqual(sectionSelectionState(section: section, selectedIds: ["other"]), .none)
        XCTAssertEqual(sectionSelectionState(section: section, selectedIds: ["a"]), .partial)
        XCTAssertEqual(sectionSelectionState(section: section, selectedIds: ["a", "other"]), .partial)
        XCTAssertEqual(sectionSelectionState(section: section, selectedIds: ["a", "b"]), .all)
        XCTAssertEqual(sectionSelectionState(section: section, selectedIds: ["a", "b", "other"]), .all)
        XCTAssertEqual(section.selectedCount(["a", "other"]), 1)
        XCTAssertEqual(section.selectedCount(["a", "b", "other"]), 2)
    }

    @MainActor
    func testBeginSelectionWithSection() {
        let vm = GalleryViewModel(defaults: makeDefaults())
        let a = item("a", date: date("2026-08-20T12:00:00+02:00"))
        let b = item("b", date: date("2026-08-20T10:00:00+02:00"))
        let c = item("c", date: date("2026-08-19T12:00:00+02:00"))
        vm.items = [a, b, c]
        let section = GallerySection(id: "d-2026-08-20", title: "Thu, Aug 20", monthLabel: "August 2026", year: 2026, items: [a, b])
        XCTAssertFalse(vm.isSelectionMode)

        vm.beginSelection(with: section)
        XCTAssertTrue(vm.isSelectionMode)
        XCTAssertEqual(vm.selectedIds, ["a", "b"])
    }

    @MainActor
    func testToggleSectionSelection() {
        let vm = GalleryViewModel(defaults: makeDefaults())
        let a = item("a", date: date("2026-08-20T12:00:00+02:00"))
        let b = item("b", date: date("2026-08-20T10:00:00+02:00"))
        let c = item("c", date: date("2026-08-19T12:00:00+02:00"))
        vm.items = [a, b, c]
        let firstSection = vm.sections[0]
        let secondSection = vm.sections[1]

        vm.toggleSectionSelection(firstSection)
        XCTAssertEqual(vm.selectedIds, ["a", "b"])
        XCTAssertTrue(vm.isSectionSelected(firstSection))
        XCTAssertFalse(vm.isSectionSelected(secondSection))

        // Partial selection becomes full selection on tap.
        vm.selectedIds = ["a"]
        XCTAssertFalse(vm.isSectionSelected(firstSection))
        vm.toggleSectionSelection(firstSection)
        XCTAssertEqual(vm.selectedIds, ["a", "b"])

        // Full selection clears only that section.
        vm.selectedIds.insert("c")
        vm.toggleSectionSelection(firstSection)
        XCTAssertEqual(vm.selectedIds, ["c"])
    }

    func testScrubberHelpers() {
        XCTAssertEqual(GalleryViewModel.sectionIndex(forFraction: -0.2, count: 5), 0)
        XCTAssertEqual(GalleryViewModel.sectionIndex(forFraction: 0.5, count: 5), 2)
        XCTAssertEqual(GalleryViewModel.sectionIndex(forFraction: 1.4, count: 5), 4)
        XCTAssertEqual(GalleryViewModel.sectionIndex(forFraction: 0.5, count: 1), 0)

        let singleYear = [
            GallerySection(id: "m-2026-10", title: "October 2026", monthLabel: "October 2026", year: 2026, items: []),
            GallerySection(id: "m-2026-08", title: "August 2026", monthLabel: "August 2026", year: 2026, items: [])
        ]
        XCTAssertTrue(GalleryViewModel.yearMarks(for: singleYear).isEmpty)

        let multiYear = [
            GallerySection(id: "d-2026-10-02", title: "Oct 2", monthLabel: "October 2026", year: 2026, items: []),
            GallerySection(id: "d-2026-10-01", title: "Oct 1", monthLabel: "October 2026", year: 2026, items: []),
            GallerySection(id: "d-2026-09-01", title: "Sep 1", monthLabel: "September 2026", year: 2026, items: []),
            GallerySection(id: "d-2025-12-01", title: "Dec 1, 2025", monthLabel: "December 2025", year: 2025, items: []),
            GallerySection(id: "unknown", title: "Unknown date", monthLabel: "Unknown date", year: nil, items: [])
        ]
        let marks = GalleryViewModel.yearMarks(for: multiYear)
        XCTAssertEqual(marks.map(\.year), [2026, 2025])
        XCTAssertEqual(marks[0].fraction, 0.0, accuracy: 0.0001)
        XCTAssertEqual(marks[1].fraction, 0.75, accuracy: 0.0001)

        // Stepping forward jumps from October 2026 to September 2026, then December 2025.
        XCTAssertEqual(GalleryViewModel.stepMonth(from: 0, direction: 1, in: multiYear), 2)
        XCTAssertEqual(GalleryViewModel.stepMonth(from: 2, direction: 1, in: multiYear), 3)
        // Stepping backward from December 2025 lands on the start of September 2026 (index 2).
        XCTAssertEqual(GalleryViewModel.stepMonth(from: 3, direction: -1, in: multiYear), 2)
        XCTAssertEqual(GalleryViewModel.stepMonth(from: 2, direction: -1, in: multiYear), 0)
        // Boundaries stay clamped.
        XCTAssertEqual(GalleryViewModel.stepMonth(from: 0, direction: -1, in: multiYear), 0)
        XCTAssertEqual(GalleryViewModel.stepMonth(from: 4, direction: 1, in: multiYear), 4)
    }

    func testScrubberIndexForY() {
        XCTAssertEqual(GalleryDateScrubber.index(forY: 0, height: 400, count: 5), 0)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 200, height: 400, count: 5), 2)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 400, height: 400, count: 5), 4)
        XCTAssertEqual(GalleryDateScrubber.index(forY: -20, height: 400, count: 5), 0)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 500, height: 400, count: 5), 4)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 100, height: 0, count: 5), 0)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 100, height: -50, count: 5), 0)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 200, height: 400, count: 1), 0)
        XCTAssertEqual(GalleryDateScrubber.index(forY: 200, height: 400, count: 0), 0)
    }

    func testScrubberYearTicksMarkFirstSectionOfEachYear() {
        let sections = [
            GallerySection(id: "d-2026-10-02", title: "Oct 2", monthLabel: "October 2026", year: 2026, items: []),
            GallerySection(id: "d-2026-08-01", title: "Aug 1", monthLabel: "August 2026", year: 2026, items: []),
            GallerySection(id: "d-2025-12-31", title: "Dec 31, 2025", monthLabel: "December 2025", year: 2025, items: []),
            GallerySection(id: "d-2025-01-01", title: "Jan 1, 2025", monthLabel: "January 2025", year: 2025, items: []),
            GallerySection(id: "d-2024-06-15", title: "Jun 15, 2024", monthLabel: "June 2024", year: 2024, items: []),
            GallerySection(id: "unknown", title: "Unknown date", monthLabel: "Unknown date", year: nil, items: [])
        ]
        let ticks = GalleryDateScrubber.yearTicks(for: sections)
        XCTAssertEqual(ticks.map(\.year), [2026, 2025, 2024])
        XCTAssertEqual(ticks[0].fraction, 0.0, accuracy: 0.0001)
        XCTAssertEqual(ticks[1].fraction, 0.4, accuracy: 0.0001)
        XCTAssertEqual(ticks[2].fraction, 0.8, accuracy: 0.0001)

        XCTAssertTrue(GalleryDateScrubber.yearTicks(for: Array(sections.prefix(2))).isEmpty)
        XCTAssertTrue(GalleryDateScrubber.yearTicks(for: [sections[0]]).isEmpty)
    }

    func testScrubberBubbleLabelUsesAbbreviatedMonth() {
        let items = [
            item("aug-1", date: date("2026-08-15T12:00:00+02:00")),
            item("undated", date: nil)
        ]
        let sections = GalleryViewModel.groupItems(items, by: .day, calendar: berlinEnglish)
        XCTAssertEqual(sections[0].monthLabel, "August 2026")
        XCTAssertEqual(GalleryDateScrubber.bubbleLabel(for: sections[0]), "Aug 2026")
        XCTAssertEqual(GalleryDateScrubber.bubbleLabel(for: sections[1]), "Unknown date")

        let manual = GallerySection(
            id: "d-2026-08-15",
            title: "Sat, Aug 15",
            monthLabel: "August 2026",
            bubbleLabel: "Aug 2026",
            year: 2026,
            items: []
        )
        XCTAssertEqual(GalleryDateScrubber.bubbleLabel(for: manual), "Aug 2026")
    }

    func testFirstVisibleSectionIndexFromHeaderGeometry() {
        let sections = [
            GallerySection(id: "s0", title: "Today", monthLabel: "October 2026", year: 2026, items: []),
            GallerySection(id: "s1", title: "Yesterday", monthLabel: "October 2026", year: 2026, items: []),
            GallerySection(id: "s2", title: "Oct 1", monthLabel: "October 2026", year: 2026, items: [])
        ]
        XCTAssertNil(GalleryDateScrubber.firstVisibleSectionIndex(headerMinYs: [:], sections: sections))
        XCTAssertEqual(
            GalleryDateScrubber.firstVisibleSectionIndex(
                headerMinYs: ["s0": 0, "s1": 180, "s2": 360],
                sections: sections
            ),
            0
        )
        XCTAssertEqual(
            GalleryDateScrubber.firstVisibleSectionIndex(
                headerMinYs: ["s0": -20, "s1": 0, "s2": 220],
                sections: sections
            ),
            1
        )
        XCTAssertEqual(
            GalleryDateScrubber.firstVisibleSectionIndex(
                headerMinYs: ["s1": 120, "s2": 340],
                sections: sections
            ),
            1
        )
    }

    // MARK: - Server collections

    private struct FakeCollectionsCore: ServerCollectionsFetching {
        let result: Result<[ServerCollection], Error>

        func listServerCollections() async throws -> [ServerCollection] {
            try result.get()
        }
    }

    private func coreError(_ code: String, _ message: String = "error") -> Error {
        NSError(domain: "branchdam", code: 1, userInfo: [NSLocalizedDescriptionKey: "branchdam: \(code): \(message)"])
    }

    private func berlinCalendar() -> Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return cal
    }

    private func isoDate(_ value: String) -> Date {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: value)!
    }

    func testServerCollectionDecodingAndDateParsing() throws {
        let json = """
        [
          {
            "id": 42,
            "name": "Summer Trip",
            "shared": true,
            "capturedFrom": "2026-08-10T00:00:00+02:00",
            "capturedTo": "2026-08-25T00:00:00+02:00",
            "hasOtherFilters": true,
            "queryValid": true
          },
          {
            "id": 43,
            "name": "No Dates",
            "shared": false,
            "capturedFrom": "",
            "capturedTo": "",
            "hasOtherFilters": false,
            "queryValid": true
          },
          {
            "id": 44,
            "name": "Fractional",
            "shared": false,
            "capturedFrom": "2026-08-10T00:00:00.500Z",
            "capturedTo": "",
            "hasOtherFilters": false,
            "queryValid": true
          }
        ]
        """
        let collections = try JSONDecoder().decode([ServerCollection].self, from: Data(json.utf8))
        XCTAssertEqual(collections.count, 3)
        XCTAssertEqual(collections[0].id, 42)
        XCTAssertEqual(collections[0].name, "Summer Trip")
        XCTAssertTrue(collections[0].shared)
        XCTAssertTrue(collections[0].hasOtherFilters)
        XCTAssertTrue(collections[0].queryValid)
        XCTAssertEqual(collections[0].capturedFromDate, isoDate("2026-08-10T00:00:00+02:00"))
        XCTAssertEqual(collections[0].capturedToDate, isoDate("2026-08-25T00:00:00+02:00"))
        XCTAssertFalse(collections[1].hasDateRange)
        XCTAssertNotNil(collections[2].capturedFromDate)
        XCTAssertNil(collections[2].capturedToDate)
        XCTAssertTrue(collections[2].hasDateRange)
        XCTAssertEqual(collections[2].dateRange()?.toExclusive, .distantFuture)
    }

    @MainActor
    func testCollectionSelectionSetsBerlinRangeAndClearsOnManualRange() {
        let defaults = makeDefaults()
        let vm = GalleryViewModel(defaults: defaults)
        let berlin = berlinCalendar()

        let collection = ServerCollection(
            id: 7,
            name: "Berlin Trip",
            capturedFrom: "2026-08-10T00:00:00+02:00",
            capturedTo: "2026-08-25T00:00:00+02:00",
            hasOtherFilters: true,
            queryValid: true
        )
        vm.selectCollection(collection)

        let expectedRange = GalleryDateRange(
            from: isoDate("2026-08-10T00:00:00+02:00"),
            toExclusive: isoDate("2026-08-25T00:00:00+02:00")
        )
        XCTAssertEqual(vm.filters.dateRange, expectedRange)
        XCTAssertEqual(vm.filters.selectedCollection, SelectedCollection(id: 7, name: "Berlin Trip", datesOnly: true))
        XCTAssertTrue(expectedRange.contains(isoDate("2026-08-10T00:00:00+02:00")))
        XCTAssertTrue(expectedRange.contains(isoDate("2026-08-24T23:59:59+02:00")))
        XCTAssertFalse(expectedRange.contains(isoDate("2026-08-25T00:00:00+02:00")))
        XCTAssertEqual(expectedRange.collectionDateLabel(calendar: berlin, locale: Locale(identifier: "en_US_POSIX")), "Aug 10 – 24")

        // Persisted and restored together with the date range.
        let reloaded = GalleryFilters.load(from: defaults)
        XCTAssertEqual(reloaded.selectedCollection, SelectedCollection(id: 7, name: "Berlin Trip", datesOnly: true))
        XCTAssertEqual(reloaded.dateRange, expectedRange)

        // Manual date range clears the collection.
        let manual = GalleryDateRange(from: isoDate("2026-09-01T00:00:00+02:00"), toExclusive: isoDate("2026-09-02T00:00:00+02:00"))
        vm.setDateRange(manual)
        XCTAssertEqual(vm.filters.dateRange, manual)
        XCTAssertNil(vm.filters.selectedCollection)
        XCTAssertNil(GalleryFilters.load(from: defaults).selectedCollection)
    }

    @MainActor
    func testUnusableCollectionsAreIgnored() {
        let vm = GalleryViewModel(defaults: makeDefaults())
        let invalid = [
            ServerCollection(id: 1, name: "No bounds"),
            ServerCollection(id: 2, name: "Invalid query", capturedFrom: "2026-08-10T00:00:00+02:00", capturedTo: "2026-08-25T00:00:00+02:00", queryValid: false),
            ServerCollection(id: 3, name: "Bad date", capturedFrom: "not-a-date", capturedTo: "2026-08-25T00:00:00+02:00"),
            ServerCollection(id: 4, name: "Inverted", capturedFrom: "2026-08-25T00:00:00+02:00", capturedTo: "2026-08-10T00:00:00+02:00")
        ]
        for c in invalid {
            XCTAssertFalse(c.hasDateRange, c.name)
            vm.selectCollection(c)
            XCTAssertNil(vm.filters.dateRange, c.name)
            XCTAssertNil(vm.filters.selectedCollection, c.name)
        }
    }

    @MainActor
    func testCollectionBannerCountsOnlyMissingInRangeAndUploadAllPassesExactIDs() async {
        final class Recorder: @unchecked Sendable {
            var passedIDs: [String] = []
            var forceReupload: Set<String> = []
        }
        let recorder = Recorder()
        let vm = GalleryViewModel(
            defaults: makeDefaults(),
            importAssets: { items, force, _, _ in
                recorder.passedIDs = items.map(\.localId)
                recorder.forceReupload = force
                return ImportOutcome(queued: items.count)
            },
            triggerSync: {}
        )

        vm.items = [
            item("missing-start", status: "NOT_ENQUEUED", date: isoDate("2026-08-10T00:00:00+02:00")),
            item("failed-end", status: "FAILED", date: isoDate("2026-08-24T23:59:59+02:00")),
            item("completed-in", status: "COMPLETED", date: isoDate("2026-08-15T12:00:00+02:00")),
            item("offloaded-in", status: "OFFLOADED", date: isoDate("2026-08-15T12:00:00+02:00")),
            item("pending-in", status: "PENDING", date: isoDate("2026-08-15T12:00:00+02:00")),
            item("in-progress-in", status: "IN_PROGRESS", date: isoDate("2026-08-15T12:00:00+02:00")),
            item("trashed-in", status: "COMPLETED", date: isoDate("2026-08-15T12:00:00+02:00"), serverState: "trashed"),
            item("unresolved-in", status: "NOT_ENQUEUED", lineage: "", date: isoDate("2026-08-15T12:00:00+02:00")),
            item("before", status: "NOT_ENQUEUED", date: isoDate("2026-08-09T23:59:59+02:00")),
            item("aug-25", status: "NOT_ENQUEUED", date: isoDate("2026-08-25T00:00:00+02:00"))
        ]

        // No banner before a collection is selected.
        XCTAssertNil(vm.collectionBanner)

        vm.selectCollection(ServerCollection(
            id: 10,
            name: "Aug Trip",
            capturedFrom: "2026-08-10T00:00:00+02:00",
            capturedTo: "2026-08-25T00:00:00+02:00",
            hasOtherFilters: false,
            queryValid: true
        ))

        // Transient Gallery filters must not change what the collection banner counts.
        vm.filters.statuses = [.backedUp]

        let banner = vm.collectionBanner
        XCTAssertEqual(banner?.count, 2)
        XCTAssertEqual(banner?.missing.map(\.id), ["missing-start", "failed-end"])

        vm.isSelectionMode = true
        vm.selectedIds = ["missing-start"]

        await vm.uploadCollectionMissing()?.value
        XCTAssertEqual(recorder.passedIDs, ["missing-start", "failed-end"])
        XCTAssertTrue(recorder.forceReupload.isEmpty)
        XCTAssertTrue(vm.selectedIds.isEmpty)
        XCTAssertFalse(vm.isSelectionMode)
    }

    @MainActor
    func testServerUnsupportedCollectionsState() async {
        let vm = GalleryViewModel(
            defaults: makeDefaults(),
            collectionsFetcher: FakeCollectionsCore(result: .failure(coreError("SERVER_UNSUPPORTED", "no route")))
        )
        await vm.loadCollections()
        XCTAssertEqual(vm.collectionsState, .unsupported)

        // Verify the update message key exists in Localizable.strings (sentinel detects missing key).
        let key = "Update the branchDAM server to use collections"
        let bundle = Bundle(for: GalleryViewModel.self)
        XCTAssertEqual(
            bundle.localizedString(forKey: key, value: "__MISSING__", table: nil),
            key
        )
    }

    @MainActor
    func testBatchUploadMarksTargetsQueuedBeforeImportCompletesAndRefreshesOnFinish() async {
        final class SyncCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            func increment() {
                lock.lock()
                _count += 1
                lock.unlock()
            }
            var count: Int {
                lock.lock()
                defer { lock.unlock() }
                return _count
            }
        }
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<Void, Never>?
            // `open()` can run before `wait()` has stored its continuation.
            private var isOpen = false
            func wait() async {
                await withCheckedContinuation { cont in
                    lock.lock()
                    let alreadyOpen = isOpen
                    if !alreadyOpen { continuation = cont }
                    lock.unlock()
                    if alreadyOpen { cont.resume() }
                }
            }
            func open() {
                lock.lock()
                isOpen = true
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume()
            }
        }
        final class StatusBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _statuses: [String: String] = [:]
            func set(_ s: [String: String]) {
                lock.lock()
                _statuses = s
                lock.unlock()
            }
            func get() -> [String: String] {
                lock.lock()
                defer { lock.unlock() }
                return _statuses
            }
        }

        let syncCounter = SyncCounter()
        let started = expectation(description: "import started")
        let gate = Gate()
        let statusBox = StatusBox()

        let vm = GalleryViewModel(
            defaults: makeDefaults(),
            importAssets: { items, _, progress, onFirstQueued in
                started.fulfill()
                await gate.wait()
                progress?(1, items.count)
                onFirstQueued?()
                progress?(2, items.count)
                // Simulate 1 queued, 1 failed.
                return ImportOutcome(queued: 1)
            },
            triggerSync: { syncCounter.increment() },
            loadMediaStatuses: { statusBox.get() },
            loadServerStates: { nil }
        )
        vm.items = [
            item("a", status: "NOT_ENQUEUED", lineage: "Unpaired"),
            item("b", status: "NOT_ENQUEUED", lineage: "Unpaired"),
            item("c", status: "COMPLETED", lineage: "Unpaired"),
        ]
        vm.isSelectionMode = true
        vm.selectedIds = ["a", "b"]

        let task = vm.batchUpload()

        // Immediately after calling batchUpload (before the import resumes),
        // targeted items must already be marked PENDING and selection cleared.
        XCTAssertTrue(vm.selectedIds.isEmpty)
        XCTAssertFalse(vm.isSelectionMode)
        XCTAssertEqual(vm.items.first(where: { $0.id == "a" })?.backupStatus, "PENDING")
        XCTAssertEqual(vm.items.first(where: { $0.id == "b" })?.backupStatus, "PENDING")
        XCTAssertEqual(vm.items.first(where: { $0.id == "c" })?.backupStatus, "COMPLETED")
        XCTAssertEqual(vm.batchStatusMessage, "Queuing 0 of 2…")

        await fulfillment(of: [started], timeout: 5)
        // Still pending while the importer is suspended.
        XCTAssertEqual(vm.items.first(where: { $0.id == "a" })?.backupStatus, "PENDING")
        XCTAssertEqual(vm.items.first(where: { $0.id == "b" })?.backupStatus, "PENDING")

        // Engine reports "a" queued and "b" not queued (failed to stage).
        statusBox.set(["a": "PENDING"])
        gate.open()

        // Wait until the final message is set (don't wait for the 2.5s clear sleep).
        let deadline = Date().addingTimeInterval(5)
        while vm.batchStatusMessage != "1 queued, 1 failed" && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        task?.cancel()

        XCTAssertEqual(vm.batchStatusMessage, "1 queued, 1 failed")
        XCTAssertEqual(vm.items.first(where: { $0.id == "a" })?.backupStatus, "PENDING")
        XCTAssertEqual(vm.items.first(where: { $0.id == "b" })?.backupStatus, "NOT_ENQUEUED")
        XCTAssertEqual(vm.items.first(where: { $0.id == "c" })?.backupStatus, "COMPLETED")
        // Sync triggered once on first queued item and once at completion.
        XCTAssertEqual(syncCounter.count, 2)
    }

    @MainActor
    func testBatchUploadPreservesPendingMarksWhenStatusReadFails() async {
        let vm = GalleryViewModel(
            defaults: makeDefaults(),
            importAssets: { items, _, progress, onFirstQueued in
                progress?(items.count, items.count)
                onFirstQueued?()
                return ImportOutcome(queued: items.count)
            },
            triggerSync: {},
            loadMediaStatuses: { nil },
            loadServerStates: { nil }
        )
        vm.items = [
            item("a", status: "NOT_ENQUEUED", lineage: "Unpaired"),
            item("b", status: "NOT_ENQUEUED", lineage: "Unpaired"),
        ]
        vm.isSelectionMode = true
        vm.selectedIds = ["a", "b"]

        let task = vm.batchUpload()
        let deadline = Date().addingTimeInterval(5)
        while vm.batchStatusMessage != "2 queued for upload" && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        task?.cancel()

        XCTAssertEqual(vm.batchStatusMessage, "2 queued for upload")
        XCTAssertEqual(vm.items.first(where: { $0.id == "a" })?.backupStatus, "PENDING")
        XCTAssertEqual(vm.items.first(where: { $0.id == "b" })?.backupStatus, "PENDING")
    }

    @MainActor
    func testSameFilenameDoesNotShareBackupStatus() async {
        final class Recorder: @unchecked Sendable {
            var names: [String] = []
        }
        let recorder = Recorder()
        // The ids share their first 8 characters, so both resolve to the same
        // fallback filename, "IMG_SAMENAME.JPG".
        let vm = GalleryViewModel(
            defaults: makeDefaults(),
            importAssets: { items, _, _, _ in
                recorder.names = items.map(\.filename)
                return ImportOutcome(queued: 1)
            },
            triggerSync: {},
            loadMediaStatuses: { ["SAMENAME-1": "COMPLETED", "IMG_SAMENAME.JPG": "COMPLETED"] },
            loadServerStates: { nil }
        )
        vm.items = [item("SAMENAME-1"), item("SAMENAME-2")]
        vm.selectedIds = ["SAMENAME-1", "SAMENAME-2"]

        let task = vm.batchUpload()
        let deadline = Date().addingTimeInterval(5)
        while vm.batchStatusMessage != "1 queued, 1 failed" && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        task?.cancel()

        XCTAssertEqual(recorder.names, ["IMG_SAMENAME.JPG", "IMG_SAMENAME.JPG"])
        XCTAssertEqual(vm.items.map(\.backupStatus), ["COMPLETED", "NOT_ENQUEUED"])
        XCTAssertEqual(GalleryViewModel.applyFilters(vm.items, GalleryFilters(statuses: [.notBackedUp])).map(\.id),
                       ["SAMENAME-2"])
        XCTAssertEqual(GalleryViewModel.uploadTargets(vm.items, includeTrashed: false).map(\.id), ["SAMENAME-2"])
    }

    func testPrimaryBackupStatusIgnoresFilenames() {
        let statuses = ["a": "COMPLETED", "ph://b": "PENDING", "IMG_0001.JPG": "COMPLETED"]
        XCTAssertEqual(GalleryViewModel.primaryBackupStatus(id: "a", allStatuses: statuses), "COMPLETED")
        XCTAssertEqual(GalleryViewModel.primaryBackupStatus(id: "b", allStatuses: statuses), "PENDING")
        XCTAssertEqual(GalleryViewModel.primaryBackupStatus(id: "c", allStatuses: statuses), "NOT_ENQUEUED")
    }

    func testUploadFinishedMessageCounts() {
        XCTAssertEqual(GalleryViewModel.uploadFinishedMessage(queued: 62, total: 62), "62 queued for upload")
        XCTAssertEqual(GalleryViewModel.uploadFinishedMessage(queued: 60, total: 62), "60 queued, 2 failed")
        XCTAssertEqual(GalleryViewModel.uploadFinishedMessage(queued: 0, total: 2), "2 failed")
        XCTAssertEqual(
            GalleryViewModel.uploadResultMessage(ImportOutcome(queued: 2, waiting: 3, waitReason: .uploads), total: 5),
            "2 queued for upload. 3 waiting for uploads to finish"
        )
        XCTAssertEqual(
            GalleryViewModel.uploadResultMessage(ImportOutcome(queued: 2, waiting: 2, waitReason: .mobileData), total: 5),
            "2 queued, 1 failed. 2 waiting for Wi-Fi"
        )
        XCTAssertEqual(
            GalleryViewModel.uploadResultMessage(ImportOutcome(queued: 0, waiting: 2, waitReason: .lowSpace), total: 3),
            "1 failed. 2 waiting for free storage space"
        )
    }

    @MainActor
    func testCollectionsEngineNotReadyShowsFriendlyMessage() async {
        let vm = GalleryViewModel(
            defaults: makeDefaults(),
            collectionsFetcher: FakeCollectionsCore(result: .failure(ServerAssetsEngineNotReady()))
        )
        await vm.loadCollections()
        XCTAssertEqual(vm.collectionsState, .failed("branchDAM is not ready yet. Try again in a moment."))
    }
}
