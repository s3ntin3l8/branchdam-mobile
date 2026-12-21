import Foundation
#if canImport(BranchdamCore) && !BRANCHDAM_ALLOW_MOCK_CORE
import BranchdamCore
#elseif !BRANCHDAM_ALLOW_MOCK_CORE
#error("Missing BranchdamCore native framework. Run 'make mobile-build-ios' before building (or define BRANCHDAM_ALLOW_MOCK_CORE to use mocks).")
#endif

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
