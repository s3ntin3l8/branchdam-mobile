import Foundation

/// One entry of `BindingCheckSafeSpaceCandidatesWithState`'s JSON array
/// (`{"localId": ..., "eligible": ..., "reason": ...}`).
public struct SafeSpaceVerdict: Codable, Equatable, Sendable {
    public let localId: String
    public let eligible: Bool
    public let reason: String?

    public init(localId: String, eligible: Bool, reason: String? = nil) {
        self.localId = localId
        self.eligible = eligible
        self.reason = reason
    }
}

/// Server-backed check for Safe Space candidates.
/// Returns `nil` when the server/engine could not be reached or failed,
/// in which case nothing may be treated as safe.
public protocol SafeSpaceCandidateChecking {
    func checkSafeSpaceCandidates(
        _ states: [(localId: String, sizeBytes: Int64, modifiedUnix: Int64)]
    ) -> [SafeSpaceVerdict]?
}

/// What the Safe Space screen shows and reclaims after a server check.
public struct SafeSpaceSummary: Equatable, Sendable {
    /// Items the engine explicitly marked `eligible: true`.
    public let eligible: [SafeSpaceCandidate]
    public let reclaimableBytes: Int64
    /// Backed-up items checked against the server.
    public let checkedCount: Int
    /// Checked items not yet safe to reclaim.
    public let ineligibleCount: Int

    public init(
        eligible: [SafeSpaceCandidate],
        reclaimableBytes: Int64,
        checkedCount: Int,
        ineligibleCount: Int
    ) {
        self.eligible = eligible
        self.reclaimableBytes = reclaimableBytes
        self.checkedCount = checkedCount
        self.ineligibleCount = ineligibleCount
    }
}

/// Parses `BindingCheckSafeSpaceCandidatesWithState`'s JSON. Malformed entries are skipped.
public func parseSafeSpaceVerdicts(_ json: String?) -> [SafeSpaceVerdict] {
    guard let json, !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          let data = json.data(using: .utf8),
          let raw = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
        return []
    }
    var out = [SafeSpaceVerdict]()
    out.reserveCapacity(raw.count)
    for element in raw {
        guard let obj = element as? [String: Any],
              let localId = obj["localId"] as? String,
              !localId.isEmpty else { continue }
        let eligible = obj["eligible"] as? Bool ?? false
        let rawReason = obj["reason"] as? String
        let reason = rawReason.flatMap { $0.isEmpty ? nil : $0 }
        out.append(SafeSpaceVerdict(localId: localId, eligible: eligible, reason: reason))
    }
    return out
}

/// Collapses per-resource verdicts into one verdict per candidate asset.
/// An asset is eligible only when every ID in `requiredIDsByAsset[candidate.localId]`
/// (defaulting to `[candidate.localId]`) has an explicit `eligible: true` verdict;
/// otherwise it inherits the first ineligible ID's verdict (bare ID first, then companions).
public func collapseSafeSpaceVerdicts(
    candidates: [SafeSpaceCandidate],
    requiredIDsByAsset: [String: [String]],
    verdicts: [SafeSpaceVerdict]
) -> [SafeSpaceVerdict] {
    let byId = Dictionary(verdicts.map { ($0.localId, $0) }, uniquingKeysWith: { _, latest in latest })
    return candidates.map { candidate in
        let ids = requiredIDsByAsset[candidate.localId] ?? [candidate.localId]
        for id in ids {
            guard let verdict = byId[id] else {
                return SafeSpaceVerdict(localId: candidate.localId, eligible: false, reason: nil)
            }
            if !verdict.eligible {
                return SafeSpaceVerdict(localId: candidate.localId, eligible: false, reason: verdict.reason)
            }
        }
        return SafeSpaceVerdict(localId: candidate.localId, eligible: true)
    }
}

/// Combines candidates with the engine's verdicts. An item without a verdict is
/// treated as ineligible: only an explicit `eligible: true` makes something safe.
public func summarizeSafeSpace(
    candidates: [SafeSpaceCandidate],
    verdicts: [SafeSpaceVerdict]
) -> SafeSpaceSummary {
    let eligibleIds = Set(verdicts.filter(\.eligible).map(\.localId))
    let eligible = candidates
        .filter { eligibleIds.contains($0.localId) }
        .map {
            SafeSpaceCandidate(
                localId: $0.localId,
                sizeBytes: $0.sizeBytes,
                isVerified: true,
                creationDate: $0.creationDate,
                isVideo: $0.isVideo,
                duration: $0.duration,
                filename: $0.filename
            )
        }
    return SafeSpaceSummary(
        eligible: eligible,
        reclaimableBytes: eligible.reduce(0) { $0 + $1.sizeBytes },
        checkedCount: candidates.count,
        ineligibleCount: candidates.count - eligible.count
    )
}

/// Eligible items from one calendar month (`year` and `month` are 0 for undated items).
public struct SafeSpaceGroup: Identifiable, Equatable, Sendable {
    public let key: String
    public let year: Int
    public let month: Int
    public let items: [SafeSpaceCandidate]

    public var id: String { key }
    public var photoCount: Int { items.filter { !$0.isVideo }.count }
    public var videoCount: Int { items.filter(\.isVideo).count }
    public var count: Int { items.count }
    public var bytes: Int64 { items.reduce(0) { $0 + $1.sizeBytes } }
    public var isUndated: Bool { year == 0 }

    public init(key: String, year: Int, month: Int, items: [SafeSpaceCandidate]) {
        self.key = key
        self.year = year
        self.month = month
        self.items = items
    }
}

/// Groups `items` by the month they were created, newest month first; undated items last.
public func groupSafeSpaceByMonth(
    _ items: [SafeSpaceCandidate],
    calendar: Calendar = .current
) -> [SafeSpaceGroup] {
    let sorted = items.sorted { lhs, rhs in
        let lDate = lhs.creationDate ?? .distantPast
        let rDate = rhs.creationDate ?? .distantPast
        if lDate != rDate { return lDate > rDate }
        return lhs.localId < rhs.localId
    }
    var byKey = [String: [SafeSpaceCandidate]]()
    var ym = [String: (year: Int, month: Int)]()
    for item in sorted {
        let key: String
        if let date = item.creationDate {
            let comps = calendar.dateComponents([.year, .month], from: date)
            let year = comps.year ?? 0
            let month = comps.month ?? 0
            key = String(format: "%04d-%02d", year, month)
            ym[key] = (year, month)
        } else {
            key = "undated"
            ym[key] = (0, 0)
        }
        byKey[key, default: []].append(item)
    }
    return byKey.map { key, list in
        let pair = ym[key] ?? (0, 0)
        return SafeSpaceGroup(key: key, year: pair.year, month: pair.month, items: list)
    }.sorted { lhs, rhs in
        if lhs.isUndated != rhs.isUndated { return !lhs.isUndated }
        if lhs.year != rhs.year { return lhs.year > rhs.year }
        return lhs.month > rhs.month
    }
}

/// The groups whose key is in `selectedKeys`.
public func selectedGroups(
    _ groups: [SafeSpaceGroup],
    selectedKeys: Set<String>
) -> [SafeSpaceGroup] {
    groups.filter { selectedKeys.contains($0.key) }
}

/// What "Free Up" frees: the sum of the selected groups' sizes.
public func selectedBytes(
    _ groups: [SafeSpaceGroup],
    selectedKeys: Set<String>
) -> Int64 {
    selectedGroups(groups, selectedKeys: selectedKeys).reduce(0) { $0 + $1.bytes }
}

/// All items inside the selected groups.
public func selectedItems(
    _ groups: [SafeSpaceGroup],
    selectedKeys: Set<String>
) -> [SafeSpaceCandidate] {
    selectedGroups(groups, selectedKeys: selectedKeys).flatMap(\.items)
}

/// Why an item is not yet safe to free, bucketed from the engine's reason text.
public enum NotYetSafeReason: Int, CaseIterable, Equatable, Sendable {
    /// The server has not confirmed the hash yet (or does not know the item).
    case notVerified
    /// The server holds the item, but not as the Tier-3 archive copy.
    case notArchiveCopy
    /// The server asset is trashed (or otherwise not live).
    case trashedOnServer
    /// The phone's copy no longer matches what was uploaded, or cannot be compared.
    case changedOnPhone
    /// A reason this app version does not know.
    case other
}

private func substringAfter(_ text: String, delimiter: String) -> String {
    guard let range = text.range(of: delimiter) else { return text }
    return String(text[range.upperBound...])
}

/// Maps a verdict reason (e.g. `VERIFIED_REQUIRED: lifecycle ineligible: TRASHED`)
/// to its bucket, matching Android `SafeSpaceGroups.kt`.
public func classifyNotYetSafe(_ reason: String?) -> NotYetSafeReason {
    let raw = reason ?? ""
    let text = substringAfter(
        substringAfter(raw, delimiter: "reclaim ineligible: "),
        delimiter: "VERIFIED_REQUIRED:"
    ).trimmingCharacters(in: .whitespacesAndNewlines)

    if text.isEmpty { return .notVerified }
    if text.hasPrefix("not verified")
        || text.hasPrefix("node not found")
        || text.hasPrefix("server has no record")
        || text.hasPrefix("localID not found")
        || text.hasPrefix("no-server-hash") {
        return .notVerified
    }
    if text.hasPrefix("tier ineligible") { return .notArchiveCopy }
    if text.hasPrefix("lifecycle ineligible") { return .trashedOnServer }
    if text.hasPrefix("local-changed")
        || text.hasPrefix("no-local-baseline")
        || text.hasPrefix("no-local-hash")
        || text.hasPrefix("local state lookup")
        || text.hasPrefix("hash-mismatch") {
        return .changedOnPhone
    }
    return .other
}

/// Counts the checked `candidates` that are not eligible, per reason bucket.
/// Buckets with no items are omitted; order follows `NotYetSafeReason.allCases`.
public func bucketNotYetSafe(
    candidates: [SafeSpaceCandidate],
    verdicts: [SafeSpaceVerdict]
) -> [(reason: NotYetSafeReason, count: Int)] {
    let byId = Dictionary(verdicts.map { ($0.localId, $0) }, uniquingKeysWith: { _, latest in latest })
    var counts = [NotYetSafeReason: Int]()
    for candidate in candidates {
        let verdict = byId[candidate.localId]
        if verdict?.eligible == true { continue }
        let bucket = classifyNotYetSafe(verdict?.reason)
        counts[bucket, default: 0] += 1
    }
    return NotYetSafeReason.allCases.compactMap { reason in
        guard let count = counts[reason], count > 0 else { return nil }
        return (reason: reason, count: count)
    }
}
