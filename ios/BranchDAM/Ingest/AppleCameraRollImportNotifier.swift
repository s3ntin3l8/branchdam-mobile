import Foundation
import os
import Photos
@preconcurrency import UIKit
import UserNotifications

/// Copies a camera-roll asset's primary resource to a local file the Go
/// engine can read, calling back with its path (nil on failure).
public protocol AssetStager: Sendable {
    func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void)
    /// Stages a Live Photo's motion track.
    func stagePairedVideo(localIdentifier: String, completion: @escaping @Sendable (PairedVideoStaging) -> Void)
    /// Stages a RAW+JPEG asset's second still.
    func stageAlternatePhoto(localIdentifier: String, completion: @escaping @Sendable (AlternatePhotoStaging) -> Void)
    /// Stages an edited asset's current rendition.
    func stageEdit(localIdentifier: String, originalFilename: String, completion: @escaping @Sendable (EditStaging) -> Void)
}

/// What staging a Live Photo's motion track produced.
public enum PairedVideoStaging: Equatable, Sendable {
    /// The asset has no motion track.
    case none
    /// Staged to a local file.
    case staged(StagedResource)
    /// The asset could not be read for import, or the copy failed.
    case failed
}

/// What staging a second still resource produced.
public enum AlternatePhotoStaging: Equatable, Sendable {
    /// The asset has no second still.
    case none
    /// Staged to a local file.
    case staged(StagedAlternatePhoto)
    /// The asset could not be read for import, or the copy failed.
    case failed
}

/// What staging an asset's edited rendition produced.
public enum EditStaging: Equatable, Sendable {
    /// The asset has no edited rendition (unedited, or gone).
    case none
    /// Staged to a local file.
    case staged(StagedResource)
    /// It has one, but the copy failed; worth retrying later.
    case failed
}

/// A resource staged to a local file, with the name it should be uploaded
/// under.
public struct StagedResource: Equatable, Sendable {
    public let path: String
    public let filename: String

    public init(path: String, filename: String) {
        self.path = path
        self.filename = filename
    }
}

/// A second still staged to a local file, with its original filename and
/// whether it (rather than the primary resource) is the RAW master.
public struct StagedAlternatePhoto: Equatable, Sendable {
    public let path: String
    public let filename: String
    public let alternateIsRaw: Bool
    public let shouldLinkAsProRawPair: Bool

    public init(
        path: String,
        filename: String,
        alternateIsRaw: Bool = false,
        shouldLinkAsProRawPair: Bool = true
    ) {
        self.path = path
        self.filename = filename
        self.alternateIsRaw = alternateIsRaw
        self.shouldLinkAsProRawPair = shouldLinkAsProRawPair
    }
}

extension AssetStager {
    public func stagePairedVideo(localIdentifier: String, completion: @escaping @Sendable (PairedVideoStaging) -> Void) {
        completion(.none)
    }

    public func stageAlternatePhoto(localIdentifier: String, completion: @escaping @Sendable (AlternatePhotoStaging) -> Void) {
        completion(.none)
    }

    public func stageEdit(localIdentifier: String, originalFilename: String, completion: @escaping @Sendable (EditStaging) -> Void) {
        completion(.none)
    }
}

/// Stages through `PhotoKitObserver.stageResourceAtomically`, the same
/// atomic `.part`-then-rename copy into Application Support/staged_media/ that
/// auto-import has always used, under the same file name.
public struct PhotoKitAssetStager: AssetStager {
    public init() {}

    private static func fetchImportableAsset(cleanId: String) -> PHAsset? {
        let assets = PHAsset.fetchAssets(
            withLocalIdentifiers: [cleanId], options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
        )
        // The asset may have been hidden, or the setting turned off,
        // between discovery and staging a pending import.
        guard let asset = assets.firstObject,
              !asset.isHidden || PhotoKitAssetFetch.includesHiddenPhotos() else { return nil }
        return asset
    }

    public func stage(localIdentifier: String, filename: String, completion: @escaping @Sendable (String?) -> Void) {
        let cleanId = localIdentifier.hasPrefix("ph://") ? String(localIdentifier.dropFirst(5)) : localIdentifier
        guard let asset = Self.fetchImportableAsset(cleanId: cleanId) else {
            NSLog("PhotoKitAssetStager: asset %@ unavailable for import", cleanId)
            completion(nil)
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = AssetResourcePlan.primaryIndex(of: resources.map(\.type)) else {
            NSLog("PhotoKitAssetStager: asset %@ has no resources", cleanId)
            completion(nil)
            return
        }
        let resource = resources[primary]
        let safeFilename = "\(cleanId.replacingOccurrences(of: "/", with: "_"))_\(filename)"
        PhotoKitObserver.stageResourceAtomically(resource: resource, filename: safeFilename) { path in
            completion(path)
        }
    }

    public func stagePairedVideo(localIdentifier: String, completion: @escaping @Sendable (PairedVideoStaging) -> Void) {
        let cleanId = localIdentifier.hasPrefix("ph://") ? String(localIdentifier.dropFirst(5)) : localIdentifier
        guard let asset = Self.fetchImportableAsset(cleanId: cleanId) else {
            completion(.failed)
            return
        }
        guard let video = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .pairedVideo }) else {
            completion(.none)
            return
        }
        let videoFilename = video.originalFilename
        let safeFilename = "\(cleanId.replacingOccurrences(of: "/", with: "_"))_pairedVideo.mov"
        PhotoKitObserver.stageResourceAtomically(resource: video, filename: safeFilename) { path in
            if let path = path {
                completion(.staged(StagedResource(path: path, filename: videoFilename)))
            } else {
                completion(.failed)
            }
        }
    }

    public func stageAlternatePhoto(localIdentifier: String, completion: @escaping @Sendable (AlternatePhotoStaging) -> Void) {
        let cleanId = localIdentifier.hasPrefix("ph://") ? String(localIdentifier.dropFirst(5)) : localIdentifier
        guard let asset = Self.fetchImportableAsset(cleanId: cleanId) else {
            completion(.failed)
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let descriptors = resources.map {
            AssetResourcePlan.StillResourceDescriptor(type: $0.type, uniformTypeIdentifier: $0.uniformTypeIdentifier)
        }
        guard let plan = AssetResourcePlan.stillPairPlan(of: descriptors),
              let altIndex = plan.alternateIndex else {
            completion(.none)
            return
        }
        let alternate = resources[altIndex]
        let altFilename = alternate.originalFilename
        let safeFilename = "\(cleanId.replacingOccurrences(of: "/", with: "_"))_alternatePhoto_\(altFilename)"
        PhotoKitObserver.stageResourceAtomically(resource: alternate, filename: safeFilename) { path in
            if let path = path {
                completion(.staged(StagedAlternatePhoto(
                    path: path,
                    filename: altFilename,
                    alternateIsRaw: plan.alternateIsRaw,
                    shouldLinkAsProRawPair: plan.shouldLinkAsProRawPair
                )))
            } else {
                completion(.failed)
            }
        }
    }

    public func stageEdit(localIdentifier: String, originalFilename: String, completion: @escaping @Sendable (EditStaging) -> Void) {
        let cleanId = localIdentifier.hasPrefix("ph://") ? String(localIdentifier.dropFirst(5)) : localIdentifier
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [cleanId], options: nil).firstObject else {
            completion(.none)
            return
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let editIndex = AssetResourcePlan.editIndex(of: resources.map(\.type)) else {
            completion(.none)
            return
        }
        let editResource = resources[editIndex]
        let editFilename = AssetResourcePlan.editFilename(
            originalFilename: originalFilename,
            renditionFilename: editResource.originalFilename,
            renditionUTI: editResource.uniformTypeIdentifier
        )
        let safeFilename = "\(cleanId.replacingOccurrences(of: "/", with: "_"))_edit_\(editFilename)"
        PhotoKitObserver.stageResourceAtomically(resource: editResource, filename: safeFilename) { path in
            if let path = path {
                completion(.staged(StagedResource(path: path, filename: editFilename)))
            } else {
                completion(.failed)
            }
        }
    }
}

extension Notification.Name {
    /// The assets awaiting an import decision may have changed.
    static let branchdamPendingImportsChanged = Notification.Name("com.branchdam.mobile.pendingImportsChanged")
}

/// The camera-roll import flow: the "New Photos Detected" notification
/// and its actions, and the import of pending assets.
///
/// Assets awaiting a decision, and the ones the user skipped, live in the
/// core's pending_import table (`PendingImportEngine`), not in memory, so
/// an action delivered after the app was relaunched still finds them and
/// a skipped asset is never offered again. Importing always stages the
/// asset's bytes to a real file first (`AssetStager`); the old handler
/// enqueued a "ph://" path the engine cannot open.
public final class AppleCameraRollImportNotifier: @unchecked Sendable {
    public static let shared = AppleCameraRollImportNotifier()

    /// Backwards-compatible alias of
    /// [BranchDamKeys.autoImportCameraRoll.rawValue] retained for
    /// any external callers (and tests) that depended on the
    /// previous static-let shape. New code should reference
    /// `BranchDamKeys.autoImportCameraRoll` directly.
    public static var keyAutoImportEnabled: String { BranchDamKeys.autoImportCameraRoll.rawValue }
    public static let categoryIdentifier = "com.branchdam.category.cameraRollImport"

    public static let actionImportNow = "com.branchdam.action.importNow"
    public static let actionLater = "com.branchdam.action.later"
    public static let actionSkip = "com.branchdam.action.skip"

    /// userInfo key: seconds since the epoch at which the notification
    /// was posted. An action applies to the assets staged by then, so
    /// "Skip" never suppresses a photo the user was not told about.
    public static let userInfoStagedBeforeKey = "stagedBeforeUnix"

    /// One request identifier, so a newer notification replaces the
    /// previous one instead of stacking.
    public static let notificationIdentifier = "com.branchdam.notification.cameraRollImport"

    /// A notification action.
    public enum Action: Equatable, Sendable {
        case importNow
        case later
        case skip

        public init?(actionIdentifier: String) {
            switch actionIdentifier {
            case AppleCameraRollImportNotifier.actionImportNow: self = .importNow
            case AppleCameraRollImportNotifier.actionLater: self = .later
            case AppleCameraRollImportNotifier.actionSkip: self = .skip
            default: return nil
            }
        }
    }

    public var autoImportEnabled: Bool {
        get {
            return UserDefaults.standard.bool(forKey: BranchDamKeys.autoImportCameraRoll.rawValue)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: BranchDamKeys.autoImportCameraRoll.rawValue)
        }
    }

    private let engine: PendingImportEngine
    private let stager: AssetStager
    private let budget: ImportBudget
    private let approvals: ImportApprovals
    private let afterImport: @Sendable (Action, Int) -> Void
    /// Records the still -> motion-track lineage edge (still ID, video
    /// ID, still name, video name).
    private let linkPairedVideo: @Sendable (String, String, String, String) -> Void
    /// Records the RAW -> JPEG/HEIC lineage edge (parent ID, child ID,
    /// parent name, child name).
    private let linkAlternatePhoto: @Sendable (String, String, String, String) -> Void
    /// Records the original -> edited rendition lineage edge (parent ID,
    /// child ID, parent name, child name).
    private let linkEdit: @Sendable (String, String, String, String) -> Void
    /// `afterImport` for an auto-import pass, with the number queued.
    private let afterAutoImport: @Sendable (Int) -> Void
    /// Sends what is staged, to make room for what waits.
    private let syncStaged: @Sendable () -> Void
    /// Starts (or joins) a drain from a background task; calls back with
    /// whether it sent anything.
    private let drain: @Sendable (@escaping @Sendable (Bool) -> Void) -> Void
    private let cancelDrain: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.branchdam.mobile.import", qos: .userInitiated)
    /// Auto-import pass state; `queue` only.
    private var autoImportRunning = false
    private var autoImportRerun = false
    private var autoImportRerunAll = false
    /// Assets some import pass is working on; `queue` only.
    private var inFlight: [String: Int] = [:]
    private var autoImportIdleWaiters: [@Sendable () -> Void] = []

    /// - Parameters:
    ///   - afterImport: called with the action and the number of assets
    ///     queued; by default Import now syncs at once and Later schedules
    ///     the background sync. An auto-import pass's default sync starts
    ///     nothing once the background task it runs for has expired.
    public init(
        engine: PendingImportEngine = BranchDamCoreBridge.shared,
        stager: AssetStager = PhotoKitAssetStager(),
        budget: ImportBudget = ImportBudget(),
        approvals: ImportApprovals = ImportApprovals(),
        afterImport: (@Sendable (Action, Int) -> Void)? = nil,
        linkPairedVideo: (@Sendable (String, String, String, String) -> Void)? = nil,
        linkAlternatePhoto: (@Sendable (String, String, String, String) -> Void)? = nil,
        linkEdit: (@Sendable (String, String, String, String) -> Void)? = nil,
        syncStaged: (@Sendable () -> Void)? = nil,
        drain: (@Sendable (@escaping @Sendable (Bool) -> Void) -> Void)? = nil,
        cancelDrain: (@Sendable () -> Void)? = nil
    ) {
        self.syncStaged = syncStaged ?? {
            BackgroundSyncManager.shared.triggerImmediateSync(yieldsToExpiredScan: true)
        }
        self.drain = drain ?? { done in
            BackgroundSyncManager.shared.triggerImmediateSync(holdsBackgroundTask: false) { done($0) }
        }
        self.cancelDrain = cancelDrain ?? { BackgroundSyncManager.shared.cancelSync() }
        if let afterImport {
            self.afterAutoImport = { afterImport(.importNow, $0) }
        } else {
            self.afterAutoImport = { queued in
                if queued > 0 { BackgroundSyncManager.shared.triggerImmediateSync(yieldsToExpiredScan: true) }
            }
        }
        self.engine = engine
        self.stager = stager
        self.budget = budget
        self.approvals = approvals
        self.linkPairedVideo = linkPairedVideo ?? { stillID, videoID, stillName, videoName in
            _ = LivePhotoExtractor.linkLivePhoto(stillId: stillID, videoId: videoID, stillFilename: stillName, videoFilename: videoName)
        }
        self.linkAlternatePhoto = linkAlternatePhoto ?? { parentID, childID, _, _ in
            _ = BranchDamCoreBridge.shared.enqueueLineageEvent(
                parentUUID: parentID,
                childUUID: childID,
                relationshipType: "DERIVED_FROM",
                resolver: "ios_apple_proraw_pair",
                confidence: 1.00
            )
        }
        self.linkEdit = linkEdit ?? { parentID, childID, _, _ in
            _ = BranchDamCoreBridge.shared.enqueueLineageEvent(
                parentUUID: parentID,
                childUUID: childID,
                relationshipType: "DERIVED_FROM",
                resolver: "ios_apple_edit",
                confidence: 1.00
            )
        }
        self.afterImport = afterImport ?? { action, queued in
            switch action {
            case .importNow:
                if queued > 0 { BackgroundSyncManager.shared.triggerImmediateSync() }
            case .later:
                BackgroundSyncManager.shared.scheduleBackgroundSync()
            case .skip:
                break
            }
        }
    }

    // MARK: - Pending assets (blocking engine calls; call off the main thread)

    public func isAssetSuppressed(identifier: String) -> Bool {
        engine.isImportSuppressed(localID: identifier)
    }

    @discardableResult
    public func suppressAsset(identifier: String) -> Bool {
        engine.suppressPendingImport(localID: identifier)
    }

    /// Persists [asset] as awaiting the user's decision. `.suppressed`
    /// (nothing staged) when the user already skipped it.
    ///
    /// `createdAtUnix` is passed as 0: the engine stamps the staging time
    /// itself (the core's `created_at_unix`), and that stamp is what
    /// `listPendingImports` returns and the notification cutoff compares.
    public func stagePendingAsset(_ asset: DiscoveredAsset) -> PendingImportStageResult {
        engine.stagePendingImport(PendingImportItem(
            localId: asset.localIdentifier,
            filename: asset.filename,
            capturedAtUnix: asset.creationDateUnix,
            createdAtUnix: 0
        ))
    }

    /// The engine's upload status for [localID]; nil when it could not
    /// be read.
    public func uploadStatus(localID: String) -> String? {
        engine.mediaStatus(localID: localID)
    }

    /// Assets awaiting a decision; empty when they can't be read.
    public func getPendingAssets() -> [PendingImportItem] {
        listPendingAssets() ?? []
    }

    /// Like [getPendingAssets], but nil when they can't be read.
    public func listPendingAssets() -> [PendingImportItem]? {
        let approved = approvals.ids
        return engine.listPendingImports()?.filter { !approved.contains($0.localId) }
    }

    /// How many assets the user asked for still wait to be copied.
    public func waitingImportCount() -> Int {
        let approved = approvals.ids
        return (engine.listPendingImports() ?? []).filter { approved.contains($0.localId) }.count
    }

    public static func postPendingImportsChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .branchdamPendingImportsChanged, object: nil)
        }
    }

    // MARK: - Notification

    public func registerNotificationCategories() {
        let importAction = UNNotificationAction(
            identifier: Self.actionImportNow,
            title: String(localized: "Import now"),
            options: [.foreground]
        )
        let laterAction = UNNotificationAction(
            identifier: Self.actionLater,
            title: String(localized: "Later"),
            options: []
        )
        let skipAction = UNNotificationAction(
            identifier: Self.actionSkip,
            title: String(localized: "Skip"),
            options: [.destructive]
        )

        let category = UNNotificationCategory(
            identifier: Self.categoryIdentifier,
            actions: [importAction, laterAction, skipAction],
            intentIdentifiers: [],
            options: []
        )

        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    public func postImportNotification(count: Int, stagedBeforeUnix: Int64 = Int64(Date().timeIntervalSince1970)) {
        guard count > 0 else { return }

        let content = UNMutableNotificationContent()
        content.title = String(localized: "New Photos Detected")
        // Plural forms (one/other) live in Localizable.stringsdict under
        // "%lld new photos ready to import to branchDAM".
        content.body = String(localized: "\(count) new photos ready to import to branchDAM")
        content.categoryIdentifier = Self.categoryIdentifier
        content.userInfo = [Self.userInfoStagedBeforeKey: NSNumber(value: stagedBeforeUnix)]

        let request = UNNotificationRequest(
            identifier: Self.notificationIdentifier,
            content: content,
            trigger: nil
        )

        UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
    }

    // MARK: - Actions

    /// Applies an import action to the pending assets staged at or
    /// before [stagedBeforeUnix], on a background queue. [shownIDs], the
    /// rows an in-app action was tapped on, limits it to those.
    ///
    /// - Import now / Later: stage each asset to a file, queue it for
    ///   upload, and forget its pending row once queued (an asset whose
    ///   staging or enqueue failed stays pending). What the budget does not
    ///   allow yet stays pending and approved, and is imported later.
    /// - Skip: suppress each asset so no later scan offers it again.
    ///
    /// [completion] gets false, with nothing changed, when the pending
    /// assets can't be read (engine not open).
    public func handleAction(
        _ action: Action,
        stagedBeforeUnix: Int64 = .max,
        shownIDs: Set<String>? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        queue.async {
            guard let pending = self.engine.listPendingImports() else {
                completion?(false)
                return
            }
            let targets = pending.filter {
                $0.createdAtUnix <= stagedBeforeUnix && shownIDs?.contains($0.localId) != false
            }
            switch action {
            case .skip:
                // Never what the user already asked to upload.
                let approved = self.approvals.ids
                for item in targets where !approved.contains(item.localId) {
                    self.engine.suppressPendingImport(localID: item.localId)
                }
                Self.postPendingImportsChanged()
                completion?(true)
            case .importNow, .later:
                self.approvals.approve(targets.map(\.localId))
                self.importItems(targets) { pass in
                    self.afterImport(action, pass.queued)
                    // Import now with nothing queued starts no sync itself.
                    if action == .importNow, pass.queued == 0, pass.waitReason == .uploads {
                        self.syncStaged()
                    }
                    Self.postPendingImportsChanged()
                    completion?(true)
                }
            }
        }
    }

    /// String-identifier form of [handleAction]; unknown identifiers are
    /// ignored (completion gets false).
    public func handleAction(
        actionIdentifier: String,
        stagedBeforeUnix: Int64 = .max,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        guard let action = Action(actionIdentifier: actionIdentifier) else {
            completion?(false)
            return
        }
        handleAction(action, stagedBeforeUnix: stagedBeforeUnix, completion: completion)
    }

    /// Imports every pending asset, as auto-import does after a scan (and
    /// on launch, for assets a killed process left pending).
    ///
    /// Runs one import at a time: a request made while one is running
    /// is folded into a single follow-up pass. Its completion then gets 0
    /// -- "this call queued nothing itself", not "nothing is queued": the
    /// follow-up pass imports its assets. (The gallery uses importAssets,
    /// which always reports its own count.)
    public func importAllPending(completion: (@Sendable (Int) -> Void)? = nil) {
        queue.async {
            if self.autoImportRunning {
                self.autoImportRerun = true
                self.autoImportRerunAll = true
                completion?(0)
                return
            }
            self.runAutoImport { completion?($0.queued) }
        }
    }

    /// Calls [completion] once no auto-import pass is running, including
    /// the follow-up passes of requests made meanwhile. Unlike
    /// `importAllPending`'s completion, it waits for a pass that was
    /// already running. An `importAllPending` call made before this one is
    /// waited for.
    func whenAutoImportIdle(_ completion: @escaping @Sendable () -> Void) {
        queue.async {
            if self.autoImportRunning {
                self.autoImportIdleWaiters.append(completion)
            } else {
                completion()
            }
        }
    }

    /// Imports what waits for the budget: every pending asset with
    /// auto-import on, else only those the user asked for. Called when there
    /// may be room or a usable network again.
    public func resumeDeferred() {
        queue.async {
            if self.autoImportRunning {
                self.autoImportRerun = true
                return
            }
            self.runAutoImport(onlyApproved: !self.autoImportEnabled, resumed: true, nil)
        }
    }

    /// For the background task, after its drain: copies and sends in turn
    /// until nothing waits for staged copies to upload, a drain sends nothing,
    /// or the time runs out. Returns what stops it on expiry.
    func continueInBackground(completion: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let run = OSAllocatedUnfairLock(initialState: (expired: false, draining: false))
        importAndDrain(run: run, completion: completion)
        return { [cancelDrain] in
            let draining = run.withLock { state in
                state.expired = true
                return state.draining
            }
            // Only a drain this run waits for is its to cancel.
            if draining { cancelDrain() }
        }
    }

    private func importAndDrain(
        run: OSAllocatedUnfairLock<(expired: Bool, draining: Bool)>,
        completion: @escaping @Sendable () -> Void
    ) {
        queue.async {
            if run.withLock({ $0.expired }) {
                completion()
                return
            }
            if self.autoImportRunning {
                self.autoImportIdleWaiters.append { self.importAndDrain(run: run, completion: completion) }
                return
            }
            self.runAutoImport(onlyApproved: !self.autoImportEnabled, resumed: true, notifies: false) { pass in
                let blocked = pass.waitReason == .uploads
                let drains = run.withLock { state in
                    state.draining = !state.expired && (pass.queued > 0 || blocked)
                    return state.draining
                }
                guard drains else {
                    completion()
                    return
                }
                self.drain { sent in
                    run.withLock { $0.draining = false }
                    if sent && blocked {
                        self.importAndDrain(run: run, completion: completion)
                    } else {
                        completion()
                    }
                }
                // An expiry before the drain existed cancelled nothing.
                if run.withLock({ $0.expired && $0.draining }) { self.cancelDrain() }
            }
        }
    }

    /// `resumeDeferred`, unless the app is in the background, where the
    /// background task's scan does it.
    public func resumeDeferredIfAppActive() {
        Task { @MainActor in
            if UIApplication.shared.applicationState == .active {
                self.resumeDeferred()
            }
        }
    }

    /// queue only. [resumed] passes start a sync only for what they newly
    /// queued: a row that stays (a companion that keeps failing) would
    /// otherwise be retried after every drain it started itself. Without
    /// [notifies] the caller does the sync.
    private func runAutoImport(
        onlyApproved: Bool = false,
        resumed: Bool = false,
        notifies: Bool = true,
        _ completion: (@Sendable (ImportPass) -> Void)?
    ) {
        let approved = approvals.ids
        let pending = (engine.listPendingImports() ?? []).filter {
            inFlight[$0.localId] == nil && (!onlyApproved || approved.contains($0.localId))
        }
        guard !pending.isEmpty else {
            completion?(ImportPass())
            return
        }
        autoImportRunning = true
        importItems(pending) { pass in
            // On `queue` (importItems notifies there).
            if notifies {
                let count = resumed ? max(pass.completed, pass.newlyQueued) : pass.queued
                self.afterAutoImport(count)
                if count == 0, pass.waitReason == .uploads {
                    self.syncStaged()
                }
            }
            Self.postPendingImportsChanged()
            completion?(pass)
            self.autoImportRunning = false
            if self.autoImportRerun {
                let all = self.autoImportRerunAll || self.autoImportEnabled
                self.autoImportRerun = false
                self.autoImportRerunAll = false
                self.runAutoImport(onlyApproved: !all, resumed: true, nil)
            }
            // The follow-up pass, when it started one, keeps them waiting.
            if !self.autoImportRunning {
                let waiters = self.autoImportIdleWaiters
                self.autoImportIdleWaiters = []
                waiters.forEach { $0() }
            }
        }
    }

    /// How many assets are staged at once. Each is a full-size copy into
    /// Application Support/staged_media/, so a large backlog (a first scan, or
    /// rows a killed process left) is worked through a few at a time rather than
    /// all at once.
    static let importChunkSize = 4

    /// Imports [items] a chunk at a time, as far as the budget allows.
    /// Call on `queue`; [completion] runs there.
    private func importItems(
        _ items: [PendingImportItem],
        force: Set<String> = [],
        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil,
        onFirstQueued: (@Sendable () -> Void)? = nil,
        completion: @escaping @Sendable (ImportPass) -> Void
    ) {
        let tracker = ImportProgressTracker(
            total: items.count,
            progress: progress,
            onFirstQueued: onFirstQueued
        )
        let ids = items.map(\.localId)
        for id in ids { inFlight[id, default: 0] += 1 }
        importChunk(
            items[...], force: force.union(approvals.forcedIDs), pass: ImportPass(), tracker: tracker
        ) { pass in
            for id in ids {
                let left = (self.inFlight[id] ?? 0) - 1
                self.inFlight[id] = left > 0 ? left : nil
            }
            completion(pass)
        }
    }

    /// What stops the next chunk, else how many assets it may hold. queue
    /// only. Copies no upload row knows about are not awaiting upload.
    /// Failed copies don't count either: they stay until a retry, and would
    /// stop every import for good. With an unreadable status map every copy
    /// on disk counts, so the limits still hold.
    private func nextChunk() -> (obstacle: BackfillWaitReason?, size: Int) {
        guard budget.isNetworkAllowed() else { return (.mobileData, 0) }
        var unreferenced: [String] = []
        if let statuses = engine.allMediaStatuses() {
            let staged = StagedCopyStatuses(statuses)
            unreferenced = PhotoKitObserver.stagedCopyPaths(in: budget.stagingDirectory)
                .filter { staged[$0] == nil || staged[$0] == "FAILED" }
        }
        let usage = budget.usage(excluding: Set(unreferenced))
        if let obstacle = budget.obstacle(usage) { return (obstacle, 0) }
        return (nil, max(1, min(Self.importChunkSize, budget.limits.stagedCopies - usage.copies)))
    }

    private func importChunk(
        _ remaining: ArraySlice<PendingImportItem>,
        force: Set<String>,
        pass: ImportPass,
        tracker: ImportProgressTracker,
        completion: @escaping @Sendable (ImportPass) -> Void
    ) {
        guard !remaining.isEmpty else {
            completion(pass)
            return
        }
        let next = nextChunk()
        if let obstacle = next.obstacle {
            var stopped = pass
            stopped.waiting += remaining.count
            stopped.waitReason = obstacle
            completion(stopped)
            return
        }
        let chunk = remaining.prefix(next.size)
        let rest = remaining.dropFirst(chunk.count)
        let group = DispatchGroup()
        let counter = PassCounter(pass)
        for item in chunk {
            group.enter()
            let wasQueued = UploadStatus.isQueued(engine.mediaStatus(localID: item.localId) ?? "")
            importItem(item, force: force.contains(item.localId)) { [budget, approvals] result in
                if result != .failed {
                    counter.update {
                        $0.queued += 1
                        if !wasQueued { $0.newlyQueued += 1 }
                    }
                    tracker.recordQueued()
                }
                if result == .queued {
                    counter.update { $0.completed += 1 }
                } else if result == .failed {
                    // A failed companion keeps the approval, so later passes
                    // still retry it.
                    if !budget.failureIsTransient {
                        // Back to awaiting a decision.
                        approvals.remove(item.localId)
                    } else if approvals.ids.contains(item.localId) {
                        counter.update {
                            $0.waiting += 1
                            $0.waitReason = budget.isLowOnSpace ? .lowSpace : .mobileData
                        }
                    }
                }
                tracker.recordCompleted()
                group.leave()
            }
        }
        group.notify(queue: queue) {
            self.importChunk(rest, force: force, pass: counter.value, tracker: tracker, completion: completion)
        }
    }

    /// Imports one asset: stages and queues the still unless the engine
    /// already has it, then its Live Photo motion track, if any. The
    /// pending row is forgotten only once both are queued (or there is no
    /// motion track), so a failed video copy -- or a process killed
    /// between the two -- leaves the row for a later pass, which skips the
    /// already-queued still and retries just the video. [done] gets what is
    /// in the upload queue afterwards, newly or already (a gallery re-tap
    /// of a queued asset is not a failure). A FAILED upload is staged and
    /// enqueued again, which is what resets it for a retry.
    private func importItem(_ item: PendingImportItem, force: Bool = false, done: @escaping @Sendable (AssetImportResult) -> Void) {
        // An unreadable status is treated as not queued: enqueueing again
        // is safe, the core dedups by content.
        if !force, UploadStatus.isQueued(engine.mediaStatus(localID: item.localId) ?? "") {
            importPairedVideo(of: item, force: force, done: done)
            return
        }
        stager.stage(localIdentifier: item.localId, filename: item.filename) { [engine] path in
            guard let path = path else {
                NSLog("AppleCameraRollImportNotifier: staging failed for %@; left pending", item.localId)
                done(.failed)
                return
            }
            let queueId = engine.enqueueStagedMedia(
                localPath: path,
                filename: item.filename,
                capturedAtUnix: item.capturedAtUnix,
                localID: item.localId
            )
            guard queueId > 0 else {
                NSLog("AppleCameraRollImportNotifier: enqueue failed for %@; left pending", item.localId)
                done(.failed)
                return
            }
            self.discardIfDeduplicated(stagedPath: path)
            self.importPairedVideo(of: item, force: force, done: done)
        }
    }

    /// When the core already had these bytes under another path, no upload
    /// row references the copy this call just staged, so it would only take
    /// up space. Deletes that one file, and only on a definite answer: an
    /// unreadable status (nil) keeps it.
    private func discardIfDeduplicated(stagedPath: String) {
        guard engine.mediaStatus(localID: stagedPath) == "NOT_ENQUEUED" else { return }
        try? FileManager.default.removeItem(atPath: stagedPath)
    }

    /// Imports one camera-roll asset and reports how far it got (the
    /// backfill counts failures; `importAssets` only counts stills).
    func importAsset(_ item: PendingImportItem) async -> AssetImportResult {
        await withCheckedContinuation { continuation in
            queue.async {
                self.importItem(item) { result in
                    // A queued asset's pending row is forgotten.
                    if result == .queued { Self.postPendingImportsChanged() }
                    continuation.resume(returning: result)
                }
            }
        }
    }

    /// Imports camera-roll assets picked in the gallery, through the same
    /// stage-then-queue path as the import notification (never a "ph://"
    /// path the engine can't read). Every pick is persisted as an approved
    /// pending import first, so what the budget does not allow yet, or a
    /// killed process leaves, is imported later. `queued` counts what is in
    /// the upload queue afterwards, newly or already (a FAILED upload counts
    /// once it has been re-queued). `forceReupload` names the assets (by
    /// local ID) whose completed rows are re-staged and re-queued; others are
    /// untouched. `progress` is called once per item as it completes (queued
    /// or failed). `onFirstQueued` is called once after the first item is
    /// queued.
    public func importAssets(
        _ items: [PendingImportItem],
        forceReupload: Set<String> = [],
        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil,
        onFirstQueued: (@Sendable () -> Void)? = nil
    ) async -> ImportOutcome {
        await withCheckedContinuation { continuation in
            queue.async {
                var saved = Set<String>()
                for item in items {
                    // Picking a skipped asset takes the skip back.
                    if self.engine.isImportSuppressed(localID: item.localId) {
                        self.engine.deletePendingImport(localID: item.localId)
                    }
                    if self.engine.stagePendingImport(item) == .staged {
                        saved.insert(item.localId)
                        self.approvals.approve(
                            [item.localId], forced: forceReupload.intersection([item.localId])
                        )
                    }
                }
                let persisted = saved
                self.importItems(
                    items,
                    force: forceReupload,
                    progress: progress,
                    onFirstQueued: onFirstQueued
                ) { pass in
                    Self.postPendingImportsChanged()
                    // Only what was saved will be imported later.
                    let waiting = min(pass.waiting, self.approvals.ids.intersection(persisted).count)
                    continuation.resume(returning: ImportOutcome(
                        queued: pass.queued, waiting: waiting,
                        waitReason: waiting > 0 ? pass.waitReason : nil
                    ))
                }
            }
        }
    }
}

extension AppleCameraRollImportNotifier {
    /// The local ID of a Live Photo's motion track: the still's ID plus
    /// "/pairedVideo" (what removal handling looks up, too).
    public static func pairedVideoLocalID(stillLocalID: String) -> String {
        stillLocalID + AssetResourcePlan.pairedVideoSuffix
    }

    /// The local ID of a RAW+JPEG asset's second still: the primary's ID
    /// plus "/alternatePhoto" (what reclaim and removal handling look up).
    public static func alternatePhotoLocalID(stillLocalID: String) -> String {
        stillLocalID + AssetResourcePlan.alternatePhotoSuffix
    }

    /// The local ID of an asset's edited rendition: the original's ID
    /// plus "/edit" (what reclaim and removal handling look up).
    public static func editLocalID(stillLocalID: String) -> String {
        stillLocalID + AssetResourcePlan.editSuffix
    }

    /// Queues a Live Photo's motion track once its still is queued, then
    /// continues to `importAlternatePhoto` so the pending row is forgotten
    /// only once all companion resources are queued (or absent). Runs for
    /// every import path (auto-import, Import now, Later, the gallery).
    fileprivate func importPairedVideo(
        of item: PendingImportItem,
        force: Bool = false,
        done: @escaping @Sendable (AssetImportResult) -> Void
    ) {
        let videoID = Self.pairedVideoLocalID(stillLocalID: item.localId)
        if !force, UploadStatus.isQueued(engine.mediaStatus(localID: videoID) ?? "") {
            importAlternatePhoto(of: item, force: force, pairedVideoFailed: false, done: done)
            return
        }
        stager.stagePairedVideo(localIdentifier: item.localId) { [engine, linkPairedVideo] result in
            switch result {
            case .none:
                self.importAlternatePhoto(of: item, force: force, pairedVideoFailed: false, done: done)
            case .failed:
                NSLog("AppleCameraRollImportNotifier: staging the motion track of %@ failed; left pending", item.localId)
                self.importAlternatePhoto(of: item, force: force, pairedVideoFailed: true, done: done)
            case .staged(let staged):
                let queueId = engine.enqueueStagedMedia(
                    localPath: staged.path,
                    filename: staged.filename,
                    capturedAtUnix: item.capturedAtUnix,
                    localID: videoID
                )
                guard queueId > 0 else {
                    NSLog("AppleCameraRollImportNotifier: enqueue of the motion track of %@ failed; left pending", item.localId)
                    self.importAlternatePhoto(of: item, force: force, pairedVideoFailed: true, done: done)
                    return
                }
                self.discardIfDeduplicated(stagedPath: staged.path)
                linkPairedVideo(item.localId, videoID, item.filename, staged.filename)
                self.importAlternatePhoto(of: item, force: force, pairedVideoFailed: false, done: done)
            }
        }
    }

    /// Queues a RAW+JPEG asset's second still once the primary still is
    /// queued, links RAW -> JPEG/HEIC, and then continues to `importEdit`
    /// so the pending row is forgotten only when every companion resource
    /// succeeded (or was absent).
    private func importAlternatePhoto(
        of item: PendingImportItem,
        force: Bool = false,
        pairedVideoFailed: Bool,
        done: @escaping @Sendable (AssetImportResult) -> Void
    ) {
        let altID = Self.alternatePhotoLocalID(stillLocalID: item.localId)
        if !force, UploadStatus.isQueued(engine.mediaStatus(localID: altID) ?? "") {
            importEdit(of: item, force: force, companionFailed: pairedVideoFailed, done: done)
            return
        }
        stager.stageAlternatePhoto(localIdentifier: item.localId) { [engine, linkAlternatePhoto] result in
            switch result {
            case .none:
                self.importEdit(of: item, force: force, companionFailed: pairedVideoFailed, done: done)
            case .failed:
                NSLog("AppleCameraRollImportNotifier: staging the second still of %@ failed; left pending", item.localId)
                self.importEdit(of: item, force: force, companionFailed: true, done: done)
            case .staged(let staged):
                let queueId = engine.enqueueStagedMedia(
                    localPath: staged.path,
                    filename: staged.filename,
                    capturedAtUnix: item.capturedAtUnix,
                    localID: altID
                )
                guard queueId > 0 else {
                    NSLog("AppleCameraRollImportNotifier: enqueue of the second still of %@ failed; left pending", item.localId)
                    self.importEdit(of: item, force: force, companionFailed: true, done: done)
                    return
                }
                self.discardIfDeduplicated(stagedPath: staged.path)
                if staged.shouldLinkAsProRawPair {
                    let parentID = staged.alternateIsRaw ? altID : item.localId
                    let childID = staged.alternateIsRaw ? item.localId : altID
                    let parentName = staged.alternateIsRaw ? staged.filename : item.filename
                    let childName = staged.alternateIsRaw ? item.filename : staged.filename
                    linkAlternatePhoto(parentID, childID, parentName, childName)
                }
                self.importEdit(of: item, force: force, companionFailed: pairedVideoFailed, done: done)
            }
        }
    }

    /// Queues an asset's edited rendition once the original is queued,
    /// links original -> edit, and forgets the pending row only when every
    /// companion resource succeeded (or was absent).
    private func importEdit(
        of item: PendingImportItem,
        force: Bool = false,
        companionFailed: Bool,
        done: @escaping @Sendable (AssetImportResult) -> Void
    ) {
        let finish: @Sendable (Bool) -> Void = { [engine, approvals] editFailed in
            if companionFailed || editFailed {
                done(.companionFailed)
            } else {
                engine.deletePendingImport(localID: item.localId)
                approvals.remove(item.localId)
                done(.queued)
            }
        }
        let editID = Self.editLocalID(stillLocalID: item.localId)
        if !force, UploadStatus.isQueued(engine.mediaStatus(localID: editID) ?? "") {
            linkEdit(item.localId, editID, item.filename, "")
            finish(false)
            return
        }
        stager.stageEdit(localIdentifier: item.localId, originalFilename: item.filename) { [engine, linkEdit] result in
            switch result {
            case .none:
                finish(false)
            case .failed:
                NSLog("AppleCameraRollImportNotifier: staging the edited rendition of %@ failed; left pending", item.localId)
                finish(true)
            case .staged(let staged):
                let queueId = engine.enqueueStagedMedia(
                    localPath: staged.path,
                    filename: staged.filename,
                    capturedAtUnix: item.capturedAtUnix,
                    localID: editID
                )
                guard queueId > 0 else {
                    NSLog("AppleCameraRollImportNotifier: enqueue of the edited rendition of %@ failed; left pending", item.localId)
                    finish(true)
                    return
                }
                self.discardIfDeduplicated(stagedPath: staged.path)
                linkEdit(item.localId, editID, item.filename, staged.filename)
                finish(false)
            }
        }
    }
}

/// What importing one asset left in the upload queue.
enum AssetImportResult: Equatable, Sendable {
    /// The still and, for a Live Photo or RAW+JPEG, its companion resource.
    case queued
    /// The still only (a companion resource—motion track or second still—failed).
    case companionFailed
    /// Nothing.
    case failed
}

private final class ImportProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int
    private let progress: (@Sendable (_ done: Int, _ total: Int) -> Void)?
    private let onFirstQueued: (@Sendable () -> Void)?
    private var completed = 0
    private var notifiedFirstQueued = false

    init(
        total: Int,
        progress: (@Sendable (_ done: Int, _ total: Int) -> Void)?,
        onFirstQueued: (@Sendable () -> Void)?
    ) {
        self.total = total
        self.progress = progress
        self.onFirstQueued = onFirstQueued
    }

    func recordQueued() {
        let shouldNotify: Bool
        lock.lock()
        if !notifiedFirstQueued {
            notifiedFirstQueued = true
            shouldNotify = true
        } else {
            shouldNotify = false
        }
        lock.unlock()
        if shouldNotify {
            onFirstQueued?()
        }
    }

    func recordCompleted() {
        lock.lock()
        completed += 1
        let done = completed
        lock.unlock()
        progress?(done, total)
    }
}

/// What one import pass did.
private struct ImportPass: Sendable {
    /// In the upload queue afterwards, newly or already.
    var queued = 0
    /// Of those, the ones that were not queued before.
    var newlyQueued = 0
    /// Fully queued, so gone from pending_import.
    var completed = 0
    /// Not copied; kept for later.
    var waiting = 0
    var waitReason: BackfillWaitReason?
}

private final class PassCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var pass: ImportPass

    init(_ pass: ImportPass) {
        self.pass = pass
    }

    func update(_ change: (inout ImportPass) -> Void) {
        lock.withLock { change(&pass) }
    }

    var value: ImportPass {
        lock.withLock { pass }
    }
}
