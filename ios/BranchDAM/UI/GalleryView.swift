import SwiftUI
import Photos

public struct GalleryItem: Identifiable, Hashable, Equatable, Sendable {
    public let id: String
    public let asset: PHAsset
    public let lineageStatus: String
    public let isRaw: Bool
    public let isOffloaded: Bool
    public let backupStatus: String
    public let derivativeLocalId: String?

    // Captured from `asset` at fetch time so filtering needs no PhotoKit.
    public let isVideo: Bool
    public let isFavorite: Bool
    public let isLivePhoto: Bool
    public let creationDate: Date?

    /// What the server last said about the item's node: "live", "trashed",
    /// "missing", or "" when it was never asked (or the state could not be read).
    public let serverState: String

    /// Uploaded, then trashed in branchDAM: it no longer reads as backed up.
    public var isTrashedOnServer: Bool { serverState == "trashed" && backupStatus == "COMPLETED" }
    public var isBackedUp: Bool { (backupStatus == "COMPLETED" && !isTrashedOnServer) || isOffloaded }
    /// True for the two states a collection's "Upload all" picks up.
    public var isMissingFromServer: Bool {
        !isOffloaded && !isTrashedOnServer && (backupStatus == "NOT_ENQUEUED" || backupStatus == "FAILED")
    }
    fileprivate var hasResourceMetadata: Bool { !lineageStatus.isEmpty }
    public var isPendingUpload: Bool { backupStatus == "PENDING" || backupStatus == "IN_PROGRESS" }

    public init(id: String, asset: PHAsset, lineageStatus: String, isRaw: Bool, isOffloaded: Bool, backupStatus: String, derivativeLocalId: String? = nil, isVideo: Bool, isFavorite: Bool, isLivePhoto: Bool, creationDate: Date?, serverState: String = "") {
        self.id = id
        self.asset = asset
        self.lineageStatus = lineageStatus
        self.isRaw = isRaw
        self.isOffloaded = isOffloaded
        self.backupStatus = backupStatus
        self.derivativeLocalId = derivativeLocalId
        self.isVideo = isVideo
        self.isFavorite = isFavorite
        self.isLivePhoto = isLivePhoto
        self.creationDate = creationDate
        self.serverState = serverState
    }

    public static func == (lhs: GalleryItem, rhs: GalleryItem) -> Bool {
        lhs.id == rhs.id && lhs.lineageStatus == rhs.lineageStatus && lhs.isOffloaded == rhs.isOffloaded && lhs.backupStatus == rhs.backupStatus && lhs.derivativeLocalId == rhs.derivativeLocalId && lhs.isVideo == rhs.isVideo && lhs.isFavorite == rhs.isFavorite && lhs.isLivePhoto == rhs.isLivePhoto && lhs.creationDate == rhs.creationDate && lhs.serverState == rhs.serverState
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public enum GalleryMediaTypeFilter: String, CaseIterable, Sendable {
    case photos, videos, raw, livePhotos

    var title: LocalizedStringKey {
        switch self {
        case .photos: return "Photos"
        case .videos: return "Videos"
        case .raw: return "RAW"
        case .livePhotos: return "Live Photos"
        }
    }

    func matches(_ item: GalleryItem) -> Bool {
        switch self {
        case .photos: return !item.isVideo
        case .videos: return item.isVideo
        // The JPEG half of a RAW+JPEG pair counts as RAW, as on Android.
        case .raw: return item.isRaw || item.lineageStatus == "RAW+JPEG"
        case .livePhotos: return item.isLivePhoto
        }
    }
}

public enum GalleryBackupStatusFilter: String, CaseIterable, Sendable {
    case notBackedUp, uploading, failed, backedUp, trashedOnServer, cloudOnly

    var title: LocalizedStringKey {
        switch self {
        case .notBackedUp: return "Not backed up"
        case .uploading: return "Uploading"
        case .failed: return "Failed"
        case .backedUp: return "Backed up"
        case .trashedOnServer: return "Trashed on server"
        case .cloudOnly: return "Cloud only"
        }
    }

    func matches(_ item: GalleryItem) -> Bool {
        // An unresolved item's status is a placeholder, not an answer.
        guard item.hasResourceMetadata else { return false }
        switch self {
        case .notBackedUp: return item.backupStatus == "NOT_ENQUEUED"
        case .uploading: return item.isPendingUpload
        case .failed: return item.backupStatus == "FAILED"
        case .backedUp: return item.backupStatus == "COMPLETED" && !item.isTrashedOnServer
        case .trashedOnServer: return item.isTrashedOnServer
        case .cloudOnly: return item.backupStatus == "OFFLOADED"
        }
    }
}

/// Half-open: `from` is inside the range, `toExclusive` is not.
public struct GalleryDateRange: Equatable, Sendable {
    public let from: Date
    public let toExclusive: Date

    public init(from: Date, toExclusive: Date) {
        self.from = from
        self.toExclusive = toExclusive
    }

    /// Every instant of the days `first` through `last` in the calendar's time zone.
    public static func ofLocalDays(first: Date, last: Date, calendar: Calendar) -> GalleryDateRange {
        let lastStart = calendar.startOfDay(for: last)
        // Adding a day, not 24 hours: a day with a DST change is 23 or 25 long.
        let dayAfter = calendar.date(byAdding: .day, value: 1, to: lastStart) ?? lastStart.addingTimeInterval(86_400)
        return GalleryDateRange(from: calendar.startOfDay(for: first),
                                toExclusive: calendar.startOfDay(for: dayAfter))
    }

    /// An instant within the last day, for showing and editing it.
    var lastInstant: Date { toExclusive.addingTimeInterval(-1) }

    public var isStartOpen: Bool { from == .distantPast }
    public var isEndOpen: Bool { toExclusive == .distantFuture }
    public var isBounded: Bool { !isStartOpen && !isEndOpen }

    func contains(_ date: Date?) -> Bool {
        guard let date else { return false }
        return date >= from && date < toExclusive
    }

    func label(now: Date = Date(), calendar: Calendar = .current) -> String {
        if !isBounded { return collectionDateLabel(calendar: calendar) }
        func day(_ date: Date) -> String {
            var style = Date.FormatStyle.dateTime.month(.abbreviated).day()
            style.timeZone = calendar.timeZone
            return calendar.isDate(date, equalTo: now, toGranularity: .year)
                ? date.formatted(style)
                : date.formatted(style.year())
        }
        let first = day(from)
        let last = day(lastInstant)
        return first == last ? first : "\(first) – \(last)"
    }

    /// "Aug 10 – 24" inside one month, "Aug 28 – Sep 3" inside one year,
    /// with years added across years, and "From <date>" / "Until <date>" for
    /// open-ended collection bounds.
    func collectionDateLabel(calendar: Calendar = .current, locale: Locale = .current) -> String {
        if isStartOpen && isEndOpen { return "" }
        let monthDay = DateFormatter()
        monthDay.calendar = calendar
        monthDay.timeZone = calendar.timeZone
        monthDay.locale = locale
        monthDay.setLocalizedDateFormatFromTemplate("MMMd")

        let full = DateFormatter()
        full.calendar = calendar
        full.timeZone = calendar.timeZone
        full.locale = locale
        full.setLocalizedDateFormatFromTemplate("yMMMd")

        if isStartOpen {
            let untilDate = full.string(from: lastInstant)
            return String(localized: "Until \(untilDate)")
        }
        if isEndOpen {
            let fromDate = full.string(from: from)
            return String(localized: "From \(fromDate)")
        }
        let first = from
        let last = lastInstant
        if calendar.isDate(first, inSameDayAs: last) {
            return monthDay.string(from: first)
        }
        let firstComps = calendar.dateComponents([.year, .month], from: first)
        let lastComps = calendar.dateComponents([.year, .month, .day], from: last)
        if firstComps.year != lastComps.year {
            return "\(full.string(from: first)) – \(full.string(from: last))"
        }
        if firstComps.month != lastComps.month {
            return "\(monthDay.string(from: first)) – \(monthDay.string(from: last))"
        }
        let dayNumber = lastComps.day ?? 0
        return "\(monthDay.string(from: first)) – \(dayNumber)"
    }
}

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

/// The server collection the Gallery is scoped to; kept with the other filters.
public struct SelectedCollection: Equatable, Sendable {
    public let id: Int64
    public let name: String
    public let datesOnly: Bool

    public init(id: Int64, name: String, datesOnly: Bool) {
        self.id = id
        self.name = name
        self.datesOnly = datesOnly
    }
}

/// What the filter sheet's "Server collection" section shows.
public enum CollectionsState: Equatable, Sendable {
    case idle
    case loading
    case loaded([ServerCollection])
    /// The server has no collections route: it needs an update.
    case unsupported
    /// The server rejected the device's credentials: re-pair.
    case authFailed
    case failed(String)
}

/// What the banner above the grid shows while a collection is active.
public struct CollectionBanner: Equatable, Sendable {
    public let range: GalleryDateRange
    /// Items in range that are `NOT_ENQUEUED` or `FAILED`.
    public let missing: [GalleryItem]

    public var count: Int { missing.count }
}

/// A user album or smart album offered in the filter sheet.
public struct GalleryAlbum: Identifiable, Equatable, Sendable {
    /// `PHAssetCollection.localIdentifier`.
    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

public struct GalleryAlbumSnapshot: Sendable {
    public let albums: [GalleryAlbum]
    /// Asset IDs in any of the selected albums.
    public let members: Set<String>
    /// Whether an album missing from `albums` is gone, not just hidden by the
    /// current photo access.
    public let isComplete: Bool

    public init(albums: [GalleryAlbum], members: Set<String>, isComplete: Bool) {
        self.albums = albums
        self.members = members
        self.isComplete = isComplete
    }
}

/// Reads albums and the membership of the selected ones. Blocking: call it off
/// the main actor.
public struct GalleryAlbumSource: Sendable {
    let snapshot: @Sendable (_ selected: Set<String>) -> GalleryAlbumSnapshot

    public init(snapshot: @escaping @Sendable (Set<String>) -> GalleryAlbumSnapshot) {
        self.snapshot = snapshot
    }

    public static let photoKit = GalleryAlbumSource { selected in
        let assetOptions = PhotoKitAssetFetch.options(for: .discovery)
        assetOptions.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue
        )

        func candidate(_ collection: PHAssetCollection) -> GalleryAlbumCandidate {
            GalleryAlbumCandidate(
                id: collection.localIdentifier,
                title: collection.localizedTitle ?? "",
                isEmpty: { PHAsset.fetchAssets(in: collection, options: assetOptions).firstObject == nil },
                forEachAssetID: { body in
                    PHAsset.fetchAssets(in: collection, options: assetOptions)
                        .enumerateObjects { asset, _, stop in
                            // A superseded read is discarded, so stop walking.
                            if Task.isCancelled {
                                stop.pointee = true
                            } else {
                                body(asset.localIdentifier)
                            }
                        }
                }
            )
        }

        var userAlbums: [GalleryAlbumCandidate] = []
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            .enumerateObjects { collection, _, _ in userAlbums.append(candidate(collection)) }

        let smartSubtypes: [PHAssetCollectionSubtype] = [
            .smartAlbumScreenshots, .smartAlbumSelfPortraits, .smartAlbumPanoramas, .smartAlbumSlomoVideos
        ]
        var smartAlbums: [GalleryAlbumCandidate] = []
        for subtype in smartSubtypes {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                .enumerateObjects { collection, _, _ in smartAlbums.append(candidate(collection)) }
        }

        return GalleryAlbumSource.makeSnapshot(
            userAlbums: userAlbums, smartAlbums: smartAlbums, selected: selected,
            authorization: PHPhotoLibrary.authorizationStatus(for: .readWrite)
        )
    }

    /// User albums by title, then the non-empty smart albums, and the members of
    /// the selected ones. Returns early, with a partial result, once cancelled.
    static func makeSnapshot(userAlbums: [GalleryAlbumCandidate], smartAlbums: [GalleryAlbumCandidate],
                             selected: Set<String>,
                             authorization: PHAuthorizationStatus) -> GalleryAlbumSnapshot {
        var listed = userAlbums.sorted {
            $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
        // A selected album stays listed when empty, so it can be deselected.
        listed += smartAlbums.filter { !Task.isCancelled && (selected.contains($0.id) || !$0.isEmpty()) }

        var members = Set<String>()
        for album in listed where selected.contains(album.id) && !Task.isCancelled {
            album.forEachAssetID { members.insert($0) }
        }

        return GalleryAlbumSnapshot(
            albums: listed.map { GalleryAlbum(id: $0.id, title: $0.title) },
            members: members,
            isComplete: authorization == .authorized
        )
    }
}

/// An album as fetched; its assets are read only when asked for.
struct GalleryAlbumCandidate {
    let id: String
    let title: String
    let isEmpty: () -> Bool
    let forEachAssetID: (@escaping (String) -> Void) -> Void
}

public enum GalleryGrouping: String, CaseIterable, Sendable {
    case day, month

    var title: LocalizedStringKey {
        switch self {
        case .day: return "Day"
        case .month: return "Month"
        }
    }
}

public struct GallerySection: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let monthLabel: String
    public let year: Int?
    public let items: [GalleryItem]

    public init(id: String, title: String, monthLabel: String, year: Int? = nil, items: [GalleryItem]) {
        self.id = id
        self.title = title
        self.monthLabel = monthLabel
        self.year = year
        self.items = items
    }
}

public struct GalleryFilters: Equatable, Sendable {
    public var mediaTypes: Set<GalleryMediaTypeFilter> = []
    public var statuses: Set<GalleryBackupStatusFilter> = []
    public var favoritesOnly = false
    public var pairsOnly = false
    public var dateRange: GalleryDateRange?
    /// The server collection that set `dateRange`, if any.
    public var selectedCollection: SelectedCollection?
    /// Selected `PHAssetCollection.localIdentifier`s. Empty = all.
    public var albumIds: Set<String> = []

    public init(mediaTypes: Set<GalleryMediaTypeFilter> = [], statuses: Set<GalleryBackupStatusFilter> = [],
                favoritesOnly: Bool = false, pairsOnly: Bool = false, dateRange: GalleryDateRange? = nil,
                selectedCollection: SelectedCollection? = nil, albumIds: Set<String> = []) {
        self.mediaTypes = mediaTypes
        self.statuses = statuses
        self.favoritesOnly = favoritesOnly
        self.pairsOnly = pairsOnly
        self.dateRange = dateRange
        self.selectedCollection = selectedCollection
        self.albumIds = albumIds
    }

    public var isActive: Bool { self != GalleryFilters() }

    static func load(from defaults: UserDefaults) -> GalleryFilters {
        func values<Value: RawRepresentable & Hashable>(_ key: BranchDamKeys) -> Set<Value> where Value.RawValue == String {
            Set((defaults.stringArray(forKey: key.rawValue) ?? []).compactMap(Value.init(rawValue:)))
        }
        var dateRange: GalleryDateRange?
        if let from = defaults.object(forKey: BranchDamKeys.galleryFilterDateFrom.rawValue) as? Date,
           let toExclusive = defaults.object(forKey: BranchDamKeys.galleryFilterDateToExclusive.rawValue) as? Date {
            dateRange = GalleryDateRange(from: from, toExclusive: toExclusive)
        }
        var selectedCollection: SelectedCollection?
        if dateRange != nil,
           let idNum = defaults.object(forKey: BranchDamKeys.galleryFilterCollectionId.rawValue) as? NSNumber {
            selectedCollection = SelectedCollection(
                id: idNum.int64Value,
                name: defaults.string(forKey: BranchDamKeys.galleryFilterCollectionName.rawValue) ?? "",
                datesOnly: defaults.bool(forKey: BranchDamKeys.galleryFilterCollectionDatesOnly.rawValue)
            )
        }
        return GalleryFilters(
            mediaTypes: values(.galleryFilterMediaTypes),
            statuses: values(.galleryFilterStatuses),
            favoritesOnly: defaults.bool(forKey: BranchDamKeys.galleryFilterFavorites.rawValue),
            pairsOnly: defaults.bool(forKey: BranchDamKeys.galleryFilterPairs.rawValue),
            dateRange: dateRange,
            selectedCollection: selectedCollection,
            albumIds: Set(defaults.stringArray(forKey: BranchDamKeys.galleryFilterAlbums.rawValue) ?? [])
        )
    }

    func save(to defaults: UserDefaults) {
        defaults.set(mediaTypes.map(\.rawValue).sorted(), forKey: BranchDamKeys.galleryFilterMediaTypes.rawValue)
        defaults.set(statuses.map(\.rawValue).sorted(), forKey: BranchDamKeys.galleryFilterStatuses.rawValue)
        defaults.set(favoritesOnly, forKey: BranchDamKeys.galleryFilterFavorites.rawValue)
        defaults.set(pairsOnly, forKey: BranchDamKeys.galleryFilterPairs.rawValue)
        defaults.set(albumIds.sorted(), forKey: BranchDamKeys.galleryFilterAlbums.rawValue)
        defaults.set(dateRange?.from, forKey: BranchDamKeys.galleryFilterDateFrom.rawValue)
        defaults.set(dateRange?.toExclusive, forKey: BranchDamKeys.galleryFilterDateToExclusive.rawValue)
        if let collection = selectedCollection {
            defaults.set(NSNumber(value: collection.id), forKey: BranchDamKeys.galleryFilterCollectionId.rawValue)
            defaults.set(collection.name, forKey: BranchDamKeys.galleryFilterCollectionName.rawValue)
            defaults.set(collection.datesOnly, forKey: BranchDamKeys.galleryFilterCollectionDatesOnly.rawValue)
        } else {
            defaults.removeObject(forKey: BranchDamKeys.galleryFilterCollectionId.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.galleryFilterCollectionName.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.galleryFilterCollectionDatesOnly.rawValue)
        }
    }
}

@MainActor
public class GalleryViewModel: ObservableObject {
    @Published public var items: [GalleryItem] = [] {
        didSet { updateVisibleItems() }
    }
    /// `items` that pass `filters`: what the grid shows and batch actions act on.
    @Published public private(set) var visibleItems: [GalleryItem] = []
    /// `visibleItems` grouped by `grouping`.
    @Published public private(set) var sections: [GallerySection] = []
    @Published public var grouping: GalleryGrouping {
        didSet {
            defaults.set(grouping.rawValue, forKey: BranchDamKeys.galleryGrouping.rawValue)
            updateSections()
        }
    }
    @Published public var filters: GalleryFilters {
        didSet {
            filters.save(to: defaults)
            if filters.albumIds != oldValue.albumIds {
                albumSelection = nil
                if filters.albumIds.isEmpty {
                    albumTask?.cancel()
                } else {
                    refreshAlbums()
                }
            }
            updateVisibleItems()
            deselectHiddenItems()
        }
    }
    /// Albums the filter sheet offers.
    @Published public private(set) var albums: [GalleryAlbum] = []
    /// The "Server collection" section of the filter sheet.
    @Published public private(set) var collectionsState: CollectionsState = .idle
    @Published public var isLoading = true
    /// True until the load has read every item's status and pairing.
    @Published public private(set) var isResolving = false

    // Multi-Selection State
    @Published public var isSelectionMode = false
    @Published public var selectedIds = Set<String>()
    @Published public var batchStatusMessage: String? = nil

    private let defaults: UserDefaults
    private let albumSource: GalleryAlbumSource
    private let collectionsFetcher: ServerCollectionsFetching
    private let importAssets: @Sendable ([PendingImportItem], Set<String>) async -> Int
    private var albumTask: Task<Void, Never>?

    /// The selected albums that can be read, and their members.
    private struct AlbumSelection {
        let ids: Set<String>
        let members: Set<String>
    }
    /// `nil` until the selected albums have been read.
    private var albumSelection: AlbumSelection?

    /// Selected albums the current photo access does not show.
    var unavailableAlbumIds: [String] {
        guard let readable = albumSelection?.ids else { return [] }
        return filters.albumIds.subtracting(readable).sorted()
    }

    /// True while albums are selected but their members are not yet known.
    var isReadingAlbums: Bool { !filters.albumIds.isEmpty && albumSelection == nil }

    /// Banner shown above the grid while a server collection is active:
    /// items in its date range with status `NOT_ENQUEUED` or `FAILED`.
    public var collectionBanner: CollectionBanner? {
        guard filters.selectedCollection != nil, let range = filters.dateRange else { return nil }
        let missing = items.filter { item in
            item.hasResourceMetadata && range.contains(item.creationDate) && item.isMissingFromServer
        }
        return CollectionBanner(range: range, missing: missing)
    }

    init(
        defaults: UserDefaults = .standard,
        albumSource: GalleryAlbumSource = .photoKit,
        collectionsFetcher: ServerCollectionsFetching = BranchDamCoreBridge.shared,
        importAssets: @escaping @Sendable ([PendingImportItem], Set<String>) async -> Int = { items, forceReupload in
            await AppleCameraRollImportNotifier.shared.importAssets(items, forceReupload: forceReupload)
        }
    ) {
        self.defaults = defaults
        self.albumSource = albumSource
        self.collectionsFetcher = collectionsFetcher
        self.importAssets = importAssets
        self.grouping = defaults.string(forKey: BranchDamKeys.galleryGrouping.rawValue)
            .flatMap(GalleryGrouping.init(rawValue:)) ?? .day
        self.filters = GalleryFilters.load(from: defaults)
    }

    /// Scopes the Gallery to `collection`'s dates (a missing bound is
    /// open-ended) and remembers it with the other filters. A collection
    /// without usable dates is ignored.
    public func selectCollection(_ collection: ServerCollection) {
        guard let range = collection.dateRange() else { return }
        var next = filters
        next.dateRange = range
        next.selectedCollection = SelectedCollection(
            id: collection.id,
            name: collection.name,
            datesOnly: collection.hasOtherFilters
        )
        filters = next
    }

    /// Sets a manual date range (or clears it); either way the collection is dropped.
    public func setDateRange(_ range: GalleryDateRange?) {
        var next = filters
        next.dateRange = range
        next.selectedCollection = nil
        filters = next
    }

    /// Loads the server's collections for the filter sheet.
    public func loadCollections() async {
        if collectionsState == .loading { return }
        collectionsState = .loading
        do {
            let list = try await collectionsFetcher.listServerCollections()
            collectionsState = .loaded(list)
        } catch {
            if error is ServerAssetsEngineNotReady {
                collectionsState = .failed(String(localized: "branchDAM is not ready yet. Try again in a moment."))
                return
            }
            switch coreErrorCode(error.localizedDescription) {
            case CoreErrorCodes.serverUnsupported:
                collectionsState = .unsupported
            case CoreErrorCodes.authFailed:
                collectionsState = .authFailed
            default:
                collectionsState = .failed(error.localizedDescription)
            }
        }
    }

    private func updateVisibleItems() {
        // Showing nothing, not everything: batch actions act on what is shown.
        guard !isReadingAlbums else {
            visibleItems = []
            sections = []
            return
        }
        var effective = filters
        effective.albumIds = albumSelection?.ids ?? []
        visibleItems = Self.applyFilters(items, effective, albumMembers: albumSelection?.members ?? [])
        updateSections()
    }

    private func updateSections() {
        sections = Self.groupItems(visibleItems, by: grouping)
    }

    /// A hidden item must not stay selected for upload or reclaim.
    private func deselectHiddenItems() {
        // Until the albums are read, what is hidden is not known.
        guard !isReadingAlbums else { return }
        selectedIds.formIntersection(visibleItems.map(\.id))
    }

    /// Re-lists the albums and re-reads the members of the selected ones.
    func refreshAlbums() {
        albumTask?.cancel()
        let selected = filters.albumIds
        let source = albumSource
        albumTask = Task { [weak self] in
            let read = Task.detached(priority: .userInitiated) {
                source.snapshot(selected)
            }
            // A detached task does not inherit cancellation.
            let snapshot = await withTaskCancellationHandler {
                await read.value
            } onCancel: {
                read.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            self.apply(snapshot, selected: selected)
        }
    }

    private func apply(_ snapshot: GalleryAlbumSnapshot, selected: Set<String>) {
        albums = snapshot.albums
        let available = selected.intersection(snapshot.albums.map(\.id))
        if snapshot.isComplete && available != selected {
            // Deleted albums: forget them, which reads the remaining ones again.
            filters.albumIds = available
            return
        }
        albumSelection = AlbumSelection(ids: available, members: snapshot.members)
        updateVisibleItems()
        deselectHiddenItems()
    }

    /// Returns once no album read is pending.
    func waitForAlbums() async {
        var awaited: Task<Void, Never>?
        while let task = albumTask, task != awaited {
            awaited = task
            await task.value
        }
    }

    /// Groups `items` by local day or month in `calendar`, descending, using each
    /// item's captured `creationDate` (with `nil` dates placed in a final
    /// "Unknown date" section). Filters are applied by callers before grouping.
    nonisolated static func groupItems(
        _ items: [GalleryItem],
        by grouping: GalleryGrouping,
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> [GallerySection] {
        guard !items.isEmpty else { return [] }

        struct BucketKey: Hashable, Comparable {
            let year: Int
            let month: Int
            let day: Int

            static func < (lhs: BucketKey, rhs: BucketKey) -> Bool {
                if lhs.year != rhs.year { return lhs.year < rhs.year }
                if lhs.month != rhs.month { return lhs.month < rhs.month }
                return lhs.day < rhs.day
            }
        }

        var buckets: [BucketKey: (date: Date, items: [GalleryItem])] = [:]
        var undated: [GalleryItem] = []

        for item in items {
            guard let date = item.creationDate else {
                undated.append(item)
                continue
            }
            let components = calendar.dateComponents([.year, .month, .day], from: date)
            let year = components.year ?? 0
            let month = components.month ?? 0
            let day = grouping == .day ? (components.day ?? 0) : 0
            let key = BucketKey(year: year, month: month, day: day)
            if var existing = buckets[key] {
                existing.items.append(item)
                buckets[key] = existing
            } else {
                buckets[key] = (date: date, items: [item])
            }
        }

        let sortedKeys = buckets.keys.sorted(by: >)
        var result: [GallerySection] = sortedKeys.compactMap { key in
            guard let bucket = buckets[key] else { return nil }
            let monthLabel = formatMonthLabel(bucket.date, calendar: calendar)
            switch grouping {
            case .day:
                let id = String(format: "d-%04d-%02d-%02d", key.year, key.month, key.day)
                let title = formatDayLabel(bucket.date, now: now, calendar: calendar)
                return GallerySection(id: id, title: title, monthLabel: monthLabel, year: key.year, items: bucket.items)
            case .month:
                let id = String(format: "m-%04d-%02d", key.year, key.month)
                return GallerySection(id: id, title: monthLabel, monthLabel: monthLabel, year: key.year, items: bucket.items)
            }
        }

        if !undated.isEmpty {
            let unknownLabel = String(localized: "Unknown date")
            result.append(GallerySection(id: "unknown", title: unknownLabel, monthLabel: unknownLabel, year: nil, items: undated))
        }

        return result
    }

    nonisolated private static func formatMonthLabel(_ date: Date, calendar: Calendar) -> String {
        var style = Date.FormatStyle.dateTime.month(.wide).year()
        style.timeZone = calendar.timeZone
        if let locale = calendar.locale {
            style.locale = locale
        }
        return date.formatted(style)
    }

    nonisolated private static func formatDayLabel(_ date: Date, now: Date, calendar: Calendar) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return String(localized: "Today")
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "Yesterday")
        }
        var style = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        style.timeZone = calendar.timeZone
        if let locale = calendar.locale {
            style.locale = locale
        }
        return calendar.isDate(date, equalTo: now, toGranularity: .year)
            ? date.formatted(style)
            : date.formatted(style.year())
    }

    /// Maps a normalized scrubber position in `0...1` to a valid section index.
    nonisolated static func sectionIndex(forFraction fraction: CGFloat, count: Int) -> Int {
        guard count > 1 else { return 0 }
        let clamped = min(max(fraction, 0), 1)
        return Int((clamped * CGFloat(count - 1)).rounded())
    }

    /// Year tick positions for libraries spanning more than one year.
    nonisolated static func yearMarks(for sections: [GallerySection]) -> [(year: Int, fraction: CGFloat)] {
        guard sections.count > 1 else { return [] }
        var seen = Set<Int>()
        var marks: [(year: Int, fraction: CGFloat)] = []
        let denominator = CGFloat(sections.count - 1)
        for (index, section) in sections.enumerated() {
            guard let year = section.year, seen.insert(year).inserted else { continue }
            marks.append((year: year, fraction: CGFloat(index) / denominator))
        }
        return marks.count > 1 ? marks : []
    }

    /// Steps from `currentIndex` to the first section of the next (`direction > 0`)
    /// or previous (`direction < 0`) distinct month label.
    nonisolated static func stepMonth(from currentIndex: Int, direction: Int, in sections: [GallerySection]) -> Int {
        guard !sections.isEmpty else { return 0 }
        let clamped = min(max(currentIndex, 0), sections.count - 1)
        let currentLabel = sections[clamped].monthLabel
        if direction > 0 {
            for index in (clamped + 1)..<sections.count where sections[index].monthLabel != currentLabel {
                return index
            }
            return clamped
        } else if direction < 0 {
            var targetLabel: String?
            var targetIndex = clamped
            for index in stride(from: clamped - 1, through: 0, by: -1) {
                let label = sections[index].monthLabel
                if let targetLabel {
                    if label == targetLabel {
                        targetIndex = index
                    } else {
                        break
                    }
                } else if label != currentLabel {
                    targetLabel = label
                    targetIndex = index
                }
            }
            return targetIndex
        }
        return clamped
    }

    /// Values within a section are ORed, sections are ANDed, and an empty
    /// section constrains nothing.
    /// `albumMembers` holds the assets of any album in `filters.albumIds`.
    nonisolated static func applyFilters(_ items: [GalleryItem], _ filters: GalleryFilters,
                                         albumMembers: Set<String> = []) -> [GalleryItem] {
        guard filters.isActive else { return items }
        return items.filter { item in
            (filters.mediaTypes.isEmpty || filters.mediaTypes.contains { $0.matches(item) })
                && (filters.statuses.isEmpty || filters.statuses.contains { $0.matches(item) })
                && (!filters.favoritesOnly || item.isFavorite)
                && (!filters.pairsOnly || item.lineageStatus == "Paired" || item.lineageStatus == "RAW+JPEG")
                && (filters.dateRange?.contains(item.creationDate) ?? true)
                && (filters.albumIds.isEmpty || albumMembers.contains(item.id))
        }
    }

    nonisolated private static let batchSize = 200
    private var loadTask: Task<Void, Never>?

    private enum GalleryUpdate: Sendable {
        case initial([GalleryItem])
        case append([GalleryItem])
        case refine(Range<Int>, [GalleryItem])
    }

    public func load() async {
        guard !Task.isCancelled else { return }
        loadTask?.cancel()
        isLoading = true
        isResolving = true
        refreshAlbums()

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await Self.fetchItems { update in
                guard !Task.isCancelled else { return }
                switch update {
                case .initial(let batch):
                    self.items = batch
                    self.isLoading = false
                case .append(let batch):
                    self.items.append(contentsOf: batch)
                case .refine(let range, let batch):
                    self.items.replaceSubrange(range, with: batch)
                }
            }
        }
        loadTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        // A newer load owns the flag once it has replaced this one.
        if loadTask == task {
            isResolving = false
        }
    }

    public func toggleSelection(id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    public func toggleSectionSelection(_ section: GallerySection) {
        let ids = Set(section.items.map(\.id))
        guard !ids.isEmpty else { return }
        if ids.isSubset(of: selectedIds) {
            selectedIds.subtract(ids)
        } else {
            selectedIds.formUnion(ids)
        }
    }

    public func isSectionSelected(_ section: GallerySection) -> Bool {
        let ids = section.items.map(\.id)
        return !ids.isEmpty && ids.allSatisfy { selectedIds.contains($0) }
    }

    public func selectAll() {
        selectedIds = Set(visibleItems.map(\.id))
    }

    var selectedItems: [GalleryItem] {
        visibleItems.filter { selectedIds.contains($0.id) }
    }

    var isAllVisibleSelected: Bool {
        !visibleItems.isEmpty && selectedItems.count == visibleItems.count
    }

    public func clearSelection() {
        selectedIds.removeAll()
    }

    /// The items an upload of `items` queues. An item trashed on the server
    /// is left out unless `includeTrashed`: the user answered "Trashed on
    /// server — upload again?" with yes.
    nonisolated static func uploadTargets(_ items: [GalleryItem], includeTrashed: Bool) -> [GalleryItem] {
        items.filter { item in
            guard item.hasResourceMetadata else { return false }
            return item.isTrashedOnServer ? includeTrashed : !item.isBackedUp
        }
    }

    /// The local IDs one gallery item may be queued under: the asset itself
    /// and the companions it can have. A companion that was never queued is
    /// unknown to the core, which ignores it.
    nonisolated static func uploadLocalIDs(forAssetID id: String) -> [String] {
        [id,
         AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id),
         AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: id),
         AppleCameraRollImportNotifier.editLocalID(stillLocalID: id)]
    }

    /// What the server said about an asset: "trashed" when it or a companion
    /// is, else the asset's own state ("" when unknown).
    nonisolated static func effectiveServerState(id: String, states: [String: String]) -> String {
        let ids = uploadLocalIDs(forAssetID: id)
        if ids.contains(where: { states[$0] == "trashed" }) { return "trashed" }
        return states[id] ?? ""
    }

    /// Selected items that upload without asking.
    fileprivate var eligibleUploadCount: Int { Self.uploadTargets(selectedItems, includeTrashed: false).count }

    /// Selected items the server trashed (upload asks first).
    var selectedTrashedCount: Int { selectedItems.filter(\.isTrashedOnServer).count }

    /// Uploads the selection. Items trashed on the server are skipped unless
    /// `includeTrashed`; the caller asks the user first.
    public func batchUpload(includeTrashed: Bool = false) {
        let targets = Self.uploadTargets(selectedItems, includeTrashed: includeTrashed)
        guard !targets.isEmpty else { return }
        enqueueUpload(targets: targets)
    }

    /// Uploads exactly the items `collectionBanner` counts (in the active
    /// collection's date range with status `NOT_ENQUEUED` or `FAILED`).
    @discardableResult
    public func uploadCollectionMissing() -> Task<Void, Never>? {
        guard let banner = collectionBanner, !banner.missing.isEmpty else { return nil }
        return enqueueUpload(targets: banner.missing)
    }

    @discardableResult
    private func enqueueUpload(targets: [GalleryItem]) -> Task<Void, Never> {
        clearSelection()
        isSelectionMode = false
        let trashedAssetIDs = targets.filter(\.isTrashedOnServer).map(\.id)
        let requests: [PendingImportItem] = targets.map { item in
            let resources = PHAssetResource.assetResources(for: item.asset)
            let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .alternatePhoto }) ?? resources.first
            let filename = primary?.originalFilename ?? "IMG_\(item.id.prefix(8)).JPG"
            // PhotoKit's date wins; the filename date is only the fallback (#514).
            let unix = BranchDamCoreBridge.captureUnix(creationDate: item.asset.creationDate, filename: filename)
            return PendingImportItem(localId: item.id, filename: filename, capturedAtUnix: unix, createdAtUnix: 0)
        }
        let importer = importAssets

        // Each asset is staged to a real file before it is queued (the
        // engine can't read a "ph://" path), off the main actor.
        return Task {
            // Tell the core first, so the enqueue re-queues the completed row
            // and sends the bytes instead of answering from it.
            if !trashedAssetIDs.isEmpty {
                let ids = trashedAssetIDs.flatMap { Self.uploadLocalIDs(forAssetID: $0) }
                await BranchDamCoreBridge.shared.requestReuploadAsync(localIDs: ids)
            }
            let enqueuedCount = await importer(requests, Set(trashedAssetIDs))

            if enqueuedCount > 0 {
                BackgroundSyncManager.shared.triggerImmediateSync()
                self.batchStatusMessage = "Enqueued \(enqueuedCount) items for upload"
            } else {
                self.batchStatusMessage = "Selected items already backed up"
            }

            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self.batchStatusMessage = nil
        }
    }

    public func batchReclaim() {
        let targets = selectedItems

        clearSelection()
        isSelectionMode = false

        // Each reclaim re-checks the node with the server; keep those
        // round trips off the main actor.
        Task {
            var approvals = [ReclaimAssetApproval]()
            var keptReasons = [String]()
            for (index, item) in targets.enumerated() {
                // A large selection takes minutes; show that it is moving.
                self.batchStatusMessage = "Checking \(index + 1) of \(targets.count)…"
                let localId = item.id
                let decision = await Task.detached(priority: .userInitiated) {
                    AppleSafeSpaceManager.decideReclaim(localId: localId)
                }.value
                switch decision {
                case .delete(let approval):
                    approvals.append(approval)
                case .keep(let reason):
                    keptReasons.append(reason)
                }
            }

            let approved = approvals
            let result = await Task.detached(priority: .userInitiated) {
                AppleSafeSpaceManager.deleteApproved(approved)
            }.value
            var keptMessages = [String]()
            if result.kept > 0 {
                keptMessages.append(String(localized: "Kept \(result.kept): \(AppleSafeSpaceManager.assetChangedReason)"))
            }
            if let reason = keptReasons.first {
                keptMessages.append(String(localized: "Kept \(keptReasons.count): \(reason)"))
            }
            let keptMessage = keptMessages.joined(separator: ". ")
            let kept = keptMessages.isEmpty ? "" : ". " + keptMessage
            if result.failure != nil {
                self.batchStatusMessage = "Reclaim cancelled or failed" + kept
            } else if result.deleted > 0 {
                self.batchStatusMessage = "Reclaimed \(result.deleted) items" + kept
                await self.load()
            } else if result.kept > 0 {
                self.batchStatusMessage = keptMessage
            } else {
                self.batchStatusMessage = "No selected items eligible for reclaim" + kept
            }

            try? await Task.sleep(nanoseconds: 2_500_000_000)
            self.batchStatusMessage = nil
        }
    }

    struct AssetMetadata {
        let id: String
        let date: Date?
        let isVideo: Bool
        var resources: [Resource] = []

        struct Resource {
            let filename: String
            let type: PHAssetResourceType
        }

        var filename: String {
            let primary = AssetResourcePlan.primaryIndex(of: resourceTypes).map { resources[$0] }
            return (primary ?? resources.first)?.filename ?? "IMG_\(id.prefix(8)).JPG"
        }

        var resourceTypes: [PHAssetResourceType] { resources.map(\.type) }
        var isRaw: Bool { resources.contains { $0.filename.uppercased().hasSuffix(".DNG") } }
    }

    struct PairAnnotation: Equatable {
        let badge: String
        var derivativeLocalId: String? = nil
    }

    nonisolated static func dateOrdered(_ assets: [AssetMetadata]) -> [AssetMetadata] {
        assets.sorted { lhs, rhs in
            guard let left = lhs.date else { return false }
            guard let right = rhs.date else { return true }
            return left > right
        }
    }

    nonisolated static func pairAnnotations(for assets: [AssetMetadata]) -> [String: PairAnnotation] {
        let candidates = assets.filter {
            AssetResourcePlan.alternatePhotoIndex(of: $0.resourceTypes) == nil
        }
        let raws = candidates.filter(\.isRaw)
        guard !raws.isEmpty else { return [:] }
        let derivatives = candidates.filter { !$0.isRaw && !$0.isVideo }
        // Keep the detector's candidate order while avoiding a full scan for every RAW.
        let byStem = Dictionary(grouping: derivatives.indices) {
            ApplePairDetector.extractStem(derivatives[$0].filename)
        }
        let bySecond = Dictionary(grouping: derivatives.indices) {
            Int64(derivatives[$0].date?.timeIntervalSince1970 ?? 0)
        }

        var matched = Set<String>()
        var annotations: [String: PairAnnotation] = [:]
        for raw in raws {
            let filename = raw.filename
            let second = Int64(raw.date?.timeIntervalSince1970 ?? 0)
            var indexes = Set(byStem[ApplePairDetector.extractStem(filename)] ?? [])
            for nearby in (second - 2)...(second + 2) {
                indexes.formUnion(bySecond[nearby] ?? [])
            }
            let available = indexes.sorted().compactMap { index -> (id: String, filename: String, dateUnix: Int64)? in
                let asset = derivatives[index]
                guard !matched.contains(asset.id) else { return nil }
                return (asset.id, asset.filename, Int64(asset.date?.timeIntervalSince1970 ?? 0))
            }
            guard let pair = ApplePairDetector.findProRawPairs(
                masters: [(raw.id, filename, second)], derivatives: available
            ).first else { continue }
            matched.insert(pair.derivativeLocalId)
            annotations[raw.id] = PairAnnotation(badge: "Paired", derivativeLocalId: pair.derivativeLocalId)
            annotations[pair.derivativeLocalId] = PairAnnotation(badge: "RAW+JPEG")
        }
        return annotations
    }

    nonisolated private static func fetchItems(
        publish: @MainActor (GalleryUpdate) -> Void
    ) async {
        let options = PhotoKitAssetFetch.options(for: .discovery)
        options.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue
        )
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        let result = PHAsset.fetchAssets(with: options)

        var assets: [PHAsset] = []
        var metadata: [AssetMetadata] = []
        var undated: [PHAsset] = []
        var next = 0
        while next < result.count, assets.count < batchSize, !Task.isCancelled {
            let asset = result.object(at: next)
            next += 1
            if let date = asset.creationDate {
                assets.append(asset)
                metadata.append(AssetMetadata(id: asset.localIdentifier, date: date, isVideo: asset.mediaType == .video))
            } else {
                undated.append(asset)
            }
        }

        // If there are fewer than 200 dated assets, fill the first page with undated ones.
        let firstUndated = undated.prefix(batchSize - assets.count)
        for asset in firstUndated {
            assets.append(asset)
            metadata.append(AssetMetadata(id: asset.localIdentifier, date: nil, isVideo: asset.mediaType == .video))
        }
        undated.removeFirst(firstUndated.count)

        func placeholders(for range: Range<Int>) -> [GalleryItem] {
            range.map { index in
                GalleryItem(id: metadata[index].id, asset: assets[index], lineageStatus: "", isRaw: false,
                            isOffloaded: false, backupStatus: "NOT_ENQUEUED",
                            isVideo: assets[index].mediaType == .video, isFavorite: assets[index].isFavorite,
                            isLivePhoto: assets[index].mediaSubtypes.contains(.photoLive),
                            creationDate: assets[index].creationDate)
            }
        }

        let firstCount = assets.count
        await publish(.initial(placeholders(for: 0..<firstCount)))
        guard !Task.isCancelled, firstCount > 0 else { return }

        // PhotoKit already supplies descending dates. Order the remainder as values
        // too so missing creation dates always trail the dated assets.
        var remaining = undated
        while next < result.count, !Task.isCancelled {
            remaining.append(result.object(at: next))
            next += 1
        }
        guard !Task.isCancelled else { return }
        let remainingByID = Dictionary(uniqueKeysWithValues: remaining.map { ($0.localIdentifier, $0) })
        let ordered = dateOrdered(remaining.map {
            AssetMetadata(id: $0.localIdentifier, date: $0.creationDate, isVideo: $0.mediaType == .video)
        })
        assets.append(contentsOf: ordered.compactMap { remainingByID[$0.id] })
        metadata.append(contentsOf: ordered)
        if assets.count > firstCount {
            await publish(.append(placeholders(for: firstCount..<assets.count)))
        }

        guard !Task.isCancelled else { return }
        let statuses = BranchDamCoreBridge.shared.getAllMediaStatuses()
        // A failed read keeps the last good map: it must not read as "restored".
        let serverStates = ServerStatesCache.resolve(BranchDamCoreBridge.shared.loadServerStates())
        var refined: [GalleryItem] = []
        for start in stride(from: 0, to: assets.count, by: batchSize) {
            let range = start..<min(start + batchSize, assets.count)
            for index in range {
                guard !Task.isCancelled else { return }
                metadata[index].resources = PHAssetResource.assetResources(for: assets[index]).map {
                    AssetMetadata.Resource(filename: $0.originalFilename, type: $0.type)
                }
            }
            let batch = range.map { index in
                let meta = metadata[index]
                let types = meta.resourceTypes
                let hasAlternatePhoto = AssetResourcePlan.alternatePhotoIndex(of: types) != nil
                let primaryStatus = statuses[meta.id] ?? statuses["ph://\(meta.id)"] ?? statuses[meta.filename] ?? "NOT_ENQUEUED"
                let backupStatus = effectiveBackupStatus(
                    id: meta.id, hasAlternatePhoto: hasAlternatePhoto,
                    hasEdit: AssetResourcePlan.editIndex(of: types) != nil,
                    primaryStatus: primaryStatus, allStatuses: statuses
                )
                return GalleryItem(
                    id: meta.id, asset: assets[index],
                    lineageStatus: hasAlternatePhoto ? "RAW+JPEG" : (meta.isRaw ? "RAW" : "Unpaired"),
                    isRaw: meta.isRaw, isOffloaded: backupStatus == "OFFLOADED", backupStatus: backupStatus,
                    isVideo: meta.isVideo, isFavorite: assets[index].isFavorite,
                    isLivePhoto: assets[index].mediaSubtypes.contains(.photoLive),
                    creationDate: assets[index].creationDate,
                    serverState: effectiveServerState(id: meta.id, states: serverStates)
                )
            }
            refined.append(contentsOf: batch)
            await publish(.refine(range, batch))
        }

        // A RAW and its companion can straddle resource batches.
        guard !Task.isCancelled else { return }
        let annotations = pairAnnotations(for: metadata)
        if !annotations.isEmpty {
            let paired = refined.map { item in
                guard let annotation = annotations[item.id] else { return item }
                return GalleryItem(id: item.id, asset: item.asset, lineageStatus: annotation.badge,
                                   isRaw: item.isRaw, isOffloaded: item.isOffloaded,
                                   backupStatus: item.backupStatus, derivativeLocalId: annotation.derivativeLocalId,
                                   isVideo: item.isVideo, isFavorite: item.isFavorite, isLivePhoto: item.isLivePhoto,
                                   creationDate: item.creationDate, serverState: item.serverState)
            }
            await publish(.refine(0..<refined.count, paired))
        }
    }

    nonisolated static func effectiveBackupStatus(
        id: String,
        hasAlternatePhoto: Bool,
        hasEdit: Bool,
        primaryStatus: String,
        allStatuses: [String: String]
    ) -> String {
        var status = primaryStatus
        if hasAlternatePhoto {
            let altId = AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: id)
            let altStatus = allStatuses[altId]
                ?? allStatuses["ph://\(altId)"]
                ?? "NOT_ENQUEUED"
            status = combinedBackupStatus(primary: status, alternate: altStatus)
        }
        if hasEdit {
            let editId = AppleCameraRollImportNotifier.editLocalID(stillLocalID: id)
            let editStatus = allStatuses[editId]
                ?? allStatuses["ph://\(editId)"]
                ?? "NOT_ENQUEUED"
            status = combinedBackupStatus(primary: status, alternate: editStatus)
        }
        return status
    }

    nonisolated static func combinedBackupStatus(primary: String, alternate: String) -> String {
        let isDone: (String) -> Bool = { $0 == "COMPLETED" || $0 == "OFFLOADED" }
        if primary == "OFFLOADED" && alternate == "OFFLOADED" {
            return "OFFLOADED"
        }
        if isDone(primary) && isDone(alternate) {
            return "COMPLETED"
        }
        if primary == "FAILED" || alternate == "FAILED" {
            return "FAILED"
        }
        if primary == "IN_PROGRESS" || alternate == "IN_PROGRESS" {
            return "IN_PROGRESS"
        }
        if primary == "PENDING" || alternate == "PENDING" {
            return "PENDING"
        }
        return "NOT_ENQUEUED"
    }
}

@MainActor
private struct AssetThumbnailView: View {
    let asset: PHAsset
    @State private var image: UIImage? = nil

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color(.secondarySystemBackground)
            }
        }
        .task(id: asset.localIdentifier) {
            image = await loadThumbnail()
        }
    }

    private func loadThumbnail() async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.isNetworkAccessAllowed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 200, height: 200),
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

@MainActor
public struct GalleryView: View {
    @StateObject private var viewModel = GalleryViewModel()
    @State private var isShowingFilters = false
    @State private var showTrashedUploadPrompt = false
    @State private var showCollectionUploadConfirm = false
    @State private var isScrubberVisible = false
    @State private var isDraggingScrubber = false
    @State private var scrubberFraction: CGFloat = 0
    @State private var activeSectionIndex = 0
    @State private var scrollViewportHeight: CGFloat = 0
    @State private var lastScrollOffset: CGFloat? = nil
    @State private var scrubberHideTask: Task<Void, Never>? = nil

    public init() {}

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let collection = viewModel.filters.selectedCollection {
                    collectionChip(collection)
                    if let banner = viewModel.collectionBanner {
                        collectionBannerView(banner)
                    }
                } else if let range = viewModel.filters.dateRange {
                    dateRangeCapsule(range)
                }

                galleryContent

                if viewModel.isSelectionMode && !viewModel.selectedItems.isEmpty {
                    let trashedCount = viewModel.selectedTrashedCount
                    let eligibleUploadCount = viewModel.eligibleUploadCount + trashedCount
                    HStack(spacing: 16) {
                        Button {
                            if trashedCount > 0 {
                                showTrashedUploadPrompt = true
                            } else {
                                viewModel.batchUpload()
                            }
                        } label: {
                            Label("Upload (\(eligibleUploadCount))", systemImage: "icloud.and.arrow.up.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(eligibleUploadCount > 0 ? Color.accentColor : Color.secondary.opacity(0.3))
                                .foregroundColor(.white)
                                .cornerRadius(10)
                        }
                        .disabled(eligibleUploadCount == 0)

                        Button(role: .destructive) {
                            viewModel.batchReclaim()
                        } label: {
                            Label("Reclaim (\(viewModel.selectedItems.count))", systemImage: "trash.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.red.opacity(0.15))
                                .foregroundColor(.red)
                                .cornerRadius(10)
                        }
                    }
                    .padding()
                    .background(Color(UIColor.secondarySystemBackground))
                }

                if let batchMsg = viewModel.batchStatusMessage {
                    Text(batchMsg)
                        .font(.caption.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.8))
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                        .padding(.bottom, 8)
                }
            }
            .navigationTitle("Gallery")
            .navigationDestination(for: String.self) { id in
                if let item = viewModel.items.first(where: { $0.id == id && $0.hasResourceMetadata }) {
                    GalleryDetailView(item: item)
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if viewModel.isSelectionMode {
                        Button("Cancel") {
                            viewModel.isSelectionMode = false
                            viewModel.clearSelection()
                        }
                    } else if !viewModel.isLoading && !viewModel.items.isEmpty
                                && !((viewModel.isResolving || viewModel.isReadingAlbums)
                                     && viewModel.visibleItems.isEmpty) {
                        Text("\(viewModel.visibleItems.count) items")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        if viewModel.isSelectionMode {
                            Button(viewModel.isAllVisibleSelected ? "Deselect All" : "Select All") {
                                if viewModel.isAllVisibleSelected {
                                    viewModel.clearSelection()
                                } else {
                                    viewModel.selectAll()
                                }
                            }
                        } else {
                            Button("Select") {
                                viewModel.isSelectionMode = true
                            }
                            Button {
                                Task { await viewModel.load() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        Menu {
                            Picker("Group by", selection: $viewModel.grouping) {
                                ForEach(GalleryGrouping.allCases, id: \.self) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                        } label: {
                            Image(systemName: viewModel.grouping == .day ? "calendar.day.timeline.left" : "calendar")
                        }
                        .accessibilityLabel("Group by")
                        Button {
                            isShowingFilters = true
                        } label: {
                            Image(systemName: viewModel.filters.isActive
                                  ? "line.3.horizontal.decrease.circle.fill"
                                  : "line.3.horizontal.decrease.circle")
                        }
                        .accessibilityLabel("Filter")
                    }
                }
            }
            .sheet(isPresented: $isShowingFilters) {
                GalleryFilterSheet(
                    filters: $viewModel.filters,
                    albums: viewModel.albums,
                    unavailableAlbumIds: viewModel.unavailableAlbumIds,
                    collectionsState: viewModel.collectionsState,
                    onLoadCollections: { Task { await viewModel.loadCollections() } },
                    onSelectCollection: { viewModel.selectCollection($0) },
                    onSetDateRange: { viewModel.setDateRange($0) }
                )
            }
            .task {
                await viewModel.load()
            }
            .alert("Upload all", isPresented: $showCollectionUploadConfirm) {
                Button("Upload all") { viewModel.uploadCollectionMissing() }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let count = viewModel.collectionBanner?.count {
                    if count == 1 {
                        Text("Upload 1 item from this collection's dates that is not backed up?")
                    } else {
                        Text("Upload \(count) items from this collection's dates that are not backed up?")
                    }
                }
            }
            .confirmationDialog("Trashed on server — upload again?",
                                isPresented: $showTrashedUploadPrompt, titleVisibility: .visible) {
                Button("Upload again") { viewModel.batchUpload(includeTrashed: true) }
                if viewModel.eligibleUploadCount > 0 {
                    Button("Skip these") { viewModel.batchUpload(includeTrashed: false) }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func collectionChip(_ collection: SelectedCollection) -> some View {
        let label = collection.datesOnly
            ? String(localized: "\(collection.name) (dates only)")
            : collection.name
        return Button {
            viewModel.setDateRange(nil)
        } label: {
            HStack(spacing: 6) {
                Text(verbatim: label)
                Image(systemName: "xmark.circle.fill")
            }
            .font(.caption.bold())
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.15))
            .clipShape(Capsule())
        }
        .accessibilityLabel(Text("Clear collection"))
        .accessibilityValue(label)
        .padding(.vertical, 6)
    }

    private func collectionBannerView(_ banner: CollectionBanner) -> some View {
        HStack(spacing: 8) {
            if banner.count == 0 {
                Text("Everything in this collection's dates is backed up")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let dates = banner.range.collectionDateLabel()
                Text("\(dates) · \(banner.count) not backed up from this phone")
                    .font(.caption)
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Upload all") {
                    showCollectionUploadConfirm = true
                }
                .font(.caption.bold())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
        .cornerRadius(10)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }

    private func dateRangeCapsule(_ range: GalleryDateRange) -> some View {
        Button {
            viewModel.filters.dateRange = nil
        } label: {
            HStack(spacing: 6) {
                Text(range.label())
                Image(systemName: "xmark.circle.fill")
            }
            .font(.caption.bold())
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.accentColor.opacity(0.15))
            .clipShape(Capsule())
        }
        .accessibilityLabel(Text("Remove date filter"))
        .accessibilityValue(range.label())
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var galleryContent: some View {
        if viewModel.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.items.isEmpty {
            ContentUnavailableView(
                "No Media Found",
                systemImage: "photo.on.rectangle",
                description: Text("No photos or videos in your library.")
            )
        } else if viewModel.visibleItems.isEmpty {
            // Status and pair filters match only once an item has been read.
            if viewModel.isResolving || viewModel.isReadingAlbums {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView {
                    Label("No Matching Media", systemImage: "line.3.horizontal.decrease.circle")
                } description: {
                    Text("No photos or videos match the filters.")
                } actions: {
                    Button("Reset Filters") {
                        viewModel.filters = GalleryFilters()
                    }
                }
            }
        } else {
            ScrollViewReader { proxy in
                ZStack(alignment: .trailing) {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 110), spacing: 2)],
                            spacing: 2,
                            pinnedViews: [.sectionHeaders]
                        ) {
                            ForEach(viewModel.sections) { section in
                                Section {
                                    ForEach(section.items) { item in
                                        if viewModel.isSelectionMode {
                                            Button {
                                                viewModel.toggleSelection(id: item.id)
                                            } label: {
                                                galleryCardContent(for: item)
                                            }
                                        } else if item.hasResourceMetadata {
                                            NavigationLink(value: item.id) {
                                                galleryCardContent(for: item)
                                            }
                                        } else {
                                            galleryCardContent(for: item)
                                        }
                                    }
                                } header: {
                                    sectionHeader(section)
                                }
                            }
                        }
                        .padding(.horizontal, 2)
                        .background(
                            GeometryReader { contentProxy in
                                Color.clear.preference(
                                    key: GalleryScrollMetricsKey.self,
                                    value: GalleryScrollMetrics(
                                        offset: contentProxy.frame(in: .named("galleryScroll")).minY,
                                        contentHeight: contentProxy.size.height
                                    )
                                )
                            }
                        )
                    }
                    .coordinateSpace(name: "galleryScroll")
                    .background(
                        GeometryReader { viewportProxy in
                            Color.clear.preference(
                                key: GalleryViewportHeightKey.self,
                                value: viewportProxy.size.height
                            )
                        }
                    )
                    .onPreferenceChange(GalleryViewportHeightKey.self) { height in
                        scrollViewportHeight = height
                    }
                    .onPreferenceChange(GalleryScrollMetricsKey.self) { metrics in
                        guard !isDraggingScrubber else { return }
                        if let last = lastScrollOffset, abs(metrics.offset - last) > 0.5 {
                            let scrollable = max(metrics.contentHeight - scrollViewportHeight, 1)
                            let fraction = min(max(-metrics.offset / scrollable, 0), 1)
                            scrubberFraction = fraction
                            activeSectionIndex = GalleryViewModel.sectionIndex(
                                forFraction: fraction,
                                count: viewModel.sections.count
                            )
                            isScrubberVisible = true
                            scheduleScrubberHide()
                        }
                        lastScrollOffset = metrics.offset
                    }

                    if viewModel.sections.count > 1 {
                        dateScrubber(proxy: proxy, sections: viewModel.sections)
                    }
                }
            }
            .onDisappear {
                scrubberHideTask?.cancel()
                scrubberHideTask = nil
                isScrubberVisible = false
                isDraggingScrubber = false
            }
        }
    }

    @ViewBuilder
    private func sectionHeader(_ section: GallerySection) -> some View {
        Group {
            if viewModel.isSelectionMode {
                Button {
                    viewModel.toggleSectionSelection(section)
                } label: {
                    sectionHeaderContent(section)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(viewModel.isSectionSelected(section) ? .isSelected : [])
            } else {
                sectionHeaderContent(section)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .id(section.id)
    }

    private func sectionHeaderContent(_ section: GallerySection) -> some View {
        HStack(spacing: 8) {
            if viewModel.isSelectionMode {
                Image(systemName: viewModel.isSectionSelected(section) ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(viewModel.isSectionSelected(section) ? .accentColor : .secondary)
            }
            Text(section.title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.primary)
            Spacer()
        }
    }

    private func dateScrubber(proxy: ScrollViewProxy, sections: [GallerySection]) -> some View {
        let clampedIndex = min(max(activeSectionIndex, 0), sections.count - 1)
        let activeLabel = sections[clampedIndex].monthLabel
        let yearMarks = GalleryViewModel.yearMarks(for: sections)

        return GeometryReader { geo in
            let trackHeight = max(geo.size.height - 32, 1)
            let thumbY = 16 + min(max(scrubberFraction, 0), 1) * trackHeight

            ZStack(alignment: .trailing) {
                ForEach(yearMarks, id: \.year) { mark in
                    let markY = 16 + mark.fraction * trackHeight
                    HStack(spacing: 4) {
                        Text(String(mark.year))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.thinMaterial, in: Capsule())
                        Rectangle()
                            .fill(Color.secondary.opacity(0.6))
                            .frame(width: 6, height: 1)
                    }
                    .position(x: geo.size.width - 34, y: markY)
                }

                if isDraggingScrubber {
                    Text(activeLabel)
                        .font(.caption.bold())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThickMaterial, in: Capsule())
                        .shadow(radius: 3)
                        .fixedSize()
                        .position(x: geo.size.width - 108, y: thumbY)
                }

                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.secondary.opacity(0.25))
                    .frame(width: 4, height: trackHeight)
                    .position(x: geo.size.width - 10, y: 16 + trackHeight / 2)

                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: 8, height: 32)
                    .position(x: geo.size.width - 10, y: thumbY)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        scrubberHideTask?.cancel()
                        isScrubberVisible = true
                        isDraggingScrubber = true
                        let fraction = min(max((value.location.y - 16) / trackHeight, 0), 1)
                        scrubberFraction = fraction
                        let index = GalleryViewModel.sectionIndex(forFraction: fraction, count: sections.count)
                        activeSectionIndex = index
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            proxy.scrollTo(sections[index].id, anchor: .top)
                        }
                    }
                    .onEnded { _ in
                        isDraggingScrubber = false
                        scheduleScrubberHide()
                    }
            )
            .opacity(isScrubberVisible || isDraggingScrubber ? 1 : 0)
            .allowsHitTesting(isScrubberVisible || isDraggingScrubber)
            .animation(.easeInOut(duration: 0.2), value: isScrubberVisible || isDraggingScrubber)
        }
        .frame(width: 44)
        .padding(.vertical, 8)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Date scrubber")
        .accessibilityValue(activeLabel)
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 1 : -1
            let target = GalleryViewModel.stepMonth(from: clampedIndex, direction: delta, in: sections)
            guard target != clampedIndex else { return }
            activeSectionIndex = target
            scrubberFraction = sections.count > 1 ? CGFloat(target) / CGFloat(sections.count - 1) : 0
            isScrubberVisible = true
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(sections[target].id, anchor: .top)
            }
            scheduleScrubberHide()
        }
    }

    private func scheduleScrubberHide() {
        scrubberHideTask?.cancel()
        scrubberHideTask = Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            isScrubberVisible = false
        }
    }

    @ViewBuilder
    private func galleryCardContent(for item: GalleryItem) -> some View {
        ZStack(alignment: .topLeading) {
            AssetThumbnailView(asset: item.asset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if item.hasResourceMetadata {
                Text(item.lineageStatus)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(statusColor(item.lineageStatus))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    .padding(4)
            }

            if item.isRaw {
                HStack {
                    Spacer()
                    Text("RAW")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.9))
                        .foregroundColor(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
            }

            VStack {
                HStack {
                    Spacer()
                    if viewModel.isSelectionMode {
                        Image(systemName: viewModel.selectedIds.contains(item.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(viewModel.selectedIds.contains(item.id) ? .accentColor : .white.opacity(0.8))
                            .font(.system(size: 18))
                            .padding(4)
                    } else if item.isTrashedOnServer {
                        Image(systemName: "trash.circle.fill")
                            .foregroundColor(.orange)
                            .font(.system(size: 14))
                            .padding(4)
                            .accessibilityLabel("Trashed on server")
                    } else if item.isBackedUp {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.system(size: 14))
                            .padding(4)
                    } else if item.backupStatus == "FAILED" {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundColor(.red)
                            .font(.system(size: 14))
                            .padding(4)
                            .accessibilityLabel("Backup failed")
                    } else if item.isPendingUpload {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .foregroundColor(.blue)
                            .font(.system(size: 14))
                            .padding(4)
                    }
                }
                Spacer()
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipped()
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "RAW+JPEG", "Paired": return .green.opacity(0.85)
        case "RAW": return Color.accentColor.opacity(0.85)
        default: return Color.gray.opacity(0.7)
        }
    }
}

private struct GalleryFilterSheet: View {
    @Binding var filters: GalleryFilters
    let albums: [GalleryAlbum]
    let unavailableAlbumIds: [String]
    let collectionsState: CollectionsState
    let onLoadCollections: () -> Void
    let onSelectCollection: (ServerCollection) -> Void
    let onSetDateRange: (GalleryDateRange?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("Media Type")) {
                    ForEach(GalleryMediaTypeFilter.allCases, id: \.self) { type in
                        row(Text(type.title), isOn: filters.mediaTypes.contains(type)) {
                            filters.mediaTypes.formSymmetricDifference([type])
                        }
                    }
                }
                Section(header: Text("Backup Status")) {
                    ForEach(GalleryBackupStatusFilter.allCases, id: \.self) { status in
                        row(Text(status.title), isOn: filters.statuses.contains(status)) {
                            filters.statuses.formSymmetricDifference([status])
                        }
                    }
                }
                if !albums.isEmpty || !unavailableAlbumIds.isEmpty {
                    Section(header: Text("Albums")) {
                        ForEach(albums) { album in
                            row(Text(verbatim: album.title), isOn: filters.albumIds.contains(album.id)) {
                                filters.albumIds.formSymmetricDifference([album.id])
                            }
                        }
                        ForEach(unavailableAlbumIds, id: \.self) { id in
                            row(Text("Unavailable album"), isOn: true) {
                                filters.albumIds.remove(id)
                            }
                        }
                    }
                }
                Section(header: Text("Server collection")) {
                    collectionSectionContent
                }
                Section(header: Text("Date")) {
                    Toggle("Filter by date", isOn: isDateFiltered)
                    if let range = filters.dateRange, filters.selectedCollection == nil, range.isBounded {
                        // Moving one end past the other drags the other along.
                        DatePicker("From", selection: Binding(
                            get: { range.from },
                            set: { setDays(first: $0, last: max($0, range.lastInstant)) }
                        ), displayedComponents: .date)
                        DatePicker("To", selection: Binding(
                            get: { range.lastInstant },
                            set: { setDays(first: min($0, range.from), last: $0) }
                        ), displayedComponents: .date)
                    }
                }
                Section {
                    Toggle("Favorites only", isOn: $filters.favoritesOnly)
                    Toggle("RAW+JPEG pairs only", isOn: $filters.pairsOnly)
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Reset") {
                        filters = GalleryFilters()
                    }
                    .disabled(!filters.isActive)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { onLoadCollections() }
    }

    @ViewBuilder
    private var collectionSectionContent: some View {
        switch collectionsState {
        case .idle, .loading:
            HStack {
                ProgressView()
                Text("Loading collections")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        case .unsupported:
            Text("Update the branchDAM server to use collections")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .authFailed:
            Text("Device not authorised — re-pair it in Settings")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .failed(let message):
            HStack {
                Text("Could not load collections: \(message)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Retry", action: onLoadCollections)
            }
        case .loaded(let collections):
            if collections.isEmpty {
                Text("No collections on the server")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                ForEach(collections) { collection in
                    let usable = collection.hasDateRange
                    let isSelected = filters.selectedCollection?.id == collection.id
                    Button {
                        onSelectCollection(collection)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: collection.name)
                                    .foregroundColor(usable ? .primary : .secondary)
                                if !usable {
                                    Text("No date range")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .disabled(!usable)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    /// Turning it on starts with the past month; either way clears any selected collection.
    private var isDateFiltered: Binding<Bool> {
        Binding(
            get: { filters.dateRange != nil && filters.selectedCollection == nil },
            set: { isOn in
                if isOn {
                    let now = Date()
                    setDays(first: Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now, last: now)
                } else {
                    onSetDateRange(nil)
                }
            }
        )
    }

    private func setDays(first: Date, last: Date) {
        onSetDateRange(.ofLocalDays(first: first, last: last, calendar: .current))
    }

    private func row(_ title: Text, isOn: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                title
                    .foregroundColor(.primary)
                Spacer()
                if isOn {
                    Image(systemName: "checkmark")
                }
            }
        }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}


private struct GalleryScrollMetrics: Equatable {
    let offset: CGFloat
    let contentHeight: CGFloat
}

private struct GalleryScrollMetricsKey: PreferenceKey {
    static let defaultValue = GalleryScrollMetrics(offset: 0, contentHeight: 0)
    static func reduce(value: inout GalleryScrollMetrics, nextValue: () -> GalleryScrollMetrics) {
        value = nextValue()
    }
}

private struct GalleryViewportHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// The last server-state map the core returned, so a failed read (engine
/// closed, DB error) leaves the Trashed badges as they were.
enum ServerStatesCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: [String: String] = [:]

    /// `fresh` when the read succeeded (and remembers it), else the last good map.
    static func resolve(_ fresh: [String: String]?) -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        if let fresh { last = fresh }
        return last
    }
}
