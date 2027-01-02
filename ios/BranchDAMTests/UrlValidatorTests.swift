import XCTest
@testable import BranchDAM

final class UrlValidatorTests: XCTestCase {

    func testValidHTTPS() {
        XCTAssertTrue(UrlValidator.isValidServerUrl("https://nas.example.com:8443", isDebug: false))
        XCTAssertTrue(UrlValidator.isValidServerUrl("https://example.com", isDebug: false))
        XCTAssertTrue(UrlValidator.isValidServerUrl("HTTPS://EXAMPLE.COM", isDebug: false))
    }

    func testValidHTTPDebug() {
        XCTAssertTrue(UrlValidator.isValidServerUrl("http://10.0.2.2:8080", isDebug: true))
        XCTAssertTrue(UrlValidator.isValidServerUrl("http://localhost:8080", isDebug: true))
        XCTAssertTrue(UrlValidator.isValidServerUrl("http://127.0.0.1:8080", isDebug: true))
        XCTAssertTrue(UrlValidator.isValidServerUrl("http://192.168.1.100:8080", isDebug: true))
        XCTAssertTrue(UrlValidator.isValidServerUrl("HTTP://LOCALHOST:8080", isDebug: true))
    }

    func testHTTPBlockedInRelease() {
        XCTAssertFalse(UrlValidator.isValidServerUrl("http://10.0.2.2:8080", isDebug: false))
        XCTAssertFalse(UrlValidator.isValidServerUrl("http://localhost:8080", isDebug: false))
        XCTAssertFalse(UrlValidator.isValidServerUrl("http://127.0.0.1:8080", isDebug: false))
        XCTAssertFalse(UrlValidator.isValidServerUrl("http://192.168.1.100:8080", isDebug: false))
    }

    func testHTTPBlockedForUnknownHostInDebug() {
        XCTAssertFalse(UrlValidator.isValidServerUrl("http://attacker.example.com", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("http://10.0.0.1:8080", isDebug: true))
    }

    func testRejectsDangerousSchemes() {
        XCTAssertFalse(UrlValidator.isValidServerUrl("javascript:alert(1)", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("file:///etc/passwd", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("data:text/html,<h1>xss</h1>", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("ftp://example.com", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("javascript:alert(1)", isDebug: false))
        XCTAssertFalse(UrlValidator.isValidServerUrl("file:///etc/passwd", isDebug: false))
    }

    func testRejectsEmptyAndBlank() {
        XCTAssertFalse(UrlValidator.isValidServerUrl("", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("   ", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl(" https://example.com ", isDebug: false))
    }

    func testRejectsMissingHost() {
        XCTAssertFalse(UrlValidator.isValidServerUrl("https://", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("https:///path", isDebug: true))
    }

    func testRejectsNonURLStrings() {
        XCTAssertFalse(UrlValidator.isValidServerUrl("not-a-url", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("://bad", isDebug: true))
        XCTAssertFalse(UrlValidator.isValidServerUrl("random text", isDebug: true))
    }

    func testCleartextHostsCsv() {
        XCTAssertEqual(
            UrlValidator.cleartextHostsCsv(isDebug: true),
            "10.0.2.2,localhost,127.0.0.1,192.168.1.100"
        )
        XCTAssertEqual(UrlValidator.cleartextHostsCsv(isDebug: false), "")
    }

    func testValidationErrorMessages() {
        XCTAssertNil(UrlValidator.validationError(for: "https://dam.example.com", isDebug: false))
        XCTAssertNil(UrlValidator.validationError(for: "http://localhost:8080", isDebug: true))
        XCTAssertEqual(
            UrlValidator.validationError(for: "   ", isDebug: false),
            "Server URL is required"
        )
        XCTAssertEqual(
            UrlValidator.validationError(for: "http://localhost:8080", isDebug: false),
            "URL must use HTTPS"
        )
        XCTAssertEqual(
            UrlValidator.validationError(for: "http://attacker.example.com", isDebug: true),
            "URL must use HTTPS or a local development host"
        )
    }
}
