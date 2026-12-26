import XCTest
import Photos
import SwiftUI
@testable import BranchDAM

/// Tests for PhotoAuthorizationBanner — the banner shown when
/// camera-roll access is denied, restricted, or not yet determined.
///
/// Extracted from ContentView.swift to its own file (and made public)
/// so the unit test target can access it.
final class PhotoAuthorizationBannerTests: XCTestCase {

    @MainActor func testTitleForDenied() {
        let banner = PhotoAuthorizationBanner(status: .denied)
        XCTAssertEqual(banner.bannerTitle, "Camera Roll Access Denied")
    }

    @MainActor func testTitleForRestricted() {
        let banner = PhotoAuthorizationBanner(status: .restricted)
        XCTAssertEqual(banner.bannerTitle, "Camera Roll Access Restricted")
    }

    @MainActor func testTitleForNotDetermined() {
        let banner = PhotoAuthorizationBanner(status: .notDetermined)
        XCTAssertEqual(banner.bannerTitle, "Camera Roll Access Needed")
    }

    @MainActor func testTitleForAuthorized() {
        let banner = PhotoAuthorizationBanner(status: .authorized)
        XCTAssertEqual(banner.bannerTitle, "Camera Roll Access Needed")
    }

    /// The button label must differ by status:
    /// - .notDetermined → "Grant Camera Roll Access"
    /// - .denied / .restricted / .authorized → "Open Settings"
    ///
    /// Tests the buttonLabel property directly (same pattern as
    /// bannerTitle) rather than walking the UIKit view hierarchy,
    /// which is fragile across simulator environments.
    @MainActor func testButtonLabelPerStatus() {
        XCTAssertEqual(PhotoAuthorizationBanner(status: .notDetermined).buttonLabel,
                       "Grant Camera Roll Access")
        XCTAssertEqual(PhotoAuthorizationBanner(status: .denied).buttonLabel,
                       "Open Settings")
        XCTAssertEqual(PhotoAuthorizationBanner(status: .restricted).buttonLabel,
                       "Open Settings")
        XCTAssertEqual(PhotoAuthorizationBanner(status: .authorized).buttonLabel,
                       "Open Settings")
    }

    @MainActor func testBodyRendersWithoutCrashing() {
        for status: PHAuthorizationStatus in [.authorized, .denied, .restricted, .notDetermined] {
            _ = PhotoAuthorizationBanner(status: status).body
        }
    }

    // MARK: - Limited library ("Select Photos")

    @MainActor func testLimitedAccessOffersTheLimitedLibraryPicker() {
        let banner = PhotoAuthorizationBanner(status: .limited)
        XCTAssertEqual(banner.bannerTitle, "Limited Photo Access")
        XCTAssertEqual(banner.buttonLabel, "Select More Photos")
        XCTAssertTrue(banner.bannerMessage.contains("only see the photos you selected"))
        _ = banner.body
    }

    func testBannerIsShownForEveryStatusShortOfFullAccess() {
        XCTAssertTrue(PhotoAuthorizationBanner.isShown(for: .notDetermined))
        XCTAssertTrue(PhotoAuthorizationBanner.isShown(for: .denied))
        XCTAssertTrue(PhotoAuthorizationBanner.isShown(for: .restricted))
        XCTAssertTrue(PhotoAuthorizationBanner.isShown(for: .limited), ".limited must not be treated as full access")
        XCTAssertFalse(PhotoAuthorizationBanner.isShown(for: .authorized))
    }
}

final class PhotoAccessGapBannerTests: XCTestCase {

    @MainActor func testUnknownStartOffersTheWholeLibrary() {
        let banner = PhotoAccessGapBanner(since: nil, onBackUp: { _ in }, onDismiss: {})
        XCTAssertEqual(
            banner.message,
            "Photos taken while access was limited may not be backed up. Back up your whole camera roll? Originals stored only in iCloud are downloaded first."
        )
        _ = banner.body
    }

    @MainActor func testKnownStartNamesTheDate() {
        let since = Date(timeIntervalSince1970: 1_700_000_000)
        let banner = PhotoAccessGapBanner(since: since, onBackUp: { _ in }, onDismiss: {})
        let date = since.formatted(date: .abbreviated, time: .omitted)
        XCTAssertEqual(
            banner.message,
            "Photos taken while access was limited may not be backed up. Back up everything taken since \(date)? Originals stored only in iCloud are downloaded first."
        )
        _ = banner.body
    }
}
