import XCTest
@testable import BranchDAM

final class LivePhotoExtractorTests: XCTestCase {

    private var dbPath: String!

    override func setUp() {
        super.setUp()
        dbPath = NSTemporaryDirectory() + "live_photo_test_\(UUID().uuidString).db"
        _ = BranchDamCoreBridge.shared.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            devCleartextHosts: "localhost"
        )
    }

    override func tearDown() {
        BranchDamCoreBridge.shared.shutdown()
        try? FileManager.default.removeItem(atPath: dbPath)
        super.tearDown()
    }

    func testLivePhotoLinking() {
        let eventUuid = LivePhotoExtractor.linkLivePhoto(
            stillId: "ph://still-1",
            videoId: "ph://video-1",
            stillFilename: "IMG_2001.HEIC",
            videoFilename: "IMG_2001.MOV"
        )
        XCTAssertFalse(eventUuid.isEmpty)
    }
}
