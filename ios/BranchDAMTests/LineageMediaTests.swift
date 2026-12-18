import XCTest
import Photos
@testable import BranchDAM

/// A library whose pictures load but whose resource bytes are whatever the test says.
private struct FakeLineageMediaLibrary: LineageMediaLibrary {
    var info: LineageAssetInfo?
    var picture: UIImage? = UIImage()
    var data: Data? = nil

    func assetInfo(localId: String) -> LineageAssetInfo? { info }
    func image(localId: String) async -> UIImage? { picture }
    func requestData(localId: String, resourceIndex: Int) async -> Data? { data }
}

final class LineageMediaTests: XCTestCase {

    func testHeaderNamesRawPairPhotoEditAndVideoEdit() {
        XCTAssertEqual(LineageLabels.header(
            resolver: "ios_apple_proraw_pair", masterIsVideo: false, derivativeIsVideo: false), "RAW + JPEG")
        XCTAssertEqual(LineageLabels.header(
            resolver: "in_phone_ios_editor", masterIsVideo: false, derivativeIsVideo: false), "Edited version")
        XCTAssertEqual(LineageLabels.header(
            resolver: "in_phone_ios_editor", masterIsVideo: true, derivativeIsVideo: true), "Edited video")
        XCTAssertEqual(LineageLabels.header(
            resolver: "ios_apple_proraw_pair", masterIsVideo: false, derivativeIsVideo: true), "RAW + Video")
    }

    func testSideLabelFollowsTheMediaType() {
        XCTAssertEqual(LineageLabels.side(filename: "IMG_1.DNG", isVideo: false), "IMG_1.DNG (RAW)")
        XCTAssertEqual(LineageLabels.side(filename: "IMG_1.HEIC", isVideo: false), "IMG_1.HEIC (HEIC)")
        XCTAssertEqual(LineageLabels.side(filename: "IMG_1.MOV", isVideo: true), "IMG_1.MOV (Video)")
    }

    func testReviewCandidatesKnowWhichSidesAreVideos() {
        let edit = AppleInPhoneEdit(originalMasterId: "m", editedDerivativeId: "e",
                                    editorApp: "ios_editor", confidence: 0.95)
        let pending = LineageViewModel.pendingReview(pairs: [], edits: [edit], videoIds: ["e"], decided: [])
        XCTAssertEqual(pending.first?.masterIsVideo, false)
        XCTAssertEqual(pending.first?.derivativeIsVideo, true)
    }

    @MainActor
    func testCompanionIsNeverThePrimaryStill() {
        let pair = LineageAssetInfo(isVideo: false, resources: [
            LineageResourceInfo(type: .photo, filename: "IMG_1.DNG"),
            LineageResourceInfo(type: .alternatePhoto, filename: "IMG_1.JPG"),
        ])
        XCTAssertEqual(LineageComparisonViewModel.companionIndex(in: pair), 1)

        let livePhoto = LineageAssetInfo(isVideo: false, resources: [
            LineageResourceInfo(type: .photo, filename: "IMG_2.DNG"),
            LineageResourceInfo(type: .pairedVideo, filename: "IMG_2.MOV"),
        ])
        XCTAssertEqual(LineageComparisonViewModel.companionIndex(in: livePhoto), 1)
    }

    @MainActor
    func testUndecodableCompanionDataFailsInsteadOfLoadingForever() async {
        let info = LineageAssetInfo(isVideo: false, resources: [
            LineageResourceInfo(type: .photo, filename: "IMG_1.DNG"),
            LineageResourceInfo(type: .alternatePhoto, filename: "IMG_1.JPG"),
        ])
        let vm = LineageComparisonViewModel(
            library: FakeLineageMediaLibrary(info: info, data: Data("not an image".utf8)))

        await vm.load(itemId: "m", derivativeLocalId: nil)

        guard case .failed = vm.derivative.state else {
            return XCTFail("expected a failed derivative, got \(vm.derivative.state)")
        }
    }

    @MainActor
    func testVideoCompanionShowsTheParentPosterAndPlaysTheResource() async {
        let info = LineageAssetInfo(isVideo: false, resources: [
            LineageResourceInfo(type: .photo, filename: "IMG_1.HEIC"),
            LineageResourceInfo(type: .pairedVideo, filename: "IMG_1.MOV"),
        ])
        let vm = LineageComparisonViewModel(library: FakeLineageMediaLibrary(info: info))

        await vm.load(itemId: "m", derivativeLocalId: nil)

        guard case .loaded = vm.derivative.state else {
            return XCTFail("expected the poster, got \(vm.derivative.state)")
        }
        XCTAssertEqual(vm.derivative.video, .resource(localId: "m", index: 1))
    }

    @MainActor
    func testMissingAssetAndMissingCompanionFail() async {
        let missing = LineageComparisonViewModel(library: FakeLineageMediaLibrary(info: nil))
        await missing.load(itemId: "m", derivativeLocalId: "d")
        guard case .failed = missing.master.state, case .failed = missing.derivative.state else {
            return XCTFail("expected both sides to fail")
        }

        let alone = LineageComparisonViewModel(library: FakeLineageMediaLibrary(
            info: LineageAssetInfo(isVideo: false, resources: [
                LineageResourceInfo(type: .photo, filename: "IMG_1.HEIC"),
            ])))
        await alone.load(itemId: "m", derivativeLocalId: nil)
        guard case .failed = alone.derivative.state else {
            return XCTFail("expected the derivative to fail without a companion")
        }
    }
}
