import Photos
import SwiftUI

@MainActor
public struct SafeSpaceView: View {
    @State private var reclaimableMB: Int = 0
    @State private var verifiedCount: Int = 0
    @State private var isReclaimed = false
    @State private var isProcessing = false
    @State private var candidateList: [SafeSpaceCandidate] = []
    @State private var keptMessage: String? = nil

    @AppStorage(BranchDamKeys.serverUrl.rawValue) private var serverUrl = ""
    @AppStorage(BranchDamKeys.pairedServerUrl.rawValue) private var pairedServerUrl = ""
    @AppStorage(BranchDamKeys.syncAuthFailedAt.rawValue) private var syncAuthFailedAt: Double = 0

    public init() {}

    private var isPaired: Bool {
        PairingStatus.isPaired(serverUrl: serverUrl, pairedServerUrl: pairedServerUrl)
    }

    private var needsRepair: Bool {
        syncAuthFailedAt > 0
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                if !isPaired {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Pair this device", systemImage: "link.badge.plus")
                            .font(.headline)
                        Text("This device isn't paired with a branchDAM server yet. Pair it in Settings by scanning the server's QR code to reclaim space.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Button("Go to Settings") {
                            NotificationCenter.default.post(name: .branchdamSwitchToSettings, object: nil)
                        }
                        .font(.caption.bold())
                        .padding(.top, 2)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                    .padding(.horizontal)
                } else if needsRepair {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Re-pair this device", systemImage: "exclamationmark.triangle.fill")
                            .font(.headline)
                            .foregroundColor(.red)
                        Text("The server rejected this device's credentials. Pair again with a new QR code in Settings to resume reclaiming space.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Button("Go to Settings") {
                            NotificationCenter.default.post(name: .branchdamSwitchToSettings, object: nil)
                        }
                        .font(.caption.bold())
                        .padding(.top, 2)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground))
                    .cornerRadius(12)
                    .padding(.horizontal)
                }

                VStack(spacing: 8) {
                    Text("\(reclaimableMB) MB")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .foregroundColor(.accentColor)
                    Text("Reclaimable Storage")
                        .font(.headline)
                    Text("\(verifiedCount) items safely archived to Tier 3 NAS")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 40)

                Spacer()

                if let keptMessage {
                    Text(keptMessage)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                }

                Button(action: {
                    reclaim()
                }) {
                    Text(reclaimButtonTitle)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(isReclaimed ? Color.green : Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(16)
                }
                .disabled(isReclaimed || isProcessing || reclaimableMB == 0)
                .padding()
            }
            .navigationTitle("Safe Space")
            .onAppear { loadCandidates() }
        }
    }

    /// A LocalizedStringKey (not a String) so the title is looked up in
    /// Localizable.strings like the other literals.
    private var reclaimButtonTitle: LocalizedStringKey {
        if isReclaimed { return "Storage Reclaimed" }
        if isProcessing { return "Reclaiming…" }
        return "Free Up \(reclaimableMB) MB"
    }

    private func reclaim() {
        guard !candidateList.isEmpty else { return }
        isProcessing = true
        keptMessage = nil
        let candidates = candidateList
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                AppleSafeSpaceManager.reclaimSafeSpace(candidates: candidates)
            }.value
            self.isProcessing = false
            self.keptMessage = report.keptReasons.first.map {
                String(localized: "Kept \(report.keptReasons.count): \($0)")
            }
            if report.reclaimedCount > 0 {
                self.isReclaimed = true
            }
            self.loadCandidates()
        }
    }

    private func loadCandidates() {
        Task {
            let (foundCandidates, verifiedNum, resultMB) = await Task.detached(priority: .userInitiated) {
                Self.fetchCandidates()
            }.value
            self.candidateList = foundCandidates
            self.verifiedCount = verifiedNum
            self.reclaimableMB = resultMB
        }
    }

    nonisolated private static func fetchCandidates() -> (candidates: [SafeSpaceCandidate], verifiedNum: Int, resultMB: Int) {
        var foundCandidates = [SafeSpaceCandidate]()
        let fetchResult = PHAsset.fetchAssets(with: PhotoKitAssetFetch.options(for: .discovery))
        var totalBytes: Int64 = 0
        var verifiedNum = 0

        fetchResult.enumerateObjects { asset, _, _ in
            // Same local ID the gallery reclaim marks offloaded.
            let id = asset.localIdentifier
            if BranchDamCoreBridge.shared.isMediaOffloaded(localID: id) {
                let estimatedSize = Int64(asset.pixelWidth * asset.pixelHeight * 3 / 4)
                let size = estimatedSize > 0 ? estimatedSize : Int64(5 * 1024 * 1024)
                foundCandidates.append(SafeSpaceCandidate(localId: id, sizeBytes: size, isVerified: true))
                totalBytes += size
                verifiedNum += 1
            }
        }

        let resultMB = Int(totalBytes / (1024 * 1024))
        return (foundCandidates, verifiedNum, resultMB)
    }
}
