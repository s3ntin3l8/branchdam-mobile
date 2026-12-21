import XCTest
@testable import BranchDAM

final class SafeSpaceGroupsTests: XCTestCase {
    private var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        utcCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    func testParseSafeSpaceVerdictsSkipsMalformedEntries() {
        let json = """
        [
          {"localId": "a", "eligible": true},
          {"localId": "b", "eligible": false, "reason": "VERIFIED_REQUIRED: not verified"},
          {"localId": "", "eligible": true},
          {"eligible": true},
          "not-an-object",
          {"localId": "c", "eligible": false, "reason": ""}
        ]
        """
        let verdicts = parseSafeSpaceVerdicts(json)
        XCTAssertEqual(verdicts, [
            SafeSpaceVerdict(localId: "a", eligible: true, reason: nil),
            SafeSpaceVerdict(localId: "b", eligible: false, reason: "VERIFIED_REQUIRED: not verified"),
            SafeSpaceVerdict(localId: "c", eligible: false, reason: nil)
        ])
        XCTAssertEqual(parseSafeSpaceVerdicts(""), [])
        XCTAssertEqual(parseSafeSpaceVerdicts("not json"), [])
    }

    func testGroupSafeSpaceByMonthOrdersNewestFirstAndUndatedLast() {
        let items = [
            SafeSpaceCandidate(localId: "undated", sizeBytes: 1_000, isVerified: true, creationDate: nil),
            SafeSpaceCandidate(localId: "jan-photo", sizeBytes: 2_000, isVerified: true, creationDate: date(2025, 1, 5), isVideo: false),
            SafeSpaceCandidate(localId: "mar-video", sizeBytes: 5_000, isVerified: true, creationDate: date(2025, 3, 20), isVideo: true),
            SafeSpaceCandidate(localId: "mar-photo", sizeBytes: 3_000, isVerified: true, creationDate: date(2025, 3, 10), isVideo: false)
        ]

        let groups = groupSafeSpaceByMonth(items, calendar: utcCalendar)
        XCTAssertEqual(groups.map(\.key), ["2025-03", "2025-01", "undated"])

        XCTAssertEqual(groups[0].year, 2025)
        XCTAssertEqual(groups[0].month, 3)
        XCTAssertEqual(groups[0].photoCount, 1)
        XCTAssertEqual(groups[0].videoCount, 1)
        XCTAssertEqual(groups[0].count, 2)
        XCTAssertEqual(groups[0].bytes, 8_000)
        XCTAssertEqual(groups[0].items.map(\.localId), ["mar-video", "mar-photo"])

        XCTAssertEqual(groups[1].count, 1)
        XCTAssertEqual(groups[1].bytes, 2_000)
        XCTAssertTrue(groups[2].isUndated)
        XCTAssertEqual(groups[2].bytes, 1_000)
    }

    func testSelectionTotalsMatchSelectedGroups() {
        let items = [
            SafeSpaceCandidate(localId: "a", sizeBytes: 100, isVerified: true, creationDate: date(2025, 5, 1)),
            SafeSpaceCandidate(localId: "b", sizeBytes: 200, isVerified: true, creationDate: date(2025, 5, 2)),
            SafeSpaceCandidate(localId: "c", sizeBytes: 400, isVerified: true, creationDate: date(2025, 4, 10)),
            SafeSpaceCandidate(localId: "d", sizeBytes: 800, isVerified: true, creationDate: nil)
        ]
        let groups = groupSafeSpaceByMonth(items, calendar: utcCalendar)

        XCTAssertEqual(selectedBytes(groups, selectedKeys: ["2025-05", "2025-04", "undated"]), 1_500)
        XCTAssertEqual(selectedBytes(groups, selectedKeys: ["2025-05", "undated"]), 1_100)
        XCTAssertEqual(selectedItems(groups, selectedKeys: ["2025-04"]).map(\.localId), ["c"])
        XCTAssertEqual(selectedBytes(groups, selectedKeys: []), 0)
    }

    func testClassifyNotYetSafeMatchesAndroidMapping() {
        XCTAssertEqual(classifyNotYetSafe(nil), .notVerified)
        XCTAssertEqual(classifyNotYetSafe(""), .notVerified)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: not verified"), .notVerified)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: node not found"), .notVerified)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: server has no record"), .notVerified)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: localID not found"), .notVerified)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: reclaim ineligible: no-server-hash"), .notVerified)

        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: tier ineligible: TIER1_HOT"), .notArchiveCopy)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: lifecycle ineligible: TRASHED"), .trashedOnServer)

        XCTAssertEqual(classifyNotYetSafe("branchdam: VERIFIED_REQUIRED: reclaim ineligible: local-changed"), .changedOnPhone)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: reclaim ineligible: no-local-baseline"), .changedOnPhone)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: reclaim ineligible: no-local-hash"), .changedOnPhone)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: local state lookup failed"), .changedOnPhone)
        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: reclaim ineligible: hash-mismatch"), .changedOnPhone)

        XCTAssertEqual(classifyNotYetSafe("VERIFIED_REQUIRED: something brand new"), .other)
    }

    func testBucketNotYetSafeSkipsEligibleAndOmitsEmptyBuckets() {
        let candidates = [
            SafeSpaceCandidate(localId: "ok", sizeBytes: 10, isVerified: false),
            SafeSpaceCandidate(localId: "missing", sizeBytes: 10, isVerified: false),
            SafeSpaceCandidate(localId: "tier", sizeBytes: 10, isVerified: false),
            SafeSpaceCandidate(localId: "trashed", sizeBytes: 10, isVerified: false),
            SafeSpaceCandidate(localId: "changed-1", sizeBytes: 10, isVerified: false),
            SafeSpaceCandidate(localId: "changed-2", sizeBytes: 10, isVerified: false)
        ]
        let verdicts = [
            SafeSpaceVerdict(localId: "ok", eligible: true),
            SafeSpaceVerdict(localId: "tier", eligible: false, reason: "VERIFIED_REQUIRED: tier ineligible: TIER2"),
            SafeSpaceVerdict(localId: "trashed", eligible: false, reason: "VERIFIED_REQUIRED: lifecycle ineligible: TRASHED"),
            SafeSpaceVerdict(localId: "changed-1", eligible: false, reason: "VERIFIED_REQUIRED: reclaim ineligible: local-changed"),
            SafeSpaceVerdict(localId: "changed-2", eligible: false, reason: "VERIFIED_REQUIRED: reclaim ineligible: no-local-baseline")
        ]

        let buckets = bucketNotYetSafe(candidates: candidates, verdicts: verdicts)
        XCTAssertEqual(buckets.map(\.reason), [.notVerified, .notArchiveCopy, .trashedOnServer, .changedOnPhone])
        XCTAssertEqual(buckets.map(\.count), [1, 1, 1, 2])
    }

    func testCompletionMessageMentionsRecentlyDeletedAfterReclaim() {
        let report = AppleSafeSpaceReport(
            totalCandidates: 2,
            verifiedCount: 2,
            reclaimedCount: 2,
            estimatedBytesFreed: 2048
        )
        XCTAssertEqual(
            SafeSpaceView.completionMessage(for: report),
            "Moved to Recently Deleted. Empty it to get the space back."
        )
    }
}
