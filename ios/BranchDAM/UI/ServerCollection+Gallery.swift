import Foundation

extension ServerCollection {
    /// The collection's dates as a Gallery range, or nil when it has none the
    /// phone can use: an invalid query, neither bound set, a bound that does not
    /// parse, or an empty/inverted range. A missing bound is open-ended.
    public func dateRange() -> GalleryDateRange? {
        guard queryValid else { return nil }
        let fromBlank = capturedFrom.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let toBlank = capturedTo.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if fromBlank && toBlank { return nil }

        let from: Date
        if fromBlank {
            from = .distantPast
        } else if let parsed = capturedFromDate {
            from = parsed
        } else {
            return nil
        }

        let toExclusive: Date
        if toBlank {
            toExclusive = .distantFuture
        } else if let parsed = capturedToDate {
            toExclusive = parsed
        } else {
            return nil
        }

        return toExclusive > from ? GalleryDateRange(from: from, toExclusive: toExclusive) : nil
    }

    /// True when the collection can be picked (it has a usable date range).
    public var hasDateRange: Bool { dateRange() != nil }
}

/// An album as fetched; its assets are read only when asked for.
struct GalleryAlbumCandidate {
    let id: String
    let title: String
    let isEmpty: () -> Bool
    let forEachAssetID: (@escaping (String) -> Void) -> Void
}
