import Foundation

/// What the Server Gallery needs from the engine: the server's asset list.
/// `BranchDamCoreBridge` implements it; tests use a fake.
protocol ServerAssetListing: Sendable {
    func listServerAssets() async throws -> ServerAssetList
}

extension BranchDamCoreBridge: ServerAssetListing {}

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
        } else {
            loadError = error.localizedDescription
        }
    }
}
