import Foundation
import Photos
import UniformTypeIdentifiers

public struct SafeSpaceCandidate: Equatable, Sendable {
    public let localId: String
    public let sizeBytes: Int64
    public let isVerified: Bool

    public init(localId: String, sizeBytes: Int64, isVerified: Bool) {
        self.localId = localId
        self.sizeBytes = sizeBytes
        self.isVerified = isVerified
    }
}

/// How a PHAsset's resources map to the local IDs their server copies are
/// queued under. Deleting a PHAsset deletes every resource, so reclaim needs
/// a verified copy of each one (#374). The stager takes the resource it
/// uploads under the bare ID from here too, so the two cannot disagree.
enum AssetResourcePlan {
    static let pairedVideoSuffix = "/pairedVideo"
    static let alternatePhotoSuffix = "/alternatePhoto"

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
        var ids = [assetID]
        for (index, type) in types.enumerated() where index != primary {
            let id: String
            switch type {
            case .pairedVideo: id = assetID + pairedVideoSuffix
            case .photo, .alternatePhoto: id = assetID + alternatePhotoSuffix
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
        for suffix in [pairedVideoSuffix, alternatePhotoSuffix] where localID.hasSuffix(suffix) {
            return String(localID.dropLast(suffix.count))
        }
        return localID
    }
}

/// Whether one asset may be deleted by a reclaim.
public enum AssetReclaimDecision: Equatable, Sendable {
    /// Every resource has a verified copy. `ids` are now flagged offloaded:
    /// pass them to `AppleSafeSpaceManager.finishReclaim` with the outcome
    /// of the deletion.
    case delete(ids: [String])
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

    /// The one reclaim decision every reclaim path takes before it deletes a
    /// PHAsset: the bare ID and every companion must pass the engine gate.
    /// If unsure, the asset is kept. Blocks on server round trips, so call
    /// it off the main actor.
    public static func decideReclaim(
        localId: String,
        engineReclaimHandler: ((_ localId: String) -> (eligible: Bool, reason: String))? = nil,
        resourceTypesHandler: ((_ localId: String) -> [PHAssetResourceType]?)? = nil
    ) -> AssetReclaimDecision {
        let listed = resourceTypesHandler.map { $0(localId) } ?? libraryResourceTypes(localId: localId)
        guard let types = listed, !types.isEmpty else {
            return .keep(reason: String(localized: "Its files could not be read"))
        }
        guard let ids = AssetResourcePlan.localIDs(assetID: localId, types: types) else {
            return .keep(reason: String(localized: "It has an edit or another file that is not backed up"))
        }

        var passed = [String]()
        for id in ids {
            let verdict = engineReclaimHandler?(id) ?? BranchDamCoreBridge.shared.reclaimSafeSpace(localID: id)
            guard verdict.eligible else {
                finishReclaim(ids: passed, deleted: false)
                return .keep(reason: keptReason(failedID: id, assetID: localId, engineReason: verdict.reason))
            }
            passed.append(id)
        }
        return .delete(ids: passed)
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
        case CoreErrorCodes.verifiedRequired:
            break
        default:
            // Transient (network, database, engine closed): no verdict.
            return String(localized: "It could not be checked. Try again later")
        }
        switch failedID.dropFirst(assetID.count) {
        case AssetResourcePlan.pairedVideoSuffix[...]:
            return String(localized: "Its Live Photo video has no verified copy on the server")
        case AssetResourcePlan.alternatePhotoSuffix[...]:
            return String(localized: "Its second photo (RAW or JPEG) has no verified copy on the server")
        default:
            return String(localized: "It has no verified copy on the server, or changed since its backup")
        }
    }

    /// nil when the asset is not in the library (or cannot be seen).
    private static func libraryResourceTypes(localId: String) -> [PHAssetResourceType]? {
        guard let asset = fetchAssets(localId: localId).firstObject else { return nil }
        return PHAssetResource.assetResources(for: asset).map(\.type)
    }

    private static func fetchAssets(localId: String) -> PHFetchResult<PHAsset> {
        let cleanId = localId.hasPrefix("ph://") ? String(localId.dropFirst(5)) : localId
        return PHAsset.fetchAssets(withLocalIdentifiers: [cleanId], options: nil)
    }

    /// Executes safe space reclaim on iOS.
    public static func reclaimSafeSpace(
        candidates: [SafeSpaceCandidate],
        engineReclaimHandler: ((_ localId: String) -> (eligible: Bool, reason: String))? = nil,
        deletionHandler: ((_ localId: String) -> Bool)? = nil,
        resourceTypesHandler: ((_ localId: String) -> [PHAssetResourceType]?)? = nil
    ) -> AppleSafeSpaceReport {
        var verifiedCount = 0
        var reclaimedCount = 0
        var bytesFreed: Int64 = 0
        var keptReasons = [String]()

        for candidate in candidates {
            guard candidate.isVerified else { continue }
            verifiedCount += 1

            let ids: [String]
            switch decideReclaim(
                localId: candidate.localId,
                engineReclaimHandler: engineReclaimHandler,
                resourceTypesHandler: resourceTypesHandler
            ) {
            case .keep(let reason):
                keptReasons.append(reason)
                continue
            case .delete(let approved):
                ids = approved
            }

            let deleted: Bool
            if let customDelete = deletionHandler {
                deleted = customDelete(candidate.localId)
            } else {
                deleted = deleteLocalAsset(localIdentifier: candidate.localId)
            }

            finishReclaim(ids: ids, deleted: deleted)
            if deleted {
                reclaimedCount += 1
                bytesFreed += candidate.sizeBytes
            } else {
                keptReasons.append(String(localized: "Deletion was cancelled or failed"))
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

    private static func deleteLocalAsset(localIdentifier: String) -> Bool {
        let assets = fetchAssets(localId: localIdentifier)
        guard assets.count > 0 else { return true }
        var success = true
        do {
            try PHPhotoLibrary.shared().performChangesAndWait {
                PHAssetChangeRequest.deleteAssets(assets)
            }
        } catch {
            success = false
        }
        return success
    }
}
