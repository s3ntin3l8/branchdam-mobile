import Foundation
import os
import Network
@preconcurrency import BackgroundTasks
@preconcurrency import UIKit

extension Notification.Name {
    /// A sync batch ended, whichever path started the drain.
    static let branchdamSyncBatchFinished = Notification.Name("com.branchdam.mobile.syncBatchFinished")
}

public class BackgroundSyncManager: @unchecked Sendable {
    public static let shared = BackgroundSyncManager()
    public static let syncTaskId = "com.branchdam.mobile.sync"
    /// Backwards-compatible alias of
    /// [BranchDamKeys.syncOnMobileData.rawValue] retained for any
    /// external callers that depended on the previous static-let
    /// shape. New code should reference `BranchDamKeys.syncOnMobileData`
    /// directly.
    public static var keySyncOnMobileData: String { BranchDamKeys.syncOnMobileData.rawValue }

    public var syncOnMobileData: Bool {
        get {
            return UserDefaults.standard.bool(forKey: BranchDamKeys.syncOnMobileData.rawValue)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: BranchDamKeys.syncOnMobileData.rawValue)
        }
    }

    /// Whether background sync runs only while the device is charging.
    /// Default off. Independent of the legacy low-battery toggle.
    public var syncOnlyWhileCharging: Bool {
        get {
            return UserDefaults.standard.bool(forKey: BranchDamKeys.syncOnlyWhileCharging.rawValue)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: BranchDamKeys.syncOnlyWhileCharging.rawValue)
        }
    }

    /// One-time migration from the old coupled behaviour, where
    /// `requiresExternalPower` was `!syncOnBatteryOnly` (so a default
    /// install synced only while charging). An install that already
    /// existed keeps its effective behaviour: charging-only unless it had
    /// turned "Sync on Low Battery" on. A fresh install gets the new
    /// default (off). The new key is written on the first run either way,
    /// so this does nothing once it exists.
    static func migrateChargingSettingIfNeeded(defaults: UserDefaults = .standard) {
        let newKey = BranchDamKeys.syncOnlyWhileCharging.rawValue
        guard defaults.object(forKey: newKey) == nil else { return }
        let legacyKey = BranchDamKeys.syncOnBatteryOnly.rawValue
        let existingInstallKeys = [
            legacyKey,
            BranchDamKeys.onboardingStarted.rawValue,
            BranchDamKeys.onboardingCompleted.rawValue,
            BranchDamKeys.serverUrl.rawValue,
            BranchDamKeys.pairedServerUrl.rawValue,
        ]
        let isExistingInstall = existingInstallKeys.contains { defaults.object(forKey: $0) != nil }
        // Always write the key, so the guard above holds on every later
        // launch: a fresh install must not be reclassified as an existing
        // one once onboarding has stored its own keys.
        defaults.set(isExistingInstall ? !defaults.bool(forKey: legacyKey) : false, forKey: newKey)
    }

    /// Runs one sync batch through the engine. A seam (internal, so only
    /// `@testable` tests can swap it) so a test can run a batch without
    /// the native engine. Read once per sync, on the calling thread.
    var runSyncBatch: @Sendable (_ timeoutSecs: Int32, _ batchSize: Int32) -> SyncBatchOutcome = {
        timeoutSecs, batchSize in
        // The core sends telemetry at the end of the batch, with these figures.
        BackgroundSyncManager.shared.pushDeviceState()
        return BranchDamCoreBridge.shared.syncBatchOutcome(timeoutSecs: timeoutSecs, batchSize: batchSize)
    }

    /// The core's telemetry network type for a path: "none" offline,
    /// "cellular" on mobile data (including a phone hotspot), else "wifi".
    static func telemetryNetworkType(offline: Bool, mobileData: Bool) -> String {
        if offline { return "none" }
        return mobileData ? "cellular" : "wifi"
    }

    /// Sends telemetry outside a sync batch (the core allows one per 15
    /// minutes). Blocks; call it off the main thread.
    func reportTelemetryIfDue() {
        pushDeviceState()
        BranchDamCoreBridge.shared.reportTelemetry()
    }

    /// Reads the phone's storage, battery and connection and hands them to
    /// the core for its telemetry report.
    func pushDeviceState() {
        let keys: Set<URLResourceKey> = [
            .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey,
        ]
        let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: keys)
        let total = Int64(values?.volumeTotalCapacity ?? 0)
        let free = values?.volumeAvailableCapacityForImportantUsage ?? 0
        let battery = Self.onMainActorSync { () -> (name: String, level: Int, charging: Bool) in
            let device = UIDevice.current
            device.isBatteryMonitoringEnabled = true
            let level = device.batteryLevel < 0 ? 0 : Int((device.batteryLevel * 100).rounded())
            let charging = device.batteryState == .charging || device.batteryState == .full
            return (device.name, level, charging)
        }
        BranchDamCoreBridge.shared.setDeviceState(
            deviceName: battery.name,
            totalBytes: total,
            freeBytes: free,
            batteryLevel: battery.level,
            isCharging: battery.charging,
            networkType: Self.telemetryNetworkType(offline: isOffline, mobileData: isOnCellular)
        )
    }

    /// Persists whether the server rejected this device's credentials:
    /// records `syncAuthFailedAt` on `AUTH_FAILED` and
    /// `syncAccountDisabledAt` on `ACCOUNT_DISABLED` (each clearing the
    /// other), removes both on `.success`, and leaves them untouched for
    /// other failures. `lastSyncTime` is written only on `.success`. The
    /// drain loop passes `recordsSyncTime: false` for each batch and records
    /// the time once, so a run that ends in a failure does not count.
    static func recordOutcome(
        _ outcome: SyncBatchOutcome,
        defaults: UserDefaults = .standard,
        now: Date = Date(),
        recordsSyncTime: Bool = true
    ) {
        switch outcome {
        case .success:
            defaults.removeObject(forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.syncAccountDisabledAt.rawValue)
            if recordsSyncTime {
                defaults.set(now.timeIntervalSince1970, forKey: BranchDamKeys.lastSyncTime.rawValue)
            }
        case .failed(code: CoreErrorCodes.authFailed):
            defaults.set(now.timeIntervalSince1970, forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.syncAccountDisabledAt.rawValue)
        case .failed(code: CoreErrorCodes.accountDisabled):
            defaults.set(now.timeIntervalSince1970, forKey: BranchDamKeys.syncAccountDisabledAt.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
        case .failed:
            break
        }
    }

    /// Reads the pending upload count from the engine. Injectable so tests
    /// can drive `CONTEXT_CANCELED` progress checks without the native engine.
    var countPendingUploads: @Sendable () -> Int64? = {
        BranchDamCoreBridge.shared.countPendingUploads()
    }

    /// Runs after every sync batch, immediate or background: reaps the
    /// staged card and camera-roll copies whose uploads have completed, as
    /// Android does after each batch. Injectable so a test can assert the call site,
    /// not just the helper. Read once per sync, on the calling thread.
    var afterBatchSweep: @Sendable () -> Void = {
        _ = AppleOtgStaging.sweepAfterSync()
        PhotoKitObserver.sweepUploadedCopies(statuses: BranchDamCoreBridge.shared.loadAllMediaStatuses())
        // The batch may have handshaken and stored new server removals.
        AppleTrashSyncObserver.rememberDeleteDefault(BranchDamCoreBridge.shared.deleteDefault())
        NotificationCenter.default.post(name: .branchdamDeleteSyncChanged, object: nil)
    }

    /// Picks up new camera-roll assets (and imports them, with auto-import
    /// on) before the background drain. Calls `completion` when done.
    var scanCameraRoll: @Sendable (_ completion: @escaping @Sendable () -> Void) -> Void = { completion in
        PhotoKitObserver.shared.scanAndImport(completion: completion)
    }

    /// Continues an unfinished camera-roll backfill after the background
    /// drain. Calls `completion` when there is nothing more to do (at once
    /// when no backfill is running) and returns what stops it on expiry.
    var continueBackfill: @Sendable (_ completion: @escaping @Sendable () -> Void) -> @Sendable () -> Void = { completion in
        // First what other imports left waiting, then the backfill.
        let stopBackfill = OSAllocatedUnfairLock<(expired: Bool, stop: (@Sendable () -> Void)?)>(
            initialState: (false, nil)
        )
        let stopImport = AppleCameraRollImportNotifier.shared.continueInBackground {
            guard !stopBackfill.withLock({ $0.expired }) else {
                completion()
                return
            }
            let stop = CameraRollBackfill.shared.continueInBackground(completion: completion)
            // An expiry since the check above found nothing to stop.
            let expired = stopBackfill.withLock { state in
                state.stop = stop
                return state.expired
            }
            if expired { stop() }
        }
        return {
            let stop = stopBackfill.withLock { state -> (@Sendable () -> Void)? in
                state.expired = true
                return state.stop
            }
            stopImport()
            stop?()
        }
    }

    /// Wakes a backfill that may be waiting: for uploads to make room, or
    /// for a network it may use.
    var wakeBackfill: @Sendable () -> Void = {
        CameraRollBackfill.shared.resumeIfAppActive()
        AppleCameraRollImportNotifier.shared.resumeDeferredIfAppActive()
    }

    /// Schedules the next background sync run. Injectable (internal, so
    /// `@testable` tests can swap it) without invoking `BGTaskScheduler`.
    /// When `nil`, calls `scheduleBackgroundSync(immediate:)`.
    var schedule: (@Sendable () -> Void)? = nil

    /// Variant of `schedule` that receives whether work remains (so tests
    /// can verify `earliestBeginDate` delay suppression). Takes precedence
    /// over `schedule` when non-nil.
    var scheduleWithWorkRemaining: (@Sendable (_ workRemains: Bool) -> Void)? = nil

    /// Sets the Go engine's cancel flag. Injectable so tests can verify
    /// that an idle or between-batch cancel does not touch the engine flag.
    var setEngineCancelFlag: @Sendable () -> Void = {
        BranchDamCoreBridge.shared.setCancelFlag()
    }

    private static func onMainActorSync<T: Sendable>(_ work: @MainActor @Sendable () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(work)
        }
        return DispatchQueue.main.sync {
            MainActor.assumeIsolated(work)
        }
    }

    /// Begins a `UIApplication` background task for a foreground-started
    /// drain. Injectable for tests.
    var beginBackgroundTask: @Sendable (_ expirationHandler: @escaping @Sendable () -> Void) -> UIBackgroundTaskIdentifier = { expirationHandler in
        BackgroundSyncManager.onMainActorSync {
            UIApplication.shared.beginBackgroundTask(
                withName: BackgroundSyncManager.syncTaskId,
                expirationHandler: expirationHandler
            )
        }
    }

    /// Ends a `UIApplication` background task. Injectable for tests.
    var endBackgroundTask: @Sendable (UIBackgroundTaskIdentifier) -> Void = { taskID in
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                UIApplication.shared.endBackgroundTask(taskID)
            }
        } else {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    UIApplication.shared.endBackgroundTask(taskID)
                }
            }
        }
    }

    /// Hands a request to the system scheduler. Injectable so tests can
    /// make it refuse.
    var submitTaskRequest: @Sendable (BGTaskRequest) throws -> Void = { request in
        try BGTaskScheduler.shared.submit(request)
    }

    /// Whether the app is in the foreground. Injectable for tests.
    var isAppActive: @Sendable () -> Bool = {
        BackgroundSyncManager.onMainActorSync { UIApplication.shared.applicationState == .active }
    }

    private let sessionLock = NSLock()
    private var activeSession: DrainSession?
    /// Expired processing tasks whose scan is still running; guarded by
    /// `sessionLock`.
    private var expiredScans = 0

    private func holdDrain(for run: ScanRun) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        guard !run.finished, !run.held else { return }
        run.held = true
        expiredScans += 1
    }

    private func scanFinished(_ run: ScanRun) {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        run.finished = true
        if run.held {
            run.held = false
            expiredScans -= 1
        }
    }

    private static let defaultBatchSize = 10
    private static let defaultTimeoutSecs = 120
    private static let defaultIntervalMinutes = 15

    /// Watches the current network path so the "Sync on Mobile Data"
    /// setting is enforced on what the device is actually using.
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.branchdam.mobile.path-monitor", qos: .utility)
    private let pathLock = NSLock()
    private var pathReported = false
    private var pathIsExpensive = false
    private var pathUsesCellular = false
    private var pathUnsatisfied = false

    // Uploads run inside the Go engine (its own net/http client, driven
    // by syncBatchOutcome); there is no background URLSession. The one this
    // class used to create was never used for any transfer.
    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.setOffline(path.status == .unsatisfied)
            let expensive = path.isExpensive
            let cellular = path.usesInterfaceType(.cellular)
            self?.updatePath(isExpensive: expensive, usesCellular: cellular)
        }
        pathMonitor.start(queue: pathMonitorQueue)
        let current = pathMonitor.currentPath
        if current.status != .unsatisfied {
            pathLock.lock()
            if !pathReported {
                pathIsExpensive = current.isExpensive
                pathUsesCellular = current.usesInterfaceType(.cellular)
                pathReported = true
            }
            pathLock.unlock()
        }
    }

    func setOffline(_ offline: Bool) {
        pathLock.lock()
        pathUnsatisfied = offline
        pathLock.unlock()
    }

    /// Whether the last reported path has no connection at all.
    var isOffline: Bool {
        pathLock.lock()
        defer { pathLock.unlock() }
        return pathUnsatisfied
    }

    func updatePath(isExpensive: Bool, usesCellular: Bool) {
        pathLock.lock()
        pathIsExpensive = isExpensive
        pathUsesCellular = usesCellular
        pathReported = true
        pathLock.unlock()

        if !shouldAllowImmediateSync(isOnCellular: Self.isMobileData(isExpensive: isExpensive, usesCellular: usesCellular)) {
            cancelSync()
        } else {
            wakeBackfill()
        }
    }

    /// Pure decision: whether a network path counts as mobile data. An
    /// expensive path covers cellular and a Wi-Fi hotspot shared from a
    /// phone, both of which spend the user's data plan.
    public static func isMobileData(isExpensive: Bool, usesCellular: Bool) -> Bool {
        isExpensive || usesCellular
    }

    /// Whether the device is on mobile data right now, as last reported by
    /// NWPathMonitor. Before the first report this fails closed (returns true)
    /// so a cold-launch sync cannot upload on cellular before the path is known.
    public var isOnCellular: Bool {
        pathLock.lock()
        defer { pathLock.unlock() }
        guard pathReported else { return true }
        return Self.isMobileData(isExpensive: pathIsExpensive, usesCellular: pathUsesCellular)
    }

    func resetReportedPathForTesting() {
        pathLock.lock()
        pathReported = false
        pathIsExpensive = false
        pathUsesCellular = false
        pathLock.unlock()
    }

    private func readBatchSize() -> Int {
        let stored = UserDefaults.standard.object(forKey: BranchDamKeys.uploadBatchSize.rawValue) as? Int
        return stored ?? Self.defaultBatchSize
    }

    private func readTimeoutSecs() -> Int {
        let stored = UserDefaults.standard.object(forKey: BranchDamKeys.syncTimeoutSecs.rawValue) as? Int
        return stored ?? Self.defaultTimeoutSecs
    }

    private func readIntervalMinutes() -> Int {
        let stored = UserDefaults.standard.object(forKey: BranchDamKeys.syncIntervalMinutes.rawValue) as? Int
        return stored ?? Self.defaultIntervalMinutes
    }

    public func shouldAllowImmediateSync(isOnCellular: Bool) -> Bool {
        if !isOnCellular {
            return true // Wi-Fi is always permitted
        }
        return syncOnMobileData // Cellular only if user opted in
    }

    /// Cancels the active drain, if any. Sets the engine cancel flag only
    /// while a batch call is in flight so an idle or between-batch cancel
    /// does not poison the next drain's first batch.
    public func cancelSync() {
        sessionLock.lock()
        let session = activeSession
        sessionLock.unlock()
        session?.cancel()
    }

    /// Drains the upload queue in batches. Only one drain runs at a time;
    /// triggers while a drain is active attach their completion to it.
    /// [isOnCellular] defaults to the measured network path; tests pass it
    /// explicitly. [holdsBackgroundTask] is false for a caller that is
    /// already inside a `BGProcessingTask`, whose expiry cancels the drain:
    /// the short `UIApplication` background task must not cut it off.
    /// [yieldsToExpiredScan] is true for an auto-import's own sync: while an
    /// expired processing task's scan is still running it starts nothing,
    /// unless the app is in the foreground. The rows stay queued.
    public func triggerImmediateSync(
        isOnCellular: Bool? = nil,
        holdsBackgroundTask: Bool = true,
        yieldsToExpiredScan: Bool = false,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        let initialCellular = isOnCellular ?? self.isOnCellular
        guard shouldAllowImmediateSync(isOnCellular: initialCellular) else {
            AppleSyncLogger.shared.log("Sync skipped: on mobile data and Sync on Mobile Data is off")
            completion?(false)
            return
        }

        let cancelEngine = setEngineCancelFlag
        // Read before the lock: it may block on the main thread.
        let yields = yieldsToExpiredScan && !isAppActive()
        // One critical section with the session's creation, so an expiry
        // either stops this here or finds the session and cancels it.
        sessionLock.lock()
        if yields && expiredScans > 0 {
            sessionLock.unlock()
            completion?(false)
            return
        }
        if let existing = activeSession {
            if let completion {
                existing.addImmediateCompletion(completion)
            }
            sessionLock.unlock()
            return
        }

        let session = DrainSession(
            isOnCellularOverride: isOnCellular,
            cancelHandler: cancelEngine
        )
        if let completion {
            session.addImmediateCompletion(completion)
        }
        activeSession = session
        sessionLock.unlock()

        guard holdsBackgroundTask else {
            startDrainLoop(session: session, queue: .global(qos: .utility))
            return
        }

        let beginBg = beginBackgroundTask
        let endBg = endBackgroundTask
        let bgTracker = ForegroundBackgroundTaskTracker(endTask: endBg)
        let taskID = beginBg { [weak session] in
            session?.cancelUnlessAdopted()
            bgTracker.endOnce()
        }
        bgTracker.setTaskID(taskID)

        startDrainLoop(
            session: session,
            queue: .global(qos: .userInitiated),
            onExit: { bgTracker.endOnce() }
        )
    }

    public func registerBackgroundTasks() {
        Self.migrateChargingSettingIfNeeded()
        BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.syncTaskId, using: nil) { task in
            guard let processingTask = task as? BGProcessingTask else { return }
            self.handleBackgroundSync(task: processingTask)
        }
    }

    func makeBackgroundSyncRequest(
        requiresExternalPower: Bool = false,
        immediate: Bool = false
    ) -> BGProcessingTaskRequest {
        let request = BGProcessingTaskRequest(identifier: Self.syncTaskId)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = requiresExternalPower || syncOnlyWhileCharging
        if !immediate {
            let intervalMinutes = readIntervalMinutes()
            request.earliestBeginDate = Date(timeIntervalSinceNow: TimeInterval(intervalMinutes * 60))
        }
        return request
    }

    public func scheduleBackgroundSync(requiresExternalPower: Bool = false, immediate: Bool = false) {
        let request = makeBackgroundSyncRequest(
            requiresExternalPower: requiresExternalPower,
            immediate: immediate
        )

        do {
            try submitTaskRequest(request)
        } catch {
            let refusal = error as NSError
            AppleSyncLogger.shared.logError(
                "Background sync not scheduled: \(refusal.domain) code \(refusal.code)"
            )
        }
    }

    private func handleBackgroundSync(task: BGProcessingTask) {
        runBackgroundSync(
            complete: { task.setTaskCompleted(success: $0) },
            cancel: { [weak self] in self?.setEngineCancelFlag() },
            install: { task.expirationHandler = $0 }
        )
    }

    private func makeScheduleAction() -> @Sendable (_ workRemains: Bool) -> Void {
        if let customWithFlag = scheduleWithWorkRemaining {
            return customWithFlag
        }
        if let custom = schedule {
            return { _ in custom() }
        }
        return { [weak self] workRemains in
            self?.scheduleBackgroundSync(immediate: workRemains)
        }
    }

    /// Runs the background sync state machine without a `BGProcessingTask` so
    /// tests can drive all exit paths (expiry, mobile-data skip, and normal
    /// completion). Calls `install` with the expiration handler before
    /// starting any work, and returns the handler so tests can invoke it directly.
    @discardableResult
    func runBackgroundSync(
        isOnCellular: Bool? = nil,
        queue: DispatchQueue = .global(qos: .background),
        complete: @escaping @Sendable (Bool) -> Void,
        cancel: @escaping @Sendable () -> Void,
        install: (@escaping @Sendable () -> Void) -> Void = { _ in }
    ) -> @Sendable () -> Void {
        let tracker = SyncTaskTracker()
        let scheduleNext = makeScheduleAction()

        // BGProcessingTaskRequest can only ask for "any network"; enforce
        // the mobile-data setting here and try again at the next window.
        let initialCellular = isOnCellular ?? self.isOnCellular
        guard shouldAllowImmediateSync(isOnCellular: initialCellular) else {
            let skipExpirationHandler: @Sendable () -> Void = {
                tracker.completeOnce {
                    complete(false)
                    scheduleNext(true)
                }
            }
            install(skipExpirationHandler)
            AppleSyncLogger.shared.log("Background sync skipped: on mobile data and Sync on Mobile Data is off")
            tracker.completeOnce {
                complete(true)
                scheduleNext(false)
            }
            return skipExpirationHandler
        }

        let drain = ExpiringWork()
        let backfill = ExpiringWork()
        let continueBackfill = continueBackfill
        let scan = ScanRun()
        let expirationHandler: @Sendable () -> Void = { [weak self] in
            // Still scanning: keep the scan's auto-import from starting a
            // drain, and stop one something else is running, as joining it
            // would have.
            if !drain.expire() {
                self?.holdDrain(for: scan)
                self?.cancelSync()
            }
            backfill.expire()
            tracker.completeOnce {
                complete(false)
                scheduleNext(true)
            }
        }
        install(expirationHandler)

        let finish: @Sendable (_ workRemains: Bool) -> Void = { workRemains in
            backfill.start {
                continueBackfill {
                    tracker.completeOnce {
                        complete(true)
                        scheduleNext(workRemains)
                    }
                }
            }
        }
        scanCameraRoll { [weak self] in
            // After the import's `afterImport`, so the hold covered it.
            self?.scanFinished(scan)
            drain.start {
                guard let self else { return {} }
                return self.joinDrain(
                    isOnCellular: isOnCellular, queue: queue, cancel: cancel, finish: finish
                )
            }
        }

        return expirationHandler
    }

    /// Attaches a background task to the running drain, or starts one, and
    /// returns what cancels it.
    private func joinDrain(
        isOnCellular: Bool?,
        queue: DispatchQueue,
        cancel: @escaping @Sendable () -> Void,
        finish: @escaping @Sendable (_ workRemains: Bool) -> Void
    ) -> @Sendable () -> Void {
        sessionLock.lock()
        let session: DrainSession
        let shouldStartLoop: Bool
        if let existing = activeSession {
            session = existing
            session.adopt(cancelHandler: cancel)
            shouldStartLoop = false
        } else {
            session = DrainSession(
                isOnCellularOverride: isOnCellular,
                cancelHandler: cancel
            )
            activeSession = session
            shouldStartLoop = true
        }
        session.addBackgroundFinish(finish)
        sessionLock.unlock()

        if shouldStartLoop {
            startDrainLoop(session: session, queue: queue)
        }

        return { [weak session] in session?.cancel() }
    }

    private func startDrainLoop(
        session: DrainSession,
        queue: DispatchQueue,
        onExit: (@Sendable () -> Void)? = nil
    ) {
        let timeout = Int32(readTimeoutSecs())
        let batch = Int32(readBatchSize())
        let runBatch = runSyncBatch
        let pendingCount = countPendingUploads
        let sweep = afterBatchSweep
        let wake = wakeBackfill

        queue.async { [weak self] in
            var anySent = false
            var batchesRun = 0
            // The last batch that ran to its end without a cancel: the core
            // answers a cancelled batch with success, so that one says nothing.
            var lastOutcome: SyncBatchOutcome?

            drainLoop: while true {
                guard let self else { break drainLoop }

                let onCellular = session.isOnCellularOverride ?? self.isOnCellular
                guard self.shouldAllowImmediateSync(isOnCellular: onCellular) else {
                    AppleSyncLogger.shared.log("Sync stopped: on mobile data and Sync on Mobile Data is off")
                    break drainLoop
                }

                guard session.beginBatchIfNotCancelled() else {
                    break drainLoop
                }

                let pendingBefore = pendingCount()
                let outcome = runBatch(timeout, batch)
                session.endBatch()
                batchesRun += 1
                // A batch can handshake, so screens re-read what that told
                // the core. Posted off the main thread.
                NotificationCenter.default.post(name: .branchdamSyncBatchFinished, object: nil)

                if !session.isCancelled {
                    lastOutcome = outcome
                }
                Self.recordOutcome(outcome, recordsSyncTime: false)
                switch outcome {
                case .success(let uploaded, let eventsSent):
                    AppleSyncLogger.shared.logSync(uploaded: uploaded, events: eventsSent)
                case .failed(let code):
                    AppleSyncLogger.shared.log("Sync batch failed: \(code ?? "unknown")")
                }
                sweep()

                switch outcome {
                case .success(let uploaded, let eventsSent):
                    // A cancel flag left over from an earlier drain makes
                    // the first batch upload nothing and still succeed.
                    // That batch consumed the flag, so one more runs
                    // normally.
                    if uploaded + eventsSent > 0 {
                        anySent = true
                    } else if batchesRun == 1, (pendingCount() ?? 0) > 0 {
                        // It may have been skipped, so it records no time.
                        lastOutcome = nil
                        continue drainLoop
                    } else {
                        break drainLoop
                    }
                case .failed(let code):
                    if code == CoreErrorCodes.contextCanceled && !session.isCancelled {
                        if let before = pendingBefore, let after = pendingCount(), after < before {
                            anySent = true
                            continue drainLoop
                        }
                    }
                    break drainLoop
                }
            }

            if let self {
                self.sessionLock.lock()
                if self.activeSession === session {
                    self.activeSession = nil
                }
                self.sessionLock.unlock()
            }

            // Before the completions, which read the recorded time.
            if let lastOutcome, case .success = lastOutcome {
                Self.recordOutcome(lastOutcome)
            }

            onExit?()
            if anySent {
                wake()
            }

            let (immediateCompletions, backgroundFinishes) = session.takeCallbacks()
            for completion in immediateCompletions {
                completion(anySent)
            }
            for finish in backgroundFinishes {
                finish(false)
            }
        }
    }
}

private final class DrainSession: @unchecked Sendable {
    let isOnCellularOverride: Bool?
    private let lock = NSLock()
    private var cancelled = false
    private var batchInFlight = false
    private var adopted = false
    private var cancelHandlers: [@Sendable () -> Void]
    private var immediateCompletions: [@Sendable (Bool) -> Void] = []
    private var backgroundFinishes: [@Sendable (_ workRemains: Bool) -> Void] = []

    init(isOnCellularOverride: Bool?, cancelHandler: @escaping @Sendable () -> Void) {
        self.isOnCellularOverride = isOnCellularOverride
        self.cancelHandlers = [cancelHandler]
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func addImmediateCompletion(_ completion: @escaping @Sendable (Bool) -> Void) {
        lock.lock()
        immediateCompletions.append(completion)
        lock.unlock()
    }

    /// A background processing task joins the drain: its expiry now bounds
    /// it, not the short `UIApplication` task it may have started under.
    func adopt(cancelHandler: @escaping @Sendable () -> Void) {
        lock.lock()
        adopted = true
        cancelHandlers.append(cancelHandler)
        lock.unlock()
    }

    func cancelUnlessAdopted() {
        lock.lock()
        let skip = adopted
        lock.unlock()
        if !skip { cancel() }
    }

    func addBackgroundFinish(_ finish: @escaping @Sendable (_ workRemains: Bool) -> Void) {
        lock.lock()
        backgroundFinishes.append(finish)
        lock.unlock()
    }

    func beginBatchIfNotCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return false }
        batchInFlight = true
        return true
    }

    func endBatch() {
        lock.lock()
        batchInFlight = false
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let inFlight = batchInFlight
        let handlers = cancelHandlers
        lock.unlock()

        if inFlight {
            for handler in handlers {
                handler()
            }
        }
    }

    func takeCallbacks() -> (
        immediate: [@Sendable (Bool) -> Void],
        background: [@Sendable (_ workRemains: Bool) -> Void]
    ) {
        lock.lock()
        let imm = immediateCompletions
        let bg = backgroundFinishes
        immediateCompletions.removeAll()
        backgroundFinishes.removeAll()
        lock.unlock()
        return (imm, bg)
    }
}

final class ForegroundBackgroundTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var taskID: UIBackgroundTaskIdentifier = .invalid
    private var ended = false
    private var expiredBeforeSet = false
    private let endTask: @Sendable (UIBackgroundTaskIdentifier) -> Void

    init(endTask: @escaping @Sendable (UIBackgroundTaskIdentifier) -> Void) {
        self.endTask = endTask
    }

    func setTaskID(_ id: UIBackgroundTaskIdentifier) {
        lock.lock()
        taskID = id
        let shouldEndNow = expiredBeforeSet && !ended && id != .invalid
        if shouldEndNow {
            ended = true
        }
        lock.unlock()

        if shouldEndNow {
            endTask(id)
        }
    }

    func endOnce() {
        lock.lock()
        if ended {
            lock.unlock()
            return
        }
        let id = taskID
        if id == .invalid {
            expiredBeforeSet = true
            lock.unlock()
            return
        }
        ended = true
        lock.unlock()

        endTask(id)
    }
}

/// One processing task's camera-roll scan; guarded by the manager's
/// `sessionLock`.
private final class ScanRun: @unchecked Sendable {
    var finished = false
    var held = false
}

/// Work started partway through a background task: not started once the
/// task has expired, and stopped when it expires.
private final class ExpiringWork: @unchecked Sendable {
    private let lock = NSLock()
    private var expired = false
    private var stop: (@Sendable () -> Void)?

    func start(_ work: () -> @Sendable () -> Void) {
        lock.lock()
        let skip = expired
        lock.unlock()
        guard !skip else { return }

        let stopper = work()

        lock.lock()
        stop = stopper
        let expiredMeanwhile = expired
        lock.unlock()
        if expiredMeanwhile { stopper() }
    }

    /// Returns whether the work had started (and so has now been stopped).
    @discardableResult
    func expire() -> Bool {
        lock.lock()
        expired = true
        let stopper = stop
        lock.unlock()
        stopper?()
        return stopper != nil
    }
}

private final class SyncTaskTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func completeOnce(action: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !completed else { return }
        completed = true
        action()
    }
}
