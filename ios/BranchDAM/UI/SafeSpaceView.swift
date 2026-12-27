import Photos
import SwiftUI

@MainActor
public struct SafeSpaceView: View {
    @State private var isLoading = false
    @State private var isProcessing = false
    @State private var groups: [SafeSpaceGroup] = []
    @State private var selectedKeys: Set<String> = []
    @State private var notYetSafe: [(reason: NotYetSafeReason, count: Int)] = []
    @State private var notYetSafeCount = 0
    @State private var loadError: String? = nil
    @State private var reclaimMessage: String? = nil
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

    @Environment(\.dismiss) private var dismiss

    public init() {}

    /// Lets a test hold the screen in the mid-reclaim state.
    init(isProcessing: Bool) {
        _isProcessing = State(initialValue: isProcessing)
    }

    private var target: FreeUpTarget { kind == .oldest ? oldestTarget : largestTarget }

    /// What the picked mode would free from the selected groups.
    /// "Free Up" sends exactly this list to the reclaim gate.
    private func updatePreview() {
        let pool = selectedItems(groups, selectedKeys: selectedKeys)
        guard let mode = FreeUpKind.mode(kind: kind, target: target, amount: amount) else {
            preview = []
            return
        }
        preview = FreeUpSelection.select(mode: mode, from: pool, rawIdsWithJpeg: rawIdsWithJpeg)
    }

    private var previewBytes: Int64 { FreeUpSelection.totalBytes(preview) }
    private var previewMB: Int { Int(previewBytes / (1024 * 1024)) }

    private var isPaired: Bool {
        PairingStatus.isPaired(serverUrl: serverUrl, pairedServerUrl: pairedServerUrl)
    }

    private var needsRepair: Bool {
        syncAuthFailedAt > 0
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if !isPaired {
                            PairingPromptCard(
                                title: "Pair this device",
                                message: "This device isn't paired with a branchDAM server yet. Pair it in Settings by scanning the server's QR code to reclaim space.",
                                systemImage: "link.badge.plus"
                            )
                        } else if needsRepair {
                            PairingPromptCard(
                                title: "Re-pair this device",
                                message: "The server rejected this device's credentials. Pair again with a new QR code in Settings to resume reclaiming space.",
                                systemImage: "exclamationmark.triangle.fill",
                                titleColor: .red
                            )
                        }

                        VStack(spacing: 8) {
                            Text("\(previewMB) MB")
                                .font(.system(size: 48, weight: .bold, design: .rounded))
                                .foregroundColor(.accentColor)
                            if isLoading {
                                Text("Checking archive status…")
                                    .font(.headline)
                                    .foregroundColor(.secondary)
                            } else {
                                Text("Reclaimable Storage")
                                    .font(.headline)
                                Text("\(preview.count) items verified on server")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)
                                if notYetSafeCount > 0 {
                                    Text("\(notYetSafeCount) not yet safe")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 16)

                        if let loadError {
                            Text(loadError)
                                .font(.footnote)
                                .foregroundColor(.red)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding()
                                .background(Color.red.opacity(0.1))
                                .cornerRadius(12)
                        }

                        if !isLoading && !groups.isEmpty {
                            modePicker

                            if kind == .everything {
                                Text("What would be freed")
                                    .font(.headline)
                                ForEach(groups) { group in
                                    SafeSpaceGroupCard(
                                        group: group,
                                        selected: selectedKeys.contains(group.key),
                                        enabled: !isProcessing,
                                        onToggle: { toggleGroup(group.key) }
                                    )
                                }
                            }
                        }

                        if !isLoading && !notYetSafe.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Not yet safe")
                                    .font(.headline)
                                ForEach(notYetSafe, id: \.reason) { entry in
                                    Text("\(entry.count) × \(Self.notYetSafeLabel(entry.reason))")
                                        .font(.footnote)
                                        .foregroundColor(.secondary)
                                }
                            }
                        }

                        if let reclaimMessage {
                            Text(reclaimMessage)
                                .font(.footnote)
                                .foregroundColor(.secondary)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 12)
                }

                Button(action: {
                    reclaim()
                }) {
                    Text(reclaimButtonTitle)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(preview.isEmpty || isLoading || isProcessing ? Color.accentColor.opacity(0.5) : Color.accentColor)
                        .foregroundColor(.white)
                        .cornerRadius(16)
                }
                .disabled(isLoading || isProcessing || preview.isEmpty)
                .padding()
            }
            .navigationTitle("Safe Space")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                        // Closing mid-reclaim would lose its result and
                        // allow a second one to be started.
                        .disabled(isProcessing)
                }
            }
            .onAppear { loadCandidates() }
            .onChange(of: groups) { _, _ in updatePreview() }
            .onChange(of: selectedKeys) { _, _ in updatePreview() }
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
        .interactiveDismissDisabled(isProcessing)
        // This screen is a sheet: close it so the requested tab shows. Not
        // mid-reclaim: dismiss() ignores interactiveDismissDisabled.
        .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSettings)) { _ in dismissUnlessProcessing() }
        .onReceive(NotificationCenter.default.publisher(for: .branchdamSwitchToSync)) { _ in dismissUnlessProcessing() }
    }

    private func dismissUnlessProcessing() {
        if !isProcessing { dismiss() }
    }

    /// A LocalizedStringKey (not a String) so the title is looked up in
    /// Localizable.strings like the other literals.
    private var reclaimButtonTitle: LocalizedStringKey {
        if isProcessing { return "Reclaiming…" }
        return "Free Up \(previewMB) MB"
    }

    private func toggleGroup(_ key: String) {
        if selectedKeys.contains(key) {
            selectedKeys.remove(key)
        } else {
            selectedKeys.insert(key)
        }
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

    private static func notYetSafeLabel(_ reason: NotYetSafeReason) -> String {
        switch reason {
        case .notVerified:
            return String(localized: "Not verified yet — the server has not confirmed the hash.")
        case .notArchiveCopy:
            return String(localized: "Not the archive copy — the server holds it, but not as the archive master.")
        case .trashedOnServer:
            return String(localized: "Trashed on server — it is no longer a live item there.")
        case .changedOnPhone:
            return String(localized: "Changed on phone since upload — or it cannot be compared with the server copy.")
        case .other:
            return String(localized: "Other — the server gave a reason this app does not know.")
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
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
        reclaimMessage = nil
        Task {
            let report = await Task.detached(priority: .userInitiated) {
                AppleSafeSpaceManager.reclaimSafeSpace(candidates: candidates)
            }.value
            self.isProcessing = false
            self.reclaimMessage = Self.completionMessage(for: report)
            self.loadCandidates()
            if self.kind == .rawPairs { self.loadRawPairs() }
        }
    }

    nonisolated static func completionMessage(for report: AppleSafeSpaceReport) -> String? {
        let keptText = report.keptReasons.first.map {
            String(localized: "Kept \(report.keptReasons.count): \($0)")
        }
        if report.reclaimedCount > 0 {
            let freed = String(localized: "Moved to Recently Deleted. Empty it to get the space back.")
            if let keptText {
                return "\(freed) \(keptText)"
            }
            return freed
        }
        return keptText
    }

    private func loadCandidates() {
        guard isPaired && !needsRepair else {
            isLoading = false
            loadError = nil
            groups = []
            selectedKeys = []
            notYetSafe = []
            notYetSafeCount = 0
            return
        }
        isLoading = true
        loadError = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.checkCandidates()
            }.value
            self.isLoading = false
            guard let result else {
                self.groups = []
                self.selectedKeys = []
                self.notYetSafe = []
                self.notYetSafeCount = 0
                self.loadError = String(
                    localized: "Couldn't check archive status with the branchDAM server. Nothing will be removed until it can be verified."
                )
                return
            }
            let newGroups = groupSafeSpaceByMonth(result.summary.eligible)
            self.groups = newGroups
            self.selectedKeys = Set(newGroups.map(\.key))
            self.notYetSafe = result.notYetSafe
            self.notYetSafeCount = result.summary.ineligibleCount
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
    /// NSUnknownKeyException, so ask first. Returns nil when PhotoKit does not report it.
    nonisolated static func reportedFileSize(_ resource: PHAssetResource) -> Int64? {
        guard resource.responds(to: NSSelectorFromString("fileSize")) else { return nil }
        return (resource.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    /// Sums the real `PHAssetResource` file sizes for an asset (0 if unavailable).
    nonisolated static func resourceFileSize(of resources: [PHAssetResource]) -> Int64 {
        resources.compactMap { reportedFileSize($0) }.reduce(0, +)
    }

    struct MockCandidateAsset: Sendable {
        let id: String
        let sizeBytes: Int64
        let modifiedUnix: Int64
        let hasPairedVideo: Bool
        let hasAlternatePhoto: Bool
        let hasEdit: Bool
        let creationDate: Date?
        let isVideo: Bool
        let duration: TimeInterval
        let filename: String
        let resourceIDs: [String]?
        let resourceTypes: [PHAssetResourceType]?
        let snapshot: ReclaimAssetSnapshot?

        init(
            id: String,
            estimatedSize: Int64,
            modifiedUnix: Int64 = 0,
            hasPairedVideo: Bool = false,
            hasAlternatePhoto: Bool = false,
            hasEdit: Bool = false,
            creationDate: Date? = nil,
            isVideo: Bool = false,
            duration: TimeInterval = 0,
            filename: String = "",
            resourceIDs: [String]? = nil,
            resourceTypes: [PHAssetResourceType]? = nil,
            snapshot: ReclaimAssetSnapshot? = nil
        ) {
            self.id = id
            self.sizeBytes = max(estimatedSize, 0)
            self.modifiedUnix = modifiedUnix
            self.hasPairedVideo = hasPairedVideo
            self.hasAlternatePhoto = hasAlternatePhoto
            self.hasEdit = hasEdit
            self.creationDate = creationDate
            self.isVideo = isVideo
            self.duration = duration
            self.filename = filename
            self.resourceIDs = resourceIDs
            self.resourceTypes = resourceTypes
            self.snapshot = snapshot
        }
    }

    struct CheckResult: Equatable, Sendable {
        let summary: SafeSpaceSummary
        let notYetSafe: [(reason: NotYetSafeReason, count: Int)]

        static func == (lhs: CheckResult, rhs: CheckResult) -> Bool {
            lhs.summary == rhs.summary
                && lhs.notYetSafe.count == rhs.notYetSafe.count
                && zip(lhs.notYetSafe, rhs.notYetSafe).allSatisfy { $0.reason == $1.reason && $0.count == $1.count }
        }
    }

    /// Loads backed-up local assets, asks the server via `verdictChecker` which ones
    /// are safe to reclaim, and buckets the rest. Returns `nil` when statuses cannot
    /// be read or the server check fails — no item is ever marked safe without an
    /// explicit server verdict.
    nonisolated static func checkCandidates(
        statusesProvider: (() -> [String: String]?)? = nil,
        verdictChecker: SafeSpaceCandidateChecking = BranchDamCoreBridge.shared,
        mockAssets: [MockCandidateAsset]? = nil,
        editHashHandler: ((String, ReclaimAssetSnapshot) -> String?)? = nil,
        recordedHashHandler: ((String) -> String?)? = nil
    ) -> CheckResult? {
        guard let allStatuses = statusesProvider?() ?? BranchDamCoreBridge.shared.loadAllMediaStatuses() else {
            return nil
        }

        var backedUp = [SafeSpaceCandidate]()
        var states = [(localId: String, sizeBytes: Int64, modifiedUnix: Int64)]()
        var requiredIDsByAsset = [String: [String]]()

        let statusOf: (String) -> String = { localID in
            allStatuses[localID] ?? allStatuses["ph://\(localID)"] ?? "NOT_ENQUEUED"
        }
        let isDone: (String) -> Bool = { status in
            status == "COMPLETED" || status == "OFFLOADED"
        }

        let processAsset: (MockCandidateAsset) -> Void = { asset in
            let id = asset.id
            let requiredIDs: [String]
            if let types = asset.resourceTypes {
                // `nil` from `AssetResourcePlan.localIDs` means the asset has a
                // resource no local ID stands for (or none), so decideReclaim will
                // always keep it — skip it instead of synthesizing IDs.
                guard let mappedIDs = AssetResourcePlan.localIDs(assetID: id, types: types) else {
                    return
                }
                let legacyEditID = AppleCameraRollImportNotifier.editLocalID(stillLocalID: id)
                // Avoid staging/hashing edits when a non-edit resource is not backed up yet.
                guard mappedIDs.filter({ $0 != legacyEditID }).allSatisfy({ isDone(statusOf($0)) }) else {
                    return
                }
                if mappedIDs.contains(legacyEditID) {
                    let snap = asset.snapshot ?? ReclaimAssetSnapshot(
                        modifiedAt: Date(timeIntervalSince1970: TimeInterval(asset.modifiedUnix)),
                        resourceTypes: types
                    )
                    switch AppleSafeSpaceManager.resolveEditIDs(
                        bareID: id,
                        ids: mappedIDs,
                        snapshot: snap,
                        editHashHandler: editHashHandler,
                        recordedHashHandler: recordedHashHandler
                    ) {
                    case .keep(let resolved):
                        requiredIDs = resolved
                    case .keepAsset:
                        return
                    }
                } else {
                    requiredIDs = mappedIDs
                }
                guard requiredIDs.allSatisfy({ isDone(statusOf($0)) }) else {
                    return
                }
            } else {
                let backupStatus = GalleryViewModel.effectiveBackupStatus(
                    id: id,
                    hasPairedVideo: asset.hasPairedVideo,
                    hasAlternatePhoto: asset.hasAlternatePhoto,
                    hasEdit: asset.hasEdit,
                    primaryStatus: statusOf(id),
                    allStatuses: allStatuses
                )
                guard isDone(backupStatus) else { return }

                if let explicitIDs = asset.resourceIDs, !explicitIDs.isEmpty {
                    requiredIDs = explicitIDs
                } else {
                    var ids = [id]
                    if asset.hasPairedVideo {
                        ids.append(AppleCameraRollImportNotifier.pairedVideoLocalID(stillLocalID: id))
                    }
                    if asset.hasAlternatePhoto {
                        ids.append(AppleCameraRollImportNotifier.alternatePhotoLocalID(stillLocalID: id))
                    }
                    if asset.hasEdit {
                        ids.append(AppleCameraRollImportNotifier.editLocalID(stillLocalID: id))
                    }
                    requiredIDs = ids
                }
            }

            // Never mark an item verified here: only an explicit server verdict does.
            backedUp.append(SafeSpaceCandidate(
                localId: id,
                sizeBytes: asset.sizeBytes,
                isVerified: false,
                creationDate: asset.creationDate,
                isVideo: asset.isVideo,
                duration: asset.duration,
                filename: asset.filename
            ))
            requiredIDsByAsset[id] = requiredIDs
            // PhotoKit has no public size key for the core's baseline, so pass 0.
            // Send every resource ID because deleting the PHAsset removes all of them.
            for reqID in requiredIDs {
                states.append((localId: reqID, sizeBytes: 0, modifiedUnix: asset.modifiedUnix))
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
                guard !types.isEmpty,
                      let snapshot = ReclaimAssetSnapshot(asset: asset, resourceTypes: types) else {
                    return
                }
                let hasPairedVideo = types.contains(.pairedVideo) || asset.mediaSubtypes.contains(.photoLive)
                let hasAlternatePhoto = AssetResourcePlan.alternatePhotoIndex(of: types) != nil
                let hasEdit = AssetResourcePlan.editIndex(of: types) != nil
                let primary = AssetResourcePlan.primaryIndex(of: types).flatMap { resources.indices.contains($0) ? resources[$0] : nil }
                    ?? resources.first
                let sizeBytes = Self.resourceFileSize(of: resources)
                let modifiedUnix = Int64(snapshot.modifiedAt.timeIntervalSince1970)
                processAsset(MockCandidateAsset(
                    id: id,
                    estimatedSize: sizeBytes,
                    modifiedUnix: modifiedUnix,
                    hasPairedVideo: hasPairedVideo,
                    hasAlternatePhoto: hasAlternatePhoto,
                    hasEdit: hasEdit,
                    creationDate: asset.creationDate,
                    isVideo: asset.mediaType == .video,
                    duration: asset.duration,
                    filename: primary?.originalFilename ?? "",
                    resourceTypes: types,
                    snapshot: snapshot
                ))
            }
        }

        guard !backedUp.isEmpty else {
            return CheckResult(
                summary: SafeSpaceSummary(eligible: [], reclaimableBytes: 0, checkedCount: 0, ineligibleCount: 0),
                notYetSafe: []
            )
        }
        guard let rawVerdicts = verdictChecker.checkSafeSpaceCandidates(states) else {
            return nil
        }
        let verdicts = collapseSafeSpaceVerdicts(
            candidates: backedUp,
            requiredIDsByAsset: requiredIDsByAsset,
            verdicts: rawVerdicts
        )
        let summary = summarizeSafeSpace(candidates: backedUp, verdicts: verdicts)
        let notYetSafe = bucketNotYetSafe(candidates: backedUp, verdicts: verdicts)
        return CheckResult(summary: summary, notYetSafe: notYetSafe)
    }

    /// Convenience wrapper kept for callers that only need the eligible list, count, and MB total.
    nonisolated static func fetchCandidates(
        statusesProvider: (() -> [String: String]?)? = nil,
        verdictChecker: SafeSpaceCandidateChecking = BranchDamCoreBridge.shared,
        mockAssets: [MockCandidateAsset]? = nil
    ) -> (candidates: [SafeSpaceCandidate], verifiedNum: Int, resultMB: Int) {
        guard let result = checkCandidates(
            statusesProvider: statusesProvider,
            verdictChecker: verdictChecker,
            mockAssets: mockAssets
        ) else {
            return (candidates: [], verifiedNum: 0, resultMB: 0)
        }
        let resultMB = Int(result.summary.reclaimableBytes / (1024 * 1024))
        return (result.summary.eligible, result.summary.eligible.count, resultMB)
    }
}

private struct SafeSpaceGroupCard: View {
    let group: SafeSpaceGroup
    let selected: Bool
    let enabled: Bool
    let onToggle: () -> Void

    private static let monthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "LLLL yyyy"
        return formatter
    }()

    private var title: String {
        if group.isUndated {
            return String(localized: "Undated")
        }
        var comps = DateComponents()
        comps.year = group.year
        comps.month = group.month
        comps.day = 1
        guard let date = Calendar.current.date(from: comps) else { return group.key }
        return Self.monthFormatter.string(from: date)
    }

    private var splitSummary: String {
        var parts = [String]()
        if group.photoCount > 0 {
            parts.append(String(localized: "\(group.photoCount) photos"))
        }
        if group.videoCount > 0 {
            parts.append(String(localized: "\(group.videoCount) videos"))
        }
        let sizeMB = group.bytes / (1024 * 1024)
        let sizeLabel = (sizeMB == 0 && group.bytes > 0)
            ? String(localized: "<1 MB")
            : String(localized: "\(sizeMB) MB")
        let counts = parts.joined(separator: ", ")
        return counts.isEmpty ? sizeLabel : "\(counts) · \(sizeLabel)"
    }

    var body: some View {
        Button(action: onToggle) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundColor(selected ? .accentColor : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                        Text(splitSummary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(group.items.prefix(6), id: \.localId) { item in
                            CandidateThumbnailView(localId: item.localId)
                                .frame(width: 56, height: 56)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
            .padding(12)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}

@MainActor
private struct CandidateThumbnailView: View {
    let localId: String
    @State private var asset: PHAsset? = nil

    var body: some View {
        Group {
            if let asset {
                AssetThumbnailView(asset: asset)
            } else {
                Color(.tertiarySystemBackground)
            }
        }
        .task(id: localId) {
            asset = PHAsset.fetchAssets(
                withLocalIdentifiers: [localId],
                options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
            ).firstObject
        }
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
