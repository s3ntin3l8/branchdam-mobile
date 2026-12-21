import Foundation
import Combine
import ImageIO
import Photos
#if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
import BranchdamCore
#elseif !BRANCHDAM_ALLOW_MOCK_CORE
#error("Missing BranchdamCore native framework. Run 'make mobile-build-ios' before building (or define BRANCHDAM_ALLOW_MOCK_CORE to use mocks).")
#endif

private let coreErrorCodePattern = try! NSRegularExpression(pattern: "branchdam: ([A-Z][A-Z0-9_]*):")

/// Extracts the core's error code from a gomobile error description.
/// The core's errors render as `branchdam: <CODE>: <message>`; anything
/// else yields nil.
public func coreErrorCode(_ message: String) -> String? {
    let range = NSRange(message.startIndex..<message.endIndex, in: message)
    guard let match = coreErrorCodePattern.firstMatch(in: message, range: range),
          match.numberOfRanges > 1,
          let codeRange = Range(match.range(at: 1), in: message) else {
        return nil
    }
    return String(message[codeRange])
}

/// Well-known error codes returned by the Go core (root `branchdam.go`).
public enum CoreErrorCodes {
    public static let authFailed = "AUTH_FAILED"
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


#if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
/// The engine's key store (`BindingSetKeyStore` in the Go binding): stores
/// a rotated API key the server delivered on a handshake (branchDAM S13)
/// in the Keychain through [PairingCredentialStore] before the engine
/// starts using it, and the previous key again if the server refuses the
/// new one. Throwing keeps the engine on its current key. The engine calls
/// it on a Go thread while one of the bridge's own calls is waiting on Go,
/// so it touches only the Keychain, never the bridge's queues.
final class KeychainRotatedKeyStore: NSObject, BranchdamKeyStoreProtocol {
    private let credentials: PairingCredentialStore

    init(credentials: PairingCredentialStore = PairingCredentialStore(store: AppleKeychain.shared)) {
        self.credentials = credentials
    }

    func storeAPIKey(_ apiKey: String?) throws {
        try credentials.saveRotatedAPIKey(apiKey ?? "")
    }
}
#endif

/// Runs blocking native calls one at a time, so cancelling a caller's task
/// ends its own call and never another's: a queued call never starts, and a
/// running one gets `cancelRunning`, which finishes before the next call
/// starts. A cancel that lands before the core has published its own cancel
/// func finds nothing, and that call runs to the core's timeout.
final class CancellableCallRunner: @unchecked Sendable {
    private final class Call: @unchecked Sendable {
        var cancelled = false
        var running = false
        let cancelSent = DispatchGroup()
    }

    private let queue = DispatchQueue(label: "com.branchdam.mobile.bridge.listing", qos: .userInitiated)
    private let lock = NSLock()
    private let cancelRunning: @Sendable () -> Void

    init(cancelRunning: @escaping @Sendable () -> Void) {
        self.cancelRunning = cancelRunning
    }

    func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        let call = Call()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result { try self.execute(call, work) })
                }
            }
        } onCancel: {
            self.cancel(call)
        }
    }

    private func execute<T>(_ call: Call, _ work: () throws -> T) throws -> T {
        try lock.withLock {
            if call.cancelled { throw CancellationError() }
            call.running = true
        }
        defer {
            lock.withLock { call.running = false }
            call.cancelSent.wait()
        }
        return try work()
    }

    /// Never blocks the canceller: the native cancel takes the binding lock,
    /// which a pending re-pair can hold up, so it runs on a global queue.
    private func cancel(_ call: Call) {
        lock.withLock {
            call.cancelled = true
            if call.running {
                DispatchQueue.global(qos: .userInitiated).async(group: call.cancelSent, execute: cancelRunning)
            }
        }
    }
}

/// Where the Server Gallery gets a server asset's thumbnail.
protocol ServerThumbnailFetching: Sendable {
    /// The cached JPEG, or nil when the server has none.
    func fetchServerThumbnail(nodeUuid: String) async throws -> URL?
}

/// The disk cache in front of `BindingFetchServerThumbnail`
/// (`Caches/server_thumbs/<nodeUuid>.jpg`). Core calls run on its own queue,
/// at most `maxConcurrent` at once, and one at a time per node: the core
/// writes a fixed `.part` path, which concurrent calls would interleave.
final class ServerThumbnailStore: ServerThumbnailFetching, @unchecked Sendable {
    static let maxConcurrent = 4
    /// How long a node with no thumbnail, or a failed fetch, is not asked
    /// for again (Android's `THUMBNAIL_MISS_TTL_MS`).
    static let defaultMissTTL: TimeInterval = 5 * 60

    private final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private let directory: URL
    /// Writes the thumbnail to the path, or returns false when there is none.
    private let download: @Sendable (_ nodeUuid: String, _ destPath: String) throws -> Bool
    private let missTTL: TimeInterval
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var misses = [String: Date]()
    /// Bumped by `forgetMisses`, so an older fetch cannot record one after it.
    private var missGeneration = 0
    /// The last operation queued for each node, which the next one waits for.
    private var latest = [String: Operation]()

    init(
        directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("server_thumbs", isDirectory: true),
        missTTL: TimeInterval = ServerThumbnailStore.defaultMissTTL,
        download: @escaping @Sendable (String, String) throws -> Bool
    ) {
        self.directory = directory
        self.missTTL = missTTL
        self.download = download
        queue.name = "com.branchdam.mobile.bridge.thumbnails"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = Self.maxConcurrent
    }

    /// Cancelling the calling task drops a fetch that has not started; a
    /// running one finishes (the core bounds it) and is cached.
    func fetchServerThumbnail(nodeUuid: String) async throws -> URL? {
        // The UUID names a file: nothing else may reach the path.
        guard UUID(uuidString: nodeUuid) != nil else { return nil }
        let destination = directory.appendingPathComponent("\(nodeUuid).jpg")
        if Self.isCached(destination) { return destination }
        if isRecentMiss(nodeUuid) { return nil }
        let cancellation = Cancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Never `Operation.cancel()`: the block must run to resume.
                let operation = BlockOperation {
                    continuation.resume(with: Result {
                        try self.load(nodeUuid, to: destination, cancellation: cancellation)
                    })
                }
                operation.completionBlock = { [weak self, weak operation] in
                    guard let self else { return }
                    self.lock.withLock {
                        if self.latest[nodeUuid] === operation { self.latest[nodeUuid] = nil }
                    }
                }
                self.lock.withLock {
                    if let previous = self.latest[nodeUuid] { operation.addDependency(previous) }
                    self.latest[nodeUuid] = operation
                    self.queue.addOperation(operation)
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private func load(_ nodeUuid: String, to destination: URL, cancellation: Cancellation) throws -> URL? {
        if cancellation.isCancelled { throw CancellationError() }
        if Self.isCached(destination) { return destination }
        // The fetch this one waited for may have missed.
        if isRecentMiss(nodeUuid) { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let generation = lock.withLock { missGeneration }
        do {
            let found = try download(nodeUuid, destination.path)
            recordMiss(nodeUuid, missed: !found, generation: generation)
            return found ? destination : nil
        } catch let error as ServerAssetsEngineNotReady {
            // Nothing was asked of the server.
            throw error
        } catch {
            recordMiss(nodeUuid, missed: true, generation: generation)
            throw error
        }
    }

    /// Lets every node be asked for again: the engine was (re)opened.
    func forgetMisses() {
        lock.withLock {
            misses = [:]
            missGeneration += 1
        }
    }

    private func isRecentMiss(_ nodeUuid: String) -> Bool {
        lock.withLock {
            guard let missedAt = misses[nodeUuid] else { return false }
            return Date().timeIntervalSince(missedAt) < missTTL
        }
    }

    private func recordMiss(_ nodeUuid: String, missed: Bool, generation: Int) {
        lock.withLock {
            guard generation == missGeneration else { return }
            misses[nodeUuid] = missed ? Date() : nil
        }
    }

    private static func isCached(_ url: URL) -> Bool {
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int
        return (size ?? 0) > 0
    }
}

/// Bridge between the Swift shells (camera-roll observer, BGTask manager,
/// audit UI) and the gomobile-bound `branchdam` Go engine.
///
/// The gomobile calls block (they marshal arguments and call into Go over
/// a sequence number channel), so the synchronous methods below dispatch
/// onto private queues and wait:
///
/// - `syncQueue` (serial) runs `syncBatchOutcome`, which can hold it for the whole
///   batch timeout.
/// - `queryQueue` (concurrent) runs every other engine call, so queue
///   counts, statuses and enqueues never wait behind an upload batch.
///   The Go engine already serialises its own SQLite access (Android
///   issues these calls from a thread pool too).
/// - Opening and closing the engine take both: they run on `syncQueue`
///   (never under an in-flight batch) as a barrier on `queryQueue` (never
///   under an in-flight query).
///
/// `@MainActor` code must not call the synchronous methods: use the
/// `...Async` variants, which wait on a background thread instead of
/// blocking the main actor.
public class BranchDamCoreBridge: @unchecked Sendable {
    public static let shared = BranchDamCoreBridge()

    /// Agent ID used when none was stored at pairing (installs paired
    /// before the agent ID was persisted, or never paired).
    public static let defaultAgentID = "iphone-companion"

    private let syncQueue = DispatchQueue(label: "com.branchdam.mobile.bridge.sync", qos: .utility)
    private let queryQueue = DispatchQueue(
        label: "com.branchdam.mobile.bridge.query",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let listingRunner = CancellableCallRunner {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        BranchdamBindingCancelListServerAssets()
        #endif
    }

    private let thumbnailStore = ServerThumbnailStore { nodeUuid, destPath in
        try BranchDamCoreBridge.shared.fetchServerThumbnailBlocking(nodeUuid: nodeUuid, destPath: destPath)
    }

    private let stateLock = NSLock()
    private var initializedFlag = false
    private var configuredBaseURLValue: String?
    private var mockOffloadedSet = Set<String>()

    public var isInitialized: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return initializedFlag
    }

    private func setInitialized(_ value: Bool, baseURL: String? = nil) {
        stateLock.lock()
        initializedFlag = value
        configuredBaseURLValue = value ? baseURL : nil
        stateLock.unlock()
        if value { thumbnailStore.forgetMisses() }
    }

    /// The server URL the open engine was configured with (the one a
    /// reachability check reaches), or nil while the engine is closed.
    public var configuredBaseURL: String? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return configuredBaseURLValue
    }

    /// Runs a query-class engine call on `queryQueue`, so it never
    /// overlaps opening or closing the engine. For the bridge extensions
    /// in other files (see PendingImportEngine.swift); must not be called
    /// from a block already on `queryQueue`.
    func onQueryQueue<T>(_ body: () -> T) -> T {
        queryQueue.sync(execute: body)
    }

    /// The app's marketing version (CFBundleShortVersionString), sent to
    /// the server as the client version. Empty when the bundle has none,
    /// in which case the engine substitutes its own version.
    public static var clientVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }

    /// True when the native `Branchdam` gomobile framework is linked into
    /// this build, false only when compiled with `BRANCHDAM_ALLOW_MOCK_CORE`.
    public static var isNativeCoreLinked: Bool {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        return true
        #else
        return false
        #endif
    }

    static func callBinding(_ body: (NSErrorPointer) -> Bool) throws {
        var err: NSError?
        guard body(&err) else {
            throw err ?? NSError(
                domain: "Branchdam",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Native core call failed"]
            )
        }
    }

    static func callBindingValue<T>(_ initial: T, _ body: (UnsafeMutablePointer<T>, NSErrorPointer) -> Bool) throws -> T {
        var value = initial
        var err: NSError?
        guard body(&value, &err) else {
            throw err ?? NSError(
                domain: "Branchdam",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Native core call failed"]
            )
        }
        return value
    }

    static func callBindingBool(_ body: (UnsafeMutablePointer<ObjCBool>, NSErrorPointer) -> Bool) throws -> Bool {
        var value: ObjCBool = false
        var err: NSError?
        guard body(&value, &err) else {
            throw err ?? NSError(
                domain: "Branchdam",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Native core call failed"]
            )
        }
        return value.boolValue
    }

    static func callBindingString(_ body: (NSErrorPointer) -> String) throws -> String {
        var err: NSError?
        let result = body(&err)
        if let err {
            throw err
        }
        return result
    }

    /// The version of the engine bundled with this build.
    public static var engineVersion: String {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let version = BranchdamVersion()
        if !version.isEmpty {
            return version
        }
        return clientVersion.isEmpty ? "unknown" : clientVersion
        #else
        return "unavailable"
        #endif
    }

    private init() {}

    public func initialize(
        dbPath: String,
        baseURL: String,
        apiKey: String = "",
        agentID: String = BranchDamCoreBridge.defaultAgentID,
        clientVersion: String = BranchDamCoreBridge.clientVersion,
        devCleartextHosts: String = ""
    ) -> Bool {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        // Re-pairing while a batch is uploading: ask it to stop at its next
        // checkpoint rather than wait out the whole batch timeout.
        if isInitialized {
            setCancelFlag()
        }
        var success = false
        withEngineExclusive {
            if self.isInitialized {
                try? Self.callBinding { BranchdamBindingClose($0) }
                self.setInitialized(false)
            }
            let keyToUse = apiKey.isEmpty ? AppleKeychain.shared.apiKey ?? "" : apiKey
            // Before the engine opens, so it can store a rotated API key.
            BranchdamBindingSetKeyStore(KeychainRotatedKeyStore())
            do {
                try Self.callBinding {
                    BranchdamBindingOpen(dbPath, baseURL, keyToUse, agentID, clientVersion, devCleartextHosts, $0)
                }
                self.setInitialized(true, baseURL: baseURL)
                success = true
            } catch {
                self.setInitialized(false)
                NSLog("BranchDamCoreBridge initialize failed: %@", String(describing: error))
            }
        }
        return success
        #else
        setInitialized(true, baseURL: baseURL)
        return true
        #endif
    }

    public func shutdown() {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        withEngineExclusive {
            try? Self.callBinding { BranchdamBindingClose($0) }
            self.setInitialized(false)
        }
        #else
        setInitialized(false)
        #endif
    }

    /// Runs [work] with no batch and no query in flight: open/close must
    /// not race either.
    private func withEngineExclusive(_ work: () -> Void) {
        syncQueue.sync {
            queryQueue.sync(flags: .barrier) {
                work()
            }
        }
    }

    /// Opens the engine from the stored pairing (server URL in
    /// UserDefaults, API key and agent ID in the Keychain) if it is not
    /// open yet.
    @discardableResult
    public func startEngineIfNeeded() -> Bool {
        if isInitialized { return true }
        let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dbPath = docsDir.appendingPathComponent("branchdam_queue.db").path
        let storedServer = UserDefaults.standard.string(forKey: BranchDamKeys.serverUrl.rawValue) ?? ""
        if !storedServer.isEmpty {
            let agentID = PairingCredentialStore(store: AppleKeychain.shared).resolvedAgentID()
            return initialize(dbPath: dbPath, baseURL: storedServer, agentID: agentID)
        }
        return false
    }

    public func fetchNamingTemplate() -> String? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var tpl: String? = nil
        queryQueue.sync {
            do {
                let res = try Self.callBindingString { BranchdamBindingFetchNamingTemplate($0) }
                if !res.isEmpty {
                    tpl = res
                }
            } catch {
                NSLog("fetchNamingTemplate failed: %@", String(describing: error))
            }
        }
        return tpl
        #else
        return nil
        #endif
    }

    /// Fallback capture time (unix seconds) parsed from a media filename by the
    /// shared Go parser (`core/capturetime`, same one Android uses), read in the
    /// device's current zone. Nil when the name carries no date. Needs no open
    /// engine, so it is safe to call before `initialize`.
    static func captureUnix(fromFilename filename: String, timeZone: TimeZone = .current) -> Int64? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let unix = BranchdamBindingCaptureTimeFromFilename(filename, timeZone.identifier)
        return unix == 0 ? nil : unix
        #else
        return nil
        #endif
    }

    /// Capture time (unix seconds) for an asset: PhotoKit's creationDate wins,
    /// else the filename date, else 0. One choice for every enqueue site.
    static func captureUnix(creationDate: Date?, filename: String, timeZone: TimeZone = .current) -> Int64 {
        if let creationDate { return Int64(creationDate.timeIntervalSince1970) }
        return captureUnix(fromFilename: filename, timeZone: timeZone) ?? 0
    }

    /// The reclaim baseline the core records with an item's BLAKE3 and
    /// re-verifies before a Safe-Space reclaim deletes it (#229): the
    /// PHAsset's modificationDate as unix seconds, or its creationDate when
    /// modificationDate is nil (common for never-edited camera originals,
    /// #232). The same fallback runs at enqueue and at reclaim, so an
    /// asset baselined on its creationDate and edited later gets a non-nil
    /// modificationDate that differs from the baseline and is kept
    /// (local-changed). PhotoKit exposes no public file size, so sizeBytes
    /// is always 0 (the core then compares the modification time only).
    /// Companions ("<id>/pairedVideo", "<id>/alternatePhoto", "<id>/edit",
    /// and "<id>/edit/<64-hex BLAKE3>") report their parent's date.
    /// Anything that is not (part of) a PHAsset in the
    /// library (an OTG card file, no photo access) or has neither date
    /// yields (0, 0), which the core never reclaims.
    static func photoLibraryFileState(localID: String) -> (sizeBytes: Int64, modifiedUnix: Int64) {
        let bareId = localID.hasPrefix("ph://") ? String(localID.dropFirst(5)) : localID
        let cleanId = AssetResourcePlan.parentAssetID(of: bareId)
        guard !cleanId.isEmpty else { return (0, 0) }
        let assets = PHAsset.fetchAssets(
            withLocalIdentifiers: [cleanId], options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
        )
        guard let asset = assets.firstObject,
              let modified = asset.modificationDate ?? asset.creationDate else { return (0, 0) }
        return (0, Int64(modified.timeIntervalSince1970))
    }

    /// The baseline to record for a copy already staged at stagedPath. The
    /// stager copied the bytes before this runs, so an asset modified after
    /// the copy began would pair the old bytes' hash with the new
    /// modificationDate -- and a later reclaim would then delete the new
    /// bytes. When the baseline date (modificationDate, or creationDate
    /// when that is nil -- see photoLibraryFileState) is not older than the
    /// staged file's creation date the baseline is dropped to (0, 0)
    /// instead, which the core never reclaims (fail-safe; a re-import
    /// records a fresh one).
    static func enqueueBaseline(localID: String, stagedPath: String) -> (sizeBytes: Int64, modifiedUnix: Int64) {
        let state = photoLibraryFileState(localID: localID)
        guard state.modifiedUnix > 0 else { return state }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: stagedPath),
              let stagedAt = (attrs[.creationDate] as? Date) ?? (attrs[.modificationDate] as? Date) else {
            return (0, 0)
        }
        // Whole seconds on both sides, matching what is recorded.
        return state.modifiedUnix < Int64(stagedAt.timeIntervalSince1970) ? state : (0, 0)
    }

    /// `sizeBytes` is kept for source compatibility but not recorded: the
    /// reclaim side cannot read a PHAsset's size, so a recorded size could
    /// only ever mismatch (see photoLibraryFileState).
    public func enqueueMedia(
        localPath: String,
        filename: String,
        capturedAtUnix: Int64,
        localID: String,
        cameraModel: String = "",
        sizeBytes: Int64 = 0
    ) -> Int64 {
        let baseline = Self.enqueueBaseline(localID: localID, stagedPath: localPath)
        return enqueueMedia(
            localPath: localPath, filename: filename, capturedAtUnix: capturedAtUnix,
            localID: localID, cameraModel: cameraModel, modifiedUnix: baseline.modifiedUnix
        )
    }

    /// The caller captured the PhotoKit baseline before copying the resource.
    func enqueueMedia(
        localPath: String, filename: String, capturedAtUnix: Int64, localID: String,
        cameraModel: String = "", modifiedUnix: Int64
    ) -> Int64 {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return 0 }
        var uploadId: Int64 = 0
        let resolvedCameraModel = cameraModel.isEmpty ? Self.readCameraModel(localPath: localPath) : cameraModel
        queryQueue.sync {
            do {
                uploadId = try Self.callBindingValue(Int64(0)) { ret, err in
                    BranchdamBindingEnqueueMediaWithBaseline(
                        localPath,
                        filename,
                        localID,
                        resolvedCameraModel,
                        "",
                        capturedAtUnix,
                        0,
                        modifiedUnix,
                        ret,
                        err
                    )
                }
            } catch {
                NSLog("enqueueMedia failed: %@", String(describing: error))
            }
        }
        return uploadId
        #else
        return 1
        #endif
    }

    static func readCameraModel(localPath: String) -> String {
        let url = URL(fileURLWithPath: localPath)
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any] else {
            return ""
        }
        return tiff[kCGImagePropertyTIFFModel as String] as? String ?? ""
    }

    /// Enqueues a lineage edge between two local media items. Despite the
    /// labels, parentUUID and childUUID are local IDs: the bare PHAsset
    /// localIdentifier the media was enqueued for upload under (or a
    /// synthetic child ID such as "<localIdentifier>/pairedVideo"). The core
    /// resolves them to server node UUIDs once both are uploaded.
    public func enqueueLineageEvent(
        parentUUID: String,
        childUUID: String,
        relationshipType: String,
        resolver: String,
        confidence: Double
    ) -> String {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return "" }
        var eventUuid: String = ""
        queryQueue.sync {
            do {
                eventUuid = try Self.callBindingString {
                    BranchdamBindingEnqueueLineageEvent(
                        parentUUID,
                        childUUID,
                        relationshipType,
                        resolver,
                        confidence,
                        $0
                    )
                }
            } catch {
                NSLog("enqueueLineageEvent failed: %@", String(describing: error))
            }
        }
        return eventUuid
        #else
        return UUID().uuidString
        #endif
    }

    /// Enqueues EVENT_NODE_DELETED for a local media item, identified by the
    /// local ID it was enqueued for upload under (not a node UUID). The core
    /// sends it as the uploaded node's UUID and drops it for media that was
    /// never uploaded or was reclaimed.
    public func enqueueDeleteEvent(localID: String) -> String {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return "" }
        var eventUuid: String = ""
        queryQueue.sync {
            do {
                eventUuid = try Self.callBindingString {
                    BranchdamBindingEnqueueDeleteEvent(localID, $0)
                }
            } catch {
                NSLog("enqueueDeleteEvent failed: %@", String(describing: error))
            }
        }
        return eventUuid
        #else
        return UUID().uuidString
        #endif
    }

    public func syncBatchOutcome(timeoutSecs: Int32 = 120, batchSize: Int32 = 10) -> SyncBatchOutcome {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return .failed(code: nil) }
        var outcome: SyncBatchOutcome = .failed(code: nil)
        syncQueue.sync {
            do {
                let resStr = try Self.callBindingString {
                    BranchdamBindingSyncBatch(Int64(timeoutSecs), Int64(batchSize), $0)
                }
                let parts = resStr.split(separator: ",")
                if parts.count == 2,
                   let u = Int32(parts[0]),
                   let e = Int32(parts[1]) {
                    outcome = .success(uploaded: u, eventsSent: e)
                } else {
                    outcome = .success(uploaded: 0, eventsSent: 0)
                }
            } catch {
                NSLog("syncBatch failed: %@", String(describing: error))
                let code = coreErrorCode(error.localizedDescription)
                    ?? coreErrorCode(String(describing: error))
                outcome = .failed(code: code)
            }
        }
        return outcome
        #else
        return .success(uploaded: 0, eventsSent: 0)
        #endif
    }

    /// Hands the core the phone's storage, battery and connection for the
    /// telemetry it sends at the end of each sync batch. `networkType` is
    /// "wifi", "cellular" or "none". Best effort: a failure is logged.
    public func setDeviceState(
        deviceName: String,
        totalBytes: Int64,
        freeBytes: Int64,
        batteryLevel: Int,
        isCharging: Bool,
        networkType: String
    ) {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return }
        do {
            try Self.callBinding {
                BranchdamBindingSetDeviceState(
                    "ios", deviceName, totalBytes, freeBytes, Int64(batteryLevel), isCharging, networkType, $0)
            }
        } catch {
            NSLog("setDeviceState failed: %@", String(describing: error))
        }
        #endif
    }

    /// Sends telemetry outside a sync batch; the core sends at most one per
    /// 15 minutes and logs a failed send instead of returning it.
    public func reportTelemetry() {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return }
        do {
            try Self.callBinding { BranchdamBindingReportTelemetry($0) }
        } catch {
            NSLog("reportTelemetry failed: %@", String(describing: error))
        }
        #endif
    }

    public func isMediaOffloaded(localID: String) -> Bool {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return false }
        var out: Bool = false
        queryQueue.sync {
            do {
                out = try Self.callBindingBool { BranchdamBindingIsMediaOffloaded(localID, $0, $1) }
            } catch {
                NSLog("isMediaOffloaded failed: %@", String(describing: error))
            }
        }
        return out
        #else
        stateLock.lock()
        defer { stateLock.unlock() }
        return mockOffloadedSet.contains(localID)
        #endif
    }

    public func setMediaOffloaded(localID: String, isOffloaded: Bool) -> Bool {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return false }
        var success = false
        queryQueue.sync {
            do {
                try Self.callBinding { BranchdamBindingSetMediaOffloaded(localID, isOffloaded, $0) }
                success = true
            } catch {
                NSLog("setMediaOffloaded failed: %@", String(describing: error))
            }
        }
        return success
        #else
        stateLock.lock()
        defer { stateLock.unlock() }
        if isOffloaded {
            mockOffloadedSet.insert(localID)
        } else {
            mockOffloadedSet.remove(localID)
        }
        return true
        #endif
    }

    public func reclaimSafeSpace(localID: String, modifiedUnix: Int64? = nil) -> (eligible: Bool, reason: String) {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return (false, "Engine not initialized") }
        // The core keeps the asset unless this date matches the enqueue baseline.
        let current = modifiedUnix ?? Self.photoLibraryFileState(localID: localID).modifiedUnix
        var eligible = false
        var reason = ""
        queryQueue.sync {
            do {
                try Self.callBinding { BranchdamBindingReclaimSafeSpace(localID, 0, current, $0) }
                eligible = true
            } catch {
                reason = String(describing: error)
                NSLog("reclaimSafeSpace failed: %@", reason)
            }
        }
        return (eligible, reason)
        #else
        return (true, "")
        #endif
    }

    /// The IDs of the RAW (.dng) photos that have a JPEG of the same base name in the same folder
    /// (the core's pairing rule, `BindingRawJpegPairs`). Empty when the call fails: the RAW mode
    /// then offers nothing. `items` are `(id, folder, name)`.
    public func rawIdsWithJpeg(items: [(id: String, folder: String, name: String)]) -> Set<String> {
        guard !items.isEmpty else { return [] }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let payload = items.map { ["id": $0.id, "folder": $0.folder, "name": $0.name] }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else { return [] }
        var out = Set<String>()
        queryQueue.sync {
            do {
                let reply = try Self.callBindingString { BranchdamBindingRawJpegPairs(json, $0) }
                if let raw = reply.data(using: .utf8),
                   let ids = try? JSONSerialization.jsonObject(with: raw) as? [String] {
                    out = Set(ids)
                }
            } catch {
                NSLog("rawIdsWithJpeg failed: %@", String(describing: error))
            }
        }
        return out
        #else
        return []
        #endif
    }

    public func getMediaStatus(localID: String) -> String {
        loadMediaStatus(localID: localID) ?? "NOT_ENQUEUED"
    }

    /// The upload status of [localID], or nil when it could not be read
    /// (engine not open, query failure) -- unlike getMediaStatus, a
    /// failure is not "NOT_ENQUEUED".
    public func loadMediaStatus(localID: String) -> String? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var status: String?
        queryQueue.sync {
            do {
                status = try Self.callBindingString { BranchdamBindingGetMediaStatus(localID, $0) }
            } catch {
                NSLog("getMediaStatus failed: %@", String(describing: error))
            }
        }
        return status
        #else
        return nil
        #endif
    }

    public func getAllMediaStatuses() -> [String: String] {
        loadAllMediaStatuses() ?? [:]
    }

    /// Every upload status by local ID, or nil when they could not be read
    /// (engine not open, query or decode failure) -- unlike
    /// getAllMediaStatuses, a failure is not an empty map, so a caller can
    /// tell "nothing queued" from "unknown".
    public func loadAllMediaStatuses() -> [String: String]? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var map: [String: String]?
        queryQueue.sync {
            do {
                let jsonStr = try Self.callBindingString { BranchdamBindingGetAllMediaStatuses($0) }
                if let data = jsonStr.data(using: .utf8) {
                    do {
                        map = try JSONDecoder().decode([String: String].self, from: data)
                    } catch {
                        NSLog("getAllMediaStatuses: decode failed: %@", String(describing: error))
                    }
                }
            } catch {
                NSLog("getAllMediaStatuses failed: %@", String(describing: error))
            }
        }
        return map
        #else
        return nil
        #endif
    }

    /// What the server last said about each uploaded item's node, by local
    /// ID: "live", "trashed" or "missing" (`bindingGetServerStates`, refreshed
    /// during each sync). An item the server was never asked about is absent.
    /// nil when the engine is not open or the call fails, so a failure never
    /// reads as "trashed" -- and never as "restored" either.
    public func loadServerStates() -> [String: String]? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var map: [String: String]?
        queryQueue.sync {
            do {
                let jsonStr = try Self.callBindingString { BranchdamBindingGetServerStates($0) }
                if let data = jsonStr.data(using: .utf8) {
                    do {
                        map = try JSONDecoder().decode([String: String].self, from: data)
                    } catch {
                        NSLog("getServerStates: decode failed: %@", String(describing: error))
                    }
                }
            } catch {
                NSLog("getServerStates failed: %@", String(describing: error))
            }
        }
        return map
        #else
        return nil
        #endif
    }

    public func getServerStates() -> [String: String] {
        loadServerStates() ?? [:]
    }

    /// The pairing's default for a delete made outside the app, from the
    /// latest handshake (`bindingDeleteDefault`): "ignore", "trash" or "ask";
    /// "" when unknown (no handshake yet, an older server, engine not open).
    /// Replaces `trashOnDeviceDeletion`, which the core no longer exposes.
    public func deleteDefault() -> String {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return "" }
        var value = ""
        queryQueue.sync {
            do {
                value = try Self.callBindingString { BranchdamBindingDeleteDefault($0) }
            } catch {
                NSLog("deleteDefault failed: %@", String(describing: error))
            }
        }
        return value
        #else
        return ""
        #endif
    }

    /// Records the user's confirmed "upload again" for an item the server
    /// trashed (`bindingRequestReupload`). Call it right before enqueueing the
    /// same local ID: that enqueue then re-queues the upload and sends the
    /// bytes. Unknown IDs are a no-op in the core. False when it failed.
    @discardableResult
    public func requestReupload(localID: String) -> Bool {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return false }
        var success = false
        queryQueue.sync {
            do {
                try Self.callBinding { BranchdamBindingRequestReupload(localID, $0) }
                success = true
            } catch {
                NSLog("requestReupload failed: %@", String(describing: error))
            }
        }
        return success
        #else
        return false
        #endif
    }

    public func countPendingUploads() -> Int64? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var count: Int64? = nil
        queryQueue.sync {
            do {
                count = try Self.callBindingValue(Int64(0)) { BranchdamBindingCountPendingUploads($0, $1) }
            } catch {
                NSLog("countPendingUploads failed: %@", String(describing: error))
            }
        }
        return count
        #else
        return isInitialized ? 0 : nil
        #endif
    }

    /// Unix seconds before which this device must be paired again because
    /// the server rotated its API key but could not deliver the new one
    /// (`bindingRepairDeadlineUnix`, #218), 0 when no such rotation is
    /// pending, or nil when the engine is not open. The engine learns it
    /// on a handshake.
    public func repairDeadlineUnix() -> Int64? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var deadline: Int64? = nil
        queryQueue.sync {
            do {
                deadline = try Self.callBindingValue(Int64(0)) { BranchdamBindingRepairDeadlineUnix($0, $1) }
            } catch {
                NSLog("repairDeadlineUnix failed: %@", String(describing: error))
            }
        }
        return deadline
        #else
        return isInitialized ? 0 : nil
        #endif
    }

    /// The server's free space and the full-disk upload pause from the
    /// engine (`bindingServerStorage`); `.unknown` when the engine is not
    /// open or the call fails.
    public func serverStorage() -> ServerSpaceStatus {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return .unknown }
        var status = ServerSpaceStatus.unknown
        queryQueue.sync {
            do {
                let jsonStr = try Self.callBindingString { BranchdamBindingServerStorage($0) }
                if let data = jsonStr.data(using: .utf8),
                   let decoded = try? JSONDecoder().decode(ServerSpaceStatus.self, from: data) {
                    status = decoded
                }
            } catch {
                NSLog("serverStorage failed: %@", String(describing: error))
            }
        }
        return status
        #else
        return .unknown
        #endif
    }

    public func resetFailedUploads() -> Int64? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var count: Int64? = nil
        queryQueue.sync {
            do {
                count = try Self.callBindingValue(Int64(0)) { BranchdamBindingResetFailedUploads($0, $1) }
            } catch {
                NSLog("resetFailedUploads failed: %@", String(describing: error))
            }
        }
        return count
        #else
        return isInitialized ? 0 : nil
        #endif
    }

    public func getActiveUploadProgress() -> ActiveUploadProgress? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var progress: ActiveUploadProgress? = nil
        do {
            let jsonStr = try Self.callBindingString { BranchdamBindingGetActiveUploadProgress($0) }
            if !jsonStr.isEmpty,
               let data = jsonStr.data(using: .utf8),
               let decoded = try? JSONDecoder().decode(ActiveUploadProgress.self, from: data) {
                progress = decoded
            }
        } catch {
            NSLog("getActiveUploadProgress failed: %@", String(describing: error))
        }
        return progress
        #else
        return nil
        #endif
    }

    public func testConnectionDetailed() -> String? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        var errorMsg: String? = nil
        queryQueue.sync {
            guard self.isInitialized else {
                errorMsg = "Engine not initialized"
                return
            }
            do {
                _ = try Self.callBindingString { BranchdamBindingFetchNamingTemplate($0) }
            } catch {
                errorMsg = String(describing: error)
            }
        }
        return errorMsg
        #else
        return isInitialized ? nil : "Engine not initialized"
        #endif
    }

    public func checkContent(fastHash: String, fullHash: String) -> String? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        var resultJson: String? = nil
        queryQueue.sync {
            do {
                let res = try Self.callBindingString { BranchdamBindingCheckContent(fastHash, fullHash, $0) }
                if !res.isEmpty {
                    resultJson = res
                }
            } catch {
                NSLog("checkContent failed: %@", String(describing: error))
            }
        }
        return resultJson
        #else
        return nil
        #endif
    }

    public func lookupBlake3ForLocalID(localID: String) -> String {
        recordedBlake3(localID: localID) ?? ""
    }

    /// nil means the read failed. An empty hash means the local ID is unknown.
    func recordedBlake3(localID: String) -> String? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return nil }
        return onQueryQueue {
            do {
                return try Self.callBindingString { BranchdamBindingLookupBlake3ForLocalID(localID, $0) }
            } catch {
                NSLog("lookupBlake3ForLocalID failed: %@", String(describing: error))
                return nil
            }
        }
        #else
        return nil
        #endif
    }

    public func computeHashes(localPath: String) -> String {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return "" }
        var hash = ""
        queryQueue.sync {
            do {
                hash = try Self.callBindingString { BranchdamBindingComputeHashes(localPath, $0) }
            } catch {
                NSLog("computeHashes failed: %@", String(describing: error))
            }
        }
        return hash
        #else
        return ""
        #endif
    }

    public func setCancelFlag() {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        guard isInitialized else { return }
        do {
            try Self.callBinding { BranchdamBindingSetCancelFlag($0) }
        } catch {
            NSLog("setCancelFlag failed: %@", String(describing: error))
        }
        #endif
    }

    // MARK: - Async variants for @MainActor callers

    /// Runs a blocking bridge call on a background thread and resumes the
    /// caller when it finishes, so SwiftUI views and view models never
    /// block the main actor on the engine.
    private func offMainActor<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    public func initializeAsync(
        dbPath: String,
        baseURL: String,
        apiKey: String = "",
        agentID: String = BranchDamCoreBridge.defaultAgentID,
        clientVersion: String = BranchDamCoreBridge.clientVersion,
        devCleartextHosts: String = ""
    ) async -> Bool {
        await offMainActor {
            self.initialize(
                dbPath: dbPath,
                baseURL: baseURL,
                apiKey: apiKey,
                agentID: agentID,
                clientVersion: clientVersion,
                devCleartextHosts: devCleartextHosts
            )
        }
    }

    @discardableResult
    public func startEngineIfNeededAsync() async -> Bool {
        await offMainActor { self.startEngineIfNeeded() }
    }

    public func fetchNamingTemplateAsync() async -> String? {
        await offMainActor { self.fetchNamingTemplate() }
    }

    public func countPendingUploadsAsync() async -> Int64? {
        await offMainActor { self.countPendingUploads() }
    }

    public func serverStorageAsync() async -> ServerSpaceStatus {
        await offMainActor { self.serverStorage() }
    }

    public func getAllMediaStatusesAsync() async -> [String: String] {
        await offMainActor { self.getAllMediaStatuses() }
    }

    public func getServerStatesAsync() async -> [String: String] {
        await offMainActor { self.getServerStates() }
    }

    public func deleteDefaultAsync() async -> String {
        await offMainActor { self.deleteDefault() }
    }

    public func requestReuploadAsync(localIDs: [String]) async {
        await offMainActor { for id in localIDs { self.requestReupload(localID: id) } }
    }

    public func repairDeadlineUnixAsync() async -> Int64? {
        await offMainActor { self.repairDeadlineUnix() }
    }

    public func resetFailedUploadsAsync() async -> Int64? {
        await offMainActor { self.resetFailedUploads() }
    }

    public func testConnectionDetailedAsync() async -> String? {
        await offMainActor { self.testConnectionDetailed() }
    }

    /// The assets the server holds, merged with this device's queue by
    /// BLAKE3. A network walk that can take a while, so it runs on its own
    /// background queue: never the main actor, and never `queryQueue` or
    /// `syncQueue`, which it would hold up for every other engine call.
    /// Cancelling the calling task aborts the walk.
    /// Throws `ServerAssetsEngineNotReady` when the engine is not open;
    /// other failures keep the core's `branchdam: <CODE>:` text, so
    /// `coreErrorCode(_:)` works on `error.localizedDescription`.
    public func listServerAssets() async throws -> ServerAssetList {
        try await listingRunner.run { try self.listServerAssetsBlocking() }
    }

    private func listServerAssetsBlocking() throws -> ServerAssetList {
        guard isInitialized else { throw ServerAssetsEngineNotReady() }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let json = try Self.callBindingString { BranchdamBindingListServerAssetsPage($0) }
        return try JSONDecoder().decode(ServerAssetList.self, from: Data(json.utf8))
        #else
        return ServerAssetList()
        #endif
    }

    /// The server's detail of `nodeUuid`. A network call the core bounds to
    /// 20 s, run off the main actor and the bridge's queues. Not serialized:
    /// the core cannot cancel it, so a queued call would wait behind an
    /// abandoned one.
    /// Throws like `listServerAssets`.
    public func serverAssetDetail(nodeUuid: String) async throws -> ServerAssetDetail {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.serverAssetDetailBlocking(nodeUuid: nodeUuid) })
            }
        }
    }

    private func serverAssetDetailBlocking(nodeUuid: String) throws -> ServerAssetDetail {
        guard isInitialized else { throw ServerAssetsEngineNotReady() }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let json = try Self.callBindingString { BranchdamBindingGetServerAssetDetail(nodeUuid, $0) }
        return try JSONDecoder().decode(ServerAssetDetail.self, from: Data(json.utf8))
        #else
        return ServerAssetDetail()
        #endif
    }

    /// The server's collections (saved searches) with their capture-date bounds.
    /// A network call the core bounds to 20 s, run off the main actor and the
    /// bridge's queues. Throws like `listServerAssets`.
    public func listServerCollections() async throws -> [ServerCollection] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try self.listServerCollectionsBlocking() })
            }
        }
    }

    private func listServerCollectionsBlocking() throws -> [ServerCollection] {
        guard isInitialized else { throw ServerAssetsEngineNotReady() }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let json = try Self.callBindingString { BranchdamBindingListServerCollections($0) }
        return try JSONDecoder().decode([ServerCollection].self, from: Data(json.utf8))
        #else
        return []
        #endif
    }

    /// The server's thumbnail of `nodeUuid` as a cached JPEG, or nil when the
    /// server has none. A cached file is returned without calling the core.
    /// Throws like `listServerAssets`.
    public func fetchServerThumbnail(nodeUuid: String) async throws -> URL? {
        try await thumbnailStore.fetchServerThumbnail(nodeUuid: nodeUuid)
    }

    private func fetchServerThumbnailBlocking(nodeUuid: String, destPath: String) throws -> Bool {
        guard isInitialized else { throw ServerAssetsEngineNotReady() }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        return try Self.callBindingBool { BranchdamBindingFetchServerThumbnail(nodeUuid, destPath, $0, $1) }
        #else
        return false
        #endif
    }

    /// Downloads the server master of `nodeUuid` to `destPath` off the main
    /// actor and off `queryQueue`/`syncQueue` (the call has no timeout and
    /// holds the binding read lock). `cancelServerDownload()` aborts it.
    /// Throws `ServerAssetsEngineNotReady` when the engine is not open.
    public func downloadServerAsset(nodeUuid: String, expectedBlake3: String, destPath: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try self.downloadServerAssetBlocking(
                        nodeUuid: nodeUuid,
                        expectedBlake3: expectedBlake3,
                        destPath: destPath
                    )
                })
            }
        }
    }

    private func downloadServerAssetBlocking(nodeUuid: String, expectedBlake3: String, destPath: String) throws {
        guard isInitialized else { throw ServerAssetsEngineNotReady() }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        try Self.callBinding {
            BranchdamBindingDownloadServerAsset(nodeUuid, expectedBlake3, destPath, $0)
        }
        #endif
    }

    /// Aborts the server download in flight, if any (takes no binding lock).
    public func cancelServerDownload() {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        BranchdamBindingCancelServerDownload()
        #endif
    }

    /// Progress of the server download in flight, or nil when none runs.
    public func serverDownloadProgress() -> ServerDownloadProgress? {
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        let json = BranchdamBindingGetServerDownloadProgress()
        guard let data = json.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(ServerDownloadProgress.self, from: data),
              !decoded.nodeUuid.isEmpty else {
            return nil
        }
        return decoded
        #else
        return nil
        #endif
    }

    /// Records a copy saved from the server as backed up (`COMPLETED`, never
    /// offloaded). Calling it again updates only the baseline.
    public func recordDownloadedMedia(
        localID: String,
        nodeUuid: String,
        blake3: String,
        sizeBytes: Int64,
        modifiedUnix: Int64
    ) throws {
        guard isInitialized else { throw ServerAssetsEngineNotReady() }
        #if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
        var caught: Error?
        queryQueue.sync {
            do {
                try Self.callBinding {
                    BranchdamBindingRecordDownloadedMedia(localID, nodeUuid, blake3, sizeBytes, modifiedUnix, $0)
                }
            } catch {
                caught = error
            }
        }
        if let caught { throw caught }
        #endif
    }
}

extension BranchDamCoreBridge: ServerThumbnailFetching {}
extension BranchDamCoreBridge: ServerCollectionsFetching {}
