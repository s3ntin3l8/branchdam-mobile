import AVKit
import os
import Photos
import XCTest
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

final class PhotoKitRequestTests: XCTestCase {

    func testDuplicateCallbacksResumeOnlyOnce() async {
        let result: String? = await PhotoKitRequest.perform(
            invalidID: PHInvalidImageRequestID,
            cancel: { _ in }
        ) { resume in
            resume("first")
            resume("second")
            DispatchQueue.global().async {
                resume("third")
            }
            return 1
        }
        XCTAssertEqual(result, "first")
    }

    func testConcurrentDuplicateCallbacksDoNotCrash() async {
        let result: Int? = await PhotoKitRequest.perform(
            invalidID: PHInvalidImageRequestID,
            cancel: { _ in }
        ) { resume in
            for i in 1...8 {
                DispatchQueue.global().async {
                    resume(i)
                }
            }
            return 2
        }
        XCTAssertNotNil(result)
    }

    func testTaskCancellationCancelsRequestIDAndIgnoresLateCallback() async {
        let cancelledIDs = OSAllocatedUnfairLock<[PHImageRequestID]>(initialState: [])
        let lateResume = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
        let started = expectation(description: "request started")
        let cancelled = expectation(description: "request cancelled")

        let task = Task<String?, Never> {
            await PhotoKitRequest.perform(
                invalidID: PHInvalidImageRequestID,
                cancel: { id in
                    cancelledIDs.withLock { $0.append(id) }
                    cancelled.fulfill()
                }
            ) { resume in
                lateResume.withLock { $0 = { resume("late") } }
                started.fulfill()
                return 42
            }
        }

        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        let result = await task.value
        await fulfillment(of: [cancelled], timeout: 5)

        XCTAssertNil(result)
        XCTAssertEqual(cancelledIDs.withLock { $0 }, [42])

        // A late callback from PhotoKit after cancellation must be a safe no-op.
        lateResume.withLock { $0 }?()
    }

    func testPreCancelledTaskSkipsStartingRequest() async {
        let started = OSAllocatedUnfairLock<Bool>(initialState: false)
        let cancelledIDs = OSAllocatedUnfairLock<[PHImageRequestID]>(initialState: [])

        let task = Task<String?, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await PhotoKitRequest.perform(
                invalidID: PHInvalidImageRequestID,
                cancel: { id in
                    cancelledIDs.withLock { $0.append(id) }
                }
            ) { _ in
                started.withLock { $0 = true }
                return 99
            }
        }

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertFalse(started.withLock { $0 })
        XCTAssertTrue(cancelledIDs.withLock { $0 }.isEmpty)
    }

    func testCancellationDuringStartStillCancelsReturnedRequestID() async {
        let cancelledIDs = OSAllocatedUnfairLock<[PHImageRequestID]>(initialState: [])
        let cancelled = expectation(description: "request cancelled")

        let task = Task<String?, Never> {
            await PhotoKitRequest.perform(
                invalidID: PHInvalidImageRequestID,
                cancel: { id in
                    cancelledIDs.withLock { $0.append(id) }
                    cancelled.fulfill()
                }
            ) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return 77
            }
        }

        let result = await task.value
        await fulfillment(of: [cancelled], timeout: 5)
        XCTAssertNil(result)
        XCTAssertEqual(cancelledIDs.withLock { $0 }, [77])
    }

    func testInvalidRequestIDIsNeverPassedToCancel() async {
        let cancelledIDs = OSAllocatedUnfairLock<[PHImageRequestID]>(initialState: [])

        let task = Task<String?, Never> {
            await PhotoKitRequest.perform(
                invalidID: PHInvalidImageRequestID,
                cancel: { id in
                    cancelledIDs.withLock { $0.append(id) }
                }
            ) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return PHInvalidImageRequestID
            }
        }

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertTrue(cancelledIDs.withLock { $0 }.isEmpty)
    }

    func testCompletedRequestIsNotCancelledAfterwards() async {
        let cancelledIDs = OSAllocatedUnfairLock<[PHImageRequestID]>(initialState: [])

        let task = Task<String?, Never> {
            await PhotoKitRequest.perform(
                invalidID: PHInvalidImageRequestID,
                cancel: { id in
                    cancelledIDs.withLock { $0.append(id) }
                }
            ) { resume in
                resume("done")
                withUnsafeCurrentTask { $0?.cancel() }
                return 55
            }
        }

        let result = await task.value
        XCTAssertEqual(result, "done")
        XCTAssertTrue(cancelledIDs.withLock { $0 }.isEmpty)
    }
}
