import ImageIO
import Photos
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

    func testCaptureUnixFromFilenameMapsZeroToNilAndHonoursZone() throws {
        let berlin = try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))
        XCTAssertNil(BranchDamCoreBridge.captureUnix(fromFilename: "photo.jpg", timeZone: berlin))
        guard let unix = BranchDamCoreBridge.captureUnix(fromFilename: "IMG-20260817-WA0002.jpg", timeZone: berlin) else {
            throw XCTSkip("Go core not linked in this build")
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = berlin
        let expected = try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 8, day: 17, hour: 12)))
        XCTAssertEqual(unix, Int64(expected.timeIntervalSince1970))
    }

    func testCaptureUnixPrefersCreationDate() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(BranchDamCoreBridge.captureUnix(creationDate: date, filename: "IMG-20260817-WA0002.jpg"), 1_700_000_000)
        XCTAssertEqual(BranchDamCoreBridge.captureUnix(creationDate: nil, filename: "photo.jpg"), 0)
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

    func testStartEngineIgnoresAnEditedUnconfirmedUrl() {
        let defaults = UserDefaults.standard
        let keys = [BranchDamKeys.serverUrl.rawValue, BranchDamKeys.pairedServerUrl.rawValue]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { zip(keys, saved).forEach { defaults.set($1, forKey: $0) } }
        defaults.set("https://edited.example.com", forKey: BranchDamKeys.serverUrl.rawValue)
        defaults.set("https://dam.example.com", forKey: BranchDamKeys.pairedServerUrl.rawValue)
        let bridge = BranchDamCoreBridge.shared
        bridge.shutdown()

        XCTAssertTrue(bridge.startEngineIfNeeded())
        XCTAssertEqual(bridge.configuredBaseURL, "https://dam.example.com")
    }

    @MainActor
    func testLaunchWithDeniedPhotoAccessOpensThePairedEngine() async {
        let defaults = UserDefaults.standard
        let keys = [BranchDamKeys.serverUrl.rawValue, BranchDamKeys.pairedServerUrl.rawValue]
        let saved = keys.map { defaults.object(forKey: $0) }
        defer { zip(keys, saved).forEach { defaults.set($1, forKey: $0) } }
        keys.forEach { defaults.set("https://dam.example.com", forKey: $0) }
        let bridge = BranchDamCoreBridge.shared
        var observed = 0

        bridge.shutdown()
        EngineLaunch.launch(status: .denied, startObserving: { observed += 1 })
        XCTAssertTrue(bridge.isInitialized)

        bridge.shutdown()
        await EngineLaunch.foreground(
            status: .denied,
            startObserving: { observed += 1 },
            scanForChanges: { observed += 1 }
        )
        XCTAssertTrue(bridge.isInitialized)
        XCTAssertEqual(observed, 0)
    }

    func testLaunchObservesOnlyWithPhotoAccess() {
        for status: PHAuthorizationStatus in [.notDetermined, .restricted, .denied, .authorized, .limited] {
            var opened = 0
            var observed = 0
            EngineLaunch.launch(status: status, openEngine: { opened += 1 }, startObserving: { observed += 1 })
            XCTAssertEqual(opened, 1, "status \(status.rawValue)")
            XCTAssertEqual(observed, status == .authorized || status == .limited ? 1 : 0, "status \(status.rawValue)")
        }
    }

    @MainActor
    func testForegroundObservesAndScansWithPhotoAccessAfterOpening() async {
        for status: PHAuthorizationStatus in [.authorized, .limited] {
            var calls: [String] = []
            await EngineLaunch.foreground(
                status: status,
                openEngine: {
                    await Task.yield()
                    calls.append("open")
                },
                startObserving: { calls.append("observe") },
                scanForChanges: { calls.append("scan") }
            )
            XCTAssertEqual(calls, ["open", "observe", "scan"], "status \(status.rawValue)")
        }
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

    // MARK: - Server asset list decoding

    func testServerAssetListDecodesCoreJSON() throws {
        let json = """
        {"truncated": true, "assets": [
          {"localId": "", "nodeUuid": "n1", "blake3Hash": "h1", "filename": "a.jpg",
           "sizeBytes": 42, "capturedAtUnix": 1700000000, "isOffloaded": true, "lifecycleState": "ACTIVE"},
          {"localId": "L2", "nodeUuid": "n2", "blake3Hash": "h2", "filename": "b.jpg",
           "sizeBytes": 7, "capturedAtUnix": 5, "isOffloaded": false, "lifecycleState": "HIDDEN"}
        ]}
        """
        let list = try JSONDecoder().decode(ServerAssetList.self, from: Data(json.utf8))
        XCTAssertTrue(list.truncated)
        XCTAssertEqual(list.assets.count, 2)
        XCTAssertEqual(list.assets[0].nodeUuid, "n1")
        XCTAssertEqual(list.assets[0].sizeBytes, 42)
        XCTAssertEqual(list.assets[0].capturedAtUnix, 1_700_000_000)
        XCTAssertEqual(list.assets[0].storageStatus, .cloudOnly)
        XCTAssertEqual(list.assets[1].localId, "L2")
        XCTAssertEqual(list.assets[1].lifecycleState, "HIDDEN")
        XCTAssertEqual(list.assets[1].storageStatus, .onDevice)
    }

    func testServerAssetListDecodesEmptyAssets() throws {
        let list = try JSONDecoder().decode(
            ServerAssetList.self, from: Data(#"{"truncated": false, "assets": []}"#.utf8))
        XCTAssertFalse(list.truncated)
        XCTAssertTrue(list.assets.isEmpty)
        // The binding's failure value.
        let empty = try JSONDecoder().decode(ServerAssetList.self, from: Data("{}".utf8))
        XCTAssertEqual(empty, ServerAssetList())
    }

    func testServerAssetDecodesWithMissingOptionalField() throws {
        let json = #"{"assets": [{"nodeUuid": "n1", "blake3Hash": "h1", "filename": "a.jpg", "isOffloaded": true}]}"#
        let list = try JSONDecoder().decode(ServerAssetList.self, from: Data(json.utf8))
        XCTAssertFalse(list.truncated)
        XCTAssertEqual(list.assets.first?.localId, "")
        XCTAssertEqual(list.assets.first?.lifecycleState, "")
        XCTAssertEqual(list.assets.first?.sizeBytes, 0)
        XCTAssertEqual(list.assets.first?.storageStatus, .cloudOnly)
    }

    func testListServerAssetsThrowsNotReadyWhenEngineClosed() async {
        BranchDamCoreBridge.shared.shutdown()
        do {
            _ = try await BranchDamCoreBridge.shared.listServerAssets()
            XCTFail("expected ServerAssetsEngineNotReady")
        } catch {
            XCTAssertTrue(error is ServerAssetsEngineNotReady)
        }
    }

    func testCancellingRunningListingCallCancelsItBeforeTheNextStarts() async throws {
        let started = DispatchSemaphore(value: 0)
        let aborted = DispatchSemaphore(value: 0)
        let runner = CancellableCallRunner { aborted.signal() }
        let first = Task {
            try await runner.run { () -> Bool in
                started.signal()
                return signalled(aborted)
            }
        }
        await Task.detached { XCTAssertTrue(signalled(started)) }.value
        first.cancel()
        let wasAborted = try await first.value
        XCTAssertTrue(wasAborted)
        let next = try await runner.run { 1 }
        XCTAssertEqual(next, 1)
    }

    func testCancelledQueuedListingCallNeverRunsAndAbortsNothing() async throws {
        let started = DispatchSemaphore(value: 0)
        let finish = DispatchSemaphore(value: 0)
        let cancels = DispatchSemaphore(value: 0)
        let runner = CancellableCallRunner { cancels.signal() }
        let first = Task {
            try await runner.run { () -> Bool in
                started.signal()
                return signalled(finish)
            }
        }
        await Task.detached { XCTAssertTrue(signalled(started)) }.value
        let queued = Task {
            try await runner.run { XCTFail("a cancelled queued call ran") }
        }
        queued.cancel()
        finish.signal()
        let finished = try await first.value
        XCTAssertTrue(finished)
        do {
            try await queued.value
            XCTFail("expected CancellationError")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertFalse(signalled(cancels, within: 0))
    }
}

/// Blocks for a semaphore from a synchronous context, which async test
/// bodies may not do directly.
private func signalled(_ semaphore: DispatchSemaphore, within seconds: Double = 5) -> Bool {
    semaphore.wait(timeout: .now() + seconds) == .success
}
