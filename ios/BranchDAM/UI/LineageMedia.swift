import SwiftUI
import Photos
import AVKit

/// Labels for the two sides of a lineage pair, from what the files are.
enum LineageLabels {
    /// The review card's header for a candidate. An in-phone edit is told
    /// apart from a camera pair by its resolver (`AppleEditCorrelator`).
    static func header(resolver: String, masterIsVideo: Bool, derivativeIsVideo: Bool) -> String {
        let hasVideo = masterIsVideo || derivativeIsVideo
        if resolver.hasPrefix("in_phone_") {
            return hasVideo ? String(localized: "Edited video") : String(localized: "Edited version")
        }
        return hasVideo ? String(localized: "RAW + Video") : String(localized: "RAW + JPEG")
    }

    static func kind(filename: String, isVideo: Bool) -> String {
        if isVideo { return String(localized: "Video") }
        switch (filename as NSString).pathExtension.lowercased() {
        case "dng": return String(localized: "RAW")
        case "jpg", "jpeg": return String(localized: "JPEG")
        case "heic", "heif": return String(localized: "HEIC")
        case "png": return String(localized: "PNG")
        default: return String(localized: "Photo")
        }
    }

    static func side(filename: String, isVideo: Bool) -> String {
        String(localized: "\(filename) (\(kind(filename: filename, isVideo: isVideo)))")
    }
}

struct LineageResourceInfo: Equatable, Sendable {
    let type: PHAssetResourceType
    let filename: String

    var isVideo: Bool {
        [.video, .pairedVideo, .fullSizeVideo, .fullSizePairedVideo].contains(type)
    }
}

struct LineageAssetInfo: Equatable, Sendable {
    let isVideo: Bool
    let resources: [LineageResourceInfo]
}

/// Something the video sheet can play: a whole asset, or one of its
/// resources (by index into `LineageAssetInfo.resources`).
enum LineageVideoSource: Identifiable, Equatable, Sendable {
    case asset(localId: String)
    case resource(localId: String, index: Int)

    var id: String {
        switch self {
        case .asset(let localId): return localId
        case .resource(let localId, let index): return "\(localId)#\(index)"
        }
    }
}

/// The PhotoKit reads the lineage screens need; a protocol so the comparison
/// view model can be tested without a photo library.
protocol LineageMediaLibrary: Sendable {
    func assetInfo(localId: String) -> LineageAssetInfo?
    /// The asset's picture (a video's poster frame), or nil when it can't be loaded.
    func image(localId: String) async -> UIImage?
    func requestData(localId: String, resourceIndex: Int) async -> Data?
}

struct PhotoKitLineageMediaLibrary: LineageMediaLibrary {
    static func asset(localId: String) -> PHAsset? {
        let cleanId = localId.hasPrefix("ph://") ? String(localId.dropFirst(5)) : localId
        return PHAsset.fetchAssets(
            withLocalIdentifiers: [cleanId], options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
        ).firstObject
    }

    static func resource(localId: String, index: Int) -> PHAssetResource? {
        guard let asset = asset(localId: localId) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.indices.contains(index) ? resources[index] : nil
    }

    func assetInfo(localId: String) -> LineageAssetInfo? {
        guard let asset = Self.asset(localId: localId) else { return nil }
        return LineageAssetInfo(
            isVideo: asset.mediaType == .video,
            resources: PHAssetResource.assetResources(for: asset).map {
                LineageResourceInfo(type: $0.type, filename: $0.originalFilename)
            }
        )
    }

    func image(localId: String) async -> UIImage? {
        guard let asset = Self.asset(localId: localId) else { return nil }
        let options = PHImageRequestOptions()
        // One callback only, so the continuation resumes exactly once.
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 1024, height: 1024),
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    func requestData(localId: String, resourceIndex: Int) async -> Data? {
        guard let resource = Self.resource(localId: localId, index: resourceIndex) else { return nil }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            let buffer = NSMutableData()
            PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { chunk in
                buffer.append(chunk)
            }, completionHandler: { error in
                continuation.resume(returning: error == nil ? buffer as Data : nil)
            })
        }
    }
}

/// The round play mark drawn over a video's poster.
struct LineagePlayBadge: View {
    var body: some View {
        Image(systemName: "play.circle.fill")
            .font(.system(size: 44))
            .symbolRenderingMode(.palette)
            .foregroundStyle(.white, Color.black.opacity(0.55))
            .accessibilityLabel(Text("Play video"))
    }
}

/// Plays one side of a pair.
struct LineageVideoSheet: View {
    let source: LineageVideoSource
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer? = nil
    @State private var temporaryFile: URL? = nil
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let player {
                    VideoPlayer(player: player)
                } else if failed {
                    ContentUnavailableView("Unable to load video", systemImage: "video.slash")
                        .environment(\.colorScheme, .dark)
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task { await load() }
        .onDisappear {
            player?.pause()
            removeTemporaryFile()
        }
    }

    private func load() async {
        let item: AVPlayerItem?
        switch source {
        case .asset(let localId):
            item = await playerItem(localId: localId)
        case .resource(let localId, let index):
            item = await playerItem(localId: localId, resourceIndex: index)
        }
        // The sheet may have been closed while the video was downloading.
        guard !Task.isCancelled else {
            removeTemporaryFile()
            return
        }
        guard let item else {
            failed = true
            return
        }
        let loaded = AVPlayer(playerItem: item)
        player = loaded
        loaded.play()
    }

    private func playerItem(localId: String) async -> AVPlayerItem? {
        guard let asset = PhotoKitLineageMediaLibrary.asset(localId: localId) else { return nil }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }

    /// PhotoKit has no player for a single resource, so it is copied out first.
    private func playerItem(localId: String, resourceIndex: Int) async -> AVPlayerItem? {
        guard let resource = PhotoKitLineageMediaLibrary.resource(localId: localId, index: resourceIndex) else {
            return nil
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension((resource.originalFilename as NSString).pathExtension)
        temporaryFile = url
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        do {
            try await PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options)
        } catch {
            NSLog("lineage video copy failed: %@", String(describing: error))
            return nil
        }
        return AVPlayerItem(url: url)
    }

    private func removeTemporaryFile() {
        if let temporaryFile {
            try? FileManager.default.removeItem(at: temporaryFile)
        }
    }
}
