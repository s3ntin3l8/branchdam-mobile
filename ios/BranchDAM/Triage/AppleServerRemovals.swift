import Foundation
import Photos

/// One asset the server asks to remove, with every pending entry of it.
public struct ServerRemovalItem: Equatable, Identifiable, Sendable {
    public let assetID: String
    public let fileName: String
    public let removalIDs: [Int64]

    public var id: String { assetID }
}

/// Carries out the removals the server queued (mirrors Android's
/// `PendingRemovalsBanner` flow) with one system delete.
public struct AppleServerRemovals: Sendable {
    static let removed = "removed"
    static let declined = "declined"
    static let notFound = "not_found"

    public enum Outcome: Equatable, Sendable {
        case done(removed: Int)
        /// The system dialog was cancelled or the change failed; nothing was
        /// recorded.
        case cancelled
    }

    let engine: DeleteSyncEngine
    let deletes: ServerRemovalDeletes
    /// Which of the asset IDs the library shows.
    let presentAssetIDs: @Sendable ([String]) -> [String]
    let authorization: @Sendable () -> PHAuthorizationStatus
    /// One system delete of the assets; returns the IDs it asked to delete,
    /// or throws when the user cancelled.
    let deleteAssets: @Sendable ([String]) throws -> [String]

    public init(
        engine: DeleteSyncEngine = BranchDamCoreBridge.shared,
        deletes: ServerRemovalDeletes = .shared,
        presentAssetIDs: @escaping @Sendable ([String]) -> [String] = AppleServerRemovals.libraryAssetIDs,
        authorization: @escaping @Sendable () -> PHAuthorizationStatus = {
            PHPhotoLibrary.authorizationStatus(for: .readWrite)
        },
        deleteAssets: @escaping @Sendable ([String]) throws -> [String] = AppleServerRemovals.deleteFromLibrary
    ) {
        self.engine = engine
        self.deletes = deletes
        self.presentAssetIDs = presentAssetIDs
        self.authorization = authorization
        self.deleteAssets = deleteAssets
    }

    /**
     * The assets to offer. An asset is offered only when the server removed
     * its own file. Removals naming just its companions (an edit, the video
     * of a Live Photo) are answered `declined` here: deleting the asset would
     * delete the original too. A removal whose asset is gone is answered
     * `not_found`, or `removed` when this app deleted it. All these answers
     * need full library access: otherwise they wait.
     */
    public func pendingItems() -> [ServerRemovalItem] {
        // Not while `apply` is between its delete and its answer: the asset
        // would read as gone and be answered `not_found`.
        let (items, results) = AppleSafeSpaceManager.deletionLock.withLock {
            () -> ([ServerRemovalItem], [Int64: String]) in
            let status = authorization()
            guard status == .authorized || status == .limited,
                  let all = engine.pendingRemovals(), !all.isEmpty else { return ([], [:]) }
            let groups = Dictionary(grouping: all) { AssetResourcePlan.parentAssetID(of: $0.localId) }
            let present = Set(presentAssetIDs(Array(groups.keys)))
            // Still there: the delete never happened, or it was undone.
            deletes.remove(Array(present))
            var results = [Int64: String]()
            if status == .authorized {
                let deleted = deletes.assetIDs()
                for (assetID, entries) in groups {
                    let result: String
                    if !present.contains(assetID) {
                        result = deleted.contains(assetID) ? Self.removed : Self.notFound
                    } else if !entries.contains(where: { $0.localId == assetID }) {
                        result = Self.declined
                    } else {
                        continue
                    }
                    for entry in entries { results[entry.id] = result }
                }
            }
            var offered = Set<String>()
            let items: [ServerRemovalItem] = all.compactMap { removal in
                // One item per asset, from the entry naming the asset itself.
                guard present.contains(removal.localId), let entries = groups[removal.localId],
                      offered.insert(removal.localId).inserted else { return nil }
                return ServerRemovalItem(
                    assetID: removal.localId, fileName: removal.fileName, removalIDs: entries.map(\.id)
                )
            }
            return (items, results)
        }
        // Outside the lock: recording also sends the answers, which can hang
        // for the network timeout. These assets are gone or never offered, so
        // `apply` cannot answer them differently meanwhile.
        if !results.isEmpty {
            _ = engine.recordRemovalResults(results)
        }
        return items
    }

    /**
     * Deletes [items] whose asset is in [removeAssetIDs] through one system
     * confirmation. Items the server no longer lists are left alone. It
     * answers `removed` for the deleted ones, `declined` for the rest.
     * Nothing is recorded when the dialog is cancelled. An asset that could
     * not be read stays pending.
     *
     * Holds the deletion lock from the delete until the answer is stored, so
     * the library scan sees it was removed for the server and does not report
     * the delete back.
     */
    public func apply(items: [ServerRemovalItem], removeAssetIDs: Set<String>) -> Outcome {
        AppleSafeSpaceManager.deletionLock.withLock {
            // [items] is what the banner showed: a sync since may have
            // dropped a removal the server cancelled.
            guard let listed = engine.pendingRemovals() else { return .cancelled }
            let listedIDs = Set(listed.map(\.id))
            let current = items.filter { item in
                listed.contains { $0.localId == item.assetID && item.removalIDs.contains($0.id) }
            }
            var results = [Int64: String]()
            for item in current where !removeAssetIDs.contains(item.assetID) {
                for id in item.removalIDs where listedIDs.contains(id) { results[id] = Self.declined }
            }
            var deleted = Set<String>()
            let chosen = current.filter { removeAssetIDs.contains($0.assetID) }
            if !chosen.isEmpty {
                let chosenIDs = chosen.map(\.assetID)
                deletes.add(chosenIDs)
                do {
                    deleted = Set(try deleteAssets(chosenIDs))
                } catch {
                    deletes.remove(chosenIDs)
                    NSLog("AppleServerRemovals: delete cancelled or failed: %@", String(describing: error))
                    return .cancelled
                }
                deletes.remove(chosenIDs.filter { !deleted.contains($0) })
                // None could be read: no dialog was shown, so no answer.
                if deleted.isEmpty { return .cancelled }
            }
            for item in chosen where deleted.contains(item.assetID) {
                for id in item.removalIDs where listedIDs.contains(id) { results[id] = Self.removed }
            }
            if !results.isEmpty && !engine.recordRemovalResults(results) {
                NSLog("AppleServerRemovals: recording %d answer(s) failed; retried on the next refresh",
                      results.count)
            }
            return .done(removed: deleted.count)
        }
    }

    public static let libraryAssetIDs: @Sendable ([String]) -> [String] = { PhotoKitObserver.presentAssetIDs($0) }

    public static let deleteFromLibrary: @Sendable ([String]) throws -> [String] = { ids in
        var found = [String]()
        try PHPhotoLibrary.shared().performChangesAndWait {
            let fetch = PHAsset.fetchAssets(
                withLocalIdentifiers: ids, options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
            )
            var assets = [PHAsset]()
            fetch.enumerateObjects { asset, _, _ in assets.append(asset) }
            found = assets.map(\.localIdentifier)
            if !assets.isEmpty {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
        }
        return found
    }
}
