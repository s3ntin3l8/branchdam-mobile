import XCTest
import AVKit
@testable import BranchDAM

private struct FakeGalleryDetailMediaLibrary: GalleryDetailMediaLibrary {
    var picture: UIImage? = nil
    var item: (@Sendable () async -> AVPlayerItem?)? = nil

    func fullImage() async -> UIImage? { picture }
    func playerItem() async -> AVPlayerItem? { await item?() }
}

@MainActor
final class GalleryDetailViewModelTests: XCTestCase {

    private func model(
        isVideo: Bool,
        library: FakeGalleryDetailMediaLibrary,
        hash: String = ""
    ) -> GalleryDetailViewModel {
        GalleryDetailViewModel(localId: "id", isVideo: isVideo, library: library,
                               lookupBlake3: { _ in hash })
    }

    func testFailedImageRequestEndsInFailure() async {
        let vm = model(isVideo: false, library: FakeGalleryDetailMediaLibrary())
        await vm.loadMedia()
        guard case .failed = vm.media else { return XCTFail("\(vm.media)") }
    }

    func testFailedVideoRequestEndsInFailure() async {
        let vm = model(isVideo: true, library: FakeGalleryDetailMediaLibrary())
        await vm.loadMedia()
        guard case .failed = vm.media else { return XCTFail("\(vm.media)") }
    }

    func testImageLoads() async {
        let vm = model(isVideo: false, library: FakeGalleryDetailMediaLibrary(picture: UIImage()))
        await vm.loadMedia()
        guard case .image = vm.media else { return XCTFail("\(vm.media)") }
    }

    /// Slow motion arrives as a composition, which has no file URL.
    func testCompositionVideoPlays() async {
        let library = FakeGalleryDetailMediaLibrary(item: {
            await MainActor.run { AVPlayerItem(asset: AVMutableComposition()) }
        })
        let vm = model(isVideo: true, library: library)
        await vm.loadMedia()
        guard case .video = vm.media else { return XCTFail("\(vm.media)") }
    }

    func testBlake3IsShownOrReportedMissing() async {
        let known = model(isVideo: false, library: FakeGalleryDetailMediaLibrary(), hash: "abc")
        XCTAssertNil(known.blake3Hash)
        await known.loadBlake3()
        XCTAssertEqual(known.blake3Hash, "abc")

        let unknown = model(isVideo: false, library: FakeGalleryDetailMediaLibrary())
        await unknown.loadBlake3()
        XCTAssertEqual(unknown.blake3Hash, "Not hashed")
    }
}
