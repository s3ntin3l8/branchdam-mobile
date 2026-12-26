import SwiftUI
import Photos
import UIKit

/// The delete banners above the Gallery. Mirrors Android's
/// `PendingServerTrashBanner` and `PendingRemovalsBanner`.
@MainActor
struct DeleteSyncBanners: View {
    /// Photos were removed from the library; the grid should reload.
    let onRemoved: () -> Void

    @StateObject private var viewModel = DeleteSyncViewModel()
    @State private var reviewingTrash = false
    @State private var reviewingRemovals = false

    var body: some View {
        VStack(spacing: 0) {
            // Keeps the view (and its tasks) alive with neither banner shown.
            Color.clear.frame(height: 0)
            if !viewModel.pendingTrash.isEmpty {
                banner("\(viewModel.pendingTrash.count) photos deleted on phone. Also trash on server?") {
                    Button("Review") { reviewingTrash = true }
                    Button("Keep on server") { answerAll(alsoOnServer: false) }
                        .disabled(viewModel.isAnswering)
                    Button("Trash on server") { answerAll(alsoOnServer: true) }
                        .disabled(viewModel.isAnswering)
                }
            }
            if !viewModel.removals.isEmpty {
                banner("Server trashed \(viewModel.removals.count) photos. Remove from phone?") {
                    Button("Review") { reviewingRemovals = true }
                    Button("Remove") { remove(Set(viewModel.removals.map(\.assetID))) }
                        .disabled(viewModel.isApplying)
                }
            }
        }
        .task { await viewModel.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .branchdamDeleteSyncChanged)
            .receive(on: DispatchQueue.main)) { _ in
                Task { await viewModel.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await viewModel.refresh() }
        }
        .sheet(isPresented: $reviewingTrash) {
            PendingServerTrashReview(items: viewModel.pendingTrash) { trash, keep in
                reviewingTrash = false
                Task {
                    if !trash.isEmpty { await viewModel.answerPendingTrash(trash, alsoOnServer: true) }
                    if !keep.isEmpty { await viewModel.answerPendingTrash(keep, alsoOnServer: false) }
                }
            }
        }
        .sheet(isPresented: $reviewingRemovals) {
            PendingRemovalsReview(items: viewModel.removals) { removing in
                reviewingRemovals = false
                remove(removing)
            }
        }
    }

    private func banner<Actions: View>(
        _ text: LocalizedStringKey, @ViewBuilder actions: () -> Actions
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(text).font(.subheadline)
            HStack(spacing: 16) {
                Spacer()
                actions()
            }
            .font(.subheadline.bold())
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(UIColor.secondarySystemBackground))
    }

    private func answerAll(alsoOnServer: Bool) {
        let ids = Set(viewModel.pendingTrash.map(\.assetID))
        Task { await viewModel.answerPendingTrash(ids, alsoOnServer: alsoOnServer) }
    }

    private func remove(_ assetIDs: Set<String>) {
        Task {
            if await viewModel.applyRemovals(removing: assetIDs) > 0 { onRemoved() }
        }
    }
}

/// A trash or keep choice per deleted photo. Undecided ones stay pending.
@MainActor
private struct PendingServerTrashReview: View {
    let items: [PendingServerTrash]
    let onApply: (_ trash: Set<String>, _ keep: Set<String>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var choices = [String: Bool]()

    var body: some View {
        NavigationStack {
            List {
                Section("Choose what to also trash on the server. Items you leave undecided stay in the list.") {
                    ForEach(items) { item in
                        HStack {
                            ServerNodeThumbnail(nodeUuid: item.nodeUuid)
                            VStack(alignment: .leading) {
                                if item.fileName.isEmpty {
                                    Text("Deleted photo")
                                } else {
                                    Text(item.fileName).lineLimit(2)
                                }
                                Picker("Server copy", selection: $choices[item.assetID]) {
                                    Text("Trash on server").tag(Bool?.some(true))
                                    Text("Keep on server").tag(Bool?.some(false))
                                }
                                .pickerStyle(.segmented)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Deleted on phone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        onApply(
                            Set(choices.filter { $0.value }.keys),
                            Set(choices.filter { !$0.value }.keys)
                        )
                    }
                    .disabled(choices.isEmpty)
                }
            }
        }
    }
}

/// Keep or remove per photo the server trashed; everything starts as remove.
@MainActor
private struct PendingRemovalsReview: View {
    let items: [ServerRemovalItem]
    let onConfirm: (Set<String>) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kept = Set<String>()

    private var removing: Set<String> { Set(items.map(\.assetID)).subtracting(kept) }

    var body: some View {
        NavigationStack {
            List {
                Section("Choose what to remove from this phone. Items you keep stay here.") {
                    ForEach(items) { item in
                        Toggle(isOn: Binding(
                            get: { !kept.contains(item.assetID) },
                            set: { remove in
                                if remove { kept.remove(item.assetID) } else { kept.insert(item.assetID) }
                            }
                        )) {
                            HStack {
                                LibraryThumbnail(assetID: item.assetID)
                                Text(item.fileName).lineLimit(1)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Trashed on server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        onConfirm(removing)
                    } label: {
                        if removing.isEmpty {
                            Text("Keep all")
                        } else {
                            Text("Remove \(removing.count) photos")
                        }
                    }
                }
            }
        }
    }
}

@MainActor
private struct LibraryThumbnail: View {
    let assetID: String
    @State private var asset: PHAsset?

    var body: some View {
        Group {
            if let asset {
                AssetThumbnailView(asset: asset)
            } else {
                Color(UIColor.secondarySystemBackground)
            }
        }
        .frame(width: 56, height: 56)
        .clipped()
        .task(id: assetID) {
            asset = PHAsset.fetchAssets(
                withLocalIdentifiers: [assetID], options: PhotoKitAssetFetch.options(for: .lookupOrTracking)
            ).firstObject
        }
    }
}

/// The deleted photo is gone from the library, so its picture comes from the
/// server copy.
@MainActor
private struct ServerNodeThumbnail: View {
    let nodeUuid: String
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Color(UIColor.secondarySystemBackground)
            }
        }
        .frame(width: 56, height: 56)
        .clipped()
        .task(id: nodeUuid) {
            guard !nodeUuid.isEmpty,
                  let url = try? await BranchDamCoreBridge.shared.fetchServerThumbnail(nodeUuid: nodeUuid) else { return }
            image = await ServerAssetImages.downsample(url, to: CGSize(width: 168, height: 168), contentMode: .fill)
        }
    }
}
