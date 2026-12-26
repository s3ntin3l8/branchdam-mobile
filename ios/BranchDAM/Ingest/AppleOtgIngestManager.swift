import Foundation
import Combine
import os
import UIKit

public struct AppleOtgIngestProgress: Equatable, Sendable {
    public let currentFileIndex: Int
    public let totalFiles: Int
    public let currentFileName: String
    public let bytesProcessed: Int64
    public let totalBytes: Int64

    public init(
        currentFileIndex: Int,
        totalFiles: Int,
        currentFileName: String,
        bytesProcessed: Int64,
        totalBytes: Int64
    ) {
        self.currentFileIndex = currentFileIndex
        self.totalFiles = totalFiles
        self.currentFileName = currentFileName
        self.bytesProcessed = bytesProcessed
        self.totalBytes = totalBytes
    }

    public var percentage: Double {
        guard totalBytes > 0 else { return 0.0 }
        return min(max(Double(bytesProcessed) / Double(totalBytes), 0.0), 1.0)
    }
}

/// One file skipped during an OTG import, with the reason shown to the user.
public struct AppleOtgFileFailure: Equatable, Sendable {
    public let fileName: String
    public let relativePath: String
    public let message: String

    public init(fileName: String, relativePath: String, message: String) {
        self.fileName = fileName
        self.relativePath = relativePath
        self.message = message
    }
}

public enum AppleOtgState: Equatable, Sendable {
    case idle
    case scanning(label: String)
    case awaitingConfirmation(scanResult: AppleOtgScanResult)
    case ingesting(progress: AppleOtgIngestProgress)
    case completed(
        importedCount: Int,
        totalBytes: Int64,
        failures: [AppleOtgFileFailure],
        otherFiles: AppleOtgOtherFiles
    )
    /// An earlier import that never finished: the app was ended mid-copy.
    case interrupted(importedCount: Int, totalFiles: Int, failedCount: Int)
    case error(message: String)
}

/// What survives of a running import: enough to tell the user how far it
/// got if it never finishes.
public struct AppleOtgImportSession: Codable, Equatable, Sendable {
    public var total: Int
    public var done: Int
    public var failed: Int

    public init(total: Int, done: Int = 0, failed: Int = 0) {
        self.total = total
        self.done = done
        self.failed = failed
    }
}

/// Persistence for the import in progress. A session still stored when the
/// manager is created was interrupted. Called from the OTG queue and the
/// main actor.
public protocol AppleOtgSessionStore: Sendable {
    func load() -> AppleOtgImportSession?
    func save(_ session: AppleOtgImportSession)
    func clear()
}

public struct DefaultsOtgSessionStore: AppleOtgSessionStore, @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> AppleOtgImportSession? {
        guard let data = defaults.data(forKey: BranchDamKeys.otgImportSession.rawValue) else { return nil }
        return try? JSONDecoder().decode(AppleOtgImportSession.self, from: data)
    }

    public func save(_ session: AppleOtgImportSession) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        defaults.set(data, forKey: BranchDamKeys.otgImportSession.rawValue)
    }

    public func clear() {
        defaults.removeObject(forKey: BranchDamKeys.otgImportSession.rawValue)
    }
}

/// The `UIApplication` background task an import holds while it copies.
public struct AppleOtgBackgroundTask: Sendable {
    public var begin: @MainActor @Sendable (_ expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    public var end: @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void

    public init(
        begin: @escaping @MainActor @Sendable (_ expirationHandler: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier,
        end: @escaping @MainActor @Sendable (UIBackgroundTaskIdentifier) -> Void
    ) {
        self.begin = begin
        self.end = end
    }

    public static let application = AppleOtgBackgroundTask(
        begin: { expirationHandler in
            UIApplication.shared.beginBackgroundTask(
                withName: "com.branchdam.mobile.otg-import",
                expirationHandler: { MainActor.assumeIsolated { expirationHandler() } }
            )
        },
        end: { UIApplication.shared.endBackgroundTask($0) }
    )
}

/// The engine calls an OTG import makes. Production goes through
/// `BranchDamCoreBridge`; tests inject a fake to force hash mismatches
/// and enqueue refusals without the Go framework.
public protocol AppleOtgIngestEngine: Sendable {
    /// BLAKE3-256 hex of the file, or "" when the engine cannot hash it.
    func computeHashes(localPath: String) -> String
    /// The BLAKE3 hash last recorded for `localID`, or "" if none.
    func lookupBlake3ForLocalID(localID: String) -> String
    /// Queue ID (> 0), or 0 when the engine refused the file.
    func enqueueMedia(localPath: String, filename: String, capturedAtUnix: Int64, localID: String) -> Int64
    /// Upload status by local path (see `getAllMediaStatuses`); empty when unknown.
    func mediaStatuses() -> [String: String]
}

public struct BridgeOtgIngestEngine: AppleOtgIngestEngine {
    public init() {}

    /// The app opens the engine at launch, but the pairing may have been
    /// stored or the engine closed since. Open it from the stored pairing on
    /// first use (a no-op once open). Callers run on the
    /// OTG manager's background queue, never on the main actor.
    private var bridge: BranchDamCoreBridge {
        let bridge = BranchDamCoreBridge.shared
        bridge.startEngineIfNeeded()
        return bridge
    }

    public func computeHashes(localPath: String) -> String {
        bridge.computeHashes(localPath: localPath)
    }

    public func lookupBlake3ForLocalID(localID: String) -> String {
        bridge.lookupBlake3ForLocalID(localID: localID)
    }

    public func enqueueMedia(localPath: String, filename: String, capturedAtUnix: Int64, localID: String) -> Int64 {
        bridge.enqueueMedia(
            localPath: localPath,
            filename: filename,
            capturedAtUnix: capturedAtUnix,
            localID: localID
        )
    }

    public func mediaStatuses() -> [String: String] {
        bridge.getAllMediaStatuses()
    }
}

/// Where OTG card copies wait for upload, and when they may go.
///
/// Each confirmed import stages into its own session directory under
/// Application Support/otg_staging. Application Support is never purged by
/// the system (unlike tmp and Caches), and the directory is excluded from
/// iCloud backup. A copy is deleted only once the engine reports its upload
/// COMPLETED (or OFFLOADED): until then it may be the only copy left once
/// the card has been reformatted.
public enum AppleOtgStaging {
    static let directoryName = "otg_staging"
    static let partSuffix = ".part"
    /// An interrupted copy (or an empty session directory) is abandoned after this long.
    static let partGrace: TimeInterval = 60 * 60
    /// A finished copy no upload row references is removed after this long.
    static let orphanGrace: TimeInterval = 7 * 24 * 60 * 60

    public static func defaultRoot() -> URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent(directoryName, isDirectory: true)
    }

    /// Creates a fresh session directory under `root` (and `root` itself,
    /// excluded from backup).
    public static func newSessionDirectory(in root: URL) throws -> URL {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var rootURL = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? rootURL.setResourceValues(values)
        let session = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        return session
    }

    /// Names of the session directories an import is still copying into.
    /// A sync runs during the copy and sweeps after each batch, and a staged
    /// file keeps the card's (old) mtime, so until its row exists it would
    /// look like an abandoned copy.
    private static let activeSessions = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])

    static func beginStaging(into session: URL) {
        let name = session.lastPathComponent
        activeSessions.withLock { $0[name, default: 0] += 1 }
    }

    static func endStaging(into session: URL) {
        let name = session.lastPathComponent
        activeSessions.withLock { counts in
            let left = (counts[name] ?? 0) - 1
            counts[name] = left > 0 ? left : nil
        }
    }

    /// The staged location for `relativePath` inside `session`, or nil when
    /// the path would escape it (absolute, empty, or `.`/`..` segments).
    public static func stagedURL(in session: URL, relativePath: String) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else { return nil }
        return session.appendingPathComponent(relativePath)
    }

    public enum Outcome: Equatable, Sendable {
        case staged(URL)
        case failed(String)
    }

    /// Copies one candidate into `session`, verifies it and enqueues it.
    /// Any failure deletes the partial or rejected copy and returns the
    /// reason; it never throws, so one bad file cannot stop the card.
    public static func stage(
        _ candidate: AppleOtgCandidate,
        in session: URL,
        engine: any AppleOtgIngestEngine
    ) -> Outcome {
        let fm = FileManager.default
        guard candidate.sizeBytes >= 0 else {
            return .failed(String(localized: "Skipped a file with invalid size metadata"))
        }
        guard let target = stagedURL(in: session, relativePath: candidate.relativePath) else {
            return .failed(String(localized: "Skipped a file with an unsafe path"))
        }
        let part = target.deletingLastPathComponent()
            .appendingPathComponent(target.lastPathComponent + partSuffix)

        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: part)
            try fm.copyItem(at: candidate.url, to: part)
            let handle = try FileHandle(forWritingTo: part)
            try handle.synchronize()
            try handle.close()

            let copied = (try fm.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.int64Value ?? -1
            guard copied == candidate.sizeBytes else {
                try? fm.removeItem(at: part)
                let got = AppleOtgCandidate.formatBytes(copied)
                let expected = AppleOtgCandidate.formatBytes(candidate.sizeBytes)
                return .failed(String(localized: "Copy incomplete; the card may be failing (got \(got), expected \(expected))"))
            }
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: part, to: target)
        } catch {
            try? fm.removeItem(at: part)
            try? fm.removeItem(at: target)
            return .failed(String(localized: "Copy failed: \(error.localizedDescription)"))
        }

        // Re-hash the staged bytes. A different hash for the same card file
        // (same path, size and mtime) means the card returned different
        // bytes than last time: refuse it rather than upload either copy.
        let fresh = engine.computeHashes(localPath: target.path)
        let prior = engine.lookupBlake3ForLocalID(localID: candidate.localID)
        if !prior.isEmpty && !fresh.isEmpty && fresh != prior {
            try? fm.removeItem(at: target)
            return .failed(String(localized: "BLAKE3 mismatch: the card returned different bytes for this file than on an earlier import. It may be failing."))
        }

        let id = engine.enqueueMedia(
            localPath: target.path,
            filename: candidate.fileName,
            capturedAtUnix: candidate.lastModifiedUnix,
            localID: candidate.localID
        )
        guard id > 0 else {
            try? fm.removeItem(at: target)
            return .failed(String(localized: "Could not add to the upload queue"))
        }
        return .staged(target)
    }

    /// Pure decision for `sweep`. `engineAnswered` is false when the status
    /// map came back empty, which is also what an unavailable engine
    /// returns: an unknown file is then kept.
    static func shouldDelete(
        fileName: String,
        status: String?,
        age: TimeInterval,
        engineAnswered: Bool
    ) -> Bool {
        if fileName.hasSuffix(partSuffix) { return age > partGrace }
        switch status {
        case "COMPLETED"?, "OFFLOADED"?:
            return true
        case nil, "NOT_ENQUEUED"?:
            return engineAnswered && age > orphanGrace
        default:
            // PENDING / IN_PROGRESS / FAILED: the upload still needs the bytes.
            return false
        }
    }

    /// The part of `path` after the staging directory, used to match a
    /// staged file to its queue row even when the app container path
    /// changed (it does across app updates) or differs by a /private prefix.
    static func stagingKey(_ path: String, directoryName: String = AppleOtgStaging.directoryName) -> String? {
        guard let range = path.range(of: "/\(directoryName)/") else { return nil }
        return String(path[range.upperBound...])
    }

    /// Sweeps the default staging root against the engine's current upload
    /// statuses. Called after every sync batch (`BackgroundSyncManager`),
    /// as Android does from its post-batch cleanup, so a copy goes as soon
    /// as its upload completes rather than at the next card scan. Safe to
    /// call from any thread; a no-op when nothing was ever staged.
    @discardableResult
    public static func sweepAfterSync(
        engine: any AppleOtgIngestEngine = BridgeOtgIngestEngine(),
        root: URL = defaultRoot()
    ) -> Int {
        guard FileManager.default.fileExists(atPath: root.path) else { return 0 }
        return sweep(root: root, statuses: engine.mediaStatuses())
    }

    /// Deletes the staged copies under `root` that `shouldDelete` allows,
    /// then old empty session directories. Returns the number of files removed.
    @discardableResult
    public static func sweep(root: URL, statuses: [String: String], now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey]
        ) else { return 0 }

        var byKey: [String: String] = [:]
        for (path, status) in statuses {
            if let key = stagingKey(path) { byKey[key] = status }
        }
        let engineAnswered = !statuses.isEmpty

        var removed = 0
        var directories: [URL] = []
        for case let url as URL in enumerator {
            let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .contentModificationDateKey])
            if values?.isDirectory == true {
                if activeSessions.withLock({ $0[url.lastPathComponent] != nil }) {
                    enumerator.skipDescendants()
                    continue
                }
                directories.append(url)
                continue
            }
            guard values?.isRegularFile == true else { continue }
            let age = now.timeIntervalSince(values?.contentModificationDate ?? now)
            let status = statuses[url.path] ?? stagingKey(url.path).flatMap { byKey[$0] }
            if shouldDelete(fileName: url.lastPathComponent, status: status, age: age, engineAnswered: engineAnswered),
               (try? fm.removeItem(at: url)) != nil {
                removed += 1
            }
        }
        // Deepest first. Deleting a child bumps its parent's mtime, so a
        // parent emptied in this pass goes on a later one.
        for dir in directories.sorted(by: { $0.path.count > $1.path.count }) {
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? now
            if now.timeIntervalSince(modified) > partGrace,
               let contents = try? fm.contentsOfDirectory(atPath: dir.path), contents.isEmpty {
                try? fm.removeItem(at: dir)
            }
        }
        return removed
    }
}

/// OTG card ingest orchestrator.
@MainActor
public class AppleOtgIngestManager: ObservableObject {
    public static let shared = AppleOtgIngestManager()

    @Published public var state: AppleOtgState = .idle

    /// Bumped by every scan, import, cancel and reset. A background run
    /// keeps going only while the generation it started with is current,
    /// so a cancelled run cannot be revived by the next one starting.
    private let runGeneration = OSAllocatedUnfairLock<Int>(initialState: 0)
    private let queue = DispatchQueue(label: "com.branchdam.mobile.otg", qos: .userInitiated)
    private let engine: any AppleOtgIngestEngine
    private let stagingRoot: URL
    private let sessionStore: any AppleOtgSessionStore
    private let backgroundTask: AppleOtgBackgroundTask
    private let triggerSync: @Sendable () -> Void
    /// Free space on the volume the card is staged to.
    private let freeSpace: @Sendable () -> Int64?
    /// The folder picked in Files, held open (security-scoped) from the
    /// scan until the import finishes or is dismissed.
    private var scopedCardURL: URL?
    /// Bumped whenever card access is taken or released, so a finishing
    /// run only releases the access it started with.
    private var cardAccessGeneration = 0

    public init(
        engine: any AppleOtgIngestEngine = BridgeOtgIngestEngine(),
        stagingRoot: URL = AppleOtgStaging.defaultRoot(),
        sessionStore: any AppleOtgSessionStore = DefaultsOtgSessionStore(),
        backgroundTask: AppleOtgBackgroundTask = .application,
        triggerSync: @escaping @Sendable () -> Void = {
            BackgroundSyncManager.shared.triggerImmediateSync()
        },
        freeSpace: (@Sendable () -> Int64?)? = nil
    ) {
        self.engine = engine
        self.stagingRoot = stagingRoot
        self.sessionStore = sessionStore
        self.backgroundTask = backgroundTask
        self.triggerSync = triggerSync
        self.freeSpace = freeSpace ?? { ImportBudget.availableCapacity(at: stagingRoot) }
        // A session on disk at creation outlived the process that ran it.
        if let session = sessionStore.load() {
            state = .interrupted(
                importedCount: session.done,
                totalFiles: session.total,
                failedCount: session.failed
            )
        }
    }

    /// Entry point for a card folder chosen in the Files picker (the
    /// card's root or its DCIM folder). Starts security-scoped access and
    /// scans it; an empty folder reports an error instead of closing.
    public func onCardFolderPicked(_ url: URL) {
        releaseCardAccess()
        if url.startAccessingSecurityScopedResource() {
            scopedCardURL = url
            cardAccessGeneration += 1
        }
        let volumeName = (try? url.resourceValues(forKeys: [.volumeNameKey]))?.volumeName
        let label = volumeName ?? url.lastPathComponent
        startScan(deviceLabel: label, directory: url, reportEmpty: true)
    }

    /// Reports a Files picker failure to the user.
    public func onCardFolderPickerFailed(_ message: String) {
        releaseCardAccess()
        state = .error(message: message)
    }

    public func onCardDetected(deviceLabel: String, directory: URL) {
        startScan(deviceLabel: deviceLabel, directory: directory, reportEmpty: false)
    }

    private func startScan(deviceLabel: String, directory: URL, reportEmpty: Bool) {
        let run = beginRun()
        state = .scanning(label: deviceLabel)
        sweepStaging()

        let runs = runGeneration
        queue.async { [weak self] in
            let result = AppleOtgCardScanner.scanDirectory(at: directory, deviceLabel: deviceLabel)
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                if runs.withLock({ $0 == run }) {
                    if !result.candidates.isEmpty {
                        self.state = .awaitingConfirmation(scanResult: result)
                    } else if reportEmpty {
                        self.releaseCardAccess()
                        let empty = String(localized: "No photos or videos were found in the selected folder. Choose the card's root or its DCIM folder.")
                        let message = [empty, result.otherFiles.notice].compactMap { $0 }.joined(separator: "\n\n")
                        self.state = .error(message: message)
                    } else {
                        self.state = .idle
                    }
                }
            }
        }
    }

    /// Copies, verifies and enqueues every candidate. A file that fails
    /// (copy error, size or hash mismatch, enqueue refusal) is skipped and
    /// listed in `.completed(failures:)`; the rest of the card still imports.
    ///
    /// A sync starts after the first queued file and again at the end. A
    /// background task is held while copying; if iOS ends the app before the
    /// copy finishes, the stored session is reported at the next start.
    public func confirmImport(
        scanResult: AppleOtgScanResult,
        stageDirectory: URL? = nil,
        onFileStaged: (@Sendable (URL, AppleOtgCandidate) -> Void)? = nil
    ) {
        let run = beginRun()
        let accessGeneration = cardAccessGeneration

        // The whole card has to fit above the free-space floor. Unknown free
        // space counts as too little.
        let free = freeSpace() ?? 0
        if free - BackfillLimits.minFreeBytes < scanResult.totalSizeBytes {
            releaseCardAccess()
            let needed = AppleOtgCandidate.formatBytes(scanResult.totalSizeBytes)
            let available = AppleOtgCandidate.formatBytes(free)
            let reserve = AppleOtgCandidate.formatBytes(BackfillLimits.minFreeBytes)
            state = .error(message: String(localized: "Not enough free space to import this card. It holds \(needed), this iPhone has \(available) free, and \(reserve) must stay free."))
            return
        }

        let destinationDir: URL
        do {
            if let stageDirectory {
                try FileManager.default.createDirectory(at: stageDirectory, withIntermediateDirectories: true)
                destinationDir = stageDirectory
            } else {
                destinationDir = try AppleOtgStaging.newSessionDirectory(in: stagingRoot)
            }
        } catch {
            releaseCardAccess()
            state = .error(message: String(localized: "Could not prepare storage for the import: \(error.localizedDescription)"))
            return
        }
        // Right away, so a concurrent sweep skips the directory.
        AppleOtgStaging.beginStaging(into: destinationDir)

        let candidates = scanResult.candidates
        let totalBytes = scanResult.totalSizeBytes
        let otherFiles = scanResult.otherFiles
        let engine = self.engine
        let runs = runGeneration
        let store = sessionStore
        let triggerSync = self.triggerSync

        let session = AppleOtgImportSession(total: candidates.count)
        store.save(session)

        let endTask = backgroundTask.end
        let bgTracker = ForegroundBackgroundTaskTracker(endTask: { taskID in
            // Every caller of endOnce is on the main thread.
            MainActor.assumeIsolated { endTask(taskID) }
        })
        // On expiry only the task ends: the copy resumes if the app does,
        // and the stored session covers the case where it is ended instead.
        bgTracker.setTaskID(backgroundTask.begin { bgTracker.endOnce() })

        queue.async { [weak self, session] in
            var session = session
            var bytesProcessed: Int64 = 0
            var importedBytes: Int64 = 0
            var importedCount = 0
            var failures: [AppleOtgFileFailure] = []

            for (index, candidate) in candidates.enumerated() {
                if !runs.withLock({ $0 == run }) { break }

                let currentBytes = bytesProcessed
                DispatchQueue.main.async { [weak self] in
                    self?.state = .ingesting(
                        progress: AppleOtgIngestProgress(
                            currentFileIndex: index + 1,
                            totalFiles: candidates.count,
                            currentFileName: candidate.fileName,
                            bytesProcessed: currentBytes,
                            totalBytes: totalBytes
                        )
                    )
                }

                let outcome = AppleOtgStaging.stage(candidate, in: destinationDir, engine: engine)
                bytesProcessed += max(candidate.sizeBytes, 0)
                switch outcome {
                case .staged(let url):
                    importedBytes += candidate.sizeBytes
                    importedCount += 1
                    if importedCount == 1 {
                        DispatchQueue.main.async { triggerSync() }
                    }
                    onFileStaged?(url, candidate)
                case .failed(let message):
                    failures.append(AppleOtgFileFailure(
                        fileName: candidate.fileName,
                        relativePath: candidate.relativePath,
                        message: message
                    ))
                }

                session.done = importedCount
                session.failed = failures.count
                // Under the generation lock, so a cancel cannot clear the
                // store and then have this run write it back.
                runs.withLock { [session] current in
                    if current == run { store.save(session) }
                }
            }

            runs.withLock { current in
                if current == run { store.clear() }
            }
            AppleOtgStaging.endStaging(into: destinationDir)

            let finalBytes = importedBytes
            let finalImportedCount = importedCount
            let finalFailures = failures
            DispatchQueue.main.async { [weak self] in
                if let self {
                    if self.cardAccessGeneration == accessGeneration {
                        self.releaseCardAccess()
                    }
                    // A cancelled run already set .idle; a newer run owns the
                    // state now, so a superseded run leaves it alone.
                    if runs.withLock({ $0 == run }) {
                        self.state = .completed(
                            importedCount: finalImportedCount,
                            totalBytes: finalBytes,
                            failures: finalFailures,
                            otherFiles: otherFiles
                        )
                    }
                }
                // After the state is published. Also for a cancelled run or
                // a released manager: what it queued still has to upload.
                if finalImportedCount > 0 { triggerSync() }
                bgTracker.endOnce()
            }
        }
    }

    public func cancelImport() {
        _ = beginRun()
        sessionStore.clear()
        releaseCardAccess()
        state = .idle
    }

    /// Dismisses a result, including a reported interruption.
    public func reset() {
        _ = beginRun()
        sessionStore.clear()
        releaseCardAccess()
        state = .idle
    }

    private func beginRun() -> Int {
        runGeneration.withLock { generation in
            generation += 1
            return generation
        }
    }

    /// Removes staged copies whose upload has completed (see
    /// `AppleOtgStaging.sweep`). Runs off the main actor.
    public func sweepStaging() {
        let engine = self.engine
        let root = stagingRoot
        queue.async {
            AppleOtgStaging.sweep(root: root, statuses: engine.mediaStatuses())
        }
    }

    private func releaseCardAccess() {
        guard let url = scopedCardURL else { return }
        url.stopAccessingSecurityScopedResource()
        scopedCardURL = nil
        cardAccessGeneration += 1
    }
}
