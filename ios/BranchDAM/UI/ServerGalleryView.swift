import ImageIO
import SwiftUI
import Photos

/// Decides when the Server Gallery reloads on its own, mirroring Android's
/// `OnPaired`: on a transition to paired, and when the tab (re)appears
/// paired while what it holds is stale.
struct PairedRefreshGate {
    /// The last evaluated URL: nil before the first evaluation, "" unpaired.
    private var previous: String?

    mutating func shouldRefresh(pairedUrl: String, stale: Bool) -> Bool {
        defer { previous = pairedUrl }
        guard !pairedUrl.isEmpty else { return false }
        return stale || (previous != nil && previous != pairedUrl)
    }
}

/// What the Server Gallery shows below its filter and error card.
enum ServerGalleryContent: Equatable {
    case loading
    /// The server answered and holds nothing.
    case empty
    /// The list has items, but none passes the filter and search.
    case noMatches
    case grid
    /// Nothing loaded and nothing loading: the error card says why.
    case nothing

    static func of(
        hasLoadStarted: Bool,
        isLoading: Bool,
        hasError: Bool,
        itemCount: Int,
        filteredCount: Int
    ) -> ServerGalleryContent {
        if itemCount > 0 { return filteredCount > 0 ? .grid : .noMatches }
        if isLoading || !hasLoadStarted { return .loading }
        return hasError ? .nothing : .empty
    }
}

enum ServerGalleryFormat {
    static func size(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Item count and total size. A truncated list makes both a lower bound.
    static func summary(count: Int, totalBytes: Int64, truncated: Bool) -> String {
        let bytes = size(totalBytes)
        if truncated {
            let formattedCount = count.formatted()
            return String(localized: "\(formattedCount)+ assets • \(bytes)+ stored on server")
        }
        return String(localized: "\(count) assets • \(bytes) stored on server")
    }

    static func truncatedNotice(count: Int) -> String {
        let formattedCount = count.formatted()
        return String(localized: "Showing the newest \(formattedCount) assets")
    }
}

extension ServerStorageStatus {
    var label: String {
        switch self {
        case .serverOnly: return String(localized: "Only on server")
        case .cloudOnly: return String(localized: "Removed from this iPhone")
        case .onDevice: return String(localized: "Backed Up & On Device")
        case .backedUp: return String(localized: "Backed Up")
        }
    }

    var systemImage: String {
        switch self {
        case .serverOnly: return "icloud"
        case .cloudOnly: return "cloud.fill"
        case .onDevice: return "checkmark.icloud.fill"
        case .backedUp: return "icloud"
        }
    }

    var tint: Color {
        switch self {
        case .serverOnly, .cloudOnly: return .accentColor
        case .onDevice: return .green
        case .backedUp: return .secondary
        }
    }
}

extension ServerAssetItem {
    /// The library asset whose thumbnail may stand for this item: only one
    /// that is on device. A cloud-only asset never has one, whatever
    /// `localId` it still carries.
    var thumbnailAssetID: String? {
        guard storageStatus == .onDevice else { return nil }
        let bare = localId.hasPrefix("ph://") ? String(localId.dropFirst(5)) : localId
        return AssetResourcePlan.parentAssetID(of: bare)
    }

    fileprivate var gridID: String { "\(nodeUuid)_\(localId)_\(blake3Hash)" }
}

/// Where `ServerAssetPreview` gets its images. Tests swap both.
struct ServerAssetImages: Sendable {
    var server: ServerThumbnailFetching = BranchDamCoreBridge.shared
    var local: @Sendable (_ assetID: String) async -> UIImage? = { await ServerAssetImages.photoKit(assetID: $0) }

    private static func photoKit(assetID: String) async -> UIImage? {
        // Never prompt for library access from here.
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            return nil
        }
        return await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            // Calls the handler exactly once.
            options.deliveryMode = .highQualityFormat
            options.isNetworkAccessAllowed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 600, height: 600),
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    /// The image at `url`, decoded no larger than it takes to fill (or fit)
    /// `pixelSize`.
    static func downsample(_ url: URL, to pixelSize: CGSize, contentMode: ContentMode) async -> UIImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? CGFloat, width > 0,
              let height = properties[kCGImagePropertyPixelHeight] as? CGFloat, height > 0 else {
            return nil
        }
        let widthScale = pixelSize.width / width
        let heightScale = pixelSize.height / height
        let scale = contentMode == .fill ? max(widthScale, heightScale) : min(widthScale, heightScale)
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: (max(width, height) * min(scale, 1)).rounded(.up),
        ] as CFDictionary
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options).map { UIImage(cgImage: $0) }
    }
}

private struct ServerAssetImagesKey: EnvironmentKey {
    static let defaultValue = ServerAssetImages()
}

extension EnvironmentValues {
    var serverAssetImages: ServerAssetImages {
        get { self[ServerAssetImagesKey.self] }
        set { self[ServerAssetImagesKey.self] = newValue }
    }
}

/// The PhotoKit thumbnail of an on-device asset, else the server's, else a
/// cloud placeholder. Fills the size it is given.
@MainActor
struct ServerAssetPreview: View {
    let item: ServerAssetItem
    var contentMode: ContentMode = .fill
    @Environment(\.serverAssetImages) private var images
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?

    private struct Request: Equatable {
        let assetID: String?
        let nodeUuid: String
        let pixelWidth: CGFloat
        let pixelHeight: CGFloat
    }

    var body: some View {
        GeometryReader { geometry in
            content
                .frame(width: geometry.size.width, height: geometry.size.height)
                // Cancelled when the view disappears.
                .task(id: Request(
                    assetID: item.thumbnailAssetID,
                    nodeUuid: item.nodeUuid,
                    pixelWidth: (geometry.size.width * displayScale).rounded(.up),
                    pixelHeight: (geometry.size.height * displayScale).rounded(.up)
                )) {
                    let size = CGSize(
                        width: geometry.size.width * displayScale,
                        height: geometry.size.height * displayScale
                    )
                    let loaded = await load(pixelSize: size)
                    if !Task.isCancelled { image = loaded }
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: contentMode)
        } else {
            VStack(spacing: 4) {
                Image(systemName: "cloud.fill")
                    .font(.title)
                    .foregroundColor(.accentColor)
                Text(item.filename)
                    .font(.caption2)
                    .lineLimit(1)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func load(pixelSize: CGSize) async -> UIImage? {
        if let assetID = item.thumbnailAssetID {
            return await images.local(assetID)
        }
        guard pixelSize.width > 0, pixelSize.height > 0,
              let url = try? await images.server.fetchServerThumbnail(nodeUuid: item.nodeUuid) else {
            return nil
        }
        return await ServerAssetImages.downsample(url, to: pixelSize, contentMode: contentMode)
    }
}

/// The server's assets with their storage status. Display only.
@MainActor
struct ServerGalleryView: View {
    @StateObject private var viewModel: ServerGalleryViewModel
    @AppStorage(BranchDamKeys.serverUrl.rawValue) private var serverUrl = ""
    @AppStorage(BranchDamKeys.pairedServerUrl.rawValue) private var pairedServerUrl = ""
    @State private var refreshGate = PairedRefreshGate()

    init(viewModel: @autoclosure @escaping () -> ServerGalleryViewModel = ServerGalleryViewModel()) {
        _viewModel = StateObject(wrappedValue: viewModel())
    }

    private var isPaired: Bool {
        PairingStatus.isPaired(serverUrl: serverUrl, pairedServerUrl: pairedServerUrl)
    }

    /// The server URL while paired, else "".
    private var pairedUrl: String { isPaired ? pairedServerUrl : "" }

    private var isStale: Bool {
        viewModel.loadTask == nil
            || viewModel.loadError != nil
            || (!viewModel.isLoading && viewModel.items.isEmpty)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isPaired {
                    gallery
                } else {
                    ScrollView {
                        PairingPromptCard(
                            title: "Pair this device",
                            message: "Pair this device to view your branchDAM server gallery"
                        )
                        .padding()
                    }
                }
            }
            .navigationTitle("Server Gallery")
        }
        .task(id: pairedUrl) {
            if refreshGate.shouldRefresh(pairedUrl: pairedUrl, stale: isStale) {
                viewModel.refresh()
            }
        }
        // A same-URL re-pair leaves `pairedUrl` as it was, so the task above
        // does not run again.
        .onReceive(NotificationCenter.default.publisher(for: .branchdamPairingConnected)) { _ in
            if viewModel.loadError != nil || viewModel.isLoading {
                viewModel.refresh()
            }
        }
    }

    private var gallery: some View {
        let filtered = viewModel.filteredItems
        return ScrollView {
            VStack(spacing: 12) {
                if !viewModel.items.isEmpty {
                    summary
                }

                Picker("Filter", selection: $viewModel.filter) {
                    Text("All").tag(ServerGalleryFilter.all)
                    Text("Removed").tag(ServerGalleryFilter.cloudOnly)
                    Text("On Device").tag(ServerGalleryFilter.onDevice)
                    Text("Server Only").tag(ServerGalleryFilter.serverOnly)
                }
                .pickerStyle(.segmented)

                if let error = viewModel.loadError {
                    errorCard(error)
                }

                content(filtered)
            }
            .padding()
        }
        .searchable(
            text: $viewModel.searchQuery,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search server assets…"
        )
        .refreshable {
            viewModel.refresh()
            await viewModel.loadTask?.value
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(ServerGalleryFormat.summary(
                count: viewModel.items.count,
                totalBytes: viewModel.items.reduce(0) { $0 + $1.sizeBytes },
                truncated: viewModel.truncated
            ))
            .font(.headline)
            if viewModel.truncated {
                Text(ServerGalleryFormat.truncatedNotice(count: viewModel.items.count))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline)
                .foregroundColor(.red)
            HStack(spacing: 12) {
                Button("Retry") { viewModel.refresh() }
                if viewModel.needsRepair {
                    Button("Go to Settings") {
                        NotificationCenter.default.post(name: .branchdamSwitchToSettings, object: nil)
                    }
                }
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    @ViewBuilder
    private func content(_ filtered: [ServerAssetItem]) -> some View {
        switch ServerGalleryContent.of(
            hasLoadStarted: viewModel.loadTask != nil,
            isLoading: viewModel.isLoading,
            hasError: viewModel.loadError != nil,
            itemCount: viewModel.items.count,
            filteredCount: filtered.count
        ) {
        case .loading:
            ProgressView()
                .padding(.top, 48)
        case .empty:
            placeholderText("No assets stored on branchDAM server yet")
        case .noMatches:
            placeholderText("No matching assets")
        case .grid:
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), spacing: 8)], spacing: 8) {
                ForEach(filtered, id: \.gridID) { item in
                    NavigationLink {
                        ServerGalleryDetailView(item: item)
                    } label: {
                        cell(item)
                    }
                    .buttonStyle(.plain)
                }
            }
        case .nothing:
            EmptyView()
        }
    }

    private func placeholderText(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .padding(.top, 48)
    }

    private func cell(_ item: ServerAssetItem) -> some View {
        let status = item.storageStatus
        return Color(.secondarySystemBackground)
            .aspectRatio(1, contentMode: .fit)
            .overlay { ServerAssetPreview(item: item) }
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topLeading) {
                Image(systemName: status.systemImage)
                    .font(.caption)
                    .foregroundColor(status.tint)
                    .padding(4)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                    .padding(4)
            }
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: "\(item.filename), \(status.label)"))
    }
}
