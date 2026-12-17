import SwiftUI
import Photos

public struct ContentView: View {
    @ObservedObject private var otgManager = AppleOtgIngestManager.shared
    @State private var authorizationStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var selectedTab: Int
    @State private var limitedBannerDismissed = false

    public init(initialTab: Int = 0) {
        _selectedTab = State(initialValue: initialTab)
    }

    public var body: some View {
        ZStack {
            TabView(selection: $selectedTab) {
                AuditTriageView()
                    .tabItem {
                        Label("Lineage", systemImage: "point.3.filled.connected.trianglepath.dotted")
                    }
                    .tag(0)

                GalleryView()
                    .tabItem {
                        Label("Gallery", systemImage: "photo.stack")
                    }
                    .tag(1)

                SyncStatusView()
                    .tabItem {
                        Label("Sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .tag(2)

                SafeSpaceView()
                    .tabItem {
                        Label("Safe Space", systemImage: "sparkles.rectangle.stack")
                    }
                    .tag(3)

                ServerGalleryView()
                    .tabItem {
                        Label("Server", systemImage: "cloud.fill")
                    }
                    .tag(5)

                QrPairingView()
                    .tabItem {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .tag(4)
            }
            .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSettings)) { _ in
                selectedTab = 4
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
            } else if case .completed(let importedCount, let totalBytes, let failures) = otgManager.state {
                Color.black.opacity(0.4)
                    .edgesIgnoringSafeArea(.all)

                AppleOtgCompletedView(
                    importedCount: importedCount,
                    totalBytes: totalBytes,
                    onDismiss: { otgManager.reset() },
                    failures: failures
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
