import AVFoundation
import SwiftUI
import VisionKit

/// What the scan sheet shows, from what the device can do and the camera
/// permission.
enum QrScanSheetState: Equatable {
    /// The device cannot run the data scanner.
    case unsupported
    /// Camera access has not been asked for yet.
    case requestingAccess
    case scanning
    case denied
    /// The camera is blocked by Screen Time or device management.
    case restricted

    static func resolve(isSupported: Bool, authorization: AVAuthorizationStatus) -> QrScanSheetState {
        guard isSupported else { return .unsupported }
        switch authorization {
        case .authorized: return .scanning
        case .notDetermined: return .requestingAccess
        case .restricted: return .restricted
        case .denied: return .denied
        @unknown default: return .denied
        }
    }

    /// What to say when the scanner fails although its state allowed
    /// scanning. The framework's errors have no readable description.
    static func startFailureMessage(for error: Error) -> LocalizedStringKey {
        switch error as? DataScannerViewController.ScanningUnavailable {
        case .unsupported:
            return "QR scanning requires a device with a camera."
        case .cameraRestricted:
            return "The camera is restricted on this device, for example by Screen Time or device management. Enter the server details manually."
        default:
            return "The camera could not be started. Try again, or enter the server details manually."
        }
    }
}

/// Sheet that presents a live QR code scanner and calls back with the
/// parsed `ApplePairingConfig` on a successful `branchdam://` scan.
/// When the camera cannot be used it says why and offers manual entry:
/// `onEnterManually` runs before the sheet closes if the user picks it. A
/// caller that is itself the manual entry form passes `{}`.
public struct QrScanSheet: View {
    public let onScanned: (ApplePairingConfig) -> Void
    private let onEnterManually: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var authorization = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var startError: LocalizedStringKey?
    @State private var showsInvalidCode = false

    public init(
        onEnterManually: @escaping () -> Void,
        onScanned: @escaping (ApplePairingConfig) -> Void
    ) {
        self.onEnterManually = onEnterManually
        self.onScanned = onScanned
    }

    public var body: some View {
        NavigationStack {
            content
                .navigationTitle("Scan QR Code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    // The user may have changed the permission in Settings.
                    guard phase == .active else { return }
                    authorization = AVCaptureDevice.authorizationStatus(for: .video)
                    // Try the camera again after a failed start.
                    startError = nil
                }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch QrScanSheetState.resolve(
            isSupported: DataScannerViewController.isSupported,
            authorization: authorization
        ) {
        case .unsupported:
            unavailable(
                Text("QR scanning requires a device with a camera."),
                offersSettings: false
            )
        case .requestingAccess:
            ProgressView()
                .task {
                    _ = await AVCaptureDevice.requestAccess(for: .video)
                    authorization = AVCaptureDevice.authorizationStatus(for: .video)
                }
        case .denied:
            unavailable(
                Text("branchDAM is not allowed to use the camera. Allow it in Settings, or enter the server details manually."),
                offersSettings: true
            )
        case .restricted:
            unavailable(
                Text("The camera is restricted on this device, for example by Screen Time or device management. Enter the server details manually."),
                offersSettings: true
            )
        case .scanning:
            if let startError {
                unavailable(
                    Text(startError),
                    offersSettings: true
                )
            } else {
                scanner
            }
        }
    }

    private var scanner: some View {
        DataScannerRepresentable(
            onScanned: { config in
                onScanned(config)
                dismiss()
            },
            onInvalidCode: { showsInvalidCode = $0 },
            onFailed: { startError = QrScanSheetState.startFailureMessage(for: $0) }
        )
        .ignoresSafeArea(edges: .bottom)
        .overlay(alignment: .bottom) {
            if showsInvalidCode {
                Text("This is not a branchDAM pairing code.")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .padding()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding()
            }
        }
    }

    private func unavailable(_ reason: Text, offersSettings: Bool) -> some View {
        ContentUnavailableView {
            Label("Scanner Unavailable", systemImage: "qrcode.viewfinder")
        } description: {
            reason
        } actions: {
            if offersSettings {
                Button("Open Settings") {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
                .buttonStyle(.borderedProminent)
            }
            Button("Enter Manually") {
                onEnterManually()
                dismiss()
            }
        }
    }
}

private struct DataScannerRepresentable: UIViewControllerRepresentable {
    let onScanned: (ApplePairingConfig) -> Void
    let onInvalidCode: (Bool) -> Void
    let onFailed: (Error) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onScanned: onScanned, onInvalidCode: onInvalidCode, onFailed: onFailed)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        DispatchQueue.main.async {
            do {
                try scanner.startScanning()
            } catch {
                context.coordinator.onFailed(error)
            }
        }
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onScanned: (ApplePairingConfig) -> Void
        let onInvalidCode: (Bool) -> Void
        let onFailed: (Error) -> Void
        private var scanned = false

        init(
            onScanned: @escaping (ApplePairingConfig) -> Void,
            onInvalidCode: @escaping (Bool) -> Void,
            onFailed: @escaping (Error) -> Void
        ) {
            self.onScanned = onScanned
            self.onInvalidCode = onInvalidCode
            self.onFailed = onFailed
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            guard !scanned else { return }
            for item in addedItems {
                guard case .barcode(let code) = item else { continue }
                if let value = code.payloadStringValue,
                   let config = AppleQrParser.parse(uriString: value) {
                    scanned = true
                    dataScanner.stopScanning()
                    onScanned(config)
                    return
                }
                onInvalidCode(true)
            }
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didRemove removedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            if allItems.isEmpty { onInvalidCode(false) }
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            onFailed(error)
        }
    }
}
