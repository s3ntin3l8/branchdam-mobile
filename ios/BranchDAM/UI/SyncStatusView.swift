import Combine
import os
import SwiftUI
import UserNotifications

extension Notification.Name {
    static let branchdamSwitchToSettings = Notification.Name("com.branchdam.mobile.switchToSettings")
    /// Requests that `ContentView` switch to the Sync tab.
    /// Any sync-progress or error notification that iOS posts later should
    /// use this same notification (and `AppNavigationRequest.shared`) so
    /// cold-launch and foreground taps share one path.
    static let branchdamSwitchToSync = Notification.Name("com.branchdam.mobile.switchToSync")
}

@MainActor
final class SyncStatusViewModel: ObservableObject {
    @Published var isEngineReady = false
    @Published var isSyncing = false
    @Published var lastSyncTime: Date? = nil
    @Published var syncResultMessage: String? = nil
    @Published var pendingCount: Int64 = 0
    @Published var failedCount: Int64 = 0
    @Published var activeProgress: ActiveUploadProgress? = nil
    @Published var connectionDiagnosticError: String? = nil
    @Published var isTestingConnection = false
    @Published var needsRepair = false
    @Published var accountDisabled = false
    @Published var serverStorage = ServerSpaceStatus.unknown
    /// The server's minimum app version while this app is older, else "".
    @Published var requiredClientVersion = ""
    /// Edits `PhotoKitObserver` could not record yet and will retry.
    @Published var retryingEditCount = 0
    /// Assets awaiting an import decision; none while auto-import is on.
    @Published var pendingImports: [PendingImportItem] = []
    /// Asked for by the user, not copied yet.
    @Published var waitingImportCount = 0
    @Published var isApplyingImportAction = false
    /// The last Import or Skip tap changed nothing.
    @Published var importActionFailed = false
    /// Notifications are denied and auto-import is off, so new photos are
    /// not announced.
    @Published var showsNotificationsDeniedHint = false

    struct ProgressPollSnapshot: Sendable {
        let progress: ActiveUploadProgress?
        let pending: Int64
        let storage: ServerSpaceStatus
    }

    private static let lastSyncTimeKey = BranchDamKeys.lastSyncTime.rawValue
    private let defaults: UserDefaults
    private let readRequiredClientVersion: () async -> String
    private let countFailedUploads: @Sendable () async -> Int64?
    private let pollingTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    private let pollProgress: @Sendable () -> ProgressPollSnapshot
    private let pollIntervalNanoseconds: UInt64
    private var isCancelled = false
    private var handshakeObserver: AnyCancellable? = nil
    private let importer: AppleCameraRollImportNotifier
    private let notificationsDenied: @Sendable () async -> Bool
    /// Serial, so an older read never lands after a newer one.
    private let pendingImportsQueue = DispatchQueue(label: "com.branchdam.mobile.pendingImports", qos: .userInitiated)

    init(
        defaults: UserDefaults = .standard,
        notificationCenter: NotificationCenter = .default,
        readRequiredClientVersion: @escaping () async -> String = {
            await BranchDamCoreBridge.shared.requiredClientVersionAsync()
        },
        countFailedUploads: @escaping @Sendable () async -> Int64? = {
            await BranchDamCoreBridge.shared.countFailedUploadsAsync()
        },
        importer: AppleCameraRollImportNotifier = .shared,
        // A closure, not the method reference: Xcode 16.4 rejects the
        // reference as non-Sendable.
        notificationsDenied: @escaping @Sendable () async -> Bool = {
            await SyncStatusViewModel.systemNotificationsDenied()
        },
        pollProgress: @escaping @Sendable () -> ProgressPollSnapshot = {
            ProgressPollSnapshot(
                progress: BranchDamCoreBridge.shared.getActiveUploadProgress(),
                pending: BranchDamCoreBridge.shared.countPendingUploads() ?? 0,
                storage: BranchDamCoreBridge.shared.serverStorage()
            )
        },
        pollIntervalNanoseconds: UInt64 = 500_000_000
    ) {
        self.defaults = defaults
        self.readRequiredClientVersion = readRequiredClientVersion
        self.countFailedUploads = countFailedUploads
        self.importer = importer
        self.notificationsDenied = notificationsDenied
        self.pollProgress = pollProgress
        self.pollIntervalNanoseconds = pollIntervalNanoseconds
        // Handshakes also happen in syncs this screen did not start (card
        // import, background task), and `onAppear` does not fire again when
        // the app returns to the foreground.
        handshakeObserver = notificationCenter.publisher(for: .branchdamSyncBatchFinished)
            .merge(with: notificationCenter.publisher(for: UIApplication.willEnterForegroundNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in await self?.reloadRequiredClientVersion() }
            }
        refresh()
    }

    deinit {
        pollingTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    /// Exposed for tests to observe polling task termination on deallocation.
    var currentPollingTask: Task<Void, Never>? {
        pollingTask.withLock { $0 }
    }

    /// The reader answers "" while the engine is closed.
    private func reloadRequiredClientVersion() async {
        requiredClientVersion = await readRequiredClientVersion()
    }

    nonisolated static func systemNotificationsDenied() async -> Bool {
        await withCheckedContinuation { continuation in
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus == .denied)
            }
        }
    }

    private var autoImportEnabled: Bool {
        defaults.bool(forKey: BranchDamKeys.autoImportCameraRoll.rawValue)
    }

    func refreshPendingImports() {
        Task { await reloadPendingImports() }
    }

    /// Reads the assets awaiting a decision and whether the user can be
    /// told about new ones.
    func reloadPendingImports() async {
        let denied = await notificationsDenied()
        showsNotificationsDeniedHint = denied && !autoImportEnabled
        let rows: [PendingImportItem]? = await withCheckedContinuation { continuation in
            pendingImportsQueue.async { [importer] in
                continuation.resume(returning: importer.listPendingAssets())
            }
        }
        waitingImportCount = await withCheckedContinuation { continuation in
            pendingImportsQueue.async { [importer] in
                continuation.resume(returning: importer.waitingImportCount())
            }
        }
        if autoImportEnabled {
            pendingImports = []
        } else if let rows {
            // Unreadable is not "nothing pending": keep what is shown.
            pendingImports = rows
            importActionFailed = false
        }
    }

    /// Imports or skips the assets on screen when the user tapped, and no
    /// others.
    func applyImportAction(_ action: AppleCameraRollImportNotifier.Action) async {
        let shown = Set(pendingImports.map(\.localId))
        guard !shown.isEmpty, !isApplyingImportAction else { return }
        isApplyingImportAction = true
        importActionFailed = false
        let applied = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            importer.handleAction(action, shownIDs: shown) { ok in
                continuation.resume(returning: ok)
            }
        }
        await reloadPendingImports()
        importActionFailed = !applied
        isApplyingImportAction = false
        await reloadQueueMetrics()
    }

    func refresh() {
        isEngineReady = BranchDamCoreBridge.shared.isInitialized
        reloadLastSyncTime()
        retryingEditCount = CameraRollCursorStore(defaults: defaults).updateRetryCount
        accountDisabled = defaults.double(forKey: BranchDamKeys.syncAccountDisabledAt.rawValue) > 0
        // Re-pairing can't help a disabled account.
        needsRepair = !accountDisabled && defaults.double(forKey: BranchDamKeys.syncAuthFailedAt.rawValue) > 0
        refreshQueueMetrics()
        refreshPendingImports()
    }

    /// Reads the time `BackgroundSyncManager` recorded for the last
    /// successful sync.
    private func reloadLastSyncTime() {
        let ts = defaults.double(forKey: Self.lastSyncTimeKey)
        lastSyncTime = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
    }

    /// Refreshes the queue counters without blocking the main actor.
    func refreshQueueMetrics() {
        Task { await reloadQueueMetrics() }
    }

    /// Reads the queue counters from the engine on a background thread.
    /// The bridge calls block on the engine, so they are awaited rather
    /// than called from the main actor.
    func reloadQueueMetrics() async {
        guard isEngineReady else {
            pendingCount = 0
            failedCount = 0
            serverStorage = .unknown
            requiredClientVersion = ""
            return
        }
        await reloadRequiredClientVersion()
        serverStorage = await BranchDamCoreBridge.shared.serverStorageAsync()
        let pending = await BranchDamCoreBridge.shared.countPendingUploadsAsync() ?? 0
        let failed = await countFailedUploads() ?? 0
        pendingCount = pending
        failedCount = failed
    }

    func triggerSync() {
        guard !isSyncing else { return }
        let syncManager = BackgroundSyncManager.shared
        guard syncManager.shouldAllowImmediateSync(isOnCellular: syncManager.isOnCellular) else {
            syncResultMessage = String(localized: "On mobile data. Turn on Sync on Mobile Data in Settings to sync now.")
            return
        }
        isSyncing = true
        isCancelled = false
        syncResultMessage = nil
        startProgressPolling()

        // "Sync Now" is the manual retry: like Android, it lifts the
        // server-full pause (and resets failed uploads) before syncing.
        Task { @MainActor [weak self] in
            _ = await BranchDamCoreBridge.shared.resetFailedUploadsAsync()
            guard let self = self, !self.isCancelled else { return }
            self.startImmediateSync()
        }
    }

    private func startImmediateSync() {
        BackgroundSyncManager.shared.triggerImmediateSync { [weak self] success in
            guard let self = self else { return }
            Task { @MainActor in
                guard !self.isCancelled else { return }
                self.stopProgressPolling()
                self.reloadLastSyncTime()
                self.accountDisabled = self.defaults.double(forKey: BranchDamKeys.syncAccountDisabledAt.rawValue) > 0
                self.needsRepair = !self.accountDisabled
                    && self.defaults.double(forKey: BranchDamKeys.syncAuthFailedAt.rawValue) > 0
                self.isSyncing = false
                self.activeProgress = nil

                await self.reloadQueueMetrics()
                guard !self.isCancelled, !self.isSyncing else { return }
                if success {
                    self.syncResultMessage = String(localized: "Sync completed")
                } else if self.needsRepair || self.accountDisabled {
                    self.syncResultMessage = nil
                } else if self.pendingCount > 0 {
                    self.syncResultMessage = String(localized: "Sync attempt failed (check connection or server)")
                } else {
                    self.syncResultMessage = String(localized: "Sync batch completed (no items uploaded)")
                }
            }
        }
    }

    func cancelSync() {
        isCancelled = true
        BackgroundSyncManager.shared.cancelSync()
        stopProgressPolling()
        isSyncing = false
        activeProgress = nil
        syncResultMessage = String(localized: "Sync cancelled by user")
        refreshQueueMetrics()
    }

    func retryFailedUploads() {
        Task {
            let resetCount = await BranchDamCoreBridge.shared.resetFailedUploadsAsync() ?? 0
            syncResultMessage = String(localized: "Reset \(Int(resetCount)) failed uploads to pending")
            await reloadQueueMetrics()
            // A backfill parked behind failed copies resumes, and drains.
            if resetCount > 0 {
                BackgroundSyncManager.shared.wakeBackfill()
            }
        }
    }

    func runConnectionDiagnostic() {
        isTestingConnection = true
        connectionDiagnosticError = nil
        Task {
            // Read the engine's URL before awaiting: the check probes the
            // engine open now, and a Save and Connect that re-opens it on
            // another server while the check runs must not get that other
            // URL confirmed by this result. It differs from the stored URL
            // after an unsaved edit of the field.
            let testedServerUrl = BranchDamCoreBridge.shared.configuredBaseURL
            let err = await BranchDamCoreBridge.shared.testConnectionDetailedAsync()
            connectionDiagnosticError = err
            applyConnectionDiagnostic(err)
            // The check is a handshake, which is where the core learns it.
            await reloadRequiredClientVersion()
            // The probe runs later on the bridge's queue, so a re-open can
            // still land between this read and the handshake: confirm only
            // while the engine is still on the URL that was captured.
            if err == nil,
               BranchDamCoreBridge.shared.configuredBaseURL == testedServerUrl {
                PairingStatus.confirmPairing(
                    defaults: defaults,
                    testedServerUrl: testedServerUrl
                )
            }
            isTestingConnection = false
        }
    }

    /// A check the server answered with ACCOUNT_DISABLED shows the banner;
    /// one it accepted clears it. Other errors say nothing about the account.
    func applyConnectionDiagnostic(_ error: String?) {
        guard let error else {
            defaults.removeObject(forKey: BranchDamKeys.syncAccountDisabledAt.rawValue)
            accountDisabled = false
            return
        }
        if coreErrorCode(error) == CoreErrorCodes.accountDisabled {
            // Persisted as a sync records it, so it survives `refresh()`.
            defaults.set(Date().timeIntervalSince1970, forKey: BranchDamKeys.syncAccountDisabledAt.rawValue)
            defaults.removeObject(forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
            accountDisabled = true
            needsRepair = false
        }
    }

    /// "Server: 1.2 TB free", or nil while the server's free space is
    /// unknown (an older server, or no handshake yet).
    nonisolated static func serverFreeSpaceLabel(_ storage: ServerSpaceStatus) -> String? {
        guard storage.known else { return nil }
        let free = ByteCountFormatter.string(fromByteCount: max(storage.freeBytes, 0), countStyle: .binary)
        return String(localized: "Server: \(free) free")
    }

    /// Whether the "Server storage full: uploads paused" banner shows.
    nonisolated static func showsServerFullBanner(_ storage: ServerSpaceStatus) -> Bool {
        storage.paused
    }

    /// The "Update required" banner's text, or nil when no banner shows.
    nonisolated static func updateRequiredMessage(_ requiredVersion: String) -> String? {
        guard !requiredVersion.isEmpty else { return nil }
        return String(localized: "Update required: server needs v\(requiredVersion)")
    }

    /// "Item N of M" for the active upload. The engine's itemIndex is
    /// already 1-based (engine.go passes i+1), so it is shown as is.
    nonisolated static func progressItemLabel(itemIndex: Int, totalItems: Int) -> String? {
        guard totalItems > 0 else { return nil }
        return String(localized: "Item \(min(max(itemIndex, 1), totalItems)) of \(totalItems)")
    }

    func startProgressPolling() {
        stopProgressPolling()
        let pollProgress = self.pollProgress
        let pollIntervalNanoseconds = self.pollIntervalNanoseconds
        let task = Task.detached(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                if Task.isCancelled { break }
                guard self != nil else { break }
                let snapshot = pollProgress()
                let alive = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    self.activeProgress = snapshot.progress
                    self.pendingCount = snapshot.pending
                    self.serverStorage = snapshot.storage
                    return true
                }
                if !alive { break }
            }
        }
        pollingTask.withLock { current in
            current?.cancel()
            current = task
        }
    }

    private func stopProgressPolling() {
        pollingTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    func formatSpeed(_ speedBytesPerSec: Double) -> String {
        if speedBytesPerSec <= 0 { return "0 KB/s" }
        let kb = speedBytesPerSec / 1024.0
        if kb < 1024 {
            return String(format: "%.1f KB/s", kb)
        }
        let mb = kb / 1024.0
        return String(format: "%.1f MB/s", mb)
    }

    func formatBytes(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 MB" }
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }
}

public struct SyncStatusView: View {
    @StateObject private var viewModel = SyncStatusViewModel()
    // Observed so the "Pair this device" card goes away as soon as a
    // handshake confirms the configured URL.
    @AppStorage(BranchDamKeys.serverUrl.rawValue) private var serverUrl = ""
    @AppStorage(BranchDamKeys.pairedServerUrl.rawValue) private var pairedServerUrl = ""

    public init() {}

    private var isPaired: Bool {
        PairingStatus.isPaired(serverUrl: serverUrl, pairedServerUrl: pairedServerUrl)
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if !isPaired {
                        PairingPromptCard(
                            title: "Pair this device",
                            message: "This device isn't paired with a branchDAM server yet. Pair it in Settings by scanning the server's QR code to start syncing.",
                            systemImage: "link.badge.plus"
                        )
                    }

                    if viewModel.accountDisabled {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Account disabled", systemImage: "person.crop.circle.badge.xmark")
                                .font(.headline)
                                .foregroundColor(.red)
                            Text("Ask your branchDAM admin to re-enable it. Re-pairing will not help; syncing resumes once the account is enabled.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(12)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("accountDisabledBanner")
                    }

                    // A notice only: the server keeps serving an older app.
                    if let updateMessage = SyncStatusViewModel.updateRequiredMessage(viewModel.requiredClientVersion) {
                        Label(updateMessage, systemImage: "arrow.down.app.fill")
                            .font(.headline)
                            .foregroundColor(.orange)
                            .padding()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(.secondarySystemBackground))
                            .cornerRadius(12)
                            .accessibilityIdentifier("updateRequiredBanner")
                    }

                    if viewModel.needsRepair {
                        PairingPromptCard(
                            title: "Re-pair this device",
                            message: "The server rejected this device's credentials. Pair again with a new QR code in Settings to resume syncing.",
                            systemImage: "exclamationmark.triangle.fill",
                            titleColor: .red
                        )
                    }

                    if SyncStatusViewModel.showsServerFullBanner(viewModel.serverStorage) {
                        VStack(alignment: .leading, spacing: 8) {
                            Label("Server storage full: uploads paused", systemImage: "externaldrive.badge.exclamationmark")
                                .font(.headline)
                                .foregroundColor(.red)
                            Text("The server has no room for new uploads. Your photos stay queued and upload on their own once space is freed.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(12)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("serverStorageFullBanner")
                    }

                    if viewModel.waitingImportCount > 0 {
                        Label("\(viewModel.waitingImportCount) waiting to be copied: needs Wi-Fi or free space, or for uploads to finish", systemImage: "clock")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                    if !viewModel.pendingImports.isEmpty {
                        pendingImportsCard
                    }

                    if viewModel.showsNotificationsDeniedHint {
                        notificationsDeniedHint
                    }

                    // Engine / Connection Status Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            // Shape as well as colour: the status must not be
                            // conveyed by colour alone. The text says it too.
                            Image(systemName: viewModel.isEngineReady ? "checkmark.circle.fill" : "xmark.octagon.fill")
                                .foregroundColor(viewModel.isEngineReady ? .green : .red)
                                .accessibilityHidden(true)
                            Text(viewModel.isEngineReady ? LocalizedStringKey("Engine Ready") : LocalizedStringKey("Engine Not Initialized"))
                                .font(.body.bold())
                            Spacer()
                            Button {
                                viewModel.runConnectionDiagnostic()
                            } label: {
                                if viewModel.isTestingConnection {
                                    ProgressView()
                                        .scaleEffect(0.7)
                                } else {
                                    Text("Test Connection")
                                        .font(.caption.bold())
                                }
                            }
                            .disabled(!viewModel.isEngineReady || viewModel.isTestingConnection)
                        }

                        if let freeLabel = SyncStatusViewModel.serverFreeSpaceLabel(viewModel.serverStorage) {
                            Text(freeLabel)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .accessibilityIdentifier("serverFreeSpaceLabel")
                        }

                        if !viewModel.isEngineReady && isPaired {
                            Text("Configure a server in Settings to initialize the engine.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            Button("Go to Settings") {
                                NotificationCenter.default.post(name: .branchdamSwitchToSettings, object: nil)
                            }
                            .font(.caption.bold())
                            .padding(.top, 2)
                        }

                        if let diagErr = viewModel.connectionDiagnosticError {
                            Divider()
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.orange)
                                Text(diagErr)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    // Queue Metrics Card
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Pending Queue", systemImage: "tray.full.fill")
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                            Spacer()
                            Text("\(viewModel.pendingCount) items")
                                .font(.headline.bold())
                                .foregroundColor(viewModel.pendingCount > 0 ? .accentColor : .primary)
                        }

                        Divider()

                        HStack {
                            Label("Last Sync", systemImage: "clock.fill")
                                .font(.caption.bold())
                                .foregroundColor(.secondary)
                            Spacer()
                            Text(lastSyncLabel)
                                .font(.subheadline)
                        }

                        if viewModel.retryingEditCount > 0 {
                            Divider()
                            VStack(alignment: .leading, spacing: 4) {
                                Label("\(viewModel.retryingEditCount) edited items not backed up yet", systemImage: "exclamationmark.arrow.circlepath")
                                    .font(.caption.bold())
                                    .foregroundColor(.orange)
                                Text("The app tries again on its own. Check the free space on this device and the connection to iCloud.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("editRetryNotice")
                        }

                        if viewModel.failedCount > 0 {
                            Button {
                                viewModel.retryFailedUploads()
                            } label: {
                                Label("Retry Failed Uploads (\(viewModel.failedCount))", systemImage: "arrow.clockwise.circle")
                                    .font(.caption.bold())
                            }
                            .padding(.top, 4)
                        }

                        if let message = viewModel.syncResultMessage {
                            Divider()
                            Text(message)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)

                    // Active Upload Card (Live Progress)
                    if let prog = viewModel.activeProgress, viewModel.isSyncing {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Label("Active Upload", systemImage: "arrow.up.circle.fill")
                                    .font(.caption.bold())
                                    .foregroundColor(.blue)
                                Spacer()
                                Text(viewModel.formatSpeed(prog.speedBytesPerSec))
                                    .font(.caption.bold())
                                    .foregroundColor(.secondary)
                            }

                            Text(prog.filename)
                                .font(.subheadline.bold())
                                .lineLimit(1)

                            ProgressView(
                                value: Double(prog.bytesSent),
                                total: Double(max(prog.totalBytes, 1))
                            )
                            .tint(.blue)

                            HStack {
                                Text("\(viewModel.formatBytes(prog.bytesSent)) / \(viewModel.formatBytes(prog.totalBytes))")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                if let itemLabel = SyncStatusViewModel.progressItemLabel(
                                    itemIndex: prog.itemIndex,
                                    totalItems: prog.totalItems
                                ) {
                                    Text(itemLabel)
                                        .font(.caption.bold())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground))
                        .cornerRadius(12)
                    }

                    // Sync Control Actions
                    if viewModel.isSyncing {
                        Button(role: .destructive, action: { viewModel.cancelSync() }) {
                            HStack {
                                Image(systemName: "xmark.circle.fill")
                                Text("Abort / Cancel Sync")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.red.opacity(0.15))
                            .foregroundColor(.red)
                            .cornerRadius(12)
                        }
                    } else {
                        Button(action: { viewModel.triggerSync() }) {
                            HStack {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text("Sync Now")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(viewModel.isEngineReady ? Color.accentColor : Color.accentColor.opacity(0.8))
                            .foregroundColor(.white)
                            .cornerRadius(12)
                        }
                        .disabled(!viewModel.isEngineReady)
                    }

                    Button(action: { viewModel.refresh() }) {
                        Label("Refresh Metrics", systemImage: "arrow.clockwise")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color(.secondarySystemBackground))
                            .foregroundColor(.primary)
                            .cornerRadius(12)
                    }

                    AppleOtgCardImportButton()
                }
                .padding()
            }
            .navigationTitle("Sync Status")
            .onAppear {
                viewModel.refresh()
            }
            // Back from system settings, or from the background.
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                // A background drain may have finished while suspended.
                viewModel.refresh()
            }
            .onReceive(NotificationCenter.default.publisher(for: .branchdamPendingImportsChanged)) { _ in
                viewModel.refreshPendingImports()
            }
        }
    }

    private var pendingImportsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("\(viewModel.pendingImports.count) photos and videos are waiting to be imported", systemImage: "photo.badge.plus")
                .font(.headline)
            HStack(spacing: 12) {
                Button("Import") {
                    Task { await viewModel.applyImportAction(.importNow) }
                }
                .buttonStyle(.borderedProminent)
                Button("Skip", role: .destructive) {
                    Task { await viewModel.applyImportAction(.skip) }
                }
                .buttonStyle(.bordered)
                if viewModel.isApplyingImportAction {
                    ProgressView()
                }
            }
            .disabled(viewModel.isApplyingImportAction)
            if viewModel.importActionFailed {
                Text("Nothing was changed. Try again.")
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .accessibilityIdentifier("pendingImportsCard")
    }

    private var notificationsDeniedHint: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Notifications are off", systemImage: "bell.slash.fill")
                .font(.headline)
            Text("You won't be told about new photos. Photos waiting for your decision are listed on this screen.")
                .font(.caption)
                .foregroundColor(.secondary)
            Button("Open Settings") {
                guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
            .font(.caption.bold())
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .accessibilityIdentifier("notificationsDeniedHint")
    }

    private var lastSyncLabel: String {
        guard let date = viewModel.lastSyncTime else { return String(localized: "Never") }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}
