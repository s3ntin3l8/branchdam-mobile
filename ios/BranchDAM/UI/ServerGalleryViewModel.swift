import Foundation
import Photos

/// What the Server Gallery needs from the engine: the server's asset list.
/// `BranchDamCoreBridge` implements it; tests use a fake.
protocol ServerAssetListing: Sendable {
    func listServerAssets() async throws -> ServerAssetList
}

extension BranchDamCoreBridge: ServerAssetListing {}

/// What the detail screen needs beyond the list row. `BranchDamCoreBridge`
/// implements it; tests use a fake.
protocol ServerAssetDetailing: Sendable {
    func serverAssetDetail(nodeUuid: String) async throws -> ServerAssetDetail
}

extension BranchDamCoreBridge: ServerAssetDetailing {}

/// State of the detail screen's "Details" section.
@MainActor
final class ServerAssetDetailViewModel: ObservableObject {
    enum State: Equatable {
        case loading
        case loaded(ServerAssetDetail)
        /// The one-line note shown in place of the details.
        case failed(String)
    }

    @Published private(set) var state = State.loading

    private let detailing: ServerAssetDetailing

    init(detailing: ServerAssetDetailing = BranchDamCoreBridge.shared) {
        self.detailing = detailing
    }

    /// Loads the detail; a loaded one is kept. A cancelled load changes
    /// nothing, so the next appearance asks again.
    func load(nodeUuid: String) async {
        if case .loaded = state { return }
        state = .loading
        let result: State
        do {
            result = .loaded(try await detailing.serverAssetDetail(nodeUuid: nodeUuid))
        } catch {
            result = .failed(Self.note(for: error))
        }
        guard !Task.isCancelled else { return }
        state = result
    }

    private static func note(for error: Error) -> String {
        if error is ServerAssetsEngineNotReady {
            return String(localized: "branchDAM is not ready yet. Try again in a moment.")
        }
        switch coreErrorCode(error.localizedDescription) {
        case CoreErrorCodes.serverUnsupported:
            return String(localized: "Update the branchDAM server to see more details")
        case CoreErrorCodes.authFailed:
            return String(localized: "Device not authorised — re-pair it in Settings")
        case CoreErrorCodes.accountDisabled:
            return String(localized: "Account disabled — ask your branchDAM admin to re-enable it")
        default:
            return String(localized: "Couldn't load more details from the server.")
        }
    }
}

/// What saving a server-only asset to the iPhone needs from the engine.
/// `BranchDamCoreBridge` implements it; tests use a fake.
protocol ServerAssetSaving: Sendable {
    func downloadServerAsset(nodeUuid: String, expectedBlake3: String, destPath: String) async throws
    func cancelServerDownload()
    func serverDownloadProgress() -> ServerDownloadProgress?
    func recordDownloadedMedia(
        localID: String,
        nodeUuid: String,
        blake3: String,
        sizeBytes: Int64,
        modifiedUnix: Int64
    ) throws
    @discardableResult func deletePendingImport(localID: String) -> Bool
}

extension BranchDamCoreBridge: ServerAssetSaving {}

/// PhotoKit operations used when saving a server-only asset to the iPhone.
/// Tests inject fakes so the download -> create -> record(0) -> record(baseline)
/// flow runs without a real photo library.
struct ServerAssetPhotoSaver: Sendable {
    static let albumName = "branchDAM"

    var authorizationStatus: @Sendable () -> PHAuthorizationStatus
    var createAsset: @Sendable (
        _ fileURL: URL,
        _ resourceType: PHAssetResourceType,
        _ originalFilename: String,
        _ creationDate: Date?,
        _ completion: @escaping @Sendable (Result<String, Error>) -> Void
    ) -> Void
    var fetchModifiedUnix: @Sendable (_ localID: String) -> Int64

    static let live = ServerAssetPhotoSaver(
        authorizationStatus: {
            PHPhotoLibrary.authorizationStatus(for: .readWrite)
        },
        createAsset: { fileURL, resourceType, originalFilename, creationDate, completion in
            let created = CreatedAssetID()
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                if !originalFilename.isEmpty {
                    options.originalFilename = originalFilename
                }
                request.addResource(with: resourceType, fileURL: fileURL, options: options)
                if let creationDate {
                    request.creationDate = creationDate
                }
                guard let placeholder = request.placeholderForCreatedAsset else { return }
                created.localID = placeholder.localIdentifier

                let fetchOptions = PHFetchOptions()
                fetchOptions.predicate = NSPredicate(format: "title = %@", ServerAssetPhotoSaver.albumName)
                if let existingAlbum = PHAssetCollection.fetchAssetCollections(
                    with: .album, subtype: .any, options: fetchOptions
                ).firstObject {
                    PHAssetCollectionChangeRequest(for: existingAlbum)?
                        .addAssets([placeholder] as NSArray)
                } else {
                    let albumRequest = PHAssetCollectionChangeRequest
                        .creationRequestForAssetCollection(withTitle: ServerAssetPhotoSaver.albumName)
                    albumRequest.addAssets([placeholder] as NSArray)
                }
            }, completionHandler: { success, error in
                if success, let localID = created.localID, !localID.isEmpty {
                    completion(.success(localID))
                } else {
                    completion(.failure(error ?? NSError(
                        domain: "Branchdam",
                        code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to create Photos asset"]
                    )))
                }
            })
        },
        fetchModifiedUnix: { localID in
            BranchDamCoreBridge.photoLibraryFileState(localID: localID).modifiedUnix
        }
    )
}

/// Carries the new asset's identifier from the change block to the completion
/// handler. Unchecked: PhotoKit runs the handler only after the block returned.
private final class CreatedAssetID: @unchecked Sendable {
    var localID: String?
}

/// State machine for downloading a server-only / cloud-only asset and saving
/// it into the iPhone's Photos library under the "branchDAM" album.
@MainActor
final class ServerAssetSaveViewModel: ObservableObject {
    enum State: Equatable {
        case idle
        case downloading(bytes: Int64, total: Int64)
        case saving
        case saved(localID: String)
        case cancelled
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published var showCellularConfirm = false
    /// Non-nil when Photos `.readWrite` access is missing; the view shows
    /// `PhotoAuthorizationBanner` for this status.
    @Published private(set) var permissionPromptStatus: PHAuthorizationStatus?

    private let saving: ServerAssetSaving
    private let photoSaver: ServerAssetPhotoSaver
    private let cacheDirectory: URL?
    private let isOnCellular: @Sendable () -> Bool
    private let allowMobileData: @Sendable () -> Bool
    private(set) var saveTask: Task<Void, Never>?
    private var previousSaveTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var generation = 0
    private var createdAsset: (nodeUuid: String, localID: String)?

    init(
        saving: ServerAssetSaving = BranchDamCoreBridge.shared,
        photoSaver: ServerAssetPhotoSaver = .live,
        cacheDirectory: URL? = nil,
        isOnCellular: @escaping @Sendable () -> Bool = { BackgroundSyncManager.shared.isOnCellular },
        allowMobileData: @escaping @Sendable () -> Bool = { BackgroundSyncManager.shared.syncOnMobileData }
    ) {
        self.saving = saving
        self.photoSaver = photoSaver
        self.cacheDirectory = cacheDirectory
        self.isOnCellular = isOnCellular
        self.allowMobileData = allowMobileData
    }

    static func canSave(item: ServerAssetItem) -> Bool {
        guard !item.nodeUuid.isEmpty else { return false }
        return item.storageStatus == .serverOnly || item.storageStatus == .cloudOnly
    }

    static func resourceType(for mimeType: String) -> PHAssetResourceType {
        mimeType.lowercased().hasPrefix("video/") ? .video : .photo
    }

    static func downloadCacheURL(nodeUuid: String, baseDirectory: URL? = nil) -> URL? {
        guard UUID(uuidString: nodeUuid) != nil else { return nil }
        let root = baseDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("server_downloads", isDirectory: true)
        return root.appendingPathComponent(nodeUuid)
    }

    func requestSave(item: ServerAssetItem) {
        let status = photoSaver.authorizationStatus()
        guard status == .authorized || status == .limited else {
            permissionPromptStatus = status
            return
        }
        permissionPromptStatus = nil
        if isOnCellular() && !allowMobileData() {
            showCellularConfirm = true
            return
        }
        startSave(item: item)
    }

    func confirmCellularSave(item: ServerAssetItem) {
        showCellularConfirm = false
        startSave(item: item)
    }

    func dismissPermissionPrompt() {
        permissionPromptStatus = nil
    }

    func handleAuthorizationChanged(_ status: PHAuthorizationStatus) {
        if status == .authorized || status == .limited {
            permissionPromptStatus = nil
        } else {
            permissionPromptStatus = status
        }
    }

    func cancel() {
        generation += 1
        progressTask?.cancel()
        progressTask = nil
        saving.cancelServerDownload()
        if let running = saveTask {
            previousSaveTask = running
            running.cancel()
        }
        saveTask = nil
        state = .cancelled
    }

    func startSave(item: ServerAssetItem) {
        progressTask?.cancel()
        progressTask = nil
        let priorTask = saveTask ?? previousSaveTask
        priorTask?.cancel()
        previousSaveTask = nil
        generation += 1
        let mine = generation

        guard let destURL = Self.downloadCacheURL(nodeUuid: item.nodeUuid, baseDirectory: cacheDirectory) else {
            state = .failed(String(localized: "Couldn't save this asset to your iPhone."))
            return
        }
        let expectedBlake3 = item.blake3Hash
        let nodeUuid = item.nodeUuid
        let filename = item.filename
        let resourceType = Self.resourceType(for: item.mimeType)
        let creationDate: Date? = item.capturedAtUnix > 0
            ? Date(timeIntervalSince1970: TimeInterval(item.capturedAtUnix))
            : nil
        let saving = self.saving
        let photoSaver = self.photoSaver
        let existingLocalID = createdAsset?.nodeUuid == nodeUuid ? createdAsset?.localID : nil

        state = existingLocalID != nil ? .saving : .downloading(bytes: 0, total: item.sizeBytes)
        saveTask = Task { [weak self] in
            if let priorTask {
                await priorTask.value
            }
            guard let self, mine == self.generation, !Task.isCancelled else { return }

            let localID: String
            if let existingLocalID {
                localID = existingLocalID
            } else {
                let dir = destURL.deletingLastPathComponent()
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                } catch {
                    if mine == self.generation {
                        self.state = .failed(Self.message(for: error))
                    }
                    return
                }

                let localProgressTask = Task { [weak self] in
                    while !Task.isCancelled {
                        if let progress = saving.serverDownloadProgress(),
                           progress.nodeUuid == nodeUuid {
                            guard let self, mine == self.generation else { return }
                            self.state = .downloading(bytes: progress.bytes, total: progress.total)
                        }
                        try? await Task.sleep(nanoseconds: 200_000_000)
                    }
                }
                self.progressTask = localProgressTask
                defer {
                    localProgressTask.cancel()
                    if mine == self.generation {
                        self.progressTask = nil
                    }
                }

                if !Self.isDownloadedFilePresent(at: destURL) {
                    do {
                        try await saving.downloadServerAsset(
                            nodeUuid: nodeUuid,
                            expectedBlake3: expectedBlake3,
                            destPath: destURL.path
                        )
                    } catch {
                        localProgressTask.cancel()
                        guard mine == self.generation else { return }
                        if Task.isCancelled || coreErrorCode(error.localizedDescription) == CoreErrorCodes.contextCanceled {
                            self.state = .cancelled
                        } else {
                            self.state = .failed(Self.message(for: error))
                        }
                        return
                    }
                }
                localProgressTask.cancel()
                guard mine == self.generation, !Task.isCancelled else {
                    if mine == self.generation {
                        self.state = .cancelled
                    }
                    return
                }

                self.state = .saving
                do {
                    localID = try await withCheckedThrowingContinuation { continuation in
                        photoSaver.createAsset(destURL, resourceType, filename, creationDate) { result in
                            continuation.resume(with: result)
                        }
                    }
                } catch {
                    guard mine == self.generation else { return }
                    // Keep the cache file for retry and record nothing in queue.db.
                    self.state = .failed(Self.message(for: error))
                    return
                }
                // Remember the created PHAsset so a retry after a recording
                // failure resumes recording instead of creating a duplicate.
                self.createdAsset = (nodeUuid: nodeUuid, localID: localID)
            }

            do {
                try await Self.recordSavedAsset(
                    localID: localID,
                    nodeUuid: nodeUuid,
                    blake3: expectedBlake3,
                    saving: saving,
                    photoSaver: photoSaver
                )
            } catch {
                guard mine == self.generation else { return }
                // Keep the cache file and createdAsset so retry finishes recording.
                self.state = .failed(Self.message(for: error))
                return
            }

            if self.createdAsset?.nodeUuid == nodeUuid && self.createdAsset?.localID == localID {
                self.createdAsset = nil
            }
            try? FileManager.default.removeItem(at: destURL)
            guard mine == self.generation else { return }
            self.state = .saved(localID: localID)
        }
    }

    private static func isDownloadedFilePresent(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let type = attrs[.type] as? FileAttributeType,
              type == .typeRegular,
              let size = attrs[.size] as? Int64 else {
            return false
        }
        return size > 0
    }

    /// Runs the blocking core calls off the main actor:
    /// 1. Record `(size: 0, modifiedUnix: 0)` so the asset is marked `COMPLETED`.
    /// 2. Delete any `pending_import` row staged by `PhotoKitObserver` before
    ///    the `performChanges` completion fired.
    /// 3. Fetch the new `PHAsset`'s `modificationDate ?? creationDate` and
    ///    record again with size 0 and that baseline.
    private static func recordSavedAsset(
        localID: String,
        nodeUuid: String,
        blake3: String,
        saving: ServerAssetSaving,
        photoSaver: ServerAssetPhotoSaver
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try saving.recordDownloadedMedia(
                        localID: localID,
                        nodeUuid: nodeUuid,
                        blake3: blake3,
                        sizeBytes: 0,
                        modifiedUnix: 0
                    )
                    _ = saving.deletePendingImport(localID: localID)
                    AppleCameraRollImportNotifier.postPendingImportsChanged()
                    let modifiedUnix = photoSaver.fetchModifiedUnix(localID)
                    try saving.recordDownloadedMedia(
                        localID: localID,
                        nodeUuid: nodeUuid,
                        blake3: blake3,
                        sizeBytes: 0,
                        modifiedUnix: modifiedUnix
                    )
                    continuation.resume()
                } catch {
                    _ = saving.deletePendingImport(localID: localID)
                    AppleCameraRollImportNotifier.postPendingImportsChanged()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func message(for error: Error) -> String {
        if error is ServerAssetsEngineNotReady {
            return String(localized: "branchDAM is not ready yet. Try again in a moment.")
        }
        switch coreErrorCode(error.localizedDescription) {
        case CoreErrorCodes.authFailed:
            return String(localized: "Device not authorised — re-pair it in Settings")
        case CoreErrorCodes.accountDisabled:
            return String(localized: "Account disabled — ask your branchDAM admin to re-enable it")
        case CoreErrorCodes.serverUnsupported:
            return String(localized: "Update the branchDAM server to download assets.")
        case CoreErrorCodes.contextCanceled:
            return String(localized: "Download cancelled.")
        case "NOT_FOUND":
            return String(localized: "This asset was not found on the server.")
        case "HASH_MISMATCH":
            return String(localized: "The downloaded file did not match the server checksum.")
        default:
            return String(localized: "Couldn't save this asset to your iPhone.")
        }
    }
}

enum ServerGalleryFilter: Equatable, CaseIterable {
    case all
    case cloudOnly
    case onDevice
    case serverOnly
}

/// Display state of the Server Gallery. The list is display-only: it never
/// feeds a reclaim decision (`node-status` stays the only gate).
@MainActor
final class ServerGalleryViewModel: ObservableObject {
    @Published private(set) var items: [ServerAssetItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    /// `loadError` is the device-key rejection: offer the way to Settings.
    @Published private(set) var needsRepair = false
    /// The server holds more than `items`: counts are a lower bound.
    @Published private(set) var truncated = false
    @Published var filter: ServerGalleryFilter = .all
    @Published var searchQuery = ""

    private let listing: ServerAssetListing
    private(set) var loadTask: Task<Void, Never>?
    private var generation = 0

    init(listing: ServerAssetListing = BranchDamCoreBridge.shared) {
        self.listing = listing
    }

    /// `items` narrowed by `filter` and `searchQuery` (filename, node UUID
    /// or BLAKE3, case-insensitive).
    var filteredItems: [ServerAssetItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return items.filter { item in
            switch filter {
            case .all: break
            case .cloudOnly: if item.storageStatus != .cloudOnly { return false }
            case .onDevice: if item.storageStatus != .onDevice { return false }
            case .serverOnly: if item.storageStatus != .serverOnly { return false }
            }
            return query.isEmpty
                || item.filename.lowercased().contains(query)
                || item.nodeUuid.lowercased().contains(query)
                || item.blake3Hash.lowercased().contains(query)
        }
    }

    /// Loads the list. A superseded load is cancelled, and whatever it
    /// returns later is dropped; a failure keeps the previous list.
    func refresh() {
        loadTask?.cancel()
        generation += 1
        let mine = generation
        isLoading = true
        loadError = nil
        needsRepair = false
        loadTask = Task { [listing] in
            let result: Result<ServerAssetList, Error>
            do {
                result = .success(try await listing.listServerAssets())
            } catch {
                result = .failure(error)
            }
            guard mine == self.generation, !Task.isCancelled else { return }
            self.isLoading = false
            switch result {
            case .success(let list):
                self.items = list.assets
                self.truncated = list.truncated
            case .failure(let error):
                self.apply(error)
            }
        }
    }

    private func apply(_ error: Error) {
        if error is ServerAssetsEngineNotReady {
            loadError = String(localized: "branchDAM is not ready yet. Try again in a moment.")
        } else if coreErrorCode(error.localizedDescription) == CoreErrorCodes.authFailed {
            loadError = String(localized: "Device not authorised — re-pair it in Settings")
            needsRepair = true
        } else if coreErrorCode(error.localizedDescription) == CoreErrorCodes.accountDisabled {
            loadError = String(localized: "Account disabled — ask your branchDAM admin to re-enable it")
        } else {
            loadError = error.localizedDescription
        }
    }
}
