import Foundation
import Photos

/// Drives the two delete banners: "Also trash on server?" for photos deleted
/// outside the app, and the removals the server queued.
@MainActor
final class DeleteSyncViewModel: ObservableObject {
    @Published private(set) var pendingTrash: [PendingServerTrash] = []
    @Published private(set) var removals: [ServerRemovalItem] = []
    @Published private(set) var isApplying = false
    @Published private(set) var isAnswering = false

    private let engine: DeleteSyncEngine
    private let server: AppleServerRemovals
    private let store: PendingServerTrashStore
    private let syncNow: () -> Void
    /// Only the latest refresh may publish.
    private var generation = 0

    init(
        engine: DeleteSyncEngine = BranchDamCoreBridge.shared,
        server: AppleServerRemovals = AppleServerRemovals(),
        store: PendingServerTrashStore = .shared,
        syncNow: @escaping () -> Void = { BackgroundSyncManager.shared.triggerImmediateSync() }
    ) {
        self.engine = engine
        self.server = server
        self.store = store
        self.syncNow = syncNow
    }

    func refresh() async {
        generation += 1
        let current = generation
        pendingTrash = store.items()
        let server = self.server
        let items = await Task.detached(priority: .utility) { server.pendingItems() }.value
        guard current == generation else { return }
        removals = items
    }

    /// Answers "Also trash on server?" for [assetIDs]. Ignored while another
    /// answer is running, so a second tap cannot queue the events twice.
    func answerPendingTrash(_ assetIDs: Set<String>, alsoOnServer: Bool) async {
        guard !isAnswering else { return }
        isAnswering = true
        defer { isAnswering = false }
        let engine = self.engine
        let store = self.store
        let answered = await Task.detached(priority: .userInitiated) {
            AppleTrashSyncObserver.answerPending(
                assetIDs: assetIDs, alsoOnServer: alsoOnServer, engine: engine, pending: store
            )
        }.value
        pendingTrash = store.items()
        if answered > 0 { syncNow() }
    }

    /// Removes [removeAssetIDs] from the phone with one system prompt and
    /// keeps the other offered ones. Returns how many were removed.
    @discardableResult
    func applyRemovals(removing removeAssetIDs: Set<String>) async -> Int {
        guard !isApplying else { return 0 }
        isApplying = true
        defer { isApplying = false }
        let server = self.server
        let items = removals
        let outcome = await Task.detached(priority: .userInitiated) {
            server.apply(items: items, removeAssetIDs: removeAssetIDs)
        }.value
        await refresh()
        guard case .done(let removed) = outcome else { return 0 }
        return removed
    }
}
