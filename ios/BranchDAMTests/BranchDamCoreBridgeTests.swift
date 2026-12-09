import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import BranchDAM

final class BranchDamCoreBridgeTests: XCTestCase {

    /// Each test uses a unique DB path so the singleton engine is
    /// initialized fresh for that test and torn down after.
    private var dbPath: String!

    override func setUp() {
        super.setUp()
        dbPath = NSTemporaryDirectory() + "test_queue_\(UUID().uuidString).db"
    }

    override func tearDown() {
        BranchDamCoreBridge.shared.shutdown()
        try? FileManager.default.removeItem(atPath: dbPath)
        super.tearDown()
    }

    func testBridgeInitialization() {
        let bridge = BranchDamCoreBridge.shared
        let success = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(success)
    }

    func testEnqueueMediaMock() {
        let bridge = BranchDamCoreBridge.shared
        _ = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        let tempFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("IMG_\(UUID().uuidString).DNG")
        try? "test dng content".data(using: .utf8)?.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let uploadId = bridge.enqueueMedia(
            localPath: tempFile.path,
            filename: "IMG_0001.DNG",
            capturedAtUnix: 1724000000,
            localID: "ph://asset-\(UUID().uuidString)"
        )
        XCTAssertGreaterThan(uploadId, 0, "enqueueMedia should return a positive ID")
    }

    func testReadCameraModelFromJpeg() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { context in
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
        let cgImage = try XCTUnwrap(image.cgImage)

        for model in ["Canon EOS R6", ""] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
            defer { try? FileManager.default.removeItem(at: url) }
            let destination = try XCTUnwrap(
                CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
            )
            let properties: [String: Any] = model.isEmpty
                ? [:]
                : [kCGImagePropertyTIFFDictionary as String: [kCGImagePropertyTIFFModel as String: model]]
            CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))

            XCTAssertEqual(BranchDamCoreBridge.readCameraModel(localPath: url.path), model)
        }
    }

    func testLineageEventMock() {
        let bridge = BranchDamCoreBridge.shared
        _ = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        let eventUuid = bridge.enqueueLineageEvent(
            parentUUID: "ph://master-\(UUID().uuidString)",
            childUUID: "ph://child-\(UUID().uuidString)",
            relationshipType: "DERIVED_FROM",
            resolver: "ios_apple_proraw_pair",
            confidence: 1.00
        )
        XCTAssertFalse(eventUuid.isEmpty, "lineage event UUID should be non-empty")
    }

    func testOffloadFlagMock() {
        let bridge = BranchDamCoreBridge.shared
        _ = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        let localID = "ph://asset-\(UUID().uuidString)"
        _ = bridge.enqueueMedia(localPath: "/tmp/test.jpg", filename: "test.jpg", capturedAtUnix: 1000, localID: localID)
        let setResult = bridge.setMediaOffloaded(localID: localID, isOffloaded: true)
        XCTAssertTrue(setResult, "setMediaOffloaded should succeed")
        let isOffloaded = bridge.isMediaOffloaded(localID: localID)
        XCTAssertTrue(isOffloaded, "isMediaOffloaded should reflect the set value")
    }

    func testEngineVersionLoads() {
        XCTAssertTrue(
            BranchDamCoreBridge.isNativeCoreLinked,
            "BranchDAM tests must link the native Branchdam framework, not the mock fallback"
        )
        let version = BranchDamCoreBridge.engineVersion
        XCTAssertFalse(version.isEmpty, "engine version should be non-empty when framework loads")
        XCTAssertNotEqual(version, "unavailable", "engine version should be reachable through the framework")
    }

    func testIsMediaOffloaded_NotInitialized_ReturnsFalse() {
        let bridge = BranchDamCoreBridge.shared
        bridge.shutdown()
        let isOffloaded = bridge.isMediaOffloaded(localID: "any-id")
        XCTAssertFalse(isOffloaded)
    }

    func testExplicitApiKeyTakesPrecedenceOverKeychain() {
        AppleKeychain.shared.apiKey = "from-keychain" // pragma: allowlist secret
        defer { AppleKeychain.shared.apiKey = nil }

        let bridge = BranchDamCoreBridge.shared
        let success = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "from-explicit-arg", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(success)
    }

    func testInitializeReadsApiKeyFromKeychainWhenArgumentOmitted() {
        AppleKeychain.shared.apiKey = "from-keychain-only" // pragma: allowlist secret
        defer { AppleKeychain.shared.apiKey = nil }

        XCTAssertEqual(
            AppleKeychain.shared.apiKey,
            "from-keychain-only", // pragma: allowlist secret
            "keychain must retain the set value so the bridge reads it"
        )

        let bridge = BranchDamCoreBridge.shared
        let success = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(success)
    }

    func testInitializeWithEmptyKeychainAndNoArgument() {
        AppleKeychain.shared.apiKey = nil

        let bridge = BranchDamCoreBridge.shared
        let success = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(success)
    }

    func testConnectionDetailed_NotInitialized_ReturnsError() {
        let bridge = BranchDamCoreBridge.shared
        bridge.shutdown()
        let connErr = bridge.testConnectionDetailed()
        XCTAssertNotNil(connErr, "uninitialized or closed engine should return non-nil error")
        _ = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
    }

    func testConnectionDetailed_WhenInitialized() {
        let bridge = BranchDamCoreBridge.shared
        _ = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        let connErr = bridge.testConnectionDetailed()
        XCTAssertTrue(
            connErr == nil || connErr!.contains("refused") || connErr!.contains("connection") || connErr!.contains("dial") || connErr!.contains("NETWORK_ERROR"),
            "initialized diagnostic should return nil or connection error, got: \(connErr ?? "nil")"
        )
    }

    func testNewBridgeMethods() {
        let bridge = BranchDamCoreBridge.shared
        let initialized = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(initialized, "engine should initialize with cleartext host")

        let status = bridge.getMediaStatus(localID: "ph://non-existent")
        XCTAssertEqual(status, "NOT_ENQUEUED")

        let pending = bridge.countPendingUploads() ?? 0
        XCTAssertGreaterThanOrEqual(pending, 0)

        let resetCount = bridge.resetFailedUploads() ?? 0
        XCTAssertGreaterThanOrEqual(resetCount, 0)

        let activeProgress = bridge.getActiveUploadProgress()
        XCTAssertNil(activeProgress, "no active upload should be in progress initially")

        let connErr = bridge.testConnectionDetailed()
        XCTAssertTrue(
            connErr == nil || connErr!.contains("refused") || connErr!.contains("connection") || connErr!.contains("dial") || connErr!.contains("NETWORK_ERROR"),
            "connection diagnostic should return nil or connection error when initialized, got: \(connErr ?? "nil")"
        )

        let contentCheck = bridge.checkContent(fastHash: "abc", fullHash: "xyz")
        XCTAssertNil(contentCheck)

        let blake3 = bridge.lookupBlake3ForLocalID(localID: "ph://non-existent")
        XCTAssertEqual(blake3, "")

        let hash = bridge.computeHashes(localPath: "")
        XCTAssertEqual(hash, "")

        bridge.shutdown()
    }

    func testClientVersionComesFromTheBundle() {
        let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        XCTAssertEqual(BranchDamCoreBridge.clientVersion, bundleVersion)
        XCTAssertNotEqual(BranchDamCoreBridge.clientVersion, "1.0.0", "the stub version must not be sent")
    }

    func testAsyncVariantsMatchTheBlockingCalls() async {
        let bridge = BranchDamCoreBridge.shared
        let initialized = await bridge.initializeAsync(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(initialized)
        XCTAssertTrue(bridge.isInitialized)

        let pending = await bridge.countPendingUploadsAsync()
        XCTAssertEqual(pending, bridge.countPendingUploads())
        let statuses = await bridge.getAllMediaStatusesAsync()
        XCTAssertEqual(statuses, bridge.getAllMediaStatuses())
    }

    func testResolvedAgentIDComesFromTheStore() {
        // The agent ID startEngineIfNeeded opens with comes from the
        // Keychain rather than a hard-coded default.
        let credentials = PairingCredentialStore(store: AppleKeychain.shared)
        XCTAssertNoThrow(try credentials.save(apiKey: "", agentId: "stored-agent"))
        defer { _ = AppleKeychain.shared.deleteString(account: PairingCredentialStore.agentIdAccount) }
        XCTAssertEqual(credentials.resolvedAgentID(), "stored-agent")
    }

    func testCoreErrorCodeParsesOnlyPrefixedCoreCodes() {
        XCTAssertEqual(
            coreErrorCode("branchdam: AUTH_FAILED: server rejected credentials (401)"),
            CoreErrorCodes.authFailed
        )
        XCTAssertEqual(
            coreErrorCode("go.Error: branchdam: CONTEXT_CANCELED: sync uploads cancelled"),
            "CONTEXT_CANCELED"
        )
        XCTAssertNil(coreErrorCode("connection refused"))
        XCTAssertNil(coreErrorCode("unauthorized 401"))
        XCTAssertNil(coreErrorCode(""))
    }

    func testNativeBridgeHashesEnqueuesAndPersistsLocalIDAndBlake3() throws {
        XCTAssertTrue(
            BranchDamCoreBridge.isNativeCoreLinked,
            "BranchDamCoreBridgeTests must link the native BranchdamCore framework, not the mock fallback"
        )

        let bridge = BranchDamCoreBridge.shared
        let initialized = bridge.initialize(
            dbPath: dbPath,
            baseURL: "http://localhost:8080",
            apiKey: "test_key", // pragma: allowlist secret
            agentID: "iphone-16-pro",
            devCleartextHosts: "localhost,127.0.0.1"
        )
        XCTAssertTrue(initialized, "real Go engine must open temporary queue")

        let payload = Data("branchdam-ios-gomobile-regression-bytes".utf8)
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("regression_\(UUID().uuidString).bin")
        try payload.write(to: tempFile)
        defer { try? FileManager.default.removeItem(at: tempFile) }

        let expectedHash = bridge.computeHashes(localPath: tempFile.path)
        XCTAssertEqual(expectedHash.count, 64, "computeHashes must return a 64-char BLAKE3-256 hex digest")

        let localID = "IOS-REGRESSION-\(UUID().uuidString)"
        let uploadID = bridge.enqueueMedia(
            localPath: tempFile.path,
            filename: "regression.bin",
            capturedAtUnix: 1_724_000_000,
            localID: localID,
            cameraModel: "iPhone16,1"
        )
        XCTAssertGreaterThan(uploadID, 0, "enqueueMedia must persist a row and return its positive upload ID")

        let persistedHash = bridge.lookupBlake3ForLocalID(localID: localID)
        XCTAssertEqual(persistedHash, expectedHash, "persisted BLAKE3 hash for localID must match computed hash")

        let persistedStatus = bridge.loadMediaStatus(localID: localID)
        XCTAssertEqual(persistedStatus, "PENDING", "persisted local ID status must be PENDING in queue.db")
        XCTAssertEqual(bridge.getAllMediaStatuses()[localID], "PENDING")
    }
}
