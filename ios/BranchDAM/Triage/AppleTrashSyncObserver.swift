import Foundation
import Photos

public class AppleTrashSyncObserver {

    static let deleteDefaultIgnore = "ignore"
    static let deleteDefaultTrash = "trash"
    static let deleteDefaultAsk = "ask"
    static let deleteDefaultHideAndReview = "hide_and_review"
    static let scopeHere = "here"
    static let scopeEverywhere = "everywhere"
    static let scopeReview = "review"

    /**
     * Enqueues the delete event of one local ID of an asset removed from the
     * library, unless the asset was an intentional offload.
     *
     * The delete event is keyed by the local ID the asset was enqueued for
     * upload under; the core resolves it to the node UUID at sync time and
     * drops it for media that was never uploaded or was reclaimed, so the
     * caller does not need to know whether the asset reached the server.
     * `nodeUuid` is accepted for source compatibility and no longer gates
     * the event.
     */
    @discardableResult
    public static func processRemovedAsset(
        localId: String,
        nodeUuid: String? = nil,
        scope: String = "",
        engine: DeleteSyncEngine = BranchDamCoreBridge.shared,
        isOffloadedHandler: ((_ localId: String) -> Bool)? = nil
    ) -> String? {
        let isOffloaded = isOffloadedHandler?(localId) ?? engine.isMediaOffloaded(localID: localId)
        if isOffloaded {
            // Intentional offload - retain remote Tier 3 master and Immich derivative
            return nil
        }

        // Emits EVENT_NODE_DELETED, keyed by the local ID.
        let eventId = engine.enqueueDeleteEvent(localID: localId, scope: scope)
        return eventId.isEmpty ? nil : eventId
    }

    /**
     * Decides what a removal outside the app means for one asset, whose
     * [localIDs] are the asset's own ID and its companions'. A removal the
     * server asked for is not reported back. Otherwise the pairing's
     * [deleteDefault] applies: `trash` sends `everywhere`, `ignore` sends
     * `here`, `hide_and_review` sends `review`, `ask` adds the asset to
     * [pending], and an unknown value (an older server) sends no scope.
     *
     * Returns false when the engine could not record or answer, so the
     * removal is processed again.
     */
    public static func processRemoval(
        assetID: String,
        localIDs: [String],
        deleteDefault: String,
        engine: DeleteSyncEngine,
        pending: PendingServerTrashStore
    ) -> Bool {
        for id in localIDs {
            guard let removedByServer = engine.isRemovedByServer(localID: id) else { return false }
            // The whole asset went for that removal, companions included.
            if removedByServer { return true }
        }
        guard deleteDefault == deleteDefaultAsk else {
            let scope = scope(for: deleteDefault)
            return localIDs.allSatisfy { id in
                if engine.isMediaOffloaded(localID: id) { return true }
                // A copy saved from the server is not the server master.
                guard let downloaded = engine.isDownloadedCopy(localID: id) else { return false }
                return downloaded
                    || processRemovedAsset(localId: id, scope: scope, engine: engine,
                                           isOffloadedHandler: { _ in false }) != nil
            }
        }
        var asked = [String]()
        for id in localIDs {
            guard let status = engine.loadMediaStatus(localID: id) else { return false }
            // Never uploaded or failed: no server node, nothing to ask.
            guard ["COMPLETED", "PENDING", "IN_PROGRESS"].contains(status) else { continue }
            // A copy saved from the server is not the server master.
            guard let downloaded = engine.isDownloadedCopy(localID: id) else { return false }
            if !downloaded { asked.append(id) }
        }
        guard !asked.isEmpty else { return true }
        let info = engine.localMediaInfo(localID: asked[0])
        pending.add(PendingServerTrash(
            assetID: assetID, localIDs: asked,
            fileName: info?.fileName ?? "", nodeUuid: info?.nodeUuid ?? ""
        ))
        return true
    }

    static func scope(for deleteDefault: String) -> String {
        switch deleteDefault {
        case deleteDefaultTrash: return scopeEverywhere
        case deleteDefaultIgnore: return scopeHere
        case deleteDefaultHideAndReview: return scopeReview
        default: return ""
        }
    }

    /**
     * The engine only learns `deleteDefault` from a handshake, in memory, so
     * after a process start (or offline) it reports "". Keeps the last known
     * value so a delete made then still follows it. Returns [live] when
     * known, else the remembered one, else "".
     */
    @discardableResult
    public static func rememberDeleteDefault(_ live: String, defaults: UserDefaults = .standard) -> String {
        let key = BranchDamKeys.deleteDefaultLast.rawValue
        let known = [deleteDefaultAsk, deleteDefaultTrash, deleteDefaultIgnore, deleteDefaultHideAndReview]
        if known.contains(live) {
            defaults.set(live, forKey: key)
            return live
        }
        return defaults.string(forKey: key) ?? ""
    }

    /**
     * Answers "Also trash on server?" for [assetIDs] of the pending list:
     * each gets delete events with scope `everywhere` or `here`, then leaves
     * the list. One whose events could not all be recorded stays. Returns how
     * many were answered.
     */
    @discardableResult
    public static func answerPending(
        assetIDs: Set<String>,
        alsoOnServer: Bool,
        engine: DeleteSyncEngine,
        pending: PendingServerTrashStore
    ) -> Int {
        let scope = alsoOnServer ? scopeEverywhere : scopeHere
        let answered = pending.items().filter { item in
            assetIDs.contains(item.assetID)
                && item.localIDs.allSatisfy { !engine.enqueueDeleteEvent(localID: $0, scope: scope).isEmpty }
        }.map(\.assetID)
        pending.remove(assetIDs: answered)
        return answered.count
    }
}
