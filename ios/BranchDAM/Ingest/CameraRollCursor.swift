import Foundation

/// The camera-roll scan position, persisted across launches.
///
/// `PhotoKitObserver` prefers a PhotoKit persistent change token (the
/// library's change history since the last scan, including assets that
/// arrive late from iCloud and deletions made while the app was not
/// running). When there is no usable token -- first launch, or the
/// history expired -- it falls back to a creation-date cursor. Both used
/// to live in memory only: every launch restarted from "one hour ago",
/// so anything captured while the app was closed for longer was never
/// imported.
///
/// The token is stored as opaque archived data so this type has no
/// PhotoKit dependency and can be unit-tested with any `UserDefaults`.
public final class CameraRollCursorStore: @unchecked Sendable {
    let defaults: UserDefaults
    fileprivate let now: () -> Date
    fileprivate let lock = NSLock()

    /// How far back the very first scan looks: a day, the same window as
    /// Android's MediaStoreObserver fallback.
    public static let initialLookback: TimeInterval = 24 * 3600

    public init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.now = now
    }

    /// Creation-date cursor: assets created after it are new. On the
    /// first read ever it is set to [initialLookback] before now and
    /// persisted, so later launches resume from there instead of
    /// resetting.
    public var lastScannedDate: Date {
        lock.lock()
        defer { lock.unlock() }
        return lastScannedDateLocked()
    }

    /// lock held.
    private func lastScannedDateLocked() -> Date {
        let key = BranchDamKeys.cameraRollLastScannedTimestamp.rawValue
        if let seconds = defaults.object(forKey: key) as? Double {
            return Date(timeIntervalSince1970: seconds)
        }
        let initial = now().addingTimeInterval(-Self.initialLookback)
        defaults.set(initial.timeIntervalSince1970, forKey: key)
        return initial
    }

    /// Moves the date cursor forward to [date]; never backwards.
    public func advanceDate(to date: Date) {
        lock.lock()
        defer { lock.unlock() }
        guard date > lastScannedDateLocked() else { return }
        defaults.set(date.timeIntervalSince1970, forKey: BranchDamKeys.cameraRollLastScannedTimestamp.rawValue)
    }

    /// The archived PhotoKit persistent change token, if one was saved.
    public var changeTokenData: Data? {
        lock.lock()
        defer { lock.unlock() }
        return defaults.data(forKey: BranchDamKeys.cameraRollChangeToken.rawValue)
    }

    public func saveChangeTokenData(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        defaults.set(data, forKey: BranchDamKeys.cameraRollChangeToken.rawValue)
    }

    /// Forgets the token (it expired, or the history is unavailable); the
    /// next scan uses the date cursor.
    public func clearChangeToken() {
        lock.lock()
        defer { lock.unlock() }
        defaults.removeObject(forKey: BranchDamKeys.cameraRollChangeToken.rawValue)
    }
}

/// Updated assets (edits) that could not be recorded yet, so one of them
/// cannot hold the change token, and every photo after it, back. Persisted
/// as asset ID -> attempt count and earliest next attempt.
extension CameraRollCursorStore {
    static let firstRetryDelay: TimeInterval = 5 * 60
    static let maxRetryDelay: TimeInterval = 24 * 3600

    private static let attemptsField = "attempts"
    private static let notBeforeField = "notBefore"

    public var updateRetryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return updateRetriesLocked().count
    }

    /// The listed assets whose backoff is over.
    public var dueUpdateRetryIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        let time = now().timeIntervalSince1970
        return updateRetriesLocked()
            .filter { ($0.value[Self.notBeforeField] ?? 0) <= time }
            .keys.sorted()
    }

    /// Runs [record] for [id] unless the asset is waiting out a backoff.
    /// The asset is listed before [record] runs and unlisted only if it
    /// succeeds: staging can take minutes, and a process killed meanwhile
    /// must neither forget the asset nor block on it again at once.
    public func attemptUpdate(_ id: String, record: (String) -> Bool) {
        guard beginUpdateAttempt(id) else { return }
        if record(id) {
            removeUpdateRetries([id])
        } else {
            // The delay runs from the failure, not from the start.
            rescheduleUpdateRetry(id)
        }
    }

    public func removeUpdateRetries(_ ids: [String]) {
        lock.lock()
        defer { lock.unlock() }
        var retries = updateRetriesLocked()
        let before = retries.count
        for id in ids { retries[id] = nil }
        if retries.count != before { saveUpdateRetriesLocked(retries) }
    }

    private func beginUpdateAttempt(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var retries = updateRetriesLocked()
        let time = now().timeIntervalSince1970
        if let entry = retries[id], (entry[Self.notBeforeField] ?? 0) > time { return false }
        let attempts = (retries[id]?[Self.attemptsField] ?? 0) + 1
        retries[id] = [Self.attemptsField: attempts, Self.notBeforeField: time + Self.retryDelay(attempts: attempts)]
        saveUpdateRetriesLocked(retries)
        return true
    }

    private func rescheduleUpdateRetry(_ id: String) {
        lock.lock()
        defer { lock.unlock() }
        var retries = updateRetriesLocked()
        guard let attempts = retries[id]?[Self.attemptsField] else { return }
        retries[id]?[Self.notBeforeField] = now().timeIntervalSince1970 + Self.retryDelay(attempts: attempts)
        saveUpdateRetriesLocked(retries)
    }

    private static func retryDelay(attempts: Double) -> TimeInterval {
        min(firstRetryDelay * pow(2, attempts - 1), maxRetryDelay)
    }

    /// lock held.
    private func updateRetriesLocked() -> [String: [String: Double]] {
        let key = BranchDamKeys.cameraRollUpdateRetries.rawValue
        return defaults.dictionary(forKey: key) as? [String: [String: Double]] ?? [:]
    }

    /// lock held.
    private func saveUpdateRetriesLocked(_ retries: [String: [String: Double]]) {
        defaults.set(retries, forKey: BranchDamKeys.cameraRollUpdateRetries.rawValue)
    }
}

/// Assets whose removal was recorded, kept while they can still come back
/// from "Recently Deleted". Persisted as asset ID -> removal time.
extension CameraRollCursorStore {
    /// "Recently Deleted" keeps an asset for up to 40 days.
    static let removedAssetLifetime: TimeInterval = 40 * 24 * 3600

    public var removedAssetIDs: [String] {
        lock.lock()
        defer { lock.unlock() }
        return removedAssetsLocked().keys.sorted()
    }

    public func addRemovedAssets(_ ids: [String]) {
        lock.lock()
        defer { lock.unlock() }
        var removed = removedAssetsLocked()
        let time = now().timeIntervalSince1970
        for id in ids { removed[id] = time }
        defaults.set(removed, forKey: BranchDamKeys.cameraRollRemovedAssets.rawValue)
    }

    public func forgetRemovedAssets(_ ids: [String]) {
        lock.lock()
        defer { lock.unlock() }
        var removed = removedAssetsLocked()
        for id in ids { removed[id] = nil }
        defaults.set(removed, forKey: BranchDamKeys.cameraRollRemovedAssets.rawValue)
    }

    /// lock held. Expired entries are left out.
    private func removedAssetsLocked() -> [String: Double] {
        let key = BranchDamKeys.cameraRollRemovedAssets.rawValue
        let stored = defaults.dictionary(forKey: key) as? [String: Double] ?? [:]
        let oldest = now().timeIntervalSince1970 - Self.removedAssetLifetime
        return stored.filter { $0.value >= oldest }
    }
}

public enum PhotoAccessLevel: String, Sendable {
    case none, limited, full
}

/// What limited ("Select Photos") access may have hidden. A scan under it
/// moves the change token past photos outside the selection, and PhotoKit
/// does not report them again once access widens: its history lists an
/// insertion only while the photo is visible, and widening adds no change.
/// So the app remembers when limited access began and offers a backfill
/// from there.
extension CameraRollCursorStore {
    /// Instances share the defaults, so the read-modify-write below needs
    /// one lock for all of them.
    private static let accessLock = NSLock()

    /// Call with the current access whenever it may have changed.
    public func observeAccess(_ level: PhotoAccessLevel) {
        Self.accessLock.lock()
        defer { Self.accessLock.unlock() }
        let time = now().timeIntervalSince1970
        let gapKey = BranchDamKeys.photoAccessGapSince.rawValue
        // An earlier gap that was not answered yet keeps its start.
        if level == .limited, defaults.object(forKey: gapKey) == nil {
            let lastFull = defaults.object(forKey: BranchDamKeys.photoAccessLastFull.rawValue) as? Double
            // Nothing recorded at all: an install that was already limited
            // before this was tracked, so the start is unknown (0). A change
            // made while the app was not running happened some time after
            // full access was last seen.
            let tracked = defaults.string(forKey: BranchDamKeys.photoAccessLevel.rawValue) != nil
            defaults.set(tracked ? lastFull ?? time - Self.initialLookback : 0, forKey: gapKey)
        }
        if level == .full {
            defaults.set(time, forKey: BranchDamKeys.photoAccessLastFull.rawValue)
        }
        defaults.set(level.rawValue, forKey: BranchDamKeys.photoAccessLevel.rawValue)
    }

    /// The user accepted or dismissed the offer.
    public func resolveAccessGap() {
        Self.accessLock.lock()
        defer { Self.accessLock.unlock() }
        defaults.removeObject(forKey: BranchDamKeys.photoAccessGapSince.rawValue)
    }
}

/// Records what one camera-roll scan found, in the only safe order: each
/// asset's intent (a pending_import row, or for auto-import an upload
/// row) is persisted before the scan position moves past it.
///
/// Pure logic with the side effects injected, so the ordering is unit
/// testable without PhotoKit or the Go engine.
public enum CameraRollIntake {

    public enum Outcome: Equatable, Sendable {
        /// Recorded (staged as a pending import).
        case persisted
        /// Nothing to record: the user already skipped it.
        case alreadyDecided
        /// Nothing was recorded; the asset must be offered again.
        case failed
    }

    public struct Result: Equatable, Sendable {
        /// Assets newly recorded by this pass, oldest first.
        public let persisted: [DiscoveredAsset]
        /// True when every asset was recorded or already decided, so the
        /// caller may advance its change token past this batch.
        public let complete: Bool
        /// The date cursor after this pass, or nil when it did not move.
        public let advancedTo: Date?
    }

    /// The engine's upload status for [localID]: the scan's bulk read
    /// when it worked, else a per-asset [single] read; nil when neither
    /// could be read. nil is "unknown", never "not queued": treating it as
    /// new would stage the whole library again.
    public static func uploadStatus(
        localID: String,
        bulk: [String: String]?,
        single: (String) -> String?
    ) -> String? {
        if let bulk { return bulk[localID] ?? "NOT_ENQUEUED" }
        return single(localID)
    }

    /// Persists [assets] oldest first via [persist]. The pass stops at the
    /// first failure, and the returned cursor stays just below the failed
    /// asset's creation date so the next scan (creationDate > cursor)
    /// offers it again. Re-persisting is harmless: staging is an upsert.
    public static func commit(
        assets: [DiscoveredAsset],
        startCursor: Date,
        persist: (DiscoveredAsset) -> Outcome
    ) -> Result {
        let ordered = assets.sorted {
            ($0.effectiveCreationDate, $0.localIdentifier) < ($1.effectiveCreationDate, $1.localIdentifier)
        }
        var persisted = [DiscoveredAsset]()
        var cursor = startCursor
        var complete = true
        for asset in ordered {
            switch persist(asset) {
            case .persisted:
                persisted.append(asset)
                cursor = max(cursor, asset.effectiveCreationDate)
            case .alreadyDecided:
                cursor = max(cursor, asset.effectiveCreationDate)
            case .failed:
                let justBefore = asset.effectiveCreationDate.addingTimeInterval(-0.001)
                cursor = max(startCursor, min(cursor, justBefore))
                complete = false
            }
            if !complete { break }
        }
        return Result(persisted: persisted, complete: complete, advancedTo: cursor > startCursor ? cursor : nil)
    }
}

extension DiscoveredAsset {
    /// The exact PhotoKit creation date when known, else the whole-second
    /// `creationDateUnix`.
    public var effectiveCreationDate: Date {
        creationDate ?? Date(timeIntervalSince1970: TimeInterval(creationDateUnix))
    }
}
