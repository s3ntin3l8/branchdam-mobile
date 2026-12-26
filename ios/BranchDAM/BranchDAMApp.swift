import SwiftUI
import UserNotifications
import Photos

/// What opening the app does with the engine and the camera roll. The engine
/// opens whatever the photo access is: pairing, the Server tab and card
/// imports work without it (#612). Only observing the library needs access.
enum EngineLaunch {
    static func canObserveLibrary(_ status: PHAuthorizationStatus) -> Bool {
        status == .authorized || status == .limited
    }

    /// At launch: the engine is open before the first view reads it.
    static func launch(
        status: PHAuthorizationStatus,
        openEngine: () -> Void = { BranchDamCoreBridge.shared.startEngineIfNeeded() },
        startObserving: () -> Void = { PhotoKitObserver.shared.startObserving() }
    ) {
        openEngine()
        if canObserveLibrary(status) {
            startObserving()
        }
    }

    /// On return to the foreground. Opening blocks, so it runs off the main actor.
    @MainActor
    static func foreground(
        status: PHAuthorizationStatus,
        openEngine: () async -> Void = { await BranchDamCoreBridge.shared.startEngineIfNeededAsync() },
        startObserving: () -> Void = { PhotoKitObserver.shared.startObserving() },
        scanForChanges: () -> Void = { PhotoKitObserver.shared.scanForChanges() }
    ) async {
        await openEngine()
        if canObserveLibrary(status) {
            startObserving()
            // startObserving() is a no-op once observing, and a scan
            // skipped while the engine was closed must run.
            scanForChanges()
        }
    }
}

@main
struct BranchDAMApp: App {

    init() {
        // Before any view reads PairingStatus.isPaired: an install that
        // was set up before the confirmed URL existed keeps counting as
        // paired.
        PairingStatus.migrateIfNeeded()

        // Before the first grant or scan, so a limited grant made later is
        // told apart from one this app never saw begin.
        CameraRollCursorStore().observeAccess(.current)

        // Observes only if camera-roll access has already been granted.
        // WelcomeView handles the first-launch permission request flow.
        EngineLaunch.launch(status: PHPhotoLibrary.authorizationStatus(for: .readWrite))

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
            .onAppear {
                    CameraRollBackfill.shared.resumeIfAppActive()
                    AppleCameraRollImportNotifier.shared.resumeDeferredIfAppActive()
                }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                CameraRollCursorStore().observeAccess(.current)
                CameraRollBackfill.shared.resume()
                AppleCameraRollImportNotifier.shared.resumeDeferred()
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
