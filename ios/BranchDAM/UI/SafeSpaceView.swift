import Photos
import SwiftUI

@MainActor
public struct SafeSpaceView: View {
    @State private var isReclaimed = false
    @State private var isProcessing = false
    @State private var candidateList: [SafeSpaceCandidate] = []
    @State private var keptMessage: String? = nil
    @State private var kind: FreeUpKind = .everything
    @State private var oldestTarget: FreeUpTarget = .gigabytes
    @State private var largestTarget: FreeUpTarget = .gigabytes
    @State private var amount: String = "5"
    @State private var rawIdsWithJpeg: Set<String> = []
    /// The selection for the picked mode, recomputed only when an input changes (not on every render).
    @State private var preview: [SafeSpaceCandidate] = []

    @AppStorage(BranchDamKeys.serverUrl.rawValue) private var serverUrl = ""
    @AppStorage(BranchDamKeys.pairedServerUrl.rawValue) private var pairedServerUrl = ""
    @AppStorage(BranchDamKeys.syncAuthFailedAt.rawValue) private var syncAuthFailedAt: Double = 0

    public init() {}

    private var target: FreeUpTarget { kind == .oldest ? oldestTarget : largestTarget }

    /// What the picked mode would free. "Free Up" sends exactly this list to the reclaim gate.
    private func updatePreview() {
        guard let mode = FreeUpKind.mode(kind: kind, target: target, amount: amount) else {
            preview = []
            return
        }
        preview = FreeUpSelection.select(mode: mode, from: candidateList, rawIdsWithJpeg: rawIdsWithJpeg)
    }

    private var previewMB: Int { Int(FreeUpSelection.totalBytes(preview) / (1024 * 1024)) }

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
                    Text("\(previewMB) MB")
                        .font(.system(size: 48, weight: .bold, design: .rounded))
                        .foregroundColor(.accentColor)
                    Text("Reclaimable Storage")
                        .font(.headline)
                    Text("\(preview.count) items backed up")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .padding(.top, 40)

                modePicker
                    .padding(.horizontal)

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
                .disabled(isReclaimed || isProcessing || preview.isEmpty)
                .padding()
            }
            .navigationTitle("Safe Space")
            .onAppear { loadCandidates() }
            .onChange(of: candidateList) { _, _ in updatePreview() }
            .onChange(of: rawIdsWithJpeg) { _, _ in updatePreview() }
            .onChange(of: kind) { _, _ in updatePreview() }
            .onChange(of: oldestTarget) { _, _ in updatePreview() }
            .onChange(of: largestTarget) { _, _ in updatePreview() }
            .onChange(of: amount) { _, new in
                // Same cap as Android: more digits is never a sensible amount.
                if new.count > FreeUpKind.maxAmountLength { amount = String(new.prefix(FreeUpKind.maxAmountLength)) }
                updatePreview()
            }
        }
    }

    /// A LocalizedStringKey (not a String) so the title is looked up in
    /// Localizable.strings like the other literals.
    private var reclaimButtonTitle: LocalizedStringKey {
        if isReclaimed { return "Storage Reclaimed" }
        if isProcessing { return "Reclaiming…" }
        return "Free Up \(previewMB) MB"
    }

    @ViewBuilder private var modePicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Free up", selection: $kind) {
                Text("Everything safe").tag(FreeUpKind.everything)
                Text("Oldest first").tag(FreeUpKind.oldest)
                Text("Largest videos").tag(FreeUpKind.largestVideos)
                Text("RAW of RAW+JPEG").tag(FreeUpKind.rawPairs)
            }
            .pickerStyle(.menu)
            .onChange(of: kind) { _, _ in
                amount = target.defaultAmount
                if kind == .rawPairs { loadRawPairs() }
            }

            if kind == .oldest || kind == .largestVideos {
                Picker("Target", selection: kind == .oldest ? $oldestTarget : $largestTarget) {
                    Text("Free X GB").tag(FreeUpTarget.gigabytes)
                    if kind == .oldest {
                        Text("Older than N months").tag(FreeUpTarget.months)
                    } else {
                        Text("Top N").tag(FreeUpTarget.count)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: oldestTarget) { _, new in amount = new.defaultAmount }
                .onChange(of: largestTarget) { _, new in amount = new.defaultAmount }
                TextField("Amount", text: $amount)
                    .keyboardType(.decimalPad)
                    .textFieldStyle(.roundedBorder)
            }

            if kind == .rawPairs {
                Text("Deletes the RAW where the phone also has the matching JPEG. The JPEG stays; the RAW is safe on the server.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }

            if kind != .everything {
                previewSummary
            }
        }
    }

    @ViewBuilder private var previewSummary: some View {
        let items = preview
        if items.isEmpty {
            Text("Nothing matches.").font(.footnote).foregroundColor(.secondary)
        } else {
            let dates = items.compactMap(\.creationDate)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(items.count) items · \(Self.sizeText(FreeUpSelection.totalBytes(items)))")
                    .font(.subheadline)
                if let first = dates.min(), let last = dates.max() {
                    Text("\(first.formatted(date: .abbreviated, time: .omitted)) – \(last.formatted(date: .abbreviated, time: .omitted))")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
                if kind == .largestVideos {
                    ForEach(items.prefix(50), id: \.localId) { video in
                        Text("\(video.filename) · \(Self.sizeText(video.sizeBytes)) · \(Self.durationText(video.duration)) · \(video.creationDate?.formatted(date: .abbreviated, time: .omitted) ?? "")")
                            .font(.footnote)
                    }
                }
            }
        }
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(max(seconds, 0))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// Asks the core which RAWs have a same-name JPEG (all photos count, backed up or not).
    private func loadRawPairs() {
        Task {
            let ids = await Task.detached(priority: .userInitiated) {
                BranchDamCoreBridge.shared.rawIdsWithJpeg(items: Self.fetchPairInputs())
            }.value
            self.rawIdsWithJpeg = ids
        }
    }

    private func reclaim() {
        // The preview's own list: what the screen shows is what is sent to the gate.
        let candidates = preview
        guard !candidates.isEmpty else { return }
        isProcessing = true
        keptMessage = nil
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
            if self.kind == .rawPairs { self.loadRawPairs() }
        }
    }

    private func loadCandidates() {
        Task {
            let (foundCandidates, _, _) = await Task.detached(priority: .userInitiated) {
                Self.fetchCandidates()
            }.value
            self.candidateList = foundCandidates
        }
    }

    /// Every photo on the phone as a pairing input: the JPEG counts whatever its backup state.
    /// PhotoKit has no folders, so every photo shares one (empty) folder.
    nonisolated static func fetchPairInputs() -> [(id: String, folder: String, name: String)] {
        var out = [(id: String, folder: String, name: String)]()
        let options = PhotoKitAssetFetch.options(for: .discovery)
        PHAsset.fetchAssets(with: .image, options: options).enumerateObjects { asset, _, _ in
            if let name = PHAssetResource.assetResources(for: asset).first?.originalFilename {
                out.append((id: asset.localIdentifier, folder: "", name: name))
            }
        }
        return out
    }

    /// PhotoKit's undocumented `fileSize` key. KVC on a missing key raises an uncatchable
    /// NSUnknownKeyException, so ask first and let the caller fall back to the pixel estimate.
    nonisolated private static func reportedFileSize(_ resource: PHAssetResource) -> Int64? {
        guard resource.responds(to: NSSelectorFromString("fileSize")) else { return nil }
        return (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    struct MockCandidateAsset: Sendable {
        let id: String
        let estimatedSize: Int64
        let hasPairedVideo: Bool
        let hasAlternatePhoto: Bool
        let hasEdit: Bool
        let creationDate: Date?
        let isVideo: Bool
        let duration: TimeInterval
        let filename: String

        init(
            id: String, estimatedSize: Int64, hasPairedVideo: Bool = false, hasAlternatePhoto: Bool = false, hasEdit: Bool = false,
            creationDate: Date? = nil, isVideo: Bool = false, duration: TimeInterval = 0, filename: String = ""
        ) {
            self.creationDate = creationDate
            self.isVideo = isVideo
            self.duration = duration
            self.filename = filename
            self.id = id
            self.estimatedSize = estimatedSize
            self.hasPairedVideo = hasPairedVideo
            self.hasAlternatePhoto = hasAlternatePhoto
            self.hasEdit = hasEdit
        }
    }

    nonisolated static func fetchCandidates(
        statusesProvider: (() -> [String: String]?)? = nil,
        mockAssets: [MockCandidateAsset]? = nil
    ) -> (candidates: [SafeSpaceCandidate], verifiedNum: Int, resultMB: Int) {
        var foundCandidates = [SafeSpaceCandidate]()
        guard let allStatuses = statusesProvider?() ?? BranchDamCoreBridge.shared.loadAllMediaStatuses() else {
            return (candidates: [], verifiedNum: 0, resultMB: 0)
        }
        var totalBytes: Int64 = 0
        var verifiedNum = 0

        let processAsset: (MockCandidateAsset) -> Void = { asset in
            let id = asset.id
            let estimatedSize = asset.estimatedSize
            let hasPairedVideo = asset.hasPairedVideo
            let hasAlternatePhoto = asset.hasAlternatePhoto
            let hasEdit = asset.hasEdit
            let metaLocalId = "ph://\(id)"
            var primaryStatus = allStatuses[id] ?? allStatuses[metaLocalId] ?? "NOT_ENQUEUED"
            if hasPairedVideo {
                let pvId = AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id)
                let pvStatus = allStatuses[pvId] ?? allStatuses["ph://\(pvId)"] ?? "NOT_ENQUEUED"
                primaryStatus = GalleryViewModel.combinedBackupStatus(primary: primaryStatus, alternate: pvStatus)
            }
            let backupStatus = GalleryViewModel.effectiveBackupStatus(
                id: id,
                hasAlternatePhoto: hasAlternatePhoto,
                hasEdit: hasEdit,
                primaryStatus: primaryStatus,
                allStatuses: allStatuses
            )
            let isBackedUp = backupStatus == "COMPLETED" || backupStatus == "OFFLOADED"

            if isBackedUp {
                let size = estimatedSize > 0 ? estimatedSize : Int64(5 * 1024 * 1024)
                foundCandidates.append(SafeSpaceCandidate(
                    localId: id, sizeBytes: size, isVerified: true,
                    creationDate: asset.creationDate, isVideo: asset.isVideo,
                    duration: asset.duration, filename: asset.filename
                ))
                totalBytes += size
                verifiedNum += 1
            }
        }

        if let mockAssets {
            for mock in mockAssets {
                processAsset(mock)
            }
        } else {
            let fetchResult = PHAsset.fetchAssets(with: PhotoKitAssetFetch.options(for: .discovery))
            fetchResult.enumerateObjects { asset, _, _ in
                let id = asset.localIdentifier
                let resources = PHAssetResource.assetResources(for: asset)
                let types = resources.map(\.type)
                let hasPairedVideo = types.contains(.pairedVideo) || asset.mediaSubtypes.contains(.photoLive)
                let hasAlternatePhoto = AssetResourcePlan.alternatePhotoIndex(of: types) != nil
                let hasEdit = AssetResourcePlan.editIndex(of: types) != nil
                // The real file size when PhotoKit reports it (the largest-videos mode needs it),
                // else a pixel-count estimate.
                let primary = AssetResourcePlan.primaryIndex(of: types).flatMap { resources.indices.contains($0) ? resources[$0] : nil }
                    ?? resources.first
                let reported = primary.flatMap { Self.reportedFileSize($0) }
                let estimatedSize = reported ?? Int64(asset.pixelWidth * asset.pixelHeight * 3 / 4)
                processAsset(MockCandidateAsset(
                    id: id, estimatedSize: estimatedSize,
                    hasPairedVideo: hasPairedVideo, hasAlternatePhoto: hasAlternatePhoto, hasEdit: hasEdit,
                    creationDate: asset.creationDate, isVideo: asset.mediaType == .video,
                    duration: asset.duration, filename: primary?.originalFilename ?? ""
                ))
            }
        }

        let resultMB = Int(totalBytes / (1024 * 1024))
        return (foundCandidates, verifiedNum, resultMB)
    }
}

enum FreeUpKind: Hashable {
    case everything, oldest, largestVideos, rawPairs

    /// Digits accepted in the Amount field (as on Android).
    static let maxAmountLength = 8
    /// Upper bound for a parsed amount; 1e6 GB is ~1e15 bytes, far inside Int64.
    static let maxAmount: Double = 1_000_000

    /// The mode the picker describes, or nil while the amount is not a positive number.
    static func mode(kind: FreeUpKind, target: FreeUpTarget, amount: String) -> FreeUpMode? {
        let parsed = Double(amount.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        // Clamped so the Int/Int64 conversions below can never trap on a huge typed number.
        let number: Double? = parsed.flatMap { $0 > 0 && $0.isFinite ? min($0, FreeUpKind.maxAmount) : nil }
        let bytes = number.map { Int64($0 * 1024 * 1024 * 1024) }
        switch kind {
        case .everything: return .everything
        case .rawPairs: return .rawOfPairs
        case .oldest:
            if target == .months {
                guard let n = number.map({ Int($0) }), n > 0 else { return nil }
                return FreeUpMode.olderThanMonths(n)
            }
            return bytes.map { FreeUpMode.oldestByBytes($0) }
        case .largestVideos:
            if target == .count {
                guard let n = number.map({ Int($0) }), n > 0 else { return nil }
                return FreeUpMode.largestVideosByCount(n)
            }
            return bytes.map { FreeUpMode.largestVideosByBytes($0) }
        }
    }
}

enum FreeUpTarget: Hashable {
    case gigabytes, months, count

    var defaultAmount: String {
        switch self {
        case .gigabytes: return "5"
        case .months: return "12"
        case .count: return "10"
        }
    }
}
