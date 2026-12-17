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
}
