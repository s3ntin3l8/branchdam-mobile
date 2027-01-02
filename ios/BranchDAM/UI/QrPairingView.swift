import SwiftUI
import Photos

// MARK: - Models

public struct ApplePairingConfig: Equatable, Sendable {
    public let serverUrl: String
    public let apiKey: String
    public let agentId: String

    public init(serverUrl: String, apiKey: String, agentId: String) {
        self.serverUrl = serverUrl
        self.apiKey = apiKey
        self.agentId = agentId
    }
}

public class AppleQrParser {
    public static func parse(uriString: String) -> ApplePairingConfig? {
        let prefix = "branchdam://"
        guard uriString.hasPrefix(prefix) else { return nil }
        var body = String(uriString.dropFirst(prefix.count))
        if body.hasPrefix("?") { body.removeFirst() }

        var dict = [String: String]()
        for comp in body.components(separatedBy: "&") where !comp.isEmpty {
            guard let eqIndex = comp.firstIndex(of: "=") else {
                return nil
            }
            let name = String(comp[..<eqIndex])
            let rawValue = String(comp[comp.index(after: eqIndex)...])
            guard let decoded = rawValue.removingPercentEncoding else {
                return nil
            }
            dict[name] = decoded
        }

        guard let server = dict["server"],
              !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let key = dict["key"] ?? ""
        let agent = dict["agent"].flatMap {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0
        } ?? "iphone-companion"

        return ApplePairingConfig(serverUrl: server, apiKey: key, agentId: agent)
    }
}

// MARK: - Failed events

/// The events of this device that the server marked permanently FAILED, as
/// the Settings form shows them.
@MainActor
final class FailedEventsViewModel: ObservableObject {
    @Published private(set) var count: Int64 = 0
    private let read: () async -> Int64?

    init(read: @escaping () async -> Int64? = { await BranchDamCoreBridge.shared.failedEventsCountAsync() }) {
        self.read = read
    }

    /// The notice for `count`; nil (nothing shown) while it is zero.
    var message: String? {
        guard count > 0 else { return nil }
        return String(localized: "\(count) events from this device failed on the server")
    }

    /// Reads the count the latest handshake reported; nil (engine not open
    /// or the read failed) counts as none.
    func refresh() async {
        count = await read() ?? 0
    }
}

// MARK: - Root Settings View

public struct QrPairingView: View {
    @State private var showShareSheet = false
    /// Unix seconds before which this device must be paired again (#218):
    /// the server rotated its API key but cannot deliver the new one.
    /// 0 when no such rotation is pending.
    @State private var repairDeadlineUnix: Int64 = 0
    /// The pairing's default for a delete made outside the app ("ignore",
    /// "trash", "ask" or "hide_and_review"); "" while unknown, which hides
    /// its line.
    @State private var deleteDefault: String = ""
    @StateObject private var failedEvents = FailedEventsViewModel()

    public init() {}

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Spacer()
                        BrandMonogramView(size: 64)
                        Spacer()
                    }
                    .padding(.vertical, 8)
                }

                if let repairDeadlineText {
                    Section {
                        NavigationLink {
                            ConnectionSettingsView()
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("Re-pair this device before \(repairDeadlineText)", systemImage: "exclamationmark.triangle.fill")
                                    .font(.headline)
                                    .foregroundColor(.red)
                                Text("The server rotated the API key of this device but cannot deliver the new key. Pair again with a new QR code before then, or syncing stops.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                if let failedEventsMessage = failedEvents.message {
                    Section {
                        VStack(alignment: .leading, spacing: 4) {
                            Label(failedEventsMessage, systemImage: "exclamationmark.triangle.fill")
                                .font(.headline)
                                .foregroundColor(.red)
                            Text("A server admin can re-queue them under Processing, \"Agent events\".")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }

                if let deleteDefaultText = Self.deleteDefaultText(deleteDefault) {
                    Section {
                        Text("Photos deleted in other apps: \(Text(deleteDefaultText))")
                        Text("Change this on the server's Companion page.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                Section {
                    NavigationLink {
                        ConnectionSettingsView()
                    } label: {
                        Label("Connection", systemImage: "link")
                    }
                    NavigationLink {
                        SyncSettingsView()
                    } label: {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    NavigationLink {
                        ImportSettingsView()
                    } label: {
                        Label("Import", systemImage: "square.and.arrow.down")
                    }
                    NavigationLink {
                        AppearanceSettingsView()
                    } label: {
                        Label("Appearance", systemImage: "paintpalette")
                    }
                    NavigationLink {
                        AdvancedSettingsView()
                    } label: {
                        Label("Advanced", systemImage: "slider.horizontal.3")
                    }
                }

                Section(header: Text("Diagnostics")) {
                    Button("Share Diagnostic Log") {
                        if !FileManager.default.fileExists(atPath: AppleSyncLogger.shared.logFileURL.path) {
                            let placeholder = "No sync events recorded yet.\n"
                            try? placeholder.write(to: AppleSyncLogger.shared.logFileURL, atomically: true, encoding: .utf8)
                        }
                        showShareSheet = true
                    }
                }

                Section {
                    LabeledContent("Version", value: appVersion)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("Settings")
            .onAppear { Task { await refreshRepairDeadline() } }
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: [AppleSyncLogger.shared.logFileURL])
        }
    }

    /// What the server does with a photo deleted in another app, read-only;
    /// nil (the line is hidden) for "" and any value this app does not know.
    static func deleteDefaultText(_ value: String) -> LocalizedStringKey? {
        switch value {
        case "trash": return "moved to server trash"
        case "ignore": return "ignored on server"
        case "ask": return "ask each time"
        case "hide_and_review": return "Hidden from Immich, kept in the archive until you review it."
        default: return nil
        }
    }

    /// The re-pair deadline in the locale's medium date style, while it is
    /// set and still ahead; nil hides the prompt.
    private var repairDeadlineText: String? {
        guard repairDeadlineUnix > 0 else { return nil }
        let deadline = Date(timeIntervalSince1970: TimeInterval(repairDeadlineUnix))
        guard deadline > Date() else { return nil }
        return DateFormatter.localizedString(from: deadline, dateStyle: .medium, timeStyle: .none)
    }

    /// Handshakes (which is how the engine learns of an undeliverable key
    /// rotation, and of its withdrawal), then reads what it reported: the
    /// re-pair deadline, the failed event count and the delete default.
    @MainActor
    private func refreshRepairDeadline() async {
        let bridge = BranchDamCoreBridge.shared
        guard bridge.isInitialized else {
            repairDeadlineUnix = 0
            deleteDefault = ""
            await failedEvents.refresh()
            return
        }
        _ = await bridge.fetchNamingTemplateAsync()
        repairDeadlineUnix = await bridge.repairDeadlineUnixAsync() ?? 0
        await failedEvents.refresh()
        deleteDefault = await bridge.deleteActionAsync()
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }

    // E.9: Documents-directory DB path. Never /tmp.
    // Exposed as `internal` so the unit test target can verify
    // the path is under the documents directory, not /tmp.
    func defaultDBPath() -> String {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return paths[0].appendingPathComponent("branchdam_queue.db").path
    }
}

// MARK: - Connection Settings

@MainActor
private struct ConnectionSettingsView: View {
    @StateObject private var controller = PairingController()
    @State private var namingTemplate = ""
    @State private var isConnected = false

    var body: some View {
        ConnectionForm(controller: controller) {
            Section(header: Text("Status")) {
                HStack(spacing: 8) {
                    // Shape as well as colour: the status must not be
                    // conveyed by colour alone. The text says it too.
                    Image(systemName: isConnected ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .foregroundColor(isConnected ? .green : .red)
                        .accessibilityHidden(true)
                    Text(connectionStatusTitle)
                }
                if !namingTemplate.isEmpty {
                    LabeledContent("Naming Template", value: namingTemplate)
                        .font(.caption)
                }
                if case .failed(let message) = controller.state {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // An open engine is not a pairing: show Connected only while
            // the handshake-backed state agrees.
            isConnected = BranchDamCoreBridge.shared.isInitialized && PairingStatus.isPaired()
            if isConnected {
                Task {
                    namingTemplate = await BranchDamCoreBridge.shared.fetchNamingTemplateAsync() ?? ""
                }
            }
        }
        .onChange(of: controller.state) { _, state in
            switch state {
            case .connected:
                isConnected = true
                Task {
                    namingTemplate = await BranchDamCoreBridge.shared.fetchNamingTemplateAsync() ?? ""
                }
            case .failed:
                isConnected = false
                namingTemplate = ""
            case .idle, .connecting:
                break
            }
        }
    }

    /// A LocalizedStringKey (not a String) so the status is looked up in
    /// Localizable.strings like the other literals.
    private var connectionStatusTitle: LocalizedStringKey {
        if controller.isConnecting { return "Connecting…" }
        return isConnected ? "Connected" : "Not connected"
    }
}

// MARK: - Sync Settings

private struct SyncSettingsView: View {
    @State private var syncOnMobileData = BackgroundSyncManager.shared.syncOnMobileData
    @AppStorage(BranchDamKeys.syncIntervalMinutes.rawValue) private var syncIntervalMinutes = 15
    @State private var syncOnlyWhileCharging = BackgroundSyncManager.shared.syncOnlyWhileCharging

    var body: some View {
        Form {
            Section {
                Toggle("Allow mobile data", isOn: $syncOnMobileData)
                    .onChange(of: syncOnMobileData) { _, newValue in
                        BackgroundSyncManager.shared.syncOnMobileData = newValue
                        if !newValue && BackgroundSyncManager.shared.isOnCellular {
                            BackgroundSyncManager.shared.cancelSync()
                        }
                        if newValue {
                            CameraRollBackfill.shared.resume()
                            AppleCameraRollImportNotifier.shared.resumeDeferred()
                        }
                    }
                Text("On: syncs run on Wi-Fi or mobile data. Off: syncs run on Wi-Fi only.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Picker("Background Sync Interval", selection: $syncIntervalMinutes) {
                    Text("15 min").tag(15)
                    Text("30 min").tag(30)
                    Text("1 hour").tag(60)
                    Text("2 hours").tag(120)
                }
                Text("Earliest time between background syncs. iOS decides the exact moment, so a sync may run later.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Toggle("Only while charging", isOn: $syncOnlyWhileCharging)
                    .onChange(of: syncOnlyWhileCharging) { _, newValue in
                        BackgroundSyncManager.shared.syncOnlyWhileCharging = newValue
                        BackgroundSyncManager.shared.scheduleBackgroundSync()
                    }
                Text("On: background syncs run only while the phone is charging. Off: they can run on battery too; iOS still decides when. Syncing while the app is open is not affected.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("Sync")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Import Settings

private struct ImportSettingsView: View {
    @AppStorage(BranchDamKeys.includeHiddenPhotos.rawValue) private var includeHiddenPhotos = false
    @State private var autoImportEnabled = AppleCameraRollImportNotifier.shared.autoImportEnabled

    var body: some View {
        Form {
            Section {
                Toggle("Auto-import Camera Roll", isOn: $autoImportEnabled)
                    .onChange(of: autoImportEnabled) { _, newValue in
                        AppleCameraRollImportNotifier.shared.autoImportEnabled = newValue
                    }
                Text("Automatically enqueue new photos for upload.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Toggle("Include Hidden Photos", isOn: $includeHiddenPhotos)
                Text("iOS may withhold photos in a locked Hidden album.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            CameraRollBackfillSection()
        }
        .navigationTitle("Import")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Camera Roll Backfill

private struct CameraRollBackfillSection: View {
    @AppStorage(BranchDamKeys.backfillState.rawValue) private var state = ""
    @AppStorage(BranchDamKeys.backfillProcessed.rawValue) private var processed = 0
    @AppStorage(BranchDamKeys.backfillTotal.rawValue) private var total = 0
    @AppStorage(BranchDamKeys.backfillFailedCount.rawValue) private var failed = 0
    @AppStorage(BranchDamKeys.backfillWaitReason.rawValue) private var waitReason = ""
    @State private var limitToDate = false
    @State private var fromDate = Date()
    @State private var confirming = false
    @State private var authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)

    private var isRunning: Bool { state == BackfillState.running.rawValue }
    private var canRead: Bool { authorization == .authorized || authorization == .limited }

    var body: some View {
        Section(header: Text("Existing Photos")) {
            if authorization == .limited {
                Text("Photo access is limited: only the photos you selected will be backed up.")
                    .font(.caption)
                    .foregroundColor(.orange)
            } else if !canRead {
                Text("Allow photo access in the Settings app to back up your camera roll.")
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            if isRunning {
                progress
                if let waitText {
                    Text(waitText)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Button("Cancel Backup", role: .destructive) {
                    CameraRollBackfill.shared.cancel()
                }
            } else {
                if state == BackfillState.completed.rawValue {
                    Text("Backup queued: \(processed) of \(total) processed")
                    failedCount
                } else if state == BackfillState.cancelled.rawValue {
                    Text("Backup cancelled: \(processed) of \(total) processed")
                    failedCount
                }
                Toggle("Only from a date", isOn: $limitToDate)
                if limitToDate {
                    DatePicker("From date", selection: $fromDate, in: ...Date(), displayedComponents: .date)
                }
                Button("Back up everything") {
                    confirming = true
                }
                .disabled(!canRead)
            }
        }
        .onAppear {
            authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            CameraRollBackfill.shared.resume()
        }
        .confirmationDialog("Back up your camera roll?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Start Backup") {
                let from = limitToDate ? Calendar.current.startOfDay(for: fromDate) : nil
                CameraRollBackfill.shared.start(from: from)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Photos and videos that are not backed up yet are queued for upload. Originals stored only in iCloud are downloaded first. Nothing in your photo library is changed.")
        }
    }

    @ViewBuilder private var progress: some View {
        ProgressView(value: Double(min(processed, total)), total: Double(max(total, 1)))
        Text("\(processed) of \(total) processed")
            .font(.caption)
        failedCount
    }

    @ViewBuilder private var failedCount: some View {
        if failed > 0 {
            Text("\(failed) failed")
                .font(.caption)
                .foregroundColor(.red)
        }
    }

    private var waitText: LocalizedStringKey? {
        switch BackfillWaitReason(rawValue: waitReason) {
        case .uploads: return "Waiting for uploads to finish before copying more."
        case .failedUploads: return "Waiting: failed uploads fill the staging space. Retry them on the Sync tab."
        case .lowSpace: return "Waiting for free storage space."
        case .mobileData: return "Waiting for Wi-Fi. Turn on Sync on Mobile Data to continue now."
        case .offline: return "Waiting for a network connection."
        case .engineUnavailable: return "Waiting for the sync engine. Pair this device if you haven't."
        case .photoAccess: return "Waiting for photo access."
        case .paused: return "Paused. Continues while the app is open."
        case nil: return nil
        }
    }
}

// MARK: - Appearance Settings

private struct AppearanceSettingsView: View {
    @AppStorage(BranchDamKeys.themeMode.rawValue) private var themeMode = "system"

    var body: some View {
        Form {
            Section(header: Text("Color Scheme")) {
                Picker("Theme", selection: $themeMode) {
                    Text("Follow System").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
        }
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Advanced Settings

private struct AdvancedSettingsView: View {
    @AppStorage(BranchDamKeys.uploadBatchSize.rawValue) private var uploadBatchSize = 10
    @AppStorage(BranchDamKeys.syncTimeoutSecs.rawValue) private var syncTimeoutSecs = 120

    var body: some View {
        Form {
            Section {
                Picker("Upload Batch Size", selection: $uploadBatchSize) {
                    Text("5 items").tag(5)
                    Text("10 items").tag(10)
                    Text("20 items").tag(20)
                    Text("50 items").tag(50)
                }
                Text("Items processed per sync cycle.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Picker("Sync Timeout", selection: $syncTimeoutSecs) {
                    Text("60 s").tag(60)
                    Text("120 s").tag(120)
                    Text("300 s").tag(300)
                }
                Text("Max seconds to wait for a sync batch.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .navigationTitle("Advanced")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - ShareSheet

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
