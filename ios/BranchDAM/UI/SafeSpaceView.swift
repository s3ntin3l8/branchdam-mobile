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
                    PairingPromptCard(
                        title: "Pair this device",
                        message: "This device isn't paired with a branchDAM server yet. Pair it in Settings by scanning the server's QR code to reclaim space.",
                        systemImage: "link.badge.plus"
                    )
                    .padding(.horizontal)
                } else if needsRepair {
                    PairingPromptCard(
                        title: "Re-pair this device",
                        message: "The server rejected this device's credentials. Pair again with a new QR code in Settings to resume reclaiming space.",
                        systemImage: "exclamationmark.triangle.fill",
                        titleColor: .red
                    )
                    .padding(.horizontal)
                }

                VStack(spacing: 8) {
                    Text("\(reclaimableMB) MB")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .foregroundColor(.accentColor)
                    Text("Reclaimable Storage")
                        .font(.headline)
                    Text("\(verifiedCount) items backed up")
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

    nonisolated static func fetchCandidates(
        statusesProvider: (() -> [String: String])? = nil,
        offloadedChecker: ((String) -> Bool)? = nil,
        mockAssets: [(id: String, estimatedSize: Int64)]? = nil
    ) -> (candidates: [SafeSpaceCandidate], verifiedNum: Int, resultMB: Int) {
        var foundCandidates = [SafeSpaceCandidate]()
        let allStatuses = statusesProvider?() ?? BranchDamCoreBridge.shared.getAllMediaStatuses()
        let checkOffloaded = offloadedChecker ?? { BranchDamCoreBridge.shared.isMediaOffloaded(localID: $0) }
        var totalBytes: Int64 = 0
        var verifiedNum = 0

        let processAsset: (String, Int64) -> Void = { id, estimatedSize in
            let metaLocalId = "ph://\(id)"
            let primaryStatus = allStatuses[id] ?? allStatuses[metaLocalId] ?? "NOT_ENQUEUED"
            let isOffloaded = primaryStatus == "OFFLOADED" || checkOffloaded(id)
            let isBackedUp = primaryStatus == "COMPLETED" || isOffloaded

            if isBackedUp {
                let size = estimatedSize > 0 ? estimatedSize : Int64(5 * 1024 * 1024)
                foundCandidates.append(SafeSpaceCandidate(localId: id, sizeBytes: size, isVerified: true))
                totalBytes += size
                verifiedNum += 1
            }
        }

        if let mockAssets {
            for mock in mockAssets {
                processAsset(mock.id, mock.estimatedSize)
            }
        } else {
            let fetchResult = PHAsset.fetchAssets(with: PhotoKitAssetFetch.options(for: .discovery))
            fetchResult.enumerateObjects { asset, _, _ in
                let id = asset.localIdentifier
                let estimatedSize = Int64(asset.pixelWidth * asset.pixelHeight * 3 / 4)
                processAsset(id, estimatedSize)
            }
        }

        let resultMB = Int(totalBytes / (1024 * 1024))
        return (foundCandidates, verifiedNum, resultMB)
    }
}
