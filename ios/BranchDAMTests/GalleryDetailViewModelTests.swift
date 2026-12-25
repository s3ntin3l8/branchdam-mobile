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
private final class Attempts {
    var count = 0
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

    func testSecondLoadRetriesAFailure() async {
        let attempts = Attempts()
        let library = FakeGalleryDetailMediaLibrary(item: {
            await MainActor.run {
                attempts.count += 1
                return attempts.count == 1 ? nil : AVPlayerItem(asset: AVMutableComposition())
            }
        })
        let vm = model(isVideo: true, library: library)
        await vm.loadMedia()
        guard case .failed = vm.media else { return XCTFail("\(vm.media)") }
        await vm.loadMedia()
        guard case .video = vm.media else { return XCTFail("\(vm.media)") }
    }

    func testCancelledLoadDropsTheResult() async {
        let library = FakeGalleryDetailMediaLibrary(item: {
            withUnsafeCurrentTask { $0?.cancel() }
            return await MainActor.run { AVPlayerItem(asset: AVMutableComposition()) }
        })
        let vm = model(isVideo: true, library: library)
        await Task { await vm.loadMedia() }.value
        guard case .loading = vm.media else { return XCTFail("\(vm.media)") }
    }

    func testPausePausesThePlayer() async {
        let library = FakeGalleryDetailMediaLibrary(item: {
            await MainActor.run { AVPlayerItem(asset: AVMutableComposition()) }
        })
        let vm = model(isVideo: true, library: library)
        await vm.loadMedia()
        guard case .video(let player) = vm.media else { return XCTFail("\(vm.media)") }
        player.play()
        XCTAssertNotEqual(player.timeControlStatus, .paused)
        vm.pause()
        XCTAssertEqual(player.timeControlStatus, .paused)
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
