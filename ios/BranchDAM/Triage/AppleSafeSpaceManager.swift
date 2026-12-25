import Foundation
import Photos
import UniformTypeIdentifiers

public struct SafeSpaceCandidate: Equatable, Sendable {
    public let localId: String
    public let sizeBytes: Int64
    public let isVerified: Bool
    /// What the "Free up" modes sort and filter on. Defaults keep older call sites unchanged.
    public let creationDate: Date?
    public let isVideo: Bool
    public let duration: TimeInterval
    public let filename: String

    public init(
        localId: String,
        sizeBytes: Int64,
        isVerified: Bool,
        creationDate: Date? = nil,
        isVideo: Bool = false,
        duration: TimeInterval = 0,
        filename: String = ""
    ) {
        self.localId = localId
        self.sizeBytes = sizeBytes
        self.isVerified = isVerified
        self.creationDate = creationDate
        self.isVideo = isVideo
        self.duration = duration
        self.filename = filename
    }
}

/// How "Free up" chooses among the backed-up items. Every mode only narrows the list:
/// each pick still goes through `AppleSafeSpaceManager.decideReclaim`.
public enum FreeUpMode: Equatable, Sendable {
    case everything
    case oldestByBytes(Int64)
    case olderThanMonths(Int)
    case largestVideosByBytes(Int64)
    case largestVideosByCount(Int)
    /// The RAW of RAW+JPEG pairs the phone holds as separate photos.
    case rawOfPairs
}

/// Pure selection of the candidates a `FreeUpMode` frees.
public enum FreeUpSelection {
    /// The candidates `mode` picks. `rawIdsWithJpeg` holds the local IDs the core's pairing rule
    /// (`BindingRawJpegPairs`) matched to a same-name JPEG; only `.rawOfPairs` reads it.
    public static func select(
        mode: FreeUpMode,
        from candidates: [SafeSpaceCandidate],
        rawIdsWithJpeg: Set<String> = [],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [SafeSpaceCandidate] {
        let verified = candidates.filter(\.isVerified)
        let oldestFirst: (SafeSpaceCandidate, SafeSpaceCandidate) -> Bool = {
            ($0.creationDate!, $0.localId) < ($1.creationDate!, $1.localId)
        }
        let largestFirst: (SafeSpaceCandidate, SafeSpaceCandidate) -> Bool = {
            ($0.sizeBytes, $1.localId) > ($1.sizeBytes, $0.localId)
        }
        switch mode {
        case .everything:
            return verified
        case .oldestByBytes(let target):
            return takeUntil(verified.filter { $0.creationDate != nil }.sorted(by: oldestFirst), bytes: target)
        case .olderThanMonths(let months):
            guard months > 0, let cutoff = calendar.date(byAdding: .month, value: -months, to: now) else { return [] }
            return verified.filter { ($0.creationDate ?? .distantFuture) < cutoff }.sorted(by: oldestFirst)
        case .largestVideosByBytes(let target):
            return takeUntil(verified.filter(\.isVideo).sorted(by: largestFirst), bytes: target)
        case .largestVideosByCount(let count):
            return Array(verified.filter(\.isVideo).sorted(by: largestFirst).prefix(max(count, 0)))
        case .rawOfPairs:
            return verified.filter { rawIdsWithJpeg.contains($0.localId) }
        }
    }

    /// Items in order until their sizes reach `bytes` (the one that crosses it included).
    private static func takeUntil(_ sorted: [SafeSpaceCandidate], bytes target: Int64) -> [SafeSpaceCandidate] {
        guard target > 0 else { return [] }
        var out = [SafeSpaceCandidate]()
        var total: Int64 = 0
        for item in sorted {
            if total >= target { break }
            out.append(item)
            total += item.sizeBytes
        }
        return out
    }

    public static func totalBytes(_ items: [SafeSpaceCandidate]) -> Int64 {
        items.reduce(0) { $0 + $1.sizeBytes }
    }
}

/// How a PHAsset's resources map to the local IDs their server copies are
/// queued under. Deleting a PHAsset deletes every resource, so reclaim needs
/// a verified copy of each one (#374). The stager takes the resource it
/// uploads under the bare ID from here too, so the two cannot disagree.
enum AssetResourcePlan {
    static let pairedVideoSuffix = "/pairedVideo"
    static let alternatePhotoSuffix = "/alternatePhoto"
    static let editSuffix = "/edit"

    static func editVersionPrefix(assetID: String) -> String { assetID + editSuffix + "/" }

    static func editLocalID(assetID: String, hash: String, legacyHash: String) -> String {
        hash == legacyHash ? assetID + editSuffix : editVersionPrefix(assetID: assetID) + hash
    }

    private static func isPrimaryType(_ type: PHAssetResourceType) -> Bool {
        type == .photo || type == .video || type == .alternatePhoto
    }

    /// The index of the resource uploaded under the bare local ID.
    static func primaryIndex(of types: [PHAssetResourceType]) -> Int? {
        types.firstIndex(where: isPrimaryType) ?? (types.isEmpty ? nil : 0)
    }

    struct StillResourceDescriptor: Equatable {
        let type: PHAssetResourceType
        let uniformTypeIdentifier: String
    }

    struct StillPairPlan: Equatable {
        let primaryIndex: Int
        let alternateIndex: Int?
        /// True when the resource at `alternateIndex` is RAW and the primary
        /// resource is not, so `<id>/alternatePhoto` is the parent and `<id>`
        /// is the child in the `DERIVED_FROM` lineage event.
        let alternateIsRaw: Bool
        /// True when one half is RAW and the other is not.
        let shouldLinkAsProRawPair: Bool
    }

    /// The index of the second still resource (uploaded under
    /// `<id>/alternatePhoto`), if any.
    static func alternatePhotoIndex(of types: [PHAssetResourceType]) -> Int? {
        guard let primary = primaryIndex(of: types), isPrimaryType(types[primary]) else { return nil }
        return types.indices.first { $0 != primary && (types[$0] == .photo || types[$0] == .alternatePhoto) }
    }

    /// The index of the edited rendition (`.fullSizePhoto` for stills/Live
    /// Photos, `.fullSizeVideo` for videos), uploaded under `<id>/edit`.
    static func editIndex(of types: [PHAssetResourceType]) -> Int? {
        guard let primary = primaryIndex(of: types), isPrimaryType(types[primary]) else { return nil }
        let editType: PHAssetResourceType = types[primary] == .video ? .fullSizeVideo : .fullSizePhoto
        return types.firstIndex(of: editType)
    }

    /// Filename for an edited rendition: the original's stem plus `_edit`
    /// and the rendition's real extension.
    static func editFilename(originalFilename: String, renditionFilename: String, renditionUTI: String = "") -> String {
        let stem = (originalFilename as NSString).deletingPathExtension
        let base = stem.isEmpty ? originalFilename : stem
        let rawExt = (renditionFilename as NSString).pathExtension
        let ext = rawExt.isEmpty
            ? (UTType(renditionUTI)?.preferredFilenameExtension ?? "")
            : rawExt
        return ext.isEmpty ? "\(base)_edit" : "\(base)_edit.\(ext)"
    }

    static func isRawUniformType(_ uniformTypeIdentifier: String) -> Bool {
        UTType(uniformTypeIdentifier)?.conforms(to: .rawImage) == true
    }

    /// Pure selection of the primary still, optional second still, and which
    /// one is the RAW master (by uniform type, never by resource type or order).
    static func stillPairPlan(of resources: [StillResourceDescriptor]) -> StillPairPlan? {
        let types = resources.map(\.type)
        guard let primary = primaryIndex(of: types) else { return nil }
        let alternate = alternatePhotoIndex(of: types)
        let alternateIsRaw: Bool
        let shouldLinkAsProRawPair: Bool
        if let alternate {
            let primaryRaw = isRawUniformType(resources[primary].uniformTypeIdentifier)
            let altRaw = isRawUniformType(resources[alternate].uniformTypeIdentifier)
            alternateIsRaw = altRaw && !primaryRaw
            shouldLinkAsProRawPair = primaryRaw != altRaw
        } else {
            alternateIsRaw = false
            shouldLinkAsProRawPair = false
        }
        return StillPairPlan(
            primaryIndex: primary,
            alternateIndex: alternate,
            alternateIsRaw: alternateIsRaw,
            shouldLinkAsProRawPair: shouldLinkAsProRawPair
        )
    }

    /// Every local ID that must pass the reclaim gate before the asset may
    /// be deleted, the bare one first. nil means keep the asset: it has a
    /// resource that no local ID stands for, or none at all.
    static func localIDs(assetID: String, types: [PHAssetResourceType]) -> [String]? {
        guard let primary = primaryIndex(of: types), isPrimaryType(types[primary]) else { return nil }
        let editIdx = editIndex(of: types)
        var ids = [assetID]
        for (index, type) in types.enumerated() where index != primary {
            let id: String
            switch type {
            case .pairedVideo: id = assetID + pairedVideoSuffix
            case .photo, .alternatePhoto: id = assetID + alternatePhotoSuffix
            case .fullSizePhoto, .fullSizeVideo:
                guard index == editIdx else { return nil }
                id = assetID + editSuffix
            case .adjustmentData:
                // Once the original and current rendition are verified,
                // adjustment data no longer blocks reclaim.
                guard editIdx != nil else { return nil }
                continue
            default: return nil
            }
            // One ID vouches for one file only.
            guard !ids.contains(id) else { return nil }
            ids.append(id)
        }
        return ids
    }

    /// The library asset a local ID belongs to: itself, or the parent of a
    /// companion ID. (A localIdentifier contains slashes of its own.)
    static func parentAssetID(of localID: String) -> String {
        if let version = localID.range(of: editSuffix + "/", options: .backwards),
           localID[version.upperBound...].count == 64 {
            return String(localID[..<version.lowerBound])
        }
        for suffix in [pairedVideoSuffix, alternatePhotoSuffix, editSuffix] where localID.hasSuffix(suffix) {
            return String(localID.dropLast(suffix.count))
        }
        return localID
    }
}

public struct ReclaimAssetSnapshot: Equatable, Sendable {
    let modifiedAt: Date
    let resourceTypes: [PHAssetResourceType]

    init(modifiedAt: Date, resourceTypes: [PHAssetResourceType]) {
        self.modifiedAt = modifiedAt
        self.resourceTypes = resourceTypes
    }

    init?(asset: PHAsset, resourceTypes: [PHAssetResourceType]? = nil) {
        guard let modifiedAt = asset.modificationDate ?? asset.creationDate else { return nil }
        self.init(modifiedAt: modifiedAt, resourceTypes: resourceTypes ?? PHAssetResource.assetResources(for: asset).map(\.type))
    }
}

/// A PhotoKit asset and the resource IDs whose server copies passed the gate.
public struct ReclaimAssetApproval: Equatable, Sendable {
    fileprivate let localId: String
    fileprivate let ids: [String]
    fileprivate let snapshot: ReclaimAssetSnapshot
}

/// Whether one asset may be deleted by a reclaim.
public enum AssetReclaimDecision: Equatable, Sendable {
    /// Every resource has a verified copy and is flagged offloaded.
    case delete(ReclaimAssetApproval)
    /// Keep the asset; no flag set by this decision is left behind.
    case keep(reason: String)
}

public struct AppleSafeSpaceReport: Equatable, Sendable {
    public let totalCandidates: Int
    public let verifiedCount: Int
    public let reclaimedCount: Int
    public let estimatedBytesFreed: Int64
    /// One user-readable reason per asset that was checked and kept.
    public let keptReasons: [String]

    public init(totalCandidates: Int, verifiedCount: Int, reclaimedCount: Int, estimatedBytesFreed: Int64, keptReasons: [String] = []) {
        self.totalCandidates = totalCandidates
        self.verifiedCount = verifiedCount
        self.reclaimedCount = reclaimedCount
        self.estimatedBytesFreed = estimatedBytesFreed
        self.keptReasons = keptReasons
    }
}

public class AppleSafeSpaceManager {
    // A baseline refresh can clear the core's offload flag. Keep it and
    // removal recording out of the PhotoKit delete-and-finish window.
    static let deletionLock = NSLock()


    enum EditResolution: Equatable, Sendable {
        case keep(ids: [String])
        case keepAsset(reason: String)
    }

    /// Resolves a legacy `<id>/edit` placeholder in `ids` the same way
    /// `decideReclaim` does: drops it when the edit bytes match the original,
    /// swaps it for `<id>/edit/<hash>` when they differ from the legacy hash,
    /// or returns `.keepAsset` when the edit cannot be verified.
    static func resolveEditIDs(
        bareID: String,
        ids: [String],
        snapshot: ReclaimAssetSnapshot,
        editHashHandler: ((String, ReclaimAssetSnapshot) -> String?)? = nil,
        recordedHashHandler: ((String) -> String?)? = nil
    ) -> EditResolution {
        var resolved = ids
        let legacyID = bareID + AssetResourcePlan.editSuffix
        guard let index = resolved.firstIndex(of: legacyID) else {
            return .keep(ids: resolved)
        }
        let hashReader = editHashHandler ?? readEditHash
        let lookup = recordedHashHandler ?? BranchDamCoreBridge.shared.recordedBlake3(localID:)
        guard let hash = hashReader(bareID, snapshot), !hash.isEmpty,
              let legacyHash = lookup(legacyID) else {
            return .keepAsset(reason: assetChangedReason)
        }
        // An edit whose bytes equal the original needs no second copy.
        if let originalHash = lookup(bareID), hash == originalHash {
            resolved.remove(at: index)
        } else {
            let editID = AssetResourcePlan.editLocalID(assetID: bareID, hash: hash, legacyHash: legacyHash)
            guard editID == legacyID || lookup(editID) == hash else {
                return .keepAsset(reason: String(localized: "Its edited version has no verified copy on the server"))
            }
            resolved[index] = editID
        }
        return .keep(ids: resolved)
    }

    /// The one reclaim decision every reclaim path takes before it deletes a
    /// PHAsset: the bare ID and every companion must pass the engine gate.
    /// If unsure, the asset is kept. Blocks on server round trips, so call
    /// it off the main actor.
    public static func decideReclaim(
        localId: String,
        engineReclaimHandler: ((_ localId: String) -> (eligible: Bool, reason: String))? = nil,
        snapshotHandler: ((_ localId: String) -> ReclaimAssetSnapshot?)? = nil,
        editHashHandler: ((String, ReclaimAssetSnapshot) -> String?)? = nil,
        recordedHashHandler: ((String) -> String?)? = nil
    ) -> AssetReclaimDecision {
        let bareID = bareLocalID(localId)
        guard let snapshot = snapshotHandler.map({ $0(bareID) }) ?? readSnapshot(localId: bareID),
              !snapshot.resourceTypes.isEmpty else {
            return .keep(reason: String(localized: "Its files could not be read"))
        }
        guard let mappedIDs = AssetResourcePlan.localIDs(assetID: bareID, types: snapshot.resourceTypes) else {
            return .keep(reason: String(localized: "It has an edit or another file that is not backed up"))
        }

        let ids: [String]
        switch resolveEditIDs(
            bareID: bareID,
            ids: mappedIDs,
            snapshot: snapshot,
            editHashHandler: editHashHandler,
            recordedHashHandler: recordedHashHandler
        ) {
        case .keep(let resolved):
            ids = resolved
        case .keepAsset(let reason):
            return .keep(reason: reason)
        }

        var passed = [String]()
        for id in ids {
            let verdict = engineReclaimHandler?(id) ?? BranchDamCoreBridge.shared.reclaimSafeSpace(
                localID: id, modifiedUnix: Int64(snapshot.modifiedAt.timeIntervalSince1970)
            )
            guard verdict.eligible else {
                finishReclaim(ids: passed, deleted: false)
                return .keep(reason: keptReason(failedID: id, assetID: bareID, engineReason: verdict.reason))
            }
            passed.append(id)
        }
        return .delete(ReclaimAssetApproval(localId: localId, ids: passed, snapshot: snapshot))
    }

    /// Records the outcome of deleting an approved asset. A flag left set on
    /// an asset still on the phone would hide a later real delete, so every
    /// ID is rolled back unless the asset is gone. No delete event is queued
    /// either way: EVENT_NODE_DELETED would trash the Tier-3 master the
    /// reclaim relies on, and the flags keep trash sync from reporting it.
    public static func finishReclaim(ids: [String], deleted: Bool) {
        for id in ids {
            _ = BranchDamCoreBridge.shared.setMediaOffloaded(localID: id, isOffloaded: deleted)
        }
    }

    private static func keptReason(failedID: String, assetID: String, engineReason: String) -> String {
        switch coreErrorCode(engineReason) {
        case CoreErrorCodes.authFailed:
            return String(localized: "The server rejected this device. Pair it again in Settings")
        case CoreErrorCodes.accountDisabled:
            return String(localized: "Account disabled — ask your branchDAM admin to re-enable it")
        case CoreErrorCodes.verifiedRequired:
            break
        default:
            // Transient (network, database, engine closed): no verdict.
            return String(localized: "It could not be checked. Try again later")
        }
        if failedID.hasPrefix(AssetResourcePlan.editVersionPrefix(assetID: assetID)) {
            return String(localized: "Its edited version has no verified copy on the server")
        }
        switch failedID.dropFirst(assetID.count) {
        case AssetResourcePlan.pairedVideoSuffix[...]:
            return String(localized: "Its Live Photo video has no verified copy on the server")
        case AssetResourcePlan.alternatePhotoSuffix[...]:
            return String(localized: "Its second photo (RAW or JPEG) has no verified copy on the server")
        case AssetResourcePlan.editSuffix[...]:
            return String(localized: "Its edited version has no verified copy on the server")
        default:
            return String(localized: "It has no verified copy on the server, or changed since its backup")
        }
    }

    static var assetChangedReason: String {
        String(localized: "The photo or video changed or could no longer be read")
    }

    private static func readSnapshot(localId: String) -> ReclaimAssetSnapshot? {
        fetchAsset(localId: localId).flatMap { ReclaimAssetSnapshot(asset: $0) }
    }

    private static func readEditHash(localId: String, snapshot: ReclaimAssetSnapshot) -> String? {
        guard let asset = fetchAsset(localId: localId) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard ReclaimAssetSnapshot(asset: asset, resourceTypes: resources.map(\.type)) == snapshot,
              let index = AssetResourcePlan.editIndex(of: snapshot.resourceTypes),
              case .staged(let path) = PhotoKitObserver.stageFreshResource(resources[index], allowNetwork: false)
        else { return nil }
        defer { try? FileManager.default.removeItem(atPath: path) }
        let hash = BranchDamCoreBridge.shared.computeHashes(localPath: path)
        guard readSnapshot(localId: localId) == snapshot else { return nil }
        return hash
    }

    private static func bareLocalID(_ localId: String) -> String {
        localId.hasPrefix("ph://") ? String(localId.dropFirst(5)) : localId
    }

    private static func fetchAsset(localId: String) -> PHAsset? {
        PHAsset.fetchAssets(
            withLocalIdentifiers: [bareLocalID(localId)], options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
        ).firstObject
    }

    /// `changed` holds the `localId` of every asset the change block left out because it no longer matched its approval.
    typealias DeleteResult = (deleted: Int, kept: Int, failure: String?, changed: Set<String>)

    /// Re-fetch each asset inside the PhotoKit change block. Run off the main actor.
    static func deleteApproved(_ approvals: [ReclaimAssetApproval]) -> DeleteResult {
        deletionLock.withLock {
            deleteApproved(
                approvals,
                performChanges: { try PHPhotoLibrary.shared().performChangesAndWait($0) },
                readAsset: { localId -> (PHAsset, ReclaimAssetSnapshot)? in
                    guard let asset = fetchAsset(localId: localId),
                          let snapshot = ReclaimAssetSnapshot(asset: asset) else { return nil }
                    return (asset, snapshot)
                },
                deleteAssets: { PHAssetChangeRequest.deleteAssets($0 as NSArray) }
            )
        }
    }

    static func deleteApproved<Asset>(
        _ approvals: [ReclaimAssetApproval],
        performChanges: (_ changes: @escaping () -> Void) throws -> Void,
        readAsset: @escaping (String) -> (Asset, ReclaimAssetSnapshot)?,
        deleteAssets: @escaping ([Asset]) -> Void
    ) -> DeleteResult {
        guard !approvals.isEmpty else { return (0, 0, nil, []) }
        var ready = [ReclaimAssetApproval]()
        var keptIDs = [String]()
        var changed = Set<String>()
        do {
            try performChanges {
                var assets = [Asset]()
                ready = approvals.filter { approval in
                    guard let (asset, snapshot) = readAsset(approval.localId),
                          snapshot == approval.snapshot else {
                        keptIDs.append(contentsOf: approval.ids)
                        changed.insert(approval.localId)
                        return false
                    }
                    assets.append(asset)
                    return true
                }
                if !assets.isEmpty {
                    deleteAssets(assets)
                }
            }
        } catch {
            finishReclaim(ids: approvals.flatMap(\.ids), deleted: false)
            return (0, changed.count, error.localizedDescription, changed)
        }
        finishReclaim(ids: keptIDs, deleted: false)
        finishReclaim(ids: ready.flatMap(\.ids), deleted: true)
        return (ready.count, changed.count, nil, changed)
    }

    /// Executes safe space reclaim on iOS. Every candidate is decided first, then all approvals are
    /// deleted in one change block, so iOS asks for confirmation once. `deletionHandler` replaces
    /// PhotoKit's delete in tests.
    public static func reclaimSafeSpace(
        candidates: [SafeSpaceCandidate],
        engineReclaimHandler: ((_ localId: String) -> (eligible: Bool, reason: String))? = nil,
        deletionHandler: ((_ localIds: [String]) -> Bool)? = nil,
        snapshotHandler: ((_ localId: String) -> ReclaimAssetSnapshot?)? = nil,
        editHashHandler: ((String, ReclaimAssetSnapshot) -> String?)? = nil,
        recordedHashHandler: ((String) -> String?)? = nil
    ) -> AppleSafeSpaceReport {
        var verifiedCount = 0
        var keptReasons = [String]()
        var approved = [(approval: ReclaimAssetApproval, sizeBytes: Int64)]()

        for candidate in candidates {
            guard candidate.isVerified else { continue }
            verifiedCount += 1

            switch decideReclaim(
                localId: candidate.localId,
                engineReclaimHandler: engineReclaimHandler,
                snapshotHandler: snapshotHandler,
                editHashHandler: editHashHandler,
                recordedHashHandler: recordedHashHandler
            ) {
            case .keep(let reason):
                keptReasons.append(reason)
            case .delete(let approval):
                approved.append((approval, candidate.sizeBytes))
            }
        }

        let approvals = approved.map(\.approval)
        let result = deletionHandler.map { delete in
            deleteApproved(approvals, using: delete, snapshotHandler: snapshotHandler)
        } ?? deleteApproved(approvals)

        var reclaimedCount = 0
        var bytesFreed: Int64 = 0
        for (approval, sizeBytes) in approved {
            if result.changed.contains(approval.localId) {
                keptReasons.append(assetChangedReason)
            } else if result.failure != nil {
                keptReasons.append(String(localized: "Deletion was cancelled or failed"))
            } else {
                reclaimedCount += 1
                bytesFreed += sizeBytes
            }
        }

        return AppleSafeSpaceReport(
            totalCandidates: candidates.count,
            verifiedCount: verifiedCount,
            reclaimedCount: reclaimedCount,
            estimatedBytesFreed: bytesFreed,
            keptReasons: keptReasons
        )
    }

    /// `deleteApproved` with an injected delete in place of PhotoKit; `false` stands for a cancelled prompt.
    private static func deleteApproved(
        _ approvals: [ReclaimAssetApproval],
        using delete: @escaping ([String]) -> Bool,
        snapshotHandler: ((_ localId: String) -> ReclaimAssetSnapshot?)?
    ) -> DeleteResult {
        var succeeded = true
        return deleteApproved(
            approvals,
            performChanges: { changes in
                changes()
                if !succeeded { throw CocoaError(.userCancelled) }
            },
            readAsset: { localId -> (String, ReclaimAssetSnapshot)? in
                let bareID = bareLocalID(localId)
                let current = snapshotHandler.map { $0(bareID) } ?? readSnapshot(localId: bareID)
                return current.map { (localId, $0) }
            },
            deleteAssets: { succeeded = delete($0) }
        )
    }
}
