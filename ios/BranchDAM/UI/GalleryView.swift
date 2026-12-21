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
    var hasResourceMetadata: Bool { !lineageStatus.isEmpty }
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

    public func selectedCount(_ selectedIds: Set<String>) -> Int {
        items.reduce(0) { $0 + (selectedIds.contains($1.id) ? 1 : 0) }
    }
}

public enum SectionSelection: Equatable, Sendable {
    case none, partial, all
}

public func sectionSelectionState(section: GallerySection, selectedIds: Set<String>) -> SectionSelection {
    guard !section.items.isEmpty else { return .none }
    switch section.selectedCount(selectedIds) {
    case 0: return .none
    case section.items.count: return .all
    default: return .partial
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
        let state = sectionSelectionState(section: section, selectedIds: viewModel.selectedIds)
        Group {
            if viewModel.isSelectionMode {
                Button {
                    viewModel.toggleSectionSelection(section)
                } label: {
                    sectionHeaderContent(section, selectionState: state)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .accessibilityAddTraits(.isButton)
                .accessibilityValue(sectionSelectionValue(state))
                .accessibilityHint(sectionSelectionHint(state))
            } else {
                sectionHeaderContent(section, selectionState: state)
                    .contentShape(Rectangle())
                    .onLongPressGesture {
                        viewModel.beginSelection(with: section)
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .id(section.id)
    }

    private func sectionHeaderContent(_ section: GallerySection, selectionState state: SectionSelection) -> some View {
        HStack(spacing: 8) {
            Text(section.title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.primary)
            Spacer()
            if viewModel.isSelectionMode {
                if state != .none {
                    let count = section.selectedCount(viewModel.selectedIds)
                    Text("\(count) of \(section.items.count)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }
                Image(systemName: sectionSelectionIcon(state))
                    .foregroundColor(state == .none ? .secondary : .accentColor)
            }
        }
        .contentShape(Rectangle())
    }

    private func sectionSelectionIcon(_ state: SectionSelection) -> String {
        switch state {
        case .none: return "circle"
        case .partial: return "minus.circle.fill"
        case .all: return "checkmark.circle.fill"
        }
    }

    private func sectionSelectionValue(_ state: SectionSelection) -> LocalizedStringKey {
        switch state {
        case .none: return "none selected"
        case .partial: return "some selected"
        case .all: return "all selected"
        }
    }

    private func sectionSelectionHint(_ state: SectionSelection) -> LocalizedStringKey {
        switch state {
        case .all: return "Deselects all items in this group"
        case .none, .partial: return "Selects all items in this group"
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
