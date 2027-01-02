import SwiftUI

// MARK: - Pairing attempt

/// What a pairing attempt shows, mirroring the states of Android's onboarding
/// Pair page: nothing tried yet, a handshake running, or the result.
public enum PairingUiState: Equatable {
    case idle
    case connecting
    case connected(String)
    case failed(String)

    public init(_ result: PairingResult) {
        switch result {
        case .connected(let serverUrl): self = .connected(serverUrl)
        case .failed(let message): self = .failed(message)
        }
    }
}

/// Runs pairing attempts for one screen: Settings' Connection page and the
/// onboarding Pair page each own one, and both connect through `pair`.
@MainActor
final class PairingController: ObservableObject {
    typealias Attempt = @MainActor (_ url: String, _ key: String, _ agentId: String) async -> PairingResult

    @Published private(set) var state: PairingUiState = .idle

    private let attempt: Attempt
    private var lastRequest: (url: String, key: String, agentId: String)?

    init(attempt: @escaping Attempt = { url, key, agentId in
        await PairingController.pair(url: url, key: key, agentId: agentId)
    }) {
        self.attempt = attempt
    }

    var isConnecting: Bool { state == .connecting }

    /// Starts an attempt unless the URL is blank or one is already running.
    /// The URL is trimmed first, matching `PairingStatus.storedServerUrl`, so
    /// a blank URL never replaces a configured server.
    /// The returned task finishes once `state` holds the result.
    @discardableResult
    func connect(url rawUrl: String, key: String, agentId: String) -> Task<Void, Never>? {
        let url = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty, !isConnecting else { return nil }
        lastRequest = (url, key, agentId)
        state = .connecting
        return Task {
            state = PairingUiState(await attempt(url, key, agentId))
        }
    }

    /// Shows an earlier, still-confirmed pairing as Connected, so a screen
    /// reopened after a successful attempt does not ask to pair again.
    /// Only from Idle: a running or finished attempt keeps its state.
    func resume(serverUrl: String) {
        guard state == .idle else { return }
        state = .connected(serverUrl)
    }

    /// Repeats the last attempt with the same values.
    @discardableResult
    func retry() -> Task<Void, Never>? {
        guard let lastRequest else { return nil }
        return connect(url: lastRequest.url, key: lastRequest.key, agentId: lastRequest.agentId)
    }

    // Validate the server URL before mutating Keychain, UserDefaults, or
    // PairingStatus so an invalid or non-HTTPS URL never overwrites working
    // credentials.
    // T2-5: persist the API key -- and the agent ID the server bound it
    // to -- into the iOS keychain before the bridge opens the engine, so
    // every later launch reopens as the same agent. An empty key clears
    // any previously-stored key so the user can rotate without re-pairing.
    // If the Keychain refuses the write, nothing is changed and the user
    // is told, rather than connecting with credentials that would be gone
    // at the next launch.
    static func pair(
        url rawUrl: String,
        key: String,
        agentId rawAgentId: String,
        store: SecretStore = AppleKeychain.shared,
        defaults: UserDefaults = .standard,
        isDebug: Bool = UrlValidator.isDebugBuild
    ) async -> PairingResult {
        let url = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        if let validationError = UrlValidator.validationError(for: url, isDebug: isDebug) {
            return .failed(validationError)
        }

        let agentId = rawAgentId.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAgentId = agentId.isEmpty ? BranchDamCoreBridge.defaultAgentID : agentId
        do {
            try PairingCredentialStore(store: store).save(apiKey: key, agentId: resolvedAgentId)
        } catch let error as PairingStoreError {
            return .failed(error.message)
        } catch {
            return .failed(error.localizedDescription)
        }

        // The only place the URL is stored. It is the configured one that
        // confirmPairing below checks against.
        defaults.set(url, forKey: BranchDamKeys.serverUrl.rawValue)

        // A confirmation made for another server no longer holds: the
        // device is unpaired until this URL answers.
        PairingStatus.invalidateIfServerChanged(defaults: defaults, serverUrl: url)

        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        let dbPath = paths[0].appendingPathComponent("branchdam_queue.db").path
        let bridge = BranchDamCoreBridge.shared
        let initialized = await bridge.initializeAsync(
            dbPath: dbPath,
            baseURL: url,
            apiKey: key,
            agentID: resolvedAgentId,
            devCleartextHosts: UrlValidator.cleartextHostsCsv(isDebug: isDebug)
        )
        // Opening the engine does not prove the server answered; only
        // a reachability check without an error counts as connected.
        let connectionError = initialized ? await bridge.testConnectionDetailedAsync() : nil
        let result = PairingResult.from(
            initialized: initialized,
            connectionError: connectionError,
            serverUrl: url
        )
        if case .connected = result {
            // Confirm only the URL that was tested, not one another
            // attempt stored while the check ran.
            PairingStatus.confirmPairing(defaults: defaults, testedServerUrl: url)
            PairingPostConnect.run(defaults: defaults)
        }
        return result
    }
}

// MARK: - After a connection

extension Notification.Name {
    /// Posted after every successful pairing. A re-pair against the same
    /// server URL changes no stored pairing key, so screens showing a
    /// rejected key listen for this.
    static let branchdamPairingConnected = Notification.Name("com.branchdam.mobile.pairingConnected")
}

/// What follows a successful pairing, wherever it was made.
enum PairingPostConnect {
    /// Clears any stale auth-failure banner and kicks off both an immediate
    /// sync (mirroring Android's SettingsViewModel.connect) and the periodic
    /// background schedule + catch-up camera-roll scan.
    static func run(
        defaults: UserDefaults = .standard,
        scheduleSync: () -> Void = { BackgroundSyncManager.shared.scheduleBackgroundSync() },
        triggerSync: () -> Void = { BackgroundSyncManager.shared.triggerImmediateSync() },
        scanChanges: () -> Void = { PhotoKitObserver.shared.scanForChanges() }
    ) {
        defaults.removeObject(forKey: BranchDamKeys.syncAuthFailedAt.rawValue)
        defaults.removeObject(forKey: BranchDamKeys.syncAccountDisabledAt.rawValue)
        scheduleSync()
        triggerSync()
        scanChanges()
        NotificationCenter.default.post(name: .branchdamPairingConnected, object: nil)
    }
}

// MARK: - Connection form

/// The server URL, API key and Agent ID fields with **Scan QR Code** and
/// **Save and Connect**, shared by Settings' Connection page and the
/// onboarding Pair page's **Enter Manually**. `status` sits between the
/// fields and the connect button.
@MainActor
struct ConnectionForm<Status: View>: View {
    @ObservedObject var controller: PairingController
    private let status: Status

    /// A draft: `PairingController.pair` alone stores the URL, so an edit
    /// left without connecting never reaches a later launch.
    @State private var serverUrl = ""
    @State private var apiKey = ""
    @State private var agentId = ""
    @State private var showQrScanner = false
    @State private var scannedConfig: ApplePairingConfig?
    @State private var pendingQrConfig: ApplePairingConfig?

    init(controller: PairingController, @ViewBuilder status: () -> Status) {
        self.controller = controller
        self.status = status()
    }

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

            status

            Section {
                Button("Save and Connect") {
                    controller.connect(url: serverUrl, key: apiKey, agentId: agentId)
                }
                .disabled(
                    serverUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || controller.isConnecting
                )
            }
        }
        .onAppear {
            serverUrl = PairingStatus.engineServerUrl() ?? ""
            apiKey = AppleKeychain.shared.apiKey ?? ""
            agentId = PairingCredentialStore(store: AppleKeychain.shared).resolvedAgentID()
        }
        .sheet(isPresented: $showQrScanner, onDismiss: {
            if let config = scannedConfig {
                scannedConfig = nil
                pendingQrConfig = config
            }
        }) {
            // This form is the manual entry, so closing the scanner is enough.
            QrScanSheet(onEnterManually: {}) { config in
                scannedConfig = config
            }
        }
        .qrPairingConfirmationAlert(config: $pendingQrConfig) { config in
            serverUrl = config.serverUrl
            apiKey = config.apiKey
            agentId = config.agentId
            controller.connect(url: config.serverUrl, key: config.apiKey, agentId: config.agentId)
        }
    }
}

// MARK: - QR pairing confirmation

extension View {
    /// Presents a confirmation alert displaying the scanned server URL and
    /// agent ID before connecting, so scanning an unexpected QR code never
    /// silently overwrites Keychain credentials or UserDefaults.
    @MainActor
    func qrPairingConfirmationAlert(
        config: Binding<ApplePairingConfig?>,
        onConfirm: @escaping @MainActor (ApplePairingConfig) -> Void
    ) -> some View {
        alert(
            "Pair with Server",
            isPresented: Binding(
                get: { config.wrappedValue != nil },
                set: { if !$0 { config.wrappedValue = nil } }
            ),
            presenting: config.wrappedValue
        ) { scanned in
            Button("Save and Connect") {
                config.wrappedValue = nil
                onConfirm(scanned)
            }
            Button("Cancel", role: .cancel) {
                config.wrappedValue = nil
            }
        } message: { scanned in
            Text("Server: \(scanned.serverUrl)\nAgent ID: \(scanned.agentId)")
        }
    }
}
