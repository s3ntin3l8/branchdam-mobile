import Foundation

/// Well-known error codes returned by the Go core (root `branchdam.go`).
public enum CoreErrorCodes {
    public static let authFailed = "AUTH_FAILED"
    /// The user who paired this device is disabled: wait, don't re-pair.
    public static let accountDisabled = "ACCOUNT_DISABLED"
    public static let serverUnsupported = "SERVER_UNSUPPORTED"
    public static let contextCanceled = "CONTEXT_CANCELED"
    public static let verifiedRequired = "VERIFIED_REQUIRED"
}

/// Outcome of a single `syncBatchOutcome` call.
public enum SyncBatchOutcome: Equatable, Sendable {
    case success(uploaded: Int32, eventsSent: Int32)
    case failed(code: String?)
}

public struct SafeSpaceCandidateVerdict: Codable, Equatable {
    public let localId: String
    public let nodeUuid: String
    public let blake3Hash: String
    public let isVerified: Bool?
    public let isEligible: Bool?
    public let tier: String?

    public init(localId: String, nodeUuid: String = "", blake3Hash: String = "", isVerified: Bool = false, isEligible: Bool = false, tier: String = "") {
        self.localId = localId
        self.nodeUuid = nodeUuid
        self.blake3Hash = blake3Hash
        self.isVerified = isVerified
        self.isEligible = isEligible
        self.tier = tier
    }
}

/// The server's free space and whether uploads are paused for lack of it
/// (`bindingServerStorage`). `known` is false until the server reports an
/// ingest target (an older server never does); unknown is not full.
public struct ServerSpaceStatus: Codable, Equatable, Sendable {
    public let known: Bool
    public let freeBytes: Int64
    public let totalBytes: Int64
    public let lowSpace: Bool
    public let paused: Bool

    public init(known: Bool, freeBytes: Int64, totalBytes: Int64, lowSpace: Bool, paused: Bool) {
        self.known = known
        self.freeBytes = freeBytes
        self.totalBytes = totalBytes
        self.lowSpace = lowSpace
        self.paused = paused
    }

    /// Nothing known, not paused: what the UI shows when the engine is
    /// closed or the call fails.
    public static let unknown = ServerSpaceStatus(known: false, freeBytes: 0, totalBytes: 0, lowSpace: false, paused: false)
}

public struct ActiveUploadProgress: Codable, Equatable, Sendable {
    public let filename: String
    public let bytesSent: Int64
    public let totalBytes: Int64
    public let itemIndex: Int
    public let totalItems: Int
    public let speedBytesPerSec: Double

    public init(
        filename: String,
        bytesSent: Int64,
        totalBytes: Int64,
        itemIndex: Int,
        totalItems: Int,
        speedBytesPerSec: Double
    ) {
        self.filename = filename
        self.bytesSent = bytesSent
        self.totalBytes = totalBytes
        self.itemIndex = itemIndex
        self.totalItems = totalItems
        self.speedBytesPerSec = speedBytesPerSec
    }
}

/// Where a server asset's original lives, from this device's point of view.
/// Display only: it never feeds a reclaim decision (`node-status` stays the
/// only gate).
public enum ServerStorageStatus: Equatable, Sendable {
    /// No local row for the asset's BLAKE3: this device never had it.
    case serverOnly
    /// Removed from this device (reclaimed).
    case cloudOnly
    case onDevice
    case backedUp
}

/// One asset the branchDAM server holds (`ServerAssetItem` in `branchdam.go`),
/// merged by the core with this device's `queue.db` by BLAKE3. A server
/// asset with no local row has `serverOnly` and `isOffloaded` true and an
/// empty `localId`.
public struct ServerAssetItem: Codable, Equatable, Sendable {
    public let localId: String
    public let nodeUuid: String
    public let blake3Hash: String
    public let filename: String
    public let sizeBytes: Int64
    public let capturedAtUnix: Int64
    public let isOffloaded: Bool
    public let lifecycleState: String
    public let mimeType: String
    /// nil when the core doesn't report it (an older core), which is not "no".
    public let verified: Bool?
    public let tier: String
    public let serverOnly: Bool

    public init(
        localId: String = "",
        nodeUuid: String = "",
        blake3Hash: String = "",
        filename: String = "",
        sizeBytes: Int64 = 0,
        capturedAtUnix: Int64 = 0,
        isOffloaded: Bool = false,
        lifecycleState: String = "",
        mimeType: String = "",
        verified: Bool? = nil,
        tier: String = "",
        serverOnly: Bool = false
    ) {
        self.localId = localId
        self.nodeUuid = nodeUuid
        self.blake3Hash = blake3Hash
        self.filename = filename
        self.sizeBytes = sizeBytes
        self.capturedAtUnix = capturedAtUnix
        self.isOffloaded = isOffloaded
        self.lifecycleState = lifecycleState
        self.mimeType = mimeType
        self.verified = verified
        self.tier = tier
        self.serverOnly = serverOnly
    }

    /// Every field is optional on the wire: a missing one takes its zero value.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        localId = try c.decodeIfPresent(String.self, forKey: .localId) ?? ""
        nodeUuid = try c.decodeIfPresent(String.self, forKey: .nodeUuid) ?? ""
        blake3Hash = try c.decodeIfPresent(String.self, forKey: .blake3Hash) ?? ""
        filename = try c.decodeIfPresent(String.self, forKey: .filename) ?? ""
        sizeBytes = try c.decodeIfPresent(Int64.self, forKey: .sizeBytes) ?? 0
        capturedAtUnix = try c.decodeIfPresent(Int64.self, forKey: .capturedAtUnix) ?? 0
        isOffloaded = try c.decodeIfPresent(Bool.self, forKey: .isOffloaded) ?? false
        lifecycleState = try c.decodeIfPresent(String.self, forKey: .lifecycleState) ?? ""
        mimeType = try c.decodeIfPresent(String.self, forKey: .mimeType) ?? ""
        verified = try c.decodeIfPresent(Bool.self, forKey: .verified)
        tier = try c.decodeIfPresent(String.self, forKey: .tier) ?? ""
        serverOnly = try c.decodeIfPresent(Bool.self, forKey: .serverOnly) ?? false
    }

    /// `serverOnly` wins (such an asset is also `isOffloaded`); then
    /// `isOffloaded` is cloud only; otherwise a non-empty `localId` is on
    /// device; otherwise backed up. A server asset never counts as on
    /// device without a local row (same rule as Android's `storageStatus`).
    public var storageStatus: ServerStorageStatus {
        if serverOnly { return .serverOnly }
        if isOffloaded { return .cloudOnly }
        if !localId.isEmpty { return .onDevice }
        return .backedUp
    }
}

/// The server's asset list (`BindingListServerAssetsPage`). `truncated` is
/// true when the server holds more than the core's page cap, so counts are
/// a lower bound.
public struct ServerAssetList: Codable, Equatable, Sendable {
    public let truncated: Bool
    public let assets: [ServerAssetItem]

    public init(truncated: Bool = false, assets: [ServerAssetItem] = []) {
        self.truncated = truncated
        self.assets = assets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        truncated = try c.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
        assets = try c.decodeIfPresent([ServerAssetItem].self, forKey: .assets) ?? []
    }
}

/// What `BindingGetServerAssetDetail` adds to a list row: capture time,
/// camera, dimensions and tags. Every field is optional on the wire; the
/// core sends "" or 0 for one the server has no value for.
public struct ServerAssetDetail: Decodable, Equatable, Sendable {
    /// RFC 3339 with the capture offset, e.g. `2025-10-09T08:06:40+02:00`.
    public var capturedAt: String?
    public var captureTimeSource: String?
    public var cameraMake: String?
    public var cameraModel: String?
    public var lensModel: String?
    public var width: Int?
    public var height: Int?
    public var durationMs: Int64?
    public var thumbState: String?
    public var tags: [String]?
}

/// A branchDAM collection (saved search) as `BindingListServerCollections`
/// reports it. `capturedFrom`/`capturedTo` are RFC 3339 instants of its
/// half-open capture-date range, `""` when that bound is open.
public struct ServerCollection: Decodable, Identifiable, Equatable, Sendable {
    public let id: Int64
    public let name: String
    public let shared: Bool
    public let capturedFrom: String
    public let capturedTo: String
    public let hasOtherFilters: Bool
    public let queryValid: Bool

    private enum CodingKeys: String, CodingKey {
        case id, name, shared, capturedFrom, capturedTo, hasOtherFilters, queryValid
    }

    public init(
        id: Int64,
        name: String,
        shared: Bool = false,
        capturedFrom: String = "",
        capturedTo: String = "",
        hasOtherFilters: Bool = false,
        queryValid: Bool = true
    ) {
        self.id = id
        self.name = name
        self.shared = shared
        self.capturedFrom = capturedFrom
        self.capturedTo = capturedTo
        self.hasOtherFilters = hasOtherFilters
        self.queryValid = queryValid
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(Int64.self, forKey: .id) ?? 0
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        shared = try c.decodeIfPresent(Bool.self, forKey: .shared) ?? false
        capturedFrom = try c.decodeIfPresent(String.self, forKey: .capturedFrom) ?? ""
        capturedTo = try c.decodeIfPresent(String.self, forKey: .capturedTo) ?? ""
        hasOtherFilters = try c.decodeIfPresent(Bool.self, forKey: .hasOtherFilters) ?? false
        queryValid = try c.decodeIfPresent(Bool.self, forKey: .queryValid) ?? true
    }

    /// The parsed `capturedFrom` instant, or nil when open or invalid.
    public var capturedFromDate: Date? { Self.parseRFC3339(capturedFrom) }

    /// The parsed `capturedTo` instant, or nil when open or invalid.
    public var capturedToDate: Date? { Self.parseRFC3339(capturedTo) }

    /// Parses an RFC 3339 timestamp with optional fractional seconds.
    static func parseRFC3339(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: trimmed) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: trimmed)
    }
}

protocol ServerCollectionsFetching: Sendable {
    func listServerCollections() async throws -> [ServerCollection]
}

/// A server call (the asset list, a thumbnail or an asset's detail) was made
/// while the engine is not open.
public struct ServerAssetsEngineNotReady: Error, Equatable {
    public init() {}
}

/// Progress reported by `BindingGetServerDownloadProgress`.
public struct ServerDownloadProgress: Decodable, Equatable, Sendable {
    public let nodeUuid: String
    public let bytes: Int64
    public let total: Int64

    public init(nodeUuid: String, bytes: Int64, total: Int64) {
        self.nodeUuid = nodeUuid
        self.bytes = bytes
        self.total = total
    }
}
