import SwiftUI
import Photos

/// Persisted first-run state. `WelcomeView` writes it; `BranchDAMApp` reads
/// it to pick the first screen.
public enum OnboardingState {
    public static func isCompleted(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: BranchDamKeys.onboardingCompleted.rawValue)
    }

    /// Written when the user leaves the Pair page (Continue after
    /// connecting, or Pair Later), never by the photo-access step alone.
    public static func markCompleted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: BranchDamKeys.onboardingCompleted.rawValue)
        defaults.removeObject(forKey: BranchDamKeys.onboardingStarted.rawValue)
    }

    /// Whether the Welcome screen has been shown and onboarding not yet
    /// completed.
    public static func isInProgress(defaults: UserDefaults = .standard) -> Bool {
        !isCompleted(defaults: defaults)
            && defaults.bool(forKey: BranchDamKeys.onboardingStarted.rawValue)
    }

    /// Written when the Welcome screen appears, so a grant (or a URL entered
    /// on the Pair page) during onboarding does not count as an existing
    /// install.
    public static func markStarted(defaults: UserDefaults = .standard) {
        guard !isCompleted(defaults: defaults) else { return }
        defaults.set(true, forKey: BranchDamKeys.onboardingStarted.rawValue)
    }

    /// Whether launch goes straight to the main tabs: onboarding was
    /// completed, or, for an install that never started this onboarding,
    /// access is already granted (full or limited) or a server URL is
    /// stored. Mid-onboarding it is false, so a grant does not swap the
    /// Welcome screen for the tabs before the Pair page shows.
    public static func shouldSkipWelcome(
        status: PHAuthorizationStatus,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if isCompleted(defaults: defaults) { return true }
        if isInProgress(defaults: defaults) { return false }
        return status == .authorized || status == .limited
            || PairingStatus.storedServerUrl(defaults: defaults) != nil
    }
}

/// The steps of the Welcome screen.
public enum OnboardingStep: Equatable {
    case photoAccess
    case pair
    case finished
}

/// Moves the Welcome screen from photo access to the Pair page to the tabs,
/// and marks onboarding completed only when the Pair page is left.
@MainActor
final class OnboardingFlow: ObservableObject {
    @Published private(set) var step: OnboardingStep = .photoAccess
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The Welcome screen appeared.
    func begin() {
        OnboardingState.markStarted(defaults: defaults)
    }

    /// Access was granted (full or limited) or the user tapped Set Up
    /// Later: show the Pair page. Onboarding is not complete yet.
    func photoAccessFinished() {
        guard step == .photoAccess else { return }
        step = .pair
    }

    /// Continue after Connected, or Pair Later.
    func leavePairPage() {
        OnboardingState.markCompleted(defaults: defaults)
        step = .finished
    }
}

/// What the Welcome screen shows for a photo authorization status.
public enum WelcomeAccessState: Equatable {
    case needsRequest
    case denied
    case restricted
    case granted

    public init(_ status: PHAuthorizationStatus) {
        switch status {
        case .denied: self = .denied
        case .restricted: self = .restricted
        case .authorized, .limited: self = .granted
        default: self = .needsRequest
        }
    }

    /// Denied and restricted both dead-end the system prompt; only Settings helps.
    public var needsSettings: Bool { self == .denied || self == .restricted }
}

@MainActor
public struct WelcomeView: View {
    @State private var authorizationStatus: PHAuthorizationStatus = .notDetermined
    @StateObject private var flow = OnboardingFlow()

    public init() {}

    public var body: some View {
        switch flow.step {
        case .finished:
            ContentView()
        case .pair:
            OnboardingPairPage(onLeave: { flow.leavePairPage() })
        case .photoAccess:
            photoAccessPage
        }
    }

    private var photoAccessPage: some View {
        VStack(spacing: 24) {
            Spacer()

            BrandMonogramView(size: 96)

            Text("Welcome to branchDAM")
                .font(.largeTitle.bold())

            Text("branchDAM preserves your lossless photo masters and manages storage via verified archival to your Tier 3 NAS.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal, 32)

            VStack(alignment: .leading, spacing: 12) {
                Label("Reads your camera roll to detect RAW + JPEG pairs", systemImage: "camera.fill")
                Label("Uploads lossless masters to your server", systemImage: "arrow.up.circle.fill")
                Label("Reclaims local storage after verified archival", systemImage: "sparkles")
            }
            .font(.subheadline)
            .padding(.horizontal, 48)

            Spacer()

            if accessState.needsSettings {
                let banner = PhotoAuthorizationBanner(status: authorizationStatus)
                VStack(spacing: 8) {
                    Label(banner.bannerTitle, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.bold())
                    Text(banner.bannerMessage)
                        .font(.caption)
                        .multilineTextAlignment(.center)
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 32)

                Button(action: openSettings) {
                    Text(banner.buttonLabel)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.orange)
                        .foregroundColor(.white)
                        .cornerRadius(16)
                }
                .padding(.horizontal, 32)
            } else {
                Button(action: requestPhotoAccess) {
                    Text("Grant Camera Roll Access")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(16)
                }
                .padding(.horizontal, 32)
            }

            Button(action: { flow.photoAccessFinished() }) {
                Text("Set Up Later")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            .padding(.bottom, 16)
        }
        .onAppear {
            flow.begin()
            refreshAuthorization()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            // The user may have granted access in Settings.
            refreshAuthorization()
        }
    }

    private var accessState: WelcomeAccessState { WelcomeAccessState(authorizationStatus) }

    private func refreshAuthorization() {
        authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if accessState == .granted {
            // ContentView's foreground handler starts the engine on a
            // grant it sees; a grant made in Settings reaches here first.
            startPipeline()
            flow.photoAccessFinished()
        }
    }

    private func openSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }

    private func requestPhotoAccess() {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            DispatchQueue.main.async {
                authorizationStatus = status
                if status == .authorized || status == .limited {
                    // E.1: On first-launch grant, start the engine and
                    // observer immediately so the user gets a live pipeline
                    // rather than waiting for a full app relaunch.
                    startPipeline()
                    flow.photoAccessFinished()
                }
            }
        }
    }

    private func startPipeline() {
        // Opening the engine blocks; do it off the main actor.
        Task {
            await BranchDamCoreBridge.shared.startEngineIfNeededAsync()
            PhotoKitObserver.shared.startObserving()
        }
    }
}

// MARK: - Pair page

/// The onboarding step after photo access, mirroring Android's `PairPage`:
/// Scan QR Code, Enter Manually and Pair Later, then Connecting, Connected
/// (Continue) or Failed (Retry, and the actions again).
@MainActor
private struct OnboardingPairPage: View {
    let onLeave: @MainActor () -> Void

    @StateObject private var controller = PairingController()
    @State private var showQrScanner = false
    @State private var showManualEntry = false
    @State private var enterManuallyAfterScan = false
    @State private var scannedConfig: ApplePairingConfig?
    @State private var pendingQrConfig: ApplePairingConfig?

    var body: some View {
        VStack(spacing: 24) {
            Spacer()

            Image(systemName: "qrcode.viewfinder")
                .font(.system(size: 72))
                .foregroundColor(.accentColor)
                .accessibilityHidden(true)

            Text("Pair with Your Server")
                .font(.largeTitle.bold())
                .multilineTextAlignment(.center)

            Text("Scan the pairing QR code your branchDAM server shows, or enter its address and API key.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
                .padding(.horizontal, 32)

            Spacer()

            stateContent
                .padding(.horizontal, 32)
                .padding(.bottom, 16)
        }
        .sheet(isPresented: $showQrScanner, onDismiss: {
            // Two presentations cannot be up at once: open the manual form
            // or the QR confirmation alert once the scanner has closed.
            if enterManuallyAfterScan {
                enterManuallyAfterScan = false
                showManualEntry = true
            } else if let config = scannedConfig {
                scannedConfig = nil
                pendingQrConfig = config
            }
        }) {
            QrScanSheet(onEnterManually: { enterManuallyAfterScan = true }) { config in
                scannedConfig = config
            }
        }
        .qrPairingConfirmationAlert(config: $pendingQrConfig) { config in
            controller.connect(url: config.serverUrl, key: config.apiKey, agentId: config.agentId)
        }
        .sheet(isPresented: $showManualEntry) {
            NavigationStack {
                ConnectionForm(controller: controller) {
                    manualEntryStatus
                }
                .navigationTitle("Enter Manually")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showManualEntry = false }
                    }
                }
            }
        }
        .onAppear {
            // A pairing made here before the app was closed, ahead of
            // Continue, still holds: show it rather than asking again.
            if PairingStatus.isPaired(), let serverUrl = PairingStatus.storedServerUrl() {
                controller.resume(serverUrl: serverUrl)
            }
        }
        .onChange(of: controller.state) { _, state in
            // The page shows Connected and Continue; the form has done its job.
            if case .connected = state { showManualEntry = false }
        }
    }

    @ViewBuilder
    private var stateContent: some View {
        switch controller.state {
        case .idle:
            actions(scanIsPrimary: true)
        case .connecting:
            ProgressView("Connecting…")
        case .connected(let serverUrl):
            VStack(spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .accessibilityHidden(true)
                    Text("Connected to \(serverUrl)")
                        .multilineTextAlignment(.center)
                }
                Button(action: onLeave) {
                    Text("Continue").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
        case .failed(let message):
            VStack(spacing: 12) {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "xmark.octagon.fill")
                        .foregroundColor(.red)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.callout)
                }
                Button {
                    controller.retry()
                } label: {
                    Text("Retry").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                actions(scanIsPrimary: false)
            }
        }
    }

    @ViewBuilder
    private func actions(scanIsPrimary: Bool) -> some View {
        VStack(spacing: 12) {
            if scanIsPrimary {
                Button {
                    showQrScanner = true
                } label: {
                    Text("Scan QR Code").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Button {
                    showQrScanner = true
                } label: {
                    Text("Scan QR Code").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            Button {
                showManualEntry = true
            } label: {
                Text("Enter Manually").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)

            Button(action: onLeave) {
                Text("Pair Later")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        }
    }

    @ViewBuilder
    private var manualEntryStatus: some View {
        switch controller.state {
        case .connecting:
            Section {
                ProgressView("Connecting…")
            }
        case .failed(let message):
            Section {
                Text(message)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        case .idle, .connected:
            EmptyView()
        }
    }
}
