import SwiftUI
import Photos
import AVKit

public struct ExifMetadata {
    public var filename: String = ""
    public var creationDate: String = ""
    public var dimensions: String = ""
    public var cameraModel: String = ""
    public var lensModel: String = ""
    public var iso: String = ""
    public var exposureTime: String = ""
    public var aperture: String = ""
    public var focalLength: String = ""
    public var backupStatus: String = ""
    public var lineageStatus: String = ""
}

@MainActor
public struct GalleryDetailView: View {
    public let item: GalleryItem
    @Environment(\.dismiss) private var dismiss

    @StateObject private var viewModel: GalleryDetailViewModel
    @State private var exifMetadata = ExifMetadata()
    @State private var showExifSheet = false
    @State private var showLineageComparison = false
    @State private var showDeleteConfirmation = false
    @State private var actionMessage: String? = nil
    @State private var isActioning = false
    @State private var showTrashedUploadPrompt = false

    // Zoom & Pan state
    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    public init(item: GalleryItem) {
        self.item = item
        _viewModel = StateObject(wrappedValue: GalleryDetailViewModel(
            localId: item.id,
            isVideo: item.asset.mediaType == .video,
            library: PhotoKitGalleryDetailMediaLibrary(asset: item.asset)
        ))
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Main media viewport
            ZStack {
                Color.black.edgesIgnoringSafeArea(.all)

                switch viewModel.media {
                case .loading:
                    ProgressView()
                        .tint(.white)
                case .video(let player):
                    VideoPlayer(player: player)
                        .edgesIgnoringSafeArea(.all)
                case .image(let image):
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .scaleEffect(scale)
                        .offset(offset)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { value in
                                    let delta = value / lastScale
                                    lastScale = value
                                    scale = min(max(scale * delta, 1.0), 5.0)
                                }
                                .onEnded { _ in
                                    lastScale = 1.0
                                    if scale == 1.0 {
                                        withAnimation { offset = .zero }
                                    }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { value in
                                    if scale > 1.0 {
                                        offset = CGSize(
                                            width: lastOffset.width + value.translation.width,
                                            height: lastOffset.height + value.translation.height
                                        )
                                    }
                                }
                                .onEnded { _ in
                                    lastOffset = offset
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation {
                                if scale > 1.0 {
                                    scale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                } else {
                                    scale = 2.5
                                }
                            }
                        }
                case .failed:
                    Group {
                        if item.asset.mediaType == .video {
                            ContentUnavailableView("Unable to load video", systemImage: "video.slash")
                        } else {
                            ContentUnavailableView("Unable to load photo", systemImage: "photo")
                        }
                    }
                    .environment(\.colorScheme, .dark)
                }

                if let actionMessage {
                    VStack {
                        Spacer()
                        Text(actionMessage)
                            .font(.subheadline.bold())
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.black.opacity(0.8))
                            .foregroundColor(.white)
                            .clipShape(Capsule())
                            .padding(.bottom, 24)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }

            // Bottom Action Control Bar
            HStack(spacing: 20) {
                // EXIF Info Button
                Button {
                    showExifSheet = true
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "info.circle.fill")
                            .font(.title2)
                        Text("Info")
                            .font(.caption)
                    }
                }

                // Lineage Comparison Button (if paired or RAW+JPEG)
                if item.lineageStatus == "RAW+JPEG" || item.lineageStatus == "Paired" || item.isRaw {
                    Button {
                        showLineageComparison = true
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: "square.split.2x1.fill")
                                .font(.title2)
                            Text("Compare")
                                .font(.caption)
                        }
                    }
                }

                Spacer()

                // Upload Button
                Button {
                    if item.isTrashedOnServer {
                        showTrashedUploadPrompt = true
                    } else {
                        enqueueUpload()
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.isTrashedOnServer ? "trash.circle.fill"
                              : item.isBackedUp ? "checkmark.icloud.fill" : "icloud.and.arrow.up.fill")
                            .font(.title2)
                        Text(item.isTrashedOnServer ? "Trashed on server"
                             : item.isBackedUp ? "Backed Up" : "Upload")
                            .font(.caption)
                    }
                }
                .disabled((item.isBackedUp && !item.isTrashedOnServer) || isActioning)

                // Reclaim / Delete Button
                Button(role: .destructive) {
                    showDeleteConfirmation = true
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "trash.fill")
                            .font(.title2)
                        Text("Delete")
                            .font(.caption)
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
            .background(Color(UIColor.secondarySystemBackground))
        }
        .navigationTitle(exifMetadata.filename.isEmpty ? "Asset Details" : exifMetadata.filename)
        .navigationBarTitleDisplayMode(.inline)
        // Separate tasks: a slow iCloud download must not hold up the metadata.
        .task { await viewModel.loadMedia() }
        .task { await viewModel.loadBlake3() }
        .task { await loadExifMetadata() }
        .onDisappear { viewModel.pause() }
        .sheet(isPresented: $showExifSheet) {
            ExifMetadataSheet(metadata: exifMetadata, blake3Hash: viewModel.blake3Hash ?? "—", item: item)
        }
        .sheet(isPresented: $showLineageComparison) {
            VisualLineageComparisonView(item: item)
        }
        .confirmationDialog("Trashed on server — upload again?",
                            isPresented: $showTrashedUploadPrompt, titleVisibility: .visible) {
            Button("Upload again") { enqueueUpload(reupload: true) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Remove from Photo Library?", isPresented: $showDeleteConfirmation) {
            Button("Delete from Library", role: .destructive) {
                performDelete()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The original is removed from your library and moved to Recently Deleted. The space is freed once Recently Deleted is emptied. The copy on your branchDAM server is kept. If the server copy is not verified, nothing is deleted.")
        }
    }

    private func loadExifMetadata() async {
        let resources = PHAssetResource.assetResources(for: item.asset)
        let primary = resources.first(where: {
            $0.type == .photo || $0.type == .video || $0.type == .alternatePhoto
        }) ?? resources.first
        let filename = primary?.originalFilename ?? "IMG_\(item.id.prefix(8)).JPG"

        var dateStr = "—"
        if let date = item.asset.creationDate {
            let formatter = DateFormatter()
            formatter.dateStyle = .medium
            formatter.timeStyle = .short
            dateStr = formatter.string(from: date)
        }

        let dimensions = "\(item.asset.pixelWidth) × \(item.asset.pixelHeight)"

        var meta = ExifMetadata(
            filename: filename,
            creationDate: dateStr,
            dimensions: dimensions,
            backupStatus: item.isTrashedOnServer ? "Trashed on server" : item.backupStatus,
            lineageStatus: item.lineageStatus
        )

        // Read EXIF dictionary from PHAsset
        let options = PHContentEditingInputRequestOptions()
        options.isNetworkAccessAllowed = false
        item.asset.requestContentEditingInput(with: options) { input, _ in
            if let url = input?.fullSizeImageURL,
               let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] {
                if let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                    meta.cameraModel = (tiff[kCGImagePropertyTIFFModel as String] as? String) ?? "—"
                }
                if let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any] {
                    if let isoArr = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int], let iso = isoArr.first {
                        meta.iso = "ISO \(iso)"
                    }
                    if let exp = exif[kCGImagePropertyExifExposureTime as String] as? Double {
                        meta.exposureTime = exp < 1.0 ? "1/\(Int(1.0 / exp)) s" : "\(exp) s"
                    }
                    if let f = exif[kCGImagePropertyExifFNumber as String] as? Double {
                        meta.aperture = String(format: "f/%.1f", f)
                    }
                    if let focal = exif[kCGImagePropertyExifFocalLength as String] as? Double {
                        meta.focalLength = "\(Int(focal)) mm"
                    }
                    if let lens = exif[kCGImagePropertyExifLensModel as String] as? String {
                        meta.lensModel = lens
                    }
                }
            }
            let finalMeta = meta
            DispatchQueue.main.async {
                self.exifMetadata = finalMeta
            }
        }
    }

    /// `reupload` is the user's confirmed "Trashed on server — upload again?".
    private func enqueueUpload(reupload: Bool = false) {
        isActioning = true
        let resources = PHAssetResource.assetResources(for: item.asset)
        let primary = resources.first(where: {
            $0.type == .photo || $0.type == .video || $0.type == .alternatePhoto
        }) ?? resources.first
        let filename = primary?.originalFilename ?? "IMG_\(item.id.prefix(8)).JPG"
        let unix = BranchDamCoreBridge.captureUnix(creationDate: item.asset.creationDate, filename: filename)

        let localID = item.id

        Task {
            // Tell the core first, so the enqueue re-queues the completed row
            // and sends the bytes instead of answering from it.
            if reupload {
                await BranchDamCoreBridge.shared.requestReuploadAsync(
                    localIDs: GalleryViewModel.uploadLocalIDs(forAssetID: localID))
            }
            // The asset is staged to a real file before it is queued (the
            // engine can't read a "ph://" path), off the main actor.
            let outcome = await AppleCameraRollImportNotifier.shared.importAssets([
                PendingImportItem(localId: localID, filename: filename, capturedAtUnix: unix, createdAtUnix: 0)
            ], forceReupload: reupload ? [localID] : [])

            BackgroundSyncManager.shared.triggerImmediateSync()

            withAnimation {
                actionMessage = outcome.queued > 0 ? "Enqueued for upload" : outcome.waitingMessage ?? "Upload enqueue failed"
            }
            isActioning = false

            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                withAnimation { actionMessage = nil }
            }
        }
    }

    private func performDelete() {
        let localId = item.id
        Task {
            // The reclaim re-checks the node with the server; keep the
            // round trip off the main actor.
            let decision = await Task.detached(priority: .userInitiated) {
                AppleSafeSpaceManager.decideReclaim(localId: localId)
            }.value
            switch decision {
            case .delete(let approval):
                let result = await Task.detached(priority: .userInitiated) {
                    AppleSafeSpaceManager.deleteApproved([approval])
                }.value
                if result.deleted == 1 {
                    dismiss()
                } else if result.kept > 0 {
                    withAnimation { actionMessage = AppleSafeSpaceManager.assetChangedReason }
                } else {
                    withAnimation { actionMessage = "Deletion failed: \(result.failure ?? "Cancelled")" }
                }
            case .keep(let reason):
                withAnimation { actionMessage = "Cannot reclaim: \(reason)" }
            }
            if actionMessage != nil {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                withAnimation { actionMessage = nil }
            }
        }
    }
}

private struct ExifMetadataSheet: View {
    let metadata: ExifMetadata
    let blake3Hash: String
    let item: GalleryItem
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("File Details")) {
                    LabeledContent("Filename", value: metadata.filename)
                    LabeledContent("Captured", value: metadata.creationDate)
                    LabeledContent("Dimensions", value: metadata.dimensions)
                    LabeledContent("Lineage Status", value: metadata.lineageStatus)
                    LabeledContent("Backup Status", value: metadata.backupStatus)
                }

                Section(header: Text("Camera & Lens")) {
                    LabeledContent("Camera", value: metadata.cameraModel.isEmpty ? "—" : metadata.cameraModel)
                    LabeledContent("Lens", value: metadata.lensModel.isEmpty ? "—" : metadata.lensModel)
                    LabeledContent("ISO", value: metadata.iso.isEmpty ? "—" : metadata.iso)
                    LabeledContent("Shutter", value: metadata.exposureTime.isEmpty ? "—" : metadata.exposureTime)
                    LabeledContent("Aperture", value: metadata.aperture.isEmpty ? "—" : metadata.aperture)
                    LabeledContent("Focal Length", value: metadata.focalLength.isEmpty ? "—" : metadata.focalLength)
                }

                Section(header: Text("Cryptographic Checksum")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("BLAKE3-256")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(blake3Hash)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Asset Metadata")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
