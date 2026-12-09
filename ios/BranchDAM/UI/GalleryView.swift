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

    public var isBackedUp: Bool { backupStatus == "COMPLETED" || isOffloaded }
    public var isPendingUpload: Bool { backupStatus == "PENDING" || backupStatus == "IN_PROGRESS" }

    public init(id: String, asset: PHAsset, lineageStatus: String, isRaw: Bool, isOffloaded: Bool, backupStatus: String, derivativeLocalId: String? = nil) {
        self.id = id
        self.asset = asset
        self.lineageStatus = lineageStatus
        self.isRaw = isRaw
        self.isOffloaded = isOffloaded
        self.backupStatus = backupStatus
        self.derivativeLocalId = derivativeLocalId
    }

    public static func == (lhs: GalleryItem, rhs: GalleryItem) -> Bool {
        lhs.id == rhs.id && lhs.lineageStatus == rhs.lineageStatus && lhs.isOffloaded == rhs.isOffloaded && lhs.backupStatus == rhs.backupStatus && lhs.derivativeLocalId == rhs.derivativeLocalId
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

@MainActor
public class GalleryViewModel: ObservableObject {
    @Published public var items: [GalleryItem] = []
    @Published public var isLoading = true
    @Published public var loadError: String? = nil

    // Multi-Selection State
    @Published public var isSelectionMode = false
    @Published public var selectedIds = Set<String>()
    @Published public var batchStatusMessage: String? = nil

    public init() {}

    public func load() async {
        isLoading = true
        loadError = nil
        do {
            items = try await Task.detached(priority: .userInitiated) {
                try await GalleryViewModel.fetchItems()
            }.value
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    public func toggleSelection(id: String) {
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    public func selectAll() {
        selectedIds = Set(items.map { $0.id })
    }

    public func clearSelection() {
        selectedIds.removeAll()
    }

    public func batchUpload() {
        let targets = items.filter { selectedIds.contains($0.id) && !$0.isBackedUp }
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
            let enqueuedCount = await AppleCameraRollImportNotifier.shared.importAssets(requests)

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
        let targets = items.filter { selectedIds.contains($0.id) }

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

    nonisolated private static func fetchItems() async throws -> [GalleryItem] {
        let fetchOptions = PhotoKitAssetFetch.options(for: .discovery)
        fetchOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        fetchOptions.fetchLimit = 500

        let imageResult = PHAsset.fetchAssets(with: .image, options: fetchOptions)
        let videoResult = PHAsset.fetchAssets(with: .video, options: fetchOptions)

        var assets: [PHAsset] = []
        imageResult.enumerateObjects { asset, _, _ in assets.append(asset) }
        videoResult.enumerateObjects { asset, _, _ in assets.append(asset) }

        typealias AssetMeta = (id: String, filename: String, dateUnix: Int64, isRaw: Bool, hasAlternatePhoto: Bool, hasEdit: Bool, asset: PHAsset)
        let metas: [AssetMeta] = assets.map { asset in
            let resources = PHAssetResource.assetResources(for: asset)
            let types = resources.map(\.type)
            let primary = AssetResourcePlan.primaryIndex(of: types).map { resources[$0] } ?? resources.first
            let filename = primary?.originalFilename ?? "IMG_\(asset.localIdentifier.prefix(8)).JPG"
            let dateUnix = Int64(asset.creationDate?.timeIntervalSince1970 ?? 0)
            let hasAlternatePhoto = AssetResourcePlan.alternatePhotoIndex(of: types) != nil
            let hasEdit = AssetResourcePlan.editIndex(of: types) != nil
            let isRaw = filename.uppercased().hasSuffix(".DNG") || resources.contains(where: { $0.originalFilename.uppercased().hasSuffix(".DNG") })
            return (id: asset.localIdentifier, filename: filename, dateUnix: dateUnix, isRaw: isRaw, hasAlternatePhoto: hasAlternatePhoto, hasEdit: hasEdit, asset: asset)
        }

        let raws = metas.filter { $0.isRaw && !$0.hasAlternatePhoto }.map { (id: $0.id, filename: $0.filename, dateUnix: $0.dateUnix) }
        let jpegs = metas.filter { !$0.isRaw && !$0.hasAlternatePhoto && $0.asset.mediaType == .image }
            .map { (id: $0.id, filename: $0.filename, dateUnix: $0.dateUnix) }
        let pairs = ApplePairDetector.findProRawPairs(masters: raws, derivatives: jpegs)

        var pairedRawIds = Set<String>()
        var pairedJpegIds = Set<String>()
        var rawToJpegMap = [String: String]()
        for pair in pairs {
            pairedRawIds.insert(pair.masterLocalId)
            pairedJpegIds.insert(pair.derivativeLocalId)
            rawToJpegMap[pair.masterLocalId] = pair.derivativeLocalId
        }

        let allStatuses = BranchDamCoreBridge.shared.getAllMediaStatuses()
        var galleryItems = [GalleryItem]()

        for meta in metas {
            let metaLocalId = "ph://\(meta.id)"
            let primaryStatus = allStatuses[meta.id]
                ?? allStatuses[metaLocalId]
                ?? allStatuses[meta.filename]
                ?? "NOT_ENQUEUED"
            let backupStatus = Self.effectiveBackupStatus(
                id: meta.id,
                hasAlternatePhoto: meta.hasAlternatePhoto,
                hasEdit: meta.hasEdit,
                primaryStatus: primaryStatus,
                allStatuses: allStatuses
            )
            let isOffloaded = backupStatus == "OFFLOADED"
            if pairedRawIds.contains(meta.id) || pairedRawIds.contains(metaLocalId) {
                let derivativeId = rawToJpegMap[meta.id] ?? rawToJpegMap[metaLocalId]
                galleryItems.append(
                    GalleryItem(
                        id: meta.id,
                        asset: meta.asset,
                        lineageStatus: "Paired",
                        isRaw: true,
                        isOffloaded: isOffloaded,
                        backupStatus: backupStatus,
                        derivativeLocalId: derivativeId
                    )
                )
            } else if pairedJpegIds.contains(meta.id) || pairedJpegIds.contains(metaLocalId) {
                galleryItems.append(
                    GalleryItem(
                        id: meta.id,
                        asset: meta.asset,
                        lineageStatus: "RAW+JPEG",
                        isRaw: false,
                        isOffloaded: isOffloaded,
                        backupStatus: backupStatus
                    )
                )
            } else {
                let status: String = meta.hasAlternatePhoto ? "RAW+JPEG" : (meta.isRaw ? "RAW" : "Unpaired")
                galleryItems.append(
                    GalleryItem(
                        id: meta.id,
                        asset: meta.asset,
                        lineageStatus: status,
                        isRaw: meta.isRaw,
                        isOffloaded: isOffloaded,
                        backupStatus: backupStatus
                    )
                )
            }
        }
        return galleryItems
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

    public init() {}

    private var eligibleUploadCount: Int {
        viewModel.items.filter { viewModel.selectedIds.contains($0.id) && !$0.isBackedUp }.count
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                galleryContent

                if viewModel.isSelectionMode && !viewModel.selectedIds.isEmpty {
                    HStack(spacing: 16) {
                        Button {
                            viewModel.batchUpload()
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
                            Label("Reclaim (\(viewModel.selectedIds.count))", systemImage: "trash.fill")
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
            .navigationDestination(for: GalleryItem.self) { item in
                GalleryDetailView(item: item)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if viewModel.isSelectionMode {
                        Button("Cancel") {
                            viewModel.isSelectionMode = false
                            viewModel.clearSelection()
                        }
                    } else if !viewModel.isLoading && viewModel.loadError == nil && !viewModel.items.isEmpty {
                        Text("\(viewModel.items.count) items")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    HStack(spacing: 12) {
                        if viewModel.isSelectionMode {
                            Button(viewModel.selectedIds.count == viewModel.items.count ? "Deselect All" : "Select All") {
                                if viewModel.selectedIds.count == viewModel.items.count {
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
                    }
                }
            }
            .task {
                await viewModel.load()
            }
        }
    }

    @ViewBuilder
    private var galleryContent: some View {
        if viewModel.isLoading {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = viewModel.loadError {
            ContentUnavailableView(
                "Could Not Load Gallery",
                systemImage: "exclamationmark.triangle",
                description: Text(error)
            )
        } else if viewModel.items.isEmpty {
            ContentUnavailableView(
                "No Media Found",
                systemImage: "photo.on.rectangle",
                description: Text("No photos or videos in your library.")
            )
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 110), spacing: 2)],
                    spacing: 2
                ) {
                    ForEach(viewModel.items) { item in
                        if viewModel.isSelectionMode {
                            Button {
                                viewModel.toggleSelection(id: item.id)
                            } label: {
                                galleryCardContent(for: item)
                            }
                        } else {
                            NavigationLink(value: item) {
                                galleryCardContent(for: item)
                            }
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

            Text(item.lineageStatus)
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(statusColor(item.lineageStatus))
                .foregroundColor(.white)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(4)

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
                    } else if item.isBackedUp {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundColor(.green)
                            .font(.system(size: 14))
                            .padding(4)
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
