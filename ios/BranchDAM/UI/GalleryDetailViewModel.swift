import AVKit
import Photos
import SwiftUI

/// The PhotoKit reads the gallery detail screen needs; a protocol so its view
/// model can be tested without a photo library. Each returns nil on failure.
protocol GalleryDetailMediaLibrary: Sendable {
    func fullImage() async -> UIImage?
    /// Also covers compositions (slow motion), which have no file URL.
    func playerItem() async -> AVPlayerItem?
}

struct PhotoKitGalleryDetailMediaLibrary: GalleryDetailMediaLibrary {
    let asset: PHAsset

    func fullImage() async -> UIImage? {
        let options = PHImageRequestOptions()
        // One callback only, so the continuation resumes exactly once.
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: PHImageManagerMaximumSize,
                contentMode: .aspectFit,
                options: options
            ) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    func playerItem() async -> AVPlayerItem? {
        let options = PHVideoRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: options) { item, _ in
                continuation.resume(returning: item)
            }
        }
    }
}

@MainActor
final class GalleryDetailViewModel: ObservableObject {
    enum Media {
        case loading
        case image(UIImage)
        case video(AVPlayer)
        case failed
    }

    @Published private(set) var media: Media = .loading
    /// nil until the lookup has answered.
    @Published private(set) var blake3Hash: String? = nil

    private let localId: String
    private let isVideo: Bool
    private let library: GalleryDetailMediaLibrary
    private let lookupBlake3: @Sendable (_ localId: String) async -> String

    init(
        localId: String,
        isVideo: Bool,
        library: GalleryDetailMediaLibrary,
        lookupBlake3: @escaping @Sendable (_ localId: String) async -> String = {
            await BranchDamCoreBridge.shared.lookupBlake3ForLocalIDAsync(localID: $0)
        }
    ) {
        self.localId = localId
        self.isVideo = isVideo
        self.library = library
        self.lookupBlake3 = lookupBlake3
    }

    /// Loads the picture or the player, ending in `.failed` when there is none.
    /// A second call keeps what is already loaded and retries a failure. A
    /// result that arrives after the task was cancelled (the screen is gone)
    /// is dropped.
    func loadMedia() async {
        switch media {
        case .image, .video: return
        case .loading, .failed: media = .loading
        }
        if isVideo {
            let item = await library.playerItem()
            guard !Task.isCancelled else { return }
            media = item.map { .video(AVPlayer(playerItem: $0)) } ?? .failed
        } else {
            let image = await library.fullImage()
            guard !Task.isCancelled else { return }
            media = image.map { .image($0) } ?? .failed
        }
    }

    func loadBlake3() async {
        let hash = await lookupBlake3(localId)
        blake3Hash = hash.isEmpty ? "Not hashed" : hash
    }

    func pause() {
        if case .video(let player) = media {
            player.pause()
        }
    }
}
