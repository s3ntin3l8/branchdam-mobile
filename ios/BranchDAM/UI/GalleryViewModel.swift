import Combine
import Foundation
import Photos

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
    private let importAssets: @Sendable (
        [PendingImportItem],
        Set<String>,
        (@Sendable (_ done: Int, _ total: Int) -> Void)?,
        (@Sendable () -> Void)?
    ) async -> ImportOutcome
    private let triggerSync: @Sendable () -> Void
    private let loadMediaStatuses: @Sendable () -> [String: String]?
    private let loadServerStates: @Sendable () -> [String: String]?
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
        importAssets: @escaping @Sendable (
            [PendingImportItem],
            Set<String>,
            (@Sendable (_ done: Int, _ total: Int) -> Void)?,
            (@Sendable () -> Void)?
        ) async -> ImportOutcome = { items, forceReupload, progress, onFirstQueued in
            await AppleCameraRollImportNotifier.shared.importAssets(
                items,
                forceReupload: forceReupload,
                progress: progress,
                onFirstQueued: onFirstQueued
            )
        },
        triggerSync: @escaping @Sendable () -> Void = {
            BackgroundSyncManager.shared.triggerImmediateSync()
        },
        loadMediaStatuses: @escaping @Sendable () -> [String: String]? = {
            BranchDamCoreBridge.shared.loadAllMediaStatuses()
        },
        loadServerStates: @escaping @Sendable () -> [String: String]? = {
            BranchDamCoreBridge.shared.loadServerStates()
        }
    ) {
        self.defaults = defaults
        self.albumSource = albumSource
        self.collectionsFetcher = collectionsFetcher
        self.importAssets = importAssets
        self.triggerSync = triggerSync
        self.loadMediaStatuses = loadMediaStatuses
        self.loadServerStates = loadServerStates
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
            case CoreErrorCodes.accountDisabled:
                collectionsState = .accountDisabled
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
            let bubbleLabel = formatShortMonthLabel(bucket.date, calendar: calendar)
            switch grouping {
            case .day:
                let id = String(format: "d-%04d-%02d-%02d", key.year, key.month, key.day)
                let title = formatDayLabel(bucket.date, now: now, calendar: calendar)
                return GallerySection(
                    id: id,
                    title: title,
                    monthLabel: monthLabel,
                    bubbleLabel: bubbleLabel,
                    year: key.year,
                    items: bucket.items
                )
            case .month:
                let id = String(format: "m-%04d-%02d", key.year, key.month)
                return GallerySection(
                    id: id,
                    title: monthLabel,
                    monthLabel: monthLabel,
                    bubbleLabel: bubbleLabel,
                    year: key.year,
                    items: bucket.items
                )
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

    nonisolated private static func formatShortMonthLabel(_ date: Date, calendar: Calendar) -> String {
        var style = Date.FormatStyle.dateTime.month(.abbreviated).year()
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

    public func beginSelection(with section: GallerySection) {
        let ids = Set(section.items.map(\.id))
        guard !ids.isEmpty else { return }
        isSelectionMode = true
        selectedIds.formUnion(ids)
    }

    public func isSectionSelected(_ section: GallerySection) -> Bool {
        sectionSelectionState(section: section, selectedIds: selectedIds) == .all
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
    var eligibleUploadCount: Int { Self.uploadTargets(selectedItems, includeTrashed: false).count }

    /// Selected items the server trashed (upload asks first).
    var selectedTrashedCount: Int { selectedItems.filter(\.isTrashedOnServer).count }

    nonisolated static func queuingStatusMessage(done: Int, total: Int) -> String {
        String(localized: "Queuing \(done) of \(total)…")
    }

    nonisolated static func uploadFinishedMessage(queued: Int, total: Int) -> String {
        let failed = max(0, total - queued)
        if queued > 0 && failed > 0 {
            return String(localized: "\(queued) queued, \(failed) failed")
        } else if queued > 0 {
            return String(localized: "\(queued) queued for upload")
        } else if failed > 0 {
            return String(localized: "\(failed) failed")
        } else {
            return String(localized: "Selected items already backed up")
        }
    }

    /// `uploadFinishedMessage`, with what waits for the import budget
    /// reported as waiting rather than failed.
    nonisolated static func uploadResultMessage(_ outcome: ImportOutcome, total: Int) -> String {
        guard let waiting = outcome.waitingMessage else {
            return uploadFinishedMessage(queued: outcome.queued, total: total)
        }
        if outcome.queued > 0 {
            return uploadFinishedMessage(queued: outcome.queued, total: total - outcome.waiting) + ". " + waiting
        }
        let failed = total - outcome.waiting
        return failed > 0 ? String(localized: "\(failed) failed") + ". " + waiting : waiting
    }

    /// Uploads the selection. Items trashed on the server are skipped unless
    /// `includeTrashed`; the caller asks the user first.
    @discardableResult
    public func batchUpload(includeTrashed: Bool = false) -> Task<Void, Never>? {
        let targets = Self.uploadTargets(selectedItems, includeTrashed: includeTrashed)
        guard !targets.isEmpty else { return nil }
        return enqueueUpload(targets: targets)
    }

    /// Uploads exactly the items `collectionBanner` counts (in the active
    /// collection's date range with status `NOT_ENQUEUED` or `FAILED`).
    @discardableResult
    public func uploadCollectionMissing() -> Task<Void, Never>? {
        guard let banner = collectionBanner, !banner.missing.isEmpty else { return nil }
        return enqueueUpload(targets: banner.missing)
    }

    private func markItemsPending(_ targetIDs: Set<String>) {
        items = items.map { item in
            guard targetIDs.contains(item.id) else { return item }
            return GalleryItem(
                id: item.id,
                asset: item.asset,
                lineageStatus: item.lineageStatus,
                isRaw: item.isRaw,
                isOffloaded: false,
                backupStatus: "PENDING",
                derivativeLocalId: item.derivativeLocalId,
                isVideo: item.isVideo,
                isFavorite: item.isFavorite,
                isLivePhoto: item.isLivePhoto,
                creationDate: item.creationDate,
                serverState: item.serverState
            )
        }
    }

    private func refreshStatuses(for targets: [PendingImportItem]) async {
        let targetIDs = Set(targets.map(\.localId))
        let currentItems = items.filter { targetIDs.contains($0.id) }
        let fetchStatuses = loadMediaStatuses
        let fetchServerStates = loadServerStates

        let updates: [String: (backupStatus: String, serverState: String?)]? = await Task.detached(priority: .userInitiated) {
            guard let statuses = fetchStatuses() else { return nil }
            let serverStates = fetchServerStates()
            var result: [String: (backupStatus: String, serverState: String?)] = [:]
            result.reserveCapacity(currentItems.count)
            for item in currentItems {
                let resources = PHAssetResource.assetResources(for: item.asset)
                let types = resources.map(\.type)
                let hasPairedVideo = types.contains(.pairedVideo)
                let hasAlternatePhoto = AssetResourcePlan.alternatePhotoIndex(of: types) != nil
                let hasEdit = AssetResourcePlan.editIndex(of: types) != nil
                let primaryStatus = Self.primaryBackupStatus(id: item.id, allStatuses: statuses)
                let backupStatus = Self.effectiveBackupStatus(
                    id: item.id,
                    hasPairedVideo: hasPairedVideo,
                    hasAlternatePhoto: hasAlternatePhoto,
                    hasEdit: hasEdit,
                    primaryStatus: primaryStatus,
                    allStatuses: statuses
                )
                let serverState = serverStates.map { Self.effectiveServerState(id: item.id, states: $0) }
                result[item.id] = (backupStatus: backupStatus, serverState: serverState)
            }
            return result
        }.value

        // A failed status read is not an empty map: keep the existing PENDING marks.
        guard let updates else { return }

        items = items.map { item in
            guard let update = updates[item.id] else { return item }
            return GalleryItem(
                id: item.id,
                asset: item.asset,
                lineageStatus: item.lineageStatus,
                isRaw: item.isRaw,
                isOffloaded: update.backupStatus == "OFFLOADED",
                backupStatus: update.backupStatus,
                derivativeLocalId: item.derivativeLocalId,
                isVideo: item.isVideo,
                isFavorite: item.isFavorite,
                isLivePhoto: item.isLivePhoto,
                creationDate: item.creationDate,
                serverState: update.serverState ?? item.serverState
            )
        }
    }

    @discardableResult
    private func enqueueUpload(targets: [GalleryItem]) -> Task<Void, Never> {
        clearSelection()
        isSelectionMode = false
        let targetIDs = Set(targets.map(\.id))
        let total = targets.count
        let trashedAssetIDs = targets.filter(\.isTrashedOnServer).map(\.id)
        let requests: [PendingImportItem] = targets.map { item in
            let resources = PHAssetResource.assetResources(for: item.asset)
            let primary = resources.first(where: { $0.type == .photo || $0.type == .video || $0.type == .alternatePhoto }) ?? resources.first
            let filename = primary?.originalFilename ?? "IMG_\(item.id.prefix(8)).JPG"
            // PhotoKit's date wins; the filename date is only the fallback (#514).
            let unix = BranchDamCoreBridge.captureUnix(creationDate: item.asset.creationDate, filename: filename)
            return PendingImportItem(localId: item.id, filename: filename, capturedAtUnix: unix, createdAtUnix: 0)
        }
        // Mark items queued at once before the async import Task starts.
        markItemsPending(targetIDs)
        batchStatusMessage = Self.queuingStatusMessage(done: 0, total: total)

        let importer = importAssets
        let syncTrigger = triggerSync
        let batchState = UploadBatchState()

        // Each asset is staged to a real file before it is queued (the
        // engine can't read a "ph://" path), off the main actor.
        return Task { [weak self] in
            // Tell the core first, so the enqueue re-queues the completed row
            // and sends the bytes instead of answering from it.
            if !trashedAssetIDs.isEmpty {
                let ids = trashedAssetIDs.flatMap { Self.uploadLocalIDs(forAssetID: $0) }
                await BranchDamCoreBridge.shared.requestReuploadAsync(localIDs: ids)
            }
            let outcome = await importer(
                requests,
                Set(trashedAssetIDs),
                { [weak self] done, total in
                    Task { @MainActor in
                        guard let self, batchState.shouldDisplayProgress(done: done) else { return }
                        self.batchStatusMessage = Self.queuingStatusMessage(done: done, total: total)
                    }
                },
                {
                    syncTrigger()
                }
            )
            batchState.markFinished()

            guard let self else { return }
            await self.refreshStatuses(for: requests)

            // What waits for staged copies to upload needs a sync too.
            if outcome.queued > 0 || outcome.waiting > 0 {
                syncTrigger()
            }
            self.batchStatusMessage = Self.uploadResultMessage(outcome, total: total)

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
                let primaryStatus = primaryBackupStatus(id: meta.id, allStatuses: statuses)
                let backupStatus = effectiveBackupStatus(
                    id: meta.id, hasPairedVideo: types.contains(.pairedVideo),
                    hasAlternatePhoto: hasAlternatePhoto,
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

    /// Looks up by asset id only: camera filenames repeat.
    nonisolated static func primaryBackupStatus(id: String, allStatuses: [String: String]) -> String {
        allStatuses[id] ?? allStatuses["ph://\(id)"] ?? "NOT_ENQUEUED"
    }

    nonisolated static func effectiveBackupStatus(
        id: String,
        hasPairedVideo: Bool,
        hasAlternatePhoto: Bool,
        hasEdit: Bool,
        primaryStatus: String,
        allStatuses: [String: String]
    ) -> String {
        var status = primaryStatus
        if hasPairedVideo {
            let videoId = AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id)
            let videoStatus = allStatuses[videoId]
                ?? allStatuses["ph://\(videoId)"]
                ?? "NOT_ENQUEUED"
            status = combinedBackupStatus(primary: status, alternate: videoStatus)
        }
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
private final class UploadBatchState {
    private var finished = false
    private var highestDone = 0

    func shouldDisplayProgress(done: Int) -> Bool {
        guard !finished, done > highestDone else { return false }
        highestDone = done
        return true
    }

    func markFinished() {
        finished = true
    }
}
