import SwiftUI
import Photos

public enum AppTab: Int, Sendable {
    case lineage = 0
    case gallery = 1
    case sync = 2
    case safeSpace = 3
    case settings = 4
    case server = 5
}

/// Holds a one-shot tab switch request across a cold launch where
/// `ImportNotificationDelegate` handles a notification tap before
/// `ContentView` has subscribed to `.branchdamSwitchToSync`.
public final class AppNavigationRequest: @unchecked Sendable {
    public static let shared = AppNavigationRequest()

    private let lock = NSLock()
    private var storedPendingTab: AppTab?

    public init() {}

    public var pendingTab: AppTab? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedPendingTab
        }
        set {
            lock.lock()
            storedPendingTab = newValue
            lock.unlock()
        }
    }

    /// Returns and clears the pending tab so it is consumed at most once.
    public func consumePendingTab() -> AppTab? {
        lock.lock()
        defer { lock.unlock() }
        let tab = storedPendingTab
        storedPendingTab = nil
        return tab
    }
}

public struct ContentView: View {
    @ObservedObject private var otgManager = AppleOtgIngestManager.shared
    @State private var authorizationStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var selectedTab: Int
    @State private var limitedBannerDismissed = false

    public init(initialTab: AppTab = .lineage) {
        _selectedTab = State(initialValue: initialTab.rawValue)
    }

    public var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                AuditTriageView()
                    .tabItem {
                        Label("Lineage", systemImage: "point.3.filled.connected.trianglepath.dotted")
                    }
                    .tag(AppTab.lineage.rawValue)

                GalleryView()
                    .tabItem {
                        Label("Gallery", systemImage: "photo.stack")
                    }
                    .tag(AppTab.gallery.rawValue)

                SyncStatusView()
                    .tabItem {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .tag(AppTab.sync.rawValue)

                SafeSpaceView()
                    .tabItem {
                        Label("Safe Space", systemImage: "sparkles.rectangle.stack")
                    }
                    .tag(AppTab.safeSpace.rawValue)

                ServerGalleryView()
                    .tabItem {
                        Label("Server", systemImage: "cloud.fill")
                    }
                    .tag(AppTab.server.rawValue)

                QrPairingView()
                    .tabItem {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .tag(AppTab.settings.rawValue)
            }
            .onAppear {
                if let tab = AppNavigationRequest.shared.consumePendingTab() {
                    selectedTab = tab.rawValue
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSettings)) { _ in
                selectedTab = AppTab.settings.rawValue
            }
            .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSync)) { _ in
                _ = AppNavigationRequest.shared.consumePendingTab()
                selectedTab = AppTab.sync.rawValue
            }

            // E.5: Photo authorization banner when access is not yet granted.
            // Shows for .notDetermined (Set Up Later path), .denied, and
            // .restricted so users always have an in-app path to enable access.
            // .limited ("Select Photos") is a partial grant: the banner says
            // only the selection is backed up and offers the picker; it can be
            // dismissed for this session.
            if PhotoAuthorizationBanner.isShown(for: authorizationStatus),
               !(authorizationStatus == .limited && limitedBannerDismissed) {
                VStack {
                    PhotoAuthorizationBanner(
                        status: authorizationStatus,
                        onDismiss: authorizationStatus == .limited ? { limitedBannerDismissed = true } : nil,
                        onAuthorizationChanged: { authorizationStatus = $0 }
                    )
                    Spacer()
                }
            }

            if case .awaitingConfirmation(let scanResult) = otgManager.state {
                Color.black.opacity(0.4)
                    .edgesIgnoringSafeArea(.all)

                AppleOtgImportConfirmationView(
                    scanResult: scanResult,
                    onConfirm: { otgManager.confirmImport(scanResult: scanResult) },
                    onDismiss: { otgManager.cancelImport() }
                )
                .background(Color(UIColor.systemBackground))
                .cornerRadius(20)
                .shadow(radius: 12)
                .padding()
            } else if case .ingesting(let progress) = otgManager.state {
                Color.black.opacity(0.4)
                    .edgesIgnoringSafeArea(.all)

                AppleOtgProgressView(
                    progress: progress,
                    onCancel: { otgManager.cancelImport() }
                )
            } else if case .completed(let importedCount, let totalBytes, let failures, let otherFiles) = otgManager.state {
                Color.black.opacity(0.4)
                    .edgesIgnoringSafeArea(.all)

                AppleOtgCompletedView(
                    importedCount: importedCount,
                    totalBytes: totalBytes,
                    onDismiss: { otgManager.reset() },
                    failures: failures,
                    otherFiles: otherFiles
                )
            } else if case .interrupted(let importedCount, let totalFiles, let failedCount) = otgManager.state {
                Color.black.opacity(0.4)
                    .edgesIgnoringSafeArea(.all)

                AppleOtgInterruptedView(
                    importedCount: importedCount,
                    totalFiles: totalFiles,
                    failedCount: failedCount,
                    onDismiss: { otgManager.reset() }
                )
            } else if case .error(let message) = otgManager.state {
                Color.black.opacity(0.4)
                    .edgesIgnoringSafeArea(.all)

                AppleOtgErrorView(
                    errorMessage: message,
                    onDismiss: { otgManager.reset() }
                )
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            // If the user granted access in Settings while the app was
            // backgrounded, start the engine + observer now.
            if authorizationStatus == .authorized || authorizationStatus == .limited {
                Task {
                    await BranchDamCoreBridge.shared.startEngineIfNeededAsync()
                    PhotoKitObserver.shared.startObserving()
                    // startObserving() is a no-op once observing, and a
                    // scan skipped while the engine was closed must run.
                    PhotoKitObserver.shared.scanForChanges()
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
