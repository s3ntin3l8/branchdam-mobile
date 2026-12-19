import SwiftUI
import UserNotifications
import Photos

@main
struct BranchDAMApp: App {

    init() {
        // Before any view reads PairingStatus.isPaired: an install that
        // was set up before the confirmed URL existed keeps counting as
        // paired.
        PairingStatus.migrateIfNeeded()

        let authorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)

        // Only initialize engine and start observing if camera-roll
        // access has already been granted. WelcomeView handles the
        // first-launch permission request flow.
        if authorizationStatus == .authorized || authorizationStatus == .limited {
            BranchDamCoreBridge.shared.startEngineIfNeeded()
            PhotoKitObserver.shared.startObserving()
        }

        BackgroundSyncManager.shared.registerBackgroundTasks()
        // Notification actions are only delivered to the center's
        // delegate; install it before launch finishes so an action that
        // relaunched the app is delivered too.
        UNUserNotificationCenter.current().delegate = ImportNotificationDelegate.shared
        AppleCameraRollImportNotifier.shared.registerNotificationCategories()
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in }
            }
        }
    }

    @AppStorage(BranchDamKeys.themeMode.rawValue) private var themeMode = "system"
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if OnboardingState.shouldSkipWelcome(
                    status: PHPhotoLibrary.authorizationStatus(for: .readWrite)
                ) {
                    ContentView()
                } else {
                    WelcomeView()
                }
            }
            .preferredColorScheme(resolvedColorScheme)
            // Picks up an unfinished camera-roll backfill, on launch and on
            // every return to the foreground.
            .onAppear { CameraRollBackfill.shared.resumeIfAppActive() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                CameraRollBackfill.shared.resume()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // The background sync task only runs if one is scheduled;
            // the task handler reschedules itself, but something has to
            // submit the first request. Leaving the app is the moment
            // pending uploads most need it.
            if phase == .background {
                BackgroundSyncManager.shared.scheduleBackgroundSync()
            }
            // Telemetry outside a sync batch; the core sends at most one
            // per 15 minutes.
            if phase == .active {
                DispatchQueue.global(qos: .utility).async {
                    BackgroundSyncManager.shared.reportTelemetryIfDue()
                }
            }
        }
    }

    private var resolvedColorScheme: ColorScheme? {
        switch themeMode {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }
}
