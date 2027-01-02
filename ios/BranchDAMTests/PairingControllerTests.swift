import XCTest
@testable import BranchDAM

/// Tests for `PairingController`, the pairing-attempt state shared by
/// Settings' Connection page and the onboarding Pair page. The attempt is
/// faked; `PairingController.pair` itself needs the Keychain and the engine.
@MainActor
final class PairingControllerTests: XCTestCase {

    private struct Call: Equatable {
        let url: String
        let key: String
        let agentId: String
    }

    func testStartsIdle() {
        let controller = PairingController { _, _, _ in .connected("unused") }
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(controller.isConnecting)
    }

    func testSuccessfulAttemptEndsConnected() async {
        var calls: [Call] = []
        let controller = PairingController { url, key, agentId in
            calls.append(Call(url: url, key: key, agentId: agentId))
            return .connected(url)
        }

        let task = controller.connect(url: "https://dam.example.com", key: "k", agentId: "a")
        XCTAssertEqual(controller.state, .connecting)
        XCTAssertTrue(controller.isConnecting)
        await task?.value

        XCTAssertEqual(controller.state, .connected("https://dam.example.com"))
        XCTAssertEqual(calls, [Call(url: "https://dam.example.com", key: "k", agentId: "a")])
    }

    func testFailedAttemptEndsFailedWithItsMessage() async {
        let controller = PairingController { _, _, _ in .failed("server unreachable") }
        await controller.connect(url: "https://dam.example.com", key: "k", agentId: "a")?.value
        XCTAssertEqual(controller.state, .failed("server unreachable"))
    }

    func testEmptyUrlStartsNoAttempt() {
        var attempted = false
        let controller = PairingController { _, _, _ in
            attempted = true
            return .connected("")
        }
        XCTAssertNil(controller.connect(url: "", key: "k", agentId: "a"))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(attempted)
    }

    func testSecondConnectWhileConnectingIsIgnored() async {
        var calls = 0
        let controller = PairingController { url, _, _ in
            calls += 1
            return .connected(url)
        }
        let first = controller.connect(url: "https://one.example.com", key: "", agentId: "")
        XCTAssertNil(controller.connect(url: "https://two.example.com", key: "", agentId: ""))
        await first?.value
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(controller.state, .connected("https://one.example.com"))
    }

    func testBlankUrlStartsNoAttempt() {
        var attempted = false
        let controller = PairingController { _, _, _ in
            attempted = true
            return .connected("")
        }
        XCTAssertNil(controller.connect(url: "  \n", key: "k", agentId: "a"))
        XCTAssertEqual(controller.state, .idle)
        XCTAssertFalse(attempted)
    }

    func testUrlIsTrimmedBeforeTheAttempt() async {
        var urls: [String] = []
        let controller = PairingController { url, _, _ in
            urls.append(url)
            return .connected(url)
        }
        await controller.connect(url: " https://dam.example.com\n", key: "k", agentId: "a")?.value
        XCTAssertEqual(urls, ["https://dam.example.com"])
        XCTAssertEqual(controller.state, .connected("https://dam.example.com"))
    }

    func testResumeFromIdleShowsConnected() {
        let controller = PairingController { _, _, _ in .connected("unused") }
        controller.resume(serverUrl: "https://dam.example.com")
        XCTAssertEqual(controller.state, .connected("https://dam.example.com"))
    }

    func testResumeLeavesAnAttemptsResultAlone() async {
        let controller = PairingController { _, _, _ in .failed("timeout") }
        await controller.connect(url: "https://dam.example.com", key: "k", agentId: "a")?.value
        controller.resume(serverUrl: "https://other.example.com")
        XCTAssertEqual(controller.state, .failed("timeout"))
    }

    func testPostConnectClearsSyncAuthFailedAtAndTriggersSync() {
        let suiteName = "PairingControllerTests.postConnect.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(1_700_000_000.0, forKey: BranchDamKeys.syncAuthFailedAt.rawValue)

        var scheduled = false
        var triggered = false
        var scanned = false

        PairingPostConnect.run(
            defaults: defaults,
            scheduleSync: { scheduled = true },
            triggerSync: { triggered = true },
            scanChanges: { scanned = true }
        )

        XCTAssertNil(defaults.object(forKey: BranchDamKeys.syncAuthFailedAt.rawValue))
        XCTAssertTrue(scheduled)
        XCTAssertTrue(triggered)
        XCTAssertTrue(scanned)
    }

    func testRetryRepeatsTheLastAttempt() async {
        var calls: [Call] = []
        var results: [PairingResult] = [.failed("timeout"), .connected("https://dam.example.com")]
        let controller = PairingController { url, key, agentId in
            calls.append(Call(url: url, key: key, agentId: agentId))
            return results.removeFirst()
        }

        await controller.connect(url: "https://dam.example.com", key: "k", agentId: "a")?.value
        XCTAssertEqual(controller.state, .failed("timeout"))

        await controller.retry()?.value
        XCTAssertEqual(controller.state, .connected("https://dam.example.com"))
        XCTAssertEqual(calls, [
            Call(url: "https://dam.example.com", key: "k", agentId: "a"),
            Call(url: "https://dam.example.com", key: "k", agentId: "a"),
        ])
    }

    func testRetryWithoutAnEarlierAttemptDoesNothing() {
        let controller = PairingController { _, _, _ in .connected("unused") }
        XCTAssertNil(controller.retry())
        XCTAssertEqual(controller.state, .idle)
    }

    func testUiStateFromResult() {
        XCTAssertEqual(PairingUiState(.connected("https://x")), .connected("https://x"))
        XCTAssertEqual(PairingUiState(.failed("nope")), .failed("nope"))
    }

    func testPairRejectsInvalidUrlsWithoutModifyingKeychainOrDefaults() async {
        let service = "PairingControllerTests.invalidUrl.\(UUID().uuidString)"
        let keychain = AppleKeychain(service: service)
        defer { keychain.deleteAll() }

        let suiteName = "PairingControllerTests.invalidUrl.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let originalUrl = "https://existing.example.com"
        let originalKey = "existing-api-key" // pragma: allowlist secret
        let originalAgent = "existing-agent"

        XCTAssertNoThrow(
            try PairingCredentialStore(store: keychain).save(apiKey: originalKey, agentId: originalAgent)
        )
        defaults.set(originalUrl, forKey: BranchDamKeys.serverUrl.rawValue)
        defaults.set(originalUrl, forKey: BranchDamKeys.pairedServerUrl.rawValue)

        let cases: [(url: String, isDebug: Bool)] = [
            ("http://attacker.example.com", true),
            ("http://attacker.example.com", false),
            ("http://localhost:8080", false),
            ("javascript:alert(1)", true),
            ("file:///etc/passwd", true),
            ("   ", false),
        ]

        for testCase in cases {
            let result = await PairingController.pair(
                url: testCase.url,
                key: "attacker-key", // pragma: allowlist secret
                agentId: "attacker-agent",
                store: keychain,
                defaults: defaults,
                isDebug: testCase.isDebug
            )

            guard case .failed(let message) = result else {
                XCTFail("Expected failure for \(testCase.url) (isDebug=\(testCase.isDebug)), got \(result)")
                continue
            }
            XCTAssertFalse(message.isEmpty)
            XCTAssertEqual(
                keychain.getString(account: PairingCredentialStore.apiKeyAccount),
                originalKey,
                "Keychain API key must stay untouched for \(testCase.url)"
            )
            XCTAssertEqual(
                keychain.getString(account: PairingCredentialStore.agentIdAccount),
                originalAgent,
                "Keychain agent ID must stay untouched for \(testCase.url)"
            )
            XCTAssertEqual(
                defaults.string(forKey: BranchDamKeys.serverUrl.rawValue),
                originalUrl,
                "UserDefaults serverUrl must stay untouched for \(testCase.url)"
            )
            XCTAssertEqual(
                defaults.string(forKey: BranchDamKeys.pairedServerUrl.rawValue),
                originalUrl,
                "UserDefaults pairedServerUrl must stay untouched for \(testCase.url)"
            )
            XCTAssertTrue(
                PairingStatus.isPaired(defaults: defaults),
                "PairingStatus must stay paired for \(testCase.url)"
            )
        }
    }
}
