import Foundation

/// The staged camera-roll copies that still wait for their upload.
struct StagingUsage: Equatable {
    var copies = 0
    var bytes: Int64 = 0
}

/// Whether another camera-roll asset may be copied now: the check the
/// backfill and every other import share. Copying may download the original
/// from iCloud, so it follows "Sync on Mobile Data" too.
public struct ImportBudget: Sendable {
    public var limits: BackfillLimits
    public var stagingDirectory: URL
    public var freeSpace: @Sendable () -> Int64?
    public var isNetworkAllowed: @Sendable () -> Bool
    public var isOffline: @Sendable () -> Bool

    public init(
        stagingDirectory: URL = PhotoKitObserver.stagedMediaDirectory(),
        limits: BackfillLimits = BackfillLimits(),
        freeSpace: (@Sendable () -> Int64?)? = nil,
        isNetworkAllowed: (@Sendable () -> Bool)? = nil,
        isOffline: (@Sendable () -> Bool)? = nil
    ) {
        self.stagingDirectory = stagingDirectory
        self.limits = limits
        self.freeSpace = freeSpace ?? { Self.availableCapacity(at: stagingDirectory) }
        self.isNetworkAllowed = isNetworkAllowed ?? { Self.systemNetworkAllowed() }
        self.isOffline = isOffline ?? { BackgroundSyncManager.shared.isOffline }
    }

    /// Free space on the volume holding [url], which need not exist yet.
    public static func availableCapacity(at url: URL) -> Int64? {
        var existing = url.standardizedFileURL
        while !FileManager.default.fileExists(atPath: existing.path), existing.pathComponents.count > 1 {
            existing.deleteLastPathComponent()
        }
        let values = try? existing.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    public static func systemNetworkAllowed() -> Bool {
        let manager = BackgroundSyncManager.shared
        return manager.shouldAllowImmediateSync(isOnCellular: manager.isOnCellular)
    }

    func usage(excluding unreferenced: Set<String>) -> StagingUsage {
        var usage = StagingUsage()
        for path in PhotoKitObserver.stagedCopyPaths(in: stagingDirectory) where !unreferenced.contains(path) {
            usage.copies += 1
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber
            usage.bytes += size?.int64Value ?? 0
        }
        return usage
    }

    /// Unknown free space counts as too little.
    var isLowOnSpace: Bool { (freeSpace() ?? 0) < limits.freeBytes }

    /// What stands in the way of staging one more asset, if anything.
    func obstacle(_ usage: StagingUsage) -> BackfillWaitReason? {
        if isLowOnSpace { return .lowSpace }
        if usage.copies >= limits.stagedCopies || usage.bytes >= limits.stagedBytes { return .uploads }
        return nil
    }

    /// Whether a copy that just failed is worth another try later without
    /// asking the user again: it failed for lack of space or network.
    var failureIsTransient: Bool {
        !isNetworkAllowed() || isOffline() || isLowOnSpace
    }
}

/// The pending imports the user already asked for (gallery upload, "Import
/// now", "Later") and that are not queued yet. They are imported when the
/// budget allows and are not offered for a decision again.
public final class ImportApprovals: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var ids: Set<String> {
        lock.withLock { read(.importApprovedIds) }
    }

    /// The approved assets whose completed uploads are to be sent again.
    public var forcedIDs: Set<String> {
        lock.withLock { read(.importForcedIds) }
    }

    func approve(_ ids: some Sequence<String>, forced: Set<String> = []) {
        lock.withLock {
            write(read(.importApprovedIds).union(ids), .importApprovedIds)
            write(read(.importForcedIds).union(forced), .importForcedIds)
        }
    }

    func remove(_ id: String) {
        lock.withLock {
            write(read(.importApprovedIds).subtracting([id]), .importApprovedIds)
            write(read(.importForcedIds).subtracting([id]), .importForcedIds)
        }
    }

    /// lock held.
    private func read(_ key: BranchDamKeys) -> Set<String> {
        Set(defaults.stringArray(forKey: key.rawValue) ?? [])
    }

    /// lock held.
    private func write(_ ids: Set<String>, _ key: BranchDamKeys) {
        defaults.set(ids.sorted(), forKey: key.rawValue)
    }
}

/// What a gallery import left behind.
public struct ImportOutcome: Equatable, Sendable {
    /// In the upload queue, newly or already.
    public var queued: Int
    /// Not copied yet; kept and imported later.
    public var waiting: Int
    public var waitReason: BackfillWaitReason?

    public init(queued: Int, waiting: Int = 0, waitReason: BackfillWaitReason? = nil) {
        self.queued = queued
        self.waiting = waiting
        self.waitReason = waitReason
    }

    /// What to tell the user about the assets that wait.
    public var waitingMessage: String? {
        guard waiting > 0 else { return nil }
        switch waitReason {
        case .mobileData: return String(localized: "\(waiting) waiting for Wi-Fi")
        case .lowSpace: return String(localized: "\(waiting) waiting for free storage space")
        default: return String(localized: "\(waiting) waiting for uploads to finish")
        }
    }
}
