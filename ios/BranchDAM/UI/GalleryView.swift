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

    func contains(_ date: Date?) -> Bool {
        guard let date else { return false }
        return date >= from && date < toExclusive
    }

    func label(now: Date = Date(), calendar: Calendar = .current) -> String {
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

public struct GalleryFilters: Equatable, Sendable {
    public var mediaTypes: Set<GalleryMediaTypeFilter> = []
    public var statuses: Set<GalleryBackupStatusFilter> = []
    public var favoritesOnly = false
    public var pairsOnly = false
    public var dateRange: GalleryDateRange?
    /// Selected `PHAssetCollection.localIdentifier`s. Empty = all.
    public var albumIds: Set<String> = []

    public init(mediaTypes: Set<GalleryMediaTypeFilter> = [], statuses: Set<GalleryBackupStatusFilter> = [],
                favoritesOnly: Bool = false, pairsOnly: Bool = false, dateRange: GalleryDateRange? = nil,
                albumIds: Set<String> = []) {
        self.mediaTypes = mediaTypes
        self.statuses = statuses
        self.favoritesOnly = favoritesOnly
        self.pairsOnly = pairsOnly
        self.dateRange = dateRange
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
        return GalleryFilters(
            mediaTypes: values(.galleryFilterMediaTypes),
            statuses: values(.galleryFilterStatuses),
            favoritesOnly: defaults.bool(forKey: BranchDamKeys.galleryFilterFavorites.rawValue),
            pairsOnly: defaults.bool(forKey: BranchDamKeys.galleryFilterPairs.rawValue),
            dateRange: dateRange,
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
    }
}

@MainActor
public class GalleryViewModel: ObservableObject {
    @Published public var items: [GalleryItem] = [] {
        didSet { updateVisibleItems() }
    }
    /// `items` that pass `filters`: what the grid shows and batch actions act on.
    @Published public private(set) var visibleItems: [GalleryItem] = []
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
    @Published public var isLoading = true
    /// True until the load has read every item's status and pairing.
    @Published public private(set) var isResolving = false

    // Multi-Selection State
    @Published public var isSelectionMode = false
    @Published public var selectedIds = Set<String>()
    @Published public var batchStatusMessage: String? = nil

    private let defaults: UserDefaults
    private let albumSource: GalleryAlbumSource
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

    public init(defaults: UserDefaults = .standard, albumSource: GalleryAlbumSource = .photoKit) {
        self.defaults = defaults
        self.albumSource = albumSource
        self.filters = GalleryFilters.load(from: defaults)
    }

    private func updateVisibleItems() {
        // Showing nothing, not everything: batch actions act on what is shown.
        guard !isReadingAlbums else {
            visibleItems = []
            return
        }
        var effective = filters
        effective.albumIds = albumSelection?.ids ?? []
        visibleItems = Self.applyFilters(items, effective, albumMembers: albumSelection?.members ?? [])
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
        let versionPrefix = AssetResourcePlan.editVersionPrefix(assetID: id)
        if states.contains(where: { $0.value == "trashed" && $0.key.hasPrefix(versionPrefix) }) { return "trashed" }
        return states[id] ?? ""
    }

    /// `uploadLocalIDs` plus the versioned edit renditions ("<id>/edit/<hash>")
    /// the server has a state for.
    nonisolated static func reuploadLocalIDs(forAssetID id: String, states: [String: String]) -> [String] {
        let prefix = AssetResourcePlan.editVersionPrefix(assetID: id)
        return uploadLocalIDs(forAssetID: id) + states.keys.filter { $0.hasPrefix(prefix) }.sorted()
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
        let trashedAssetIDs = targets.filter(\.isTrashedOnServer).map(\.id)
        let requests: [PendingImportItem] = targets.map { item in
            let resources = PHAssetResource.assetResources(for: item.asset)
            let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .alternatePhoto }) ?? resources.first
            let filename = primary?.originalFilename ?? "IMG_\(item.id.prefix(8)).JPG"
            let unix = Int64(item.asset.creationDate?.timeIntervalSince1970 ?? 0)
            return PendingImportItem(localId: item.id, filename: filename, capturedAtUnix: unix, createdAtUnix: 0)
        }

        clearSelection()
        isSelectionMode = false

        // Each asset is staged to a real file before it is queued (the
        // engine can't read a "ph://" path), off the main actor.
        Task {
            // Tell the core first, so the enqueue re-queues the completed row
            // and sends the bytes instead of answering from it.
            if !trashedAssetIDs.isEmpty {
                let states = await BranchDamCoreBridge.shared.getServerStatesAsync()
                let ids = trashedAssetIDs.flatMap { Self.reuploadLocalIDs(forAssetID: $0, states: states) }
                await BranchDamCoreBridge.shared.requestReuploadAsync(localIDs: ids)
            }
            let enqueuedCount = await AppleCameraRollImportNotifier.shared.importAssets(requests, forceReupload: !trashedAssetIDs.isEmpty)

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

    public init() {}

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if let range = viewModel.filters.dateRange {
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
                GalleryFilterSheet(filters: $viewModel.filters, albums: viewModel.albums,
                                   unavailableAlbumIds: viewModel.unavailableAlbumIds)
            }
            .task {
                await viewModel.load()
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
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 110), spacing: 2)],
                    spacing: 2
                ) {
                    ForEach(viewModel.visibleItems) { item in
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
                }
                .padding(.horizontal, 2)
            }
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
                Section(header: Text("Date")) {
                    Toggle("Filter by date", isOn: isDateFiltered)
                    if let range = filters.dateRange {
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
    }

    /// Turning it on starts with the past month.
    private var isDateFiltered: Binding<Bool> {
        Binding(
            get: { filters.dateRange != nil },
            set: { isOn in
                if isOn {
                    let now = Date()
                    setDays(first: Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now, last: now)
                } else {
                    filters.dateRange = nil
                }
            }
        )
    }

    private func setDays(first: Date, last: Date) {
        filters.dateRange = .ofLocalDays(first: first, last: last, calendar: .current)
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
