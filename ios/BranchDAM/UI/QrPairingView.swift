import SwiftUI

// MARK: - Models

public struct ApplePairingConfig: Equatable {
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
        guard uriString.hasPrefix("branchdam://") else { return nil }
        var body = uriString.replacingOccurrences(of: "branchdam://", with: "")
        if body.hasPrefix("?") { body.removeFirst() }

        var dict = [String: String]()
        for comp in body.components(separatedBy: "&") where !comp.isEmpty {
            let pair = comp.components(separatedBy: "=")
            guard pair.count == 2,
                  let decoded = pair[1].removingPercentEncoding else {
                return nil
            }
            dict[pair[0]] = decoded
        }

        guard let server = dict["server"], !server.isEmpty else { return nil }
        let key = dict["key"] ?? ""
        let agent = dict["agent"].flatMap { $0.isEmpty ? nil : $0 } ?? "iphone-companion"

        return ApplePairingConfig(serverUrl: server, apiKey: key, agentId: agent)
    }
}

// MARK: - Root Settings View

public struct QrPairingView: View {
    @State private var showShareSheet = false
    /// Unix seconds before which this device must be paired again (#218):
    /// the server rotated its API key but cannot deliver the new one.
    /// 0 when no such rotation is pending.
    @State private var repairDeadlineUnix: Int64 = 0

    public init() {}

    /// Clears any stale auth-failure banner and kicks off both an immediate
    /// sync (mirroring Android's SettingsViewModel.connect) and the periodic
    /// background schedule + catch-up camera-roll scan.
    static func handlePostConnect(
        defaults: UserDefaults = .standard,
        scheduleSync: () -> Void = { BackgroundSyncManager.shared.scheduleBackgroundSync() },
        triggerSync: () -> Void = { BackgroundSyncManager.shared.triggerImmediateSync() },
        scanChanges: () -> Void = { PhotoKitObserver.shared.scanForChanges() }
    ) {
        defaults.removeObject(forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
        scheduleSync()
        triggerSync()
        scanChanges()
    }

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
            .task { await refreshRepairDeadline() }
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(items: [AppleSyncLogger.shared.logFileURL])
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
    /// rotation, and of its withdrawal), then reads the re-pair deadline.
    @MainActor
    private func refreshRepairDeadline() async {
        let bridge = BranchDamCoreBridge.shared
        guard bridge.isInitialized else {
            repairDeadlineUnix = 0
            return
        }
        _ = await bridge.fetchNamingTemplateAsync()
        repairDeadlineUnix = await bridge.repairDeadlineUnixAsync() ?? 0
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
    @AppStorage(BranchDamKeys.serverUrl.rawValue) private var serverUrl = ""
    @State private var apiKey = ""
    @State private var agentId = ""
    @State private var namingTemplate = ""
    @State private var isConnected = false
    @State private var isConnecting = false
    @State private var pairingError: String? = nil
    @State private var showQrScanner = false

    var body: some View {
        Form {
            Section(header: Text("Server")) {
                TextField("Server URL", text: $serverUrl)
                    .keyboardType(.URL)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SecureField("API Key", text: $apiKey)
                TextField("Agent ID", text: $agentId)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                Button("Scan QR Code") { showQrScanner = true }
            }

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
                if let pairingError {
                    Text(pairingError)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }

            Section {
                Button("Save and Connect") {
                    connectToServer(url: serverUrl, key: apiKey, agentId: agentId)
                }
                .disabled(serverUrl.isEmpty || isConnecting)
            }
        }
        .navigationTitle("Connection")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // An open engine is not a pairing: show Connected only while
            // the handshake-backed state agrees.
            isConnected = BranchDamCoreBridge.shared.isInitialized && PairingStatus.isPaired()
            apiKey = AppleKeychain.shared.apiKey ?? ""
            agentId = PairingCredentialStore(store: AppleKeychain.shared).resolvedAgentID()
            if isConnected {
                Task {
                    namingTemplate = await BranchDamCoreBridge.shared.fetchNamingTemplateAsync() ?? ""
                }
            }
        }
        .sheet(isPresented: $showQrScanner) {
            QrScanSheet { config in
                serverUrl = config.serverUrl
                apiKey = config.apiKey
                agentId = config.agentId
                connectToServer(url: config.serverUrl, key: config.apiKey, agentId: config.agentId)
            }
        }
    }

    /// A LocalizedStringKey (not a String) so the status is looked up in
    /// Localizable.strings like the other literals.
    private var connectionStatusTitle: LocalizedStringKey {
        if isConnecting { return "Connecting…" }
        return isConnected ? "Connected" : "Not connected"
    }

    // T2-5: persist the API key -- and the agent ID the server bound it
    // to -- into the iOS keychain before the bridge opens the engine, so
    // every later launch reopens as the same agent. An empty key clears
    // any previously-stored key so the user can rotate without re-pairing.
    // If the Keychain refuses the write, nothing is changed and the user
    // is told, rather than connecting with credentials that would be gone
    // at the next launch.
    private func connectToServer(url: String, key: String, agentId rawAgentId: String) {
        guard !url.isEmpty else { return }
        let agentId = rawAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAgentId = agentId.isEmpty ? BranchDamCoreBridge.defaultAgentID : agentId
        do {
            try PairingCredentialStore(store: AppleKeychain.shared).save(apiKey: key, agentId: resolvedAgentId)
            pairingError = nil
        } catch let error as PairingStoreError {
            pairingError = error.message
            return
        } catch {
            pairingError = error.localizedDescription
            return
        }

        // A confirmation made for another server no longer holds: the
        // device is unpaired until this URL answers.
        PairingStatus.invalidateIfServerChanged(serverUrl: url)

        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        let dbPath = paths[0].appendingPathComponent("branchdam_queue.db").path
        isConnecting = true
        Task {
            let bridge = BranchDamCoreBridge.shared
            let initialized = await bridge.initializeAsync(
                dbPath: dbPath,
                baseURL: url,
                apiKey: key,
                agentID: resolvedAgentId
            )
            // Opening the engine does not prove the server answered; only
            // a reachability check without an error counts as connected.
            let connectionError = initialized ? await bridge.testConnectionDetailedAsync() : nil
            let result = PairingResult.from(
                initialized: initialized,
                connectionError: connectionError,
                serverUrl: url
            )
            switch result {
            case .connected:
                isConnected = true
                // Confirm only the URL that was tested, not one typed
                // into the field while the check ran.
                PairingStatus.confirmPairing(testedServerUrl: url)
                QrPairingView.handlePostConnect()
                namingTemplate = await bridge.fetchNamingTemplateAsync() ?? ""
            case .failed(let message):
                isConnected = false
                pairingError = message
                namingTemplate = ""
            }
            isConnecting = false
        }
    }
}

// MARK: - Sync Settings

private struct SyncSettingsView: View {
    @State private var syncOnMobileData = BackgroundSyncManager.shared.syncOnMobileData
    @AppStorage(BranchDamKeys.syncIntervalMinutes.rawValue) private var syncIntervalMinutes = 15
    @AppStorage(BranchDamKeys.syncOnBatteryOnly.rawValue) private var syncOnBatteryOnly = false

    var body: some View {
        Form {
            Section {
                Toggle("Sync on Mobile Data / Cellular", isOn: $syncOnMobileData)
                    .onChange(of: syncOnMobileData) { _, newValue in
                        BackgroundSyncManager.shared.syncOnMobileData = newValue
                    }
                Text("Allow uploads over cellular connection.")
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
                Text("How often to check for new media.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Section {
                Toggle("Sync on Low Battery", isOn: $syncOnBatteryOnly)
                Text("Allow background sync even when battery is low.")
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
        }
        .navigationTitle("Import")
        .navigationBarTitleDisplayMode(.inline)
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
    @AppStorage(BranchDamKeys.observerDebounceMs.rawValue) private var observerDebounceMs = 500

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
            Section {
                Picker("Observer Debounce", selection: $observerDebounceMs) {
                    Text("250 ms").tag(250)
                    Text("500 ms").tag(500)
                    Text("1000 ms").tag(1000)
                }
                Text("Delay before processing camera roll changes.")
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
