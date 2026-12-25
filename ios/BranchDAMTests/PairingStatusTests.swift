import XCTest
@testable import BranchDAM

/// Tests for `PairingStatus` (the confirmed-pairing state the Sync and
/// Lineage prompts read) and the `PairingResult` mapping Settings' connect
/// uses. Each test runs on its own `UserDefaults` suite.
final class PairingStatusTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "PairingStatusTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    private func storeServerUrl(_ url: String) {
        defaults.set(url, forKey: BranchDamKeys.serverUrl.rawValue)
    }

    // MARK: - engineServerUrl

    func testEngineServerUrlPrefersTheConfirmedUrlOverAnEditedOne() {
        storeServerUrl("https://dam.example.com")
        PairingStatus.confirmPairing(defaults: defaults)
        storeServerUrl("https://edited.example.com")

        XCTAssertEqual(PairingStatus.engineServerUrl(defaults: defaults), "https://dam.example.com")
    }

    func testEngineServerUrlFallsBackToAConnectedButUnansweredUrl() {
        XCTAssertNil(PairingStatus.engineServerUrl(defaults: defaults))
        storeServerUrl("https://dam.example.com")
        PairingStatus.confirmPairing(defaults: defaults)

        storeServerUrl("https://other.example.com")
        PairingStatus.invalidateIfServerChanged(defaults: defaults, serverUrl: "https://other.example.com")

        XCTAssertEqual(PairingStatus.engineServerUrl(defaults: defaults), "https://other.example.com")
    }

    // MARK: - isPaired / confirmPairing

    func testIsPairedFalseOnFreshInstall() {
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))
    }

    func testIsPairedTrueAfterConfirmPairing() {
        storeServerUrl("https://dam.example.com")
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))

        PairingStatus.confirmPairing(defaults: defaults)

        XCTAssertTrue(PairingStatus.isPaired(defaults: defaults))
        XCTAssertEqual(
            defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue),
            "https://dam.example.com"
        )
    }

    func testIsPairedFalseAfterStoredUrlIsEdited() {
        storeServerUrl("https://dam.example.com")
        PairingStatus.confirmPairing(defaults: defaults)

        // Another attempt stores a different URL.
        storeServerUrl("https://dam.example.co")

        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))
    }

    func testConfirmPairingIsNoOpWithoutUrl() {
        PairingStatus.confirmPairing(defaults: defaults)
        XCTAssertNil(defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue))

        storeServerUrl("   ")
        PairingStatus.confirmPairing(defaults: defaults)
        XCTAssertNil(defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue))
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))
    }

    func testConfirmPairingWithTestedUrlConfirmsOnlyTheTestedUrl() {
        // Engine open on A, field edited to B without reconnecting: a check
        // that reached A must not mark B as paired.
        storeServerUrl("https://b.example.com")
        PairingStatus.confirmPairing(defaults: defaults, testedServerUrl: "https://a.example.com")
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))

        PairingStatus.confirmPairing(defaults: defaults, testedServerUrl: nil)
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))

        PairingStatus.confirmPairing(defaults: defaults, testedServerUrl: "https://b.example.com")
        XCTAssertTrue(PairingStatus.isPaired(defaults: defaults))
    }

    func testIsPairedOverValuesRequiresNonBlankMatch() {
        XCTAssertFalse(PairingStatus.isPaired(serverUrl: "", pairedServerUrl: ""))
        XCTAssertFalse(PairingStatus.isPaired(serverUrl: "a", pairedServerUrl: "b"))
        XCTAssertTrue(PairingStatus.isPaired(serverUrl: "a", pairedServerUrl: "a"))
    }

    // MARK: - invalidateIfServerChanged

    func testInvalidateClearsConfirmationForDifferentUrl() {
        storeServerUrl("https://dam.example.com")
        PairingStatus.confirmPairing(defaults: defaults)

        PairingStatus.invalidateIfServerChanged(defaults: defaults, serverUrl: "https://other.example.com")

        XCTAssertNil(defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue))
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))
    }

    func testInvalidateKeepsConfirmationForSameUrl() {
        storeServerUrl("https://dam.example.com")
        PairingStatus.confirmPairing(defaults: defaults)

        PairingStatus.invalidateIfServerChanged(defaults: defaults, serverUrl: "https://dam.example.com")

        XCTAssertTrue(PairingStatus.isPaired(defaults: defaults))
    }

    // MARK: - migrateIfNeeded

    func testMigrateConfirmsExistingInstallsUrl() {
        storeServerUrl("https://dam.example.com")

        PairingStatus.migrateIfNeeded(defaults: defaults)

        XCTAssertTrue(PairingStatus.isPaired(defaults: defaults))
        XCTAssertTrue(defaults.bool(forKey: BranchDamKeys.pairedConfirmedMigrated.rawValue))
    }

    func testMigrateOnFreshInstallOnlyWritesMarker() {
        PairingStatus.migrateIfNeeded(defaults: defaults)

        XCTAssertNil(defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue))
        XCTAssertTrue(defaults.bool(forKey: BranchDamKeys.pairedConfirmedMigrated.rawValue))
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))
    }

    func testMigrateRunsOnce() {
        PairingStatus.migrateIfNeeded(defaults: defaults)

        // A URL typed after the first launch never answered: a second
        // run must not confirm it.
        storeServerUrl("https://mistyped.example.com")
        PairingStatus.migrateIfNeeded(defaults: defaults)

        XCTAssertNil(defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue))
        XCTAssertFalse(PairingStatus.isPaired(defaults: defaults))
    }

    // MARK: - PairingResult

    func testResultConnectedWhenNoConnectionError() {
        XCTAssertEqual(
            PairingResult.from(initialized: true, connectionError: nil, serverUrl: "https://dam.example.com"),
            .connected("https://dam.example.com")
        )
    }

    func testResultFailedWithConnectionError() {
        XCTAssertEqual(
            PairingResult.from(initialized: true, connectionError: "connection refused", serverUrl: "https://dam.example.com"),
            .failed("connection refused")
        )
    }

    func testResultFailedWhenInitFails() {
        let result = PairingResult.from(initialized: false, connectionError: nil, serverUrl: "https://dam.example.com")
        guard case .failed(let message) = result else {
            return XCTFail("expected .failed, got \(result)")
        }
        XCTAssertFalse(message.isEmpty)
    }

    // MARK: - Keys

    func testPairingKeysMatchAndroid() {
        XCTAssertEqual(BranchDamKeys.pairedServerUrl.rawValue, BranchDamKeys.Android.PAIRED_SERVER_URL)
        XCTAssertEqual(BranchDamKeys.pairedConfirmedMigrated.rawValue, BranchDamKeys.Android.PAIRED_CONFIRMED_MIGRATED)
        XCTAssertEqual(BranchDamKeys.serverUrl.rawValue, "branchdam_server_url")
    }
}
