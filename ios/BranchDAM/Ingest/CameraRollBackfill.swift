import Foundation
import Photos
@preconcurrency import UIKit

public enum BackfillState: String, Sendable {
    case running
    case completed
    case cancelled
}

/// Why a running backfill is not copying anything right now.
public enum BackfillWaitReason: String, Sendable {
    /// Enough staged copies await upload.
    case uploads
    /// The staged copies in the way have all failed to upload.
    case failedUploads
    case lowSpace
    case mobileData
    /// A copy failed with no network (an iCloud original can't download).
    case offline
    /// The engine is closed, or its upload statuses can't be read.
    case engineUnavailable
    case photoAccess
    /// The background time ran out.
    case paused
}

/// How much a backfill may stage before it waits.
public struct BackfillLimits: Sendable {
    /// Staged copies awaiting upload.
    public static let maxStagedCopies = 20
    /// Their total size.
    public static let maxStagedBytes: Int64 = 2 * 1024 * 1024 * 1024
    /// Free space that must remain on the device.
    public static let minFreeBytes: Int64 = 1024 * 1024 * 1024
    /// Assets enumerated per read of the upload statuses.
    public static let pageSize = 100

    public var stagedCopies = BackfillLimits.maxStagedCopies
    public var stagedBytes = BackfillLimits.maxStagedBytes
    public var freeBytes = BackfillLimits.minFreeBytes
    public var pageSize = BackfillLimits.pageSize

    public init() {}
}

/// The assets one backfill pass goes through, oldest first. Read a page at
/// a time, so a large library is never held in memory.
public protocol BackfillAssetList {
    var count: Int { get }
    func assets(in range: Range<Int>) -> [DiscoveredAsset]
}

public protocol BackfillAssetSource: Sendable {
    /// Every asset created at or after [from] (all of them when nil), or
    /// nil when the library can't be read.
    func assets(from: Date?) -> BackfillAssetList?
}

public struct PhotoKitBackfillSource: BackfillAssetSource {
    public init() {}

    public func assets(from: Date?) -> BackfillAssetList? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        // The automatic scan's options (hidden assets and burst frames
        // excluded by default, oldest first), with no fetch limit.
        let options = PHFetchOptions()
        if let from {
            options.predicate = NSPredicate(format: "creationDate >= %@", from as NSDate)
        }
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        return List(result: PHAsset.fetchAssets(with: options))
    }

    private struct List: BackfillAssetList {
        let result: PHFetchResult<PHAsset>

        var count: Int { result.count }

        func assets(in range: Range<Int>) -> [DiscoveredAsset] {
            range.map { PhotoKitObserver.discoveredAsset(from: result.object(at: $0)) }
        }
    }
}

/// The persisted backfill job (`BranchDamKeys.backfill*`), so it survives
/// the process and the settings screen can follow it.
public final class BackfillJobStore: @unchecked Sendable {
    public struct Job: Equatable, Sendable {
        public let id: String
        public let from: Date?
        /// How far an earlier pass of this job got.
        public let attemptedThrough: Date?
        public let failedIDs: Set<String>
    }

    private let defaults: UserDefaults
    /// Makes "is this job still running" and the write after it one step,
    /// so a run can't overwrite a cancel or a newer job.
    private let lock = NSLock()

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var state: BackfillState? {
        defaults.string(forKey: BranchDamKeys.backfillState.rawValue).flatMap(BackfillState.init(rawValue:))
    }

    public var processed: Int { defaults.integer(forKey: BranchDamKeys.backfillProcessed.rawValue) }
    public var total: Int { defaults.integer(forKey: BranchDamKeys.backfillTotal.rawValue) }
    public var failedCount: Int { defaults.integer(forKey: BranchDamKeys.backfillFailedCount.rawValue) }

    public var waitReason: BackfillWaitReason? {
        defaults.string(forKey: BranchDamKeys.backfillWaitReason.rawValue).flatMap(BackfillWaitReason.init(rawValue:))
    }

    /// The job to work on, or nil when none is running.
    public func runningJob() -> Job? {
        lock.lock()
        defer { lock.unlock() }
        guard state == .running, let id = defaults.string(forKey: BranchDamKeys.backfillJobId.rawValue) else {
            return nil
        }
        let from = defaults.double(forKey: BranchDamKeys.backfillFromDate.rawValue)
        let through = defaults.object(forKey: BranchDamKeys.backfillAttemptedThrough.rawValue) as? Double
        return Job(
            id: id,
            from: from > 0 ? Date(timeIntervalSince1970: from) : nil,
            attemptedThrough: through.map { Date(timeIntervalSince1970: $0) },
            failedIDs: Set(defaults.stringArray(forKey: BranchDamKeys.backfillFailedIds.rawValue) ?? [])
        )
    }

    public func isRunning(_ jobID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCurrent(jobID)
    }

    /// Replaces any previous job with a new running one.
    public func start(from: Date?) {
        lock.lock()
        defer { lock.unlock() }
        for key in [BranchDamKeys.backfillProcessed, .backfillTotal, .backfillFailedCount,
                    .backfillFailedIds, .backfillWaitReason, .backfillAttemptedThrough] {
            defaults.removeObject(forKey: key.rawValue)
        }
        defaults.set(from?.timeIntervalSince1970 ?? 0, forKey: BranchDamKeys.backfillFromDate.rawValue)
        defaults.set(UUID().uuidString, forKey: BranchDamKeys.backfillJobId.rawValue)
        defaults.set(BackfillState.running.rawValue, forKey: BranchDamKeys.backfillState.rawValue)
    }

    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard state == .running else { return }
        defaults.removeObject(forKey: BranchDamKeys.backfillWaitReason.rawValue)
        defaults.set(BackfillState.cancelled.rawValue, forKey: BranchDamKeys.backfillState.rawValue)
    }

    func setTotal(_ total: Int, jobID: String) {
        update(jobID) { $0.set(total, forKey: BranchDamKeys.backfillTotal.rawValue) }
    }

    /// Progress only moves forward: a resumed pass goes over the assets an
    /// earlier one already counted.
    func advance(processed: Int, attemptedThrough: Date?, jobID: String) {
        update(jobID) { defaults in
            if processed > defaults.integer(forKey: BranchDamKeys.backfillProcessed.rawValue) {
                defaults.set(processed, forKey: BranchDamKeys.backfillProcessed.rawValue)
            }
            let key = BranchDamKeys.backfillAttemptedThrough.rawValue
            if let date = attemptedThrough?.timeIntervalSince1970,
               date > (defaults.object(forKey: key) as? Double ?? -.greatestFiniteMagnitude) {
                defaults.set(date, forKey: key)
            }
        }
    }

    func setFailed(_ ids: Set<String>, jobID: String) {
        update(jobID) { defaults in
            defaults.set(ids.sorted(), forKey: BranchDamKeys.backfillFailedIds.rawValue)
            defaults.set(ids.count, forKey: BranchDamKeys.backfillFailedCount.rawValue)
        }
    }

    func setWaitReason(_ reason: BackfillWaitReason?, jobID: String) {
        update(jobID) { $0.set(reason?.rawValue ?? "", forKey: BranchDamKeys.backfillWaitReason.rawValue) }
    }

    func complete(jobID: String) {
        update(jobID) { defaults in
            defaults.set(defaults.integer(forKey: BranchDamKeys.backfillTotal.rawValue), forKey: BranchDamKeys.backfillProcessed.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.backfillWaitReason.rawValue)
            defaults.set(BackfillState.completed.rawValue, forKey: BranchDamKeys.backfillState.rawValue)
        }
    }

    private func isCurrent(_ jobID: String) -> Bool {
        state == .running && defaults.string(forKey: BranchDamKeys.backfillJobId.rawValue) == jobID
    }

    private func update(_ jobID: String, _ write: (UserDefaults) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard isCurrent(jobID) else { return }
        write(defaults)
    }
}

/// "Back up everything": queues the existing camera roll for upload.
///
/// It goes through the library oldest first and imports what is not queued
/// yet, through the same stage-then-queue path as every other import. It
/// stages only while the copies awaiting upload stay within
/// `BackfillLimits` and the network may be used, drives the sync drain to
/// make room, and otherwise stops with a reason. Nothing about its position
/// is needed to resume: a new pass skips what the upload queue already has.
///
/// It only reads the photo library.
public final class CameraRollBackfill: @unchecked Sendable {
    public static let shared = CameraRollBackfill()

    private let store: BackfillJobStore
    private let engine: PendingImportEngine
    private let notifier: AppleCameraRollImportNotifier
    private let source: BackfillAssetSource
    private let stagingDirectory: URL
    private let limits: BackfillLimits
    private let freeSpace: @Sendable () -> Int64?
    private let isNetworkAllowed: @Sendable () -> Bool
    private let isOffline: @Sendable () -> Bool
    private let prepareEngine: @Sendable () -> Void
    /// Starts (or joins) a sync drain; the flag is true inside a
    /// `BGProcessingTask`. Calls back when the drain ends.
    private let sync: @Sendable (Bool, @escaping @Sendable () -> Void) -> Void
    private let cancelSync: @Sendable () -> Void
    private let detectLineage: @Sendable ([DiscoveredAsset]) -> Void
    private let passPriority: TaskPriority

    /// Guards the run state below.
    private let lock = NSLock()
    private var running = false
    private var rerun = false
    private var stopRequested = false
    private var inBackground = false
    private var waiters: [@Sendable () -> Void] = []

    /// Assets of the previous page kept as lineage candidates, so a pair
    /// split by a page boundary is still found.
    private static let lineageOverlap = 4

    public init(
        store: BackfillJobStore = BackfillJobStore(),
        engine: PendingImportEngine = BranchDamCoreBridge.shared,
        notifier: AppleCameraRollImportNotifier = .shared,
        source: BackfillAssetSource = PhotoKitBackfillSource(),
        stagingDirectory: URL = PhotoKitObserver.stagedMediaDirectory(),
        limits: BackfillLimits = BackfillLimits(),
        freeSpace: (@Sendable () -> Int64?)? = nil,
        isNetworkAllowed: (@Sendable () -> Bool)? = nil,
        isOffline: (@Sendable () -> Bool)? = nil,
        prepareEngine: (@Sendable () -> Void)? = nil,
        sync: (@Sendable (Bool, @escaping @Sendable () -> Void) -> Void)? = nil,
        cancelSync: (@Sendable () -> Void)? = nil,
        detectLineage: (@Sendable ([DiscoveredAsset]) -> Void)? = nil,
        passPriority: TaskPriority = .utility
    ) {
        self.passPriority = passPriority
        self.store = store
        self.engine = engine
        self.notifier = notifier
        self.source = source
        self.stagingDirectory = stagingDirectory
        self.limits = limits
        self.freeSpace = freeSpace ?? {
            let values = try? stagingDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return values?.volumeAvailableCapacityForImportantUsage
        }
        self.isNetworkAllowed = isNetworkAllowed ?? {
            let manager = BackgroundSyncManager.shared
            return manager.shouldAllowImmediateSync(isOnCellular: manager.isOnCellular)
        }
        self.isOffline = isOffline ?? { BackgroundSyncManager.shared.isOffline }
        self.prepareEngine = prepareEngine ?? { BranchDamCoreBridge.shared.startEngineIfNeeded() }
        self.sync = sync ?? { background, done in
            BackgroundSyncManager.shared.triggerImmediateSync(holdsBackgroundTask: !background) { _ in done() }
        }
        self.cancelSync = cancelSync ?? { BackgroundSyncManager.shared.cancelSync() }
        self.detectLineage = detectLineage ?? { assets in
            PhotoKitObserver.shared.runLineageDetection(assets, includeRecentContext: false)
        }
    }

    // MARK: - Control

    /// Starts a new job for the assets created from [from] on.
    public func start(from: Date?) {
        store.start(from: from)
        resume()
    }

    /// Stops the job. What is already queued still uploads.
    public func cancel() {
        store.cancel()
    }

    /// Continues a running job in the foreground; does nothing without one.
    public func resume() {
        schedule(background: false, completion: nil)
    }

    /// `resume`, unless the app is in the background, where only the
    /// background task may run the job (it can stop it on expiry).
    public func resumeIfAppActive() {
        guard store.state == .running else { return }
        Task { @MainActor in
            if UIApplication.shared.applicationState == .active {
                self.resume()
            }
        }
    }

    /// Continues a running job inside a background task. [completion] runs
    /// once there is nothing more to do for now. Returns what stops the job
    /// when the background time expires.
    func continueInBackground(completion: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        guard store.state == .running else {
            completion()
            return {}
        }
        schedule(background: true, completion: completion)
        return { [weak self] in self?.expire() }
    }

    private func expire() {
        lock.lock()
        // Once the app came forward the run is no longer the background
        // task's to stop.
        guard inBackground else {
            lock.unlock()
            return
        }
        stopRequested = true
        lock.unlock()
        cancelSync()
    }

    private func schedule(background: Bool, completion: (@Sendable () -> Void)?) {
        guard store.state == .running else {
            completion?()
            return
        }
        lock.lock()
        inBackground = background
        stopRequested = false
        if let completion { waiters.append(completion) }
        if running {
            rerun = true
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        Task.detached(priority: passPriority) {
            repeat {
                await self.runPass()
            } while self.takeRerun()
        }
    }

    /// Whether another pass was asked for meanwhile; if not, marks the run
    /// over and releases the waiters.
    private func takeRerun() -> Bool {
        lock.lock()
        if rerun && !stopRequested && store.state == .running {
            rerun = false
            lock.unlock()
            return true
        }
        rerun = false
        running = false
        let finished = waiters
        waiters = []
        lock.unlock()
        for waiter in finished { waiter() }
        return false
    }

    private var isStopRequested: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopRequested
    }

    private var isInBackground: Bool {
        lock.lock()
        defer { lock.unlock() }
        return inBackground
    }

    // MARK: - One pass

    private struct Pass {
        let job: BackfillJobStore.Job
        var failed: Set<String>
        var processed = 0
        var lineageTail: [DiscoveredAsset] = []
    }

    private enum Step {
        case next
        case stop
    }

    private func runPass() async {
        guard let job = store.runningJob() else { return }
        prepareEngine()
        guard engine.isReady else {
            store.setWaitReason(.engineUnavailable, jobID: job.id)
            return
        }
        guard let list = source.assets(from: job.from) else {
            store.setWaitReason(.photoAccess, jobID: job.id)
            return
        }
        store.setTotal(list.count, jobID: job.id)
        store.setWaitReason(nil, jobID: job.id)

        var pass = Pass(job: job, failed: job.failedIDs)
        var start = 0
        while start < list.count {
            let end = min(start + limits.pageSize, list.count)
            let step = await importPage(list.assets(in: start..<end), pass: &pass)
            if step == .stop { return }
            start = end
        }
        store.complete(jobID: job.id)
        sync(isInBackground) {}
    }

    private func importPage(_ page: [DiscoveredAsset], pass: inout Pass) async -> Step {
        let jobID = pass.job.id
        if mustStop(jobID) { return .stop }
        guard isNetworkAllowed() else {
            store.setWaitReason(.mobileData, jobID: jobID)
            return .stop
        }
        // One read for the whole page. Unknown is not "not queued": that
        // would copy the library again.
        guard let statuses = engine.allMediaStatuses() else {
            store.setWaitReason(.engineUnavailable, jobID: jobID)
            return .stop
        }
        // Copies no upload row knows about are not awaiting upload.
        let unreferenced = Set(PhotoKitObserver.stagedCopyPaths(in: stagingDirectory).filter { statuses[$0] == nil })

        var imported: [DiscoveredAsset] = []
        var step = Step.next
        for asset in page {
            if mustStop(jobID) {
                step = .stop
                break
            }
            step = await importOne(asset, statuses: statuses, unreferenced: unreferenced, pass: &pass, imported: &imported)
            if step == .stop { break }
            pass.processed += 1
            store.advance(processed: pass.processed, attemptedThrough: asset.creationDate, jobID: jobID)
        }

        if !imported.isEmpty {
            detectLineage(pass.lineageTail + imported)
            pass.lineageTail = Array(imported.suffix(Self.lineageOverlap))
            sync(isInBackground) {}
        }
        return step
    }

    private func importOne(
        _ asset: DiscoveredAsset,
        statuses: [String: String],
        unreferenced: Set<String>,
        pass: inout Pass,
        imported: inout [DiscoveredAsset]
    ) async -> Step {
        let id = asset.localIdentifier
        let jobID = pass.job.id
        var ids = [id]
        if asset.isLivePhoto == true {
            ids.append(AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id))
        }
        if asset.hasAlternatePhoto {
            ids.append(AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: id))
        }
        if asset.hasEdit {
            ids.append(AppleCameraRollImportNotifier.editLocalID(stillLocalID: id))
        }

        if pass.failed.contains(id) || ids.allSatisfy({ UploadStatus.isQueued(statuses[$0] ?? "") }) {
            return .next
        }
        if notifier.isAssetSuppressed(identifier: id) { return .next }
        // An upload that failed after this job had already dealt with the
        // asset is counted, not queued again.
        if let through = pass.job.attemptedThrough,
           (asset.creationDate ?? .distantPast) <= through,
           ids.contains(where: { statuses[$0] == "FAILED" }) {
            recordFailure(id, pass: &pass)
            return .next
        }

        guard await makeRoom(jobID: jobID, unreferenced: unreferenced) else { return .stop }
        // Checked last, right before the copy (which may download from
        // iCloud): making room can take a long time.
        if mustStop(jobID) { return .stop }
        guard isNetworkAllowed() else {
            store.setWaitReason(.mobileData, jobID: jobID)
            return .stop
        }

        let result = await notifier.importAsset(PendingImportItem(
            localId: id,
            filename: asset.filename,
            capturedAtUnix: asset.creationDateUnix,
            createdAtUnix: 0
        ))
        if result != .failed {
            imported.append(asset)
        }
        guard result != .queued else { return .next }

        // A copy that failed for lack of space or network is not the
        // asset's fault: leave it for the next pass.
        if let free = freeSpace(), free < limits.freeBytes {
            store.setWaitReason(.lowSpace, jobID: jobID)
            return .stop
        }
        guard isNetworkAllowed() else {
            store.setWaitReason(.mobileData, jobID: jobID)
            return .stop
        }
        if isOffline() {
            store.setWaitReason(.offline, jobID: jobID)
            return .stop
        }
        // Another import of the same asset may have queued it meanwhile.
        // An unreadable status says nothing about the asset: pause.
        let after = ids.map { engine.mediaStatus(localID: $0) }
        guard !after.contains(nil) else {
            store.setWaitReason(.engineUnavailable, jobID: jobID)
            return .stop
        }
        if !after.allSatisfy({ UploadStatus.isQueued($0 ?? "") }) {
            recordFailure(id, pass: &pass)
        }
        return .next
    }

    private func recordFailure(_ id: String, pass: inout Pass) {
        pass.failed.insert(id)
        store.setFailed(pass.failed, jobID: pass.job.id)
    }

    private func mustStop(_ jobID: String) -> Bool {
        if !store.isRunning(jobID) { return true }
        guard isStopRequested else { return false }
        store.setWaitReason(.paused, jobID: jobID)
        return true
    }

    // MARK: - Backpressure

    private struct Usage: Equatable {
        var copies = 0
        var bytes: Int64 = 0
    }

    private func usage(excluding unreferenced: Set<String>) -> Usage {
        var usage = Usage()
        for path in PhotoKitObserver.stagedCopyPaths(in: stagingDirectory) where !unreferenced.contains(path) {
            usage.copies += 1
            let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? NSNumber
            usage.bytes += size?.int64Value ?? 0
        }
        return usage
    }

    /// What stands in the way of staging one more asset, if anything.
    /// Unknown free space counts as too little.
    private func obstacle(_ usage: Usage) -> BackfillWaitReason? {
        if (freeSpace() ?? 0) < limits.freeBytes { return .lowSpace }
        if usage.copies >= limits.stagedCopies || usage.bytes >= limits.stagedBytes { return .uploads }
        return nil
    }

    private func reapUploadedCopies() {
        PhotoKitObserver.sweepUploadedCopies(directory: stagingDirectory, statuses: engine.allMediaStatuses())
    }

    /// Whether another asset may be staged, syncing to make room first.
    /// False, with the reason recorded, once syncing stops helping.
    private func makeRoom(jobID: String, unreferenced: Set<String>) async -> Bool {
        if obstacle(usage(excluding: unreferenced)) == nil { return true }
        reapUploadedCopies()

        // Two fruitless drains: joining one that was just ending sends
        // nothing, the next is a fresh one.
        var fruitless = 0
        while true {
            let before = usage(excluding: unreferenced)
            guard var reason = obstacle(before) else {
                store.setWaitReason(nil, jobID: jobID)
                return true
            }
            if reason == .uploads && onlyFailedUploads(excluding: unreferenced) {
                reason = .failedUploads
            }
            if mustStop(jobID) { return false }
            store.setWaitReason(reason, jobID: jobID)
            if fruitless >= 2 { return false }

            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                sync(isInBackground) { continuation.resume() }
            }
            reapUploadedCopies()
            fruitless = usage(excluding: unreferenced) == before ? fruitless + 1 : 0
        }
    }

    private func onlyFailedUploads(excluding unreferenced: Set<String>) -> Bool {
        guard let statuses = engine.allMediaStatuses() else { return false }
        return PhotoKitObserver.stagedCopyPaths(in: stagingDirectory)
            .filter { !unreferenced.contains($0) }
            .allSatisfy { statuses[$0] == "FAILED" }
    }
}
