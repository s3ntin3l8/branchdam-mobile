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
                      isLivePhoto: Bool = false) -> GalleryItem {
        GalleryItem(id: id, asset: PHAsset(), lineageStatus: lineage, isRaw: isRaw,
                    isOffloaded: status == "OFFLOADED", backupStatus: status,
                    isVideo: isVideo, isFavorite: isFavorite, isLivePhoto: isLivePhoto)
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

    @MainActor
    func testFiltersPersist() {
        let defaults = makeDefaults()
        let filters = GalleryFilters(mediaTypes: [.raw, .videos], statuses: [.failed],
                                     favoritesOnly: true, pairsOnly: true)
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
}
