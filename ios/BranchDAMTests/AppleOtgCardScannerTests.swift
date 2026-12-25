import XCTest
@testable import BranchDAM

final class AppleOtgCardScannerTests: XCTestCase {

    var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: tempDir)
        super.tearDown()
    }

    func testExtensionCategorization() {
        XCTAssertTrue(AppleOtgCandidate.isRawExtension("IMG_0001.CR3"))
        XCTAssertTrue(AppleOtgCandidate.isRawExtension("DSC_0001.ARW"))
        XCTAssertTrue(AppleOtgCandidate.isRawExtension("PXL_2026.DNG"))
        XCTAssertFalse(AppleOtgCandidate.isRawExtension("photo.jpg"))
        XCTAssertFalse(AppleOtgCandidate.isRawExtension("video.mp4"))

        XCTAssertTrue(AppleOtgCandidate.isVideoExtension("clip.MOV"))
        XCTAssertTrue(AppleOtgCandidate.isVideoExtension("movie.mp4"))
        XCTAssertFalse(AppleOtgCandidate.isVideoExtension("photo.heic"))

        XCTAssertTrue(AppleOtgCandidate.isSupportedMedia("raw.nef"))
        XCTAssertTrue(AppleOtgCandidate.isSupportedMedia("photo.jpeg"))
        XCTAssertFalse(AppleOtgCandidate.isSupportedMedia("notes.txt"))
    }

    func testScanDirectoryHierarchy() throws {
        let dcim = tempDir.appendingPathComponent("DCIM/100EOSR5", isDirectory: true)
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)

        let cr3Data = Data(repeating: 0x42, count: 1024)
        let jpgData = Data(repeating: 0x43, count: 512)
        let mp4Data = Data(repeating: 0x44, count: 2048)

        try cr3Data.write(to: dcim.appendingPathComponent("IMG_0001.CR3"))
        try jpgData.write(to: dcim.appendingPathComponent("IMG_0001.JPG"))
        try mp4Data.write(to: dcim.appendingPathComponent("MVI_0002.MP4"))

        let scanResult = AppleOtgCardScanner.scanDirectory(at: tempDir, deviceLabel: "CANON R5")

        XCTAssertEqual(scanResult.deviceLabel, "CANON R5")
        XCTAssertEqual(scanResult.totalCount, 3)
        XCTAssertEqual(scanResult.rawCount, 1)
        XCTAssertEqual(scanResult.jpegCount, 1)
        XCTAssertEqual(scanResult.videoCount, 1)
        XCTAssertEqual(scanResult.totalSizeBytes, 3584)
    }

    func testServerMediaTypesAreSupported() {
        for name in ["a.srw", "a.nrw", "a.3fr"] {
            XCTAssertTrue(AppleOtgCandidate.isRawExtension(name), name)
        }
        for name in ["a.MTS", "a.m2ts", "a.ts", "a.webm", "a.wmv", "a.3gp", "a.flv", "a.mpg",
                     "a.mpeg", "a.lrf", "a.braw", "a.r3d", "a.crm", "a.ari", "a.mxf"] {
            XCTAssertTrue(AppleOtgCandidate.isVideoExtension(name), name)
            XCTAssertTrue(AppleOtgCandidate.isSupportedMedia(name), name)
        }
        XCTAssertTrue(AppleOtgCandidate.isSupportedMedia("a.gif"))
        XCTAssertTrue(AppleOtgCandidate.isSupportedMedia("a.bmp"))
        XCTAssertFalse(AppleOtgCandidate.isSupportedMedia("a.wav"))
    }

    func testScanReportsFilesItWillNotImport() throws {
        let dcim = tempDir.appendingPathComponent("DCIM/100MEDIA", isDirectory: true)
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        for name in ["IMG_0001.JPG", "00001.MTS", "00001.THM", "NOTES.XYZ", ".hidden"] {
            try Data(repeating: 0x41, count: 16).write(to: dcim.appendingPathComponent(name))
        }

        let scanResult = AppleOtgCardScanner.scanDirectory(at: tempDir)

        XCTAssertEqual(scanResult.candidates.map(\.fileName).sorted(), ["00001.MTS", "IMG_0001.JPG"])
        XCTAssertEqual(scanResult.otherFiles, AppleOtgOtherFiles(count: 1, extensions: ["xyz"]))
    }

    func testOtherFilesNotice() {
        XCTAssertNil(AppleOtgOtherFiles().notice)
        XCTAssertEqual(
            AppleOtgOtherFiles(count: 1, extensions: ["wav"]).notice,
            "1 other file is not imported (.wav)"
        )
        XCTAssertEqual(
            AppleOtgOtherFiles(count: 3, extensions: ["abc", "xyz"]).notice,
            "3 other files are not imported (.abc, .xyz)"
        )
        XCTAssertEqual(AppleOtgOtherFiles(count: 2).notice, "2 other files are not imported")
    }
}
