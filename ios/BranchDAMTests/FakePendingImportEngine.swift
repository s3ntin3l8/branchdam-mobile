import Foundation
@testable import BranchDAM

/// In-memory `PendingImportEngine` mirroring the core's pending_import
/// semantics, recording every call in order.
final class FakePendingImportEngine: PendingImportEngine, @unchecked Sendable {
    private let lock = NSLock()
    private var pending = [String: PendingImportItem]()
    private var suppressed = Set<String>()
    private(set) var enqueued = [(localPath: String, localID: String)]()
    private(set) var enqueuedFilenames = [String: String]()
    private(set) var log = [String]()

    var isReady = true
    var failStaging = false
    var failListing = false
    var enqueueResult: Int64 = 7
    /// Statuses reported ahead of the queue (e.g. "FAILED"); enqueueing a
    /// local ID clears its entry, as the core's re-enqueue resets a FAILED
    /// row.
    var statusOverrides = [String: String]()
    /// Status reads fail (nil), as when the engine isn't open.
    var failStatusReads = false
    /// Local IDs whose bytes the core already has: enqueueing succeeds but
    /// no upload row references the staged path.
    var deduplicated = Set<String>()
    var clock: Int64 = 1_000

    func stagePendingImport(_ item: PendingImportItem) -> PendingImportStageResult {
        lock.lock(); defer { lock.unlock() }
        log.append("stage:\(item.localId)")
        if failStaging { return .failed }
        if suppressed.contains(item.localId) { return .suppressed }
        let createdAt = pending[item.localId]?.createdAtUnix ?? clock
        pending[item.localId] = PendingImportItem(
            localId: item.localId,
            localPath: item.localPath,
            filename: item.filename,
            mimeType: item.mimeType,
            sizeBytes: item.sizeBytes,
            capturedAtUnix: item.capturedAtUnix,
            createdAtUnix: createdAt
        )
        return .staged
    }

    func listPendingImports() -> [PendingImportItem]? {
        lock.lock(); defer { lock.unlock() }
        if failListing { return nil }
        return pending.values.sorted { ($0.capturedAtUnix, $0.localId) < ($1.capturedAtUnix, $1.localId) }
    }

    @discardableResult
    func deletePendingImport(localID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        log.append("delete:\(localID)")
        let a = pending.removeValue(forKey: localID) != nil
        let b = suppressed.remove(localID) != nil
        return a || b
    }

    @discardableResult
    func suppressPendingImport(localID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        log.append("suppress:\(localID)")
        pending.removeValue(forKey: localID)
        suppressed.insert(localID)
        return true
    }

    func isImportSuppressed(localID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return suppressed.contains(localID)
    }

    func enqueueStagedMedia(localPath: String, filename: String, capturedAtUnix: Int64, localID: String) -> Int64 {
        lock.lock(); defer { lock.unlock() }
        log.append("enqueue:\(localID)")
        enqueued.append((localPath, localID))
        enqueuedFilenames[localID] = filename
        if enqueueResult > 0 {
            statusOverrides.removeValue(forKey: localID)
            statusOverrides.removeValue(forKey: localPath)
        }
        return enqueueResult
    }

    func mediaStatus(localID: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        if failStatusReads { return nil }
        return statuses()[localID] ?? "NOT_ENQUEUED"
    }

    func allMediaStatuses() -> [String: String]? {
        lock.lock(); defer { lock.unlock() }
        return failStatusReads ? nil : statuses()
    }

    /// Marks every queued upload COMPLETED, by local ID and by staged path.
    func completeUploads() {
        lock.lock(); defer { lock.unlock() }
        for key in statuses().keys {
            statusOverrides[key] = "COMPLETED"
        }
    }

    /// lock held.
    private func statuses() -> [String: String] {
        var map = [String: String]()
        if enqueueResult > 0 {
            for row in enqueued {
                map[row.localID] = "PENDING"
                if !deduplicated.contains(row.localID) { map[row.localPath] = "PENDING" }
            }
        }
        return map.merging(statusOverrides) { _, override in override }
    }
}

extension ImportBudget {
    /// Never in the way, whatever the test host's disk and network are.
    static func open() -> ImportBudget {
        ImportBudget(freeSpace: { .max }, isNetworkAllowed: { true }, isOffline: { false })
    }
}

extension ImportApprovals {
    /// Backed by a suite of its own, so tests don't share approvals.
    static func ephemeral() -> ImportApprovals {
        let name = "ImportApprovals.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return ImportApprovals(defaults: defaults)
    }
}

/// `AssetStager` that "copies" an asset to a fake path, or fails for the
/// identifiers in `failing`.
struct FakeAssetStager: AssetStager {
    var failing: Set<String> = []
    /// Local IDs that are Live Photos (have a motion track to stage).
    var livePhotos: Set<String> = []
    /// Live Photos whose motion track fails to stage.
    var failingVideos: Set<String> = []
    /// RAW+JPEG assets whose second still should stage.
    var alternatePhotos: [String: (filename: String, alternateIsRaw: Bool, shouldLinkAsProRawPair: Bool)] = [:]
    /// RAW+JPEG assets whose second still fails to stage.
    var failingAlternates: Set<String> = []
    /// Edited assets whose current rendition should stage (maps localID -> rendition filename).
    var editedAssets: [String: String] = [:]
    /// Edited assets whose edited rendition fails to stage.
    var failingEdits: Set<String> = []
    /// When set, staging writes a real file here instead of faking a path.
    var directory: URL? = nil
    var fileBytes = 16

    private func staged(_ name: String) -> String {
        guard let directory else { return "/staged/\(name)" }
        let url = directory.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: Data(count: fileBytes))
        return url.path
    }

    func stagePairedVideo(localIdentifier: String, completion: @escaping @Sendable (PairedVideoStaging) -> Void) {
        guard livePhotos.contains(localIdentifier) else {
            completion(.none)
            return
        }
        if failingVideos.contains(localIdentifier) {
            completion(.failed)
            return
        }
        let safe = localIdentifier.replacingOccurrences(of: "/", with: "_")
        completion(.staged(StagedResource(path: staged("\(safe)_pairedVideo.mov"), filename: "IMG_LIVE.MOV")))
    }

    func stageAlternatePhoto(localIdentifier: String, completion: @escaping @Sendable (AlternatePhotoStaging) -> Void) {
        guard let alt = alternatePhotos[localIdentifier] else {
            completion(.none)
            return
        }
        if failingAlternates.contains(localIdentifier) {
            completion(.failed)
            return
        }
        let safe = localIdentifier.replacingOccurrences(of: "/", with: "_")
        completion(.staged(StagedAlternatePhoto(
            path: staged("\(safe)_alternatePhoto_\(alt.filename)"),
            filename: alt.filename,
            alternateIsRaw: alt.alternateIsRaw,
            shouldLinkAsProRawPair: alt.shouldLinkAsProRawPair
        )))
    }

    func stageEdit(localIdentifier: String, originalFilename: String, completion: @escaping @Sendable (EditStaging) -> Void) {
        guard let renditionFilename = editedAssets[localIdentifier] else {
            completion(.none)
            return
        }
        if failingEdits.contains(localIdentifier) {
            completion(.failed)
            return
        }
        let editFilename = AssetResourcePlan.editFilename(
            originalFilename: originalFilename,
            renditionFilename: renditionFilename
        )
        let safe = localIdentifier.replacingOccurrences(of: "/", with: "_")
        completion(.staged(StagedResource(
            path: staged("\(safe)_edit_\(editFilename)"),
            filename: editFilename
        )))
    }

    func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void) {
        if failing.contains(localIdentifier) {
            completion(nil)
        } else {
            completion(staged("\(localIdentifier.replacingOccurrences(of: "/", with: "_"))_\(filename)"))
        }
    }
}
