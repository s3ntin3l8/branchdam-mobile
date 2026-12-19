import SwiftUI

/// The metadata of one server asset. Display only.
@MainActor
struct ServerGalleryDetailView: View {
    let item: ServerAssetItem

    private var captured: String {
        guard item.capturedAtUnix > 0 else { return "—" }
        return Date(timeIntervalSince1970: TimeInterval(item.capturedAtUnix))
            .formatted(date: .abbreviated, time: .standard)
    }

    var body: some View {
        List {
            Section {
                ServerAssetPreview(item: item, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .frame(height: 280)
            }
            Section("Server Asset Details") {
                row("Filename", item.filename)
                row("Node UUID", item.nodeUuid, monospaced: true)
                row("BLAKE3-256", item.blake3Hash, monospaced: true)
                row("Type", item.mimeType)
                row("File Size", ServerGalleryFormat.size(item.sizeBytes))
                row("Captured", captured)
                row("Verified", item.verified.map { $0 ? String(localized: "Yes") : String(localized: "No") } ?? "")
                row("Storage Tier", item.tier)
                row("Lifecycle State", item.lifecycleState)
                row("Storage Status", item.storageStatus.label)
            }
        }
        .navigationTitle(item.filename)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ title: LocalizedStringKey, _ value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value.isEmpty ? "—" : value)
                .font(monospaced ? .footnote.monospaced() : .body)
                .textSelection(.enabled)
        }
    }
}
