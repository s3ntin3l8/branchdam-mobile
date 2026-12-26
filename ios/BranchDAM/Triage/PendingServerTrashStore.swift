import Foundation

public extension Notification.Name {
    /// The pending "Also trash on server?" list changed, or a sync may have
    /// stored new server removals.
    static let branchdamDeleteSyncChanged = Notification.Name("com.branchdam.mobile.deleteSyncChanged")
}

/// One photo deleted outside the app that waits for "Also trash on server?".
public struct PendingServerTrash: Codable, Equatable, Identifiable, Sendable {
    /// The PhotoKit asset ID.
    public let assetID: String
    /// The local IDs a delete event is owed for (the asset and companions).
    public let localIDs: [String]
    /// "" when unknown; the asset itself can no longer be read.
    public let fileName: String
    /// The server node, for a thumbnail; "" until uploaded.
    public let nodeUuid: String

    public var id: String { assetID }

    public init(assetID: String, localIDs: [String], fileName: String = "", nodeUuid: String = "") {
        self.assetID = assetID
        self.localIDs = localIDs
        self.fileName = fileName
        self.nodeUuid = nodeUuid
    }
}

/// Persisted so a restart keeps the question. Mirrors Android's
/// `PendingServerTrashStore`.
public final class PendingServerTrashStore: @unchecked Sendable {
    public static let shared = PendingServerTrashStore()
    public static let defaultMaxEntries = 5_000

    private static let lock = NSLock()
    private let defaults: UserDefaults
    private let maxEntries: Int

    public init(defaults: UserDefaults = .standard, maxEntries: Int = PendingServerTrashStore.defaultMaxEntries) {
        self.defaults = defaults
        self.maxEntries = maxEntries
    }

    public func items() -> [PendingServerTrash] {
        Self.lock.withLock { load() }
    }

    /// Adds [item]; one already pending for the asset is replaced in place.
    public func add(_ item: PendingServerTrash) {
        Self.lock.withLock {
            var items = load()
            if let index = items.firstIndex(where: { $0.assetID == item.assetID }) {
                items[index] = item
            } else {
                items.append(item)
            }
            save(Array(items.suffix(maxEntries)))
        }
        notify()
    }

    public func remove(assetIDs: [String]) {
        let ids = Set(assetIDs)
        let changed = Self.lock.withLock {
            let items = load()
            let kept = items.filter { !ids.contains($0.assetID) }
            guard kept.count != items.count else { return false }
            save(kept)
            return true
        }
        if changed { notify() }
    }

    private func notify() {
        NotificationCenter.default.post(name: .branchdamDeleteSyncChanged, object: nil)
    }

    private func load() -> [PendingServerTrash] {
        guard let data = defaults.data(forKey: BranchDamKeys.pendingServerTrash.rawValue) else { return [] }
        return (try? JSONDecoder().decode([PendingServerTrash].self, from: data)) ?? []
    }

    private func save(_ items: [PendingServerTrash]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        defaults.set(data, forKey: BranchDamKeys.pendingServerTrash.rawValue)
    }
}

/// Assets being deleted for a server removal, kept from before the system
/// dialog until the library scan has seen the delete. The scan does not
/// report these back, even when the answer could not be stored (app killed,
/// write failed) or the server cancelled the removal while the dialog was open.
public final class ServerRemovalDeletes: @unchecked Sendable {
    public static let shared = ServerRemovalDeletes()

    private static let lock = NSLock()
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func assetIDs() -> Set<String> {
        Self.lock.withLock { load() }
    }

    func add(_ ids: [String]) {
        Self.lock.withLock { save(load().union(ids)) }
    }

    func remove(_ ids: [String]) {
        Self.lock.withLock { save(load().subtracting(ids)) }
    }

    private func load() -> Set<String> {
        Set(defaults.stringArray(forKey: BranchDamKeys.serverRemovalDeletes.rawValue) ?? [])
    }

    private func save(_ ids: Set<String>) {
        defaults.set(ids.sorted(), forKey: BranchDamKeys.serverRemovalDeletes.rawValue)
    }
}
