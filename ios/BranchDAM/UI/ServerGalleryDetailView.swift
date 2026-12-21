import SwiftUI

/// Text of the "Details" rows; nil when the server has no value.
enum ServerAssetDetailFormat {
    /// The capture time in the offset it was recorded in (not this phone's
    /// zone), followed by that offset. An unparsable value is shown as is.
    static func capturedAt(_ rfc3339: String?, locale: Locale = .autoupdatingCurrent) -> String? {
        guard let text = rfc3339, !text.isEmpty else { return nil }
        let parser = ISO8601DateFormatter()
        var date = parser.date(from: text)
        if date == nil {
            parser.formatOptions.insert(.withFractionalSeconds)
            date = parser.date(from: text)
        }
        let suffix = text.hasSuffix("Z") ? "+00:00" : String(text.suffix(6))
        let parts = suffix.dropFirst().split(separator: ":").compactMap { Int($0) }
        guard let date, parts.count == 2, suffix.first == "+" || suffix.first == "-",
              let zone = TimeZone(secondsFromGMT: (suffix.first == "-" ? -1 : 1) * (parts[0] * 3600 + parts[1] * 60))
        else { return text }
        var style = Date.FormatStyle(date: .abbreviated, time: .standard)
        style.timeZone = zone
        style.locale = locale
        return "\(date.formatted(style)) UTC\(suffix)"
    }

    /// The make is dropped when the model already starts with it.
    static func camera(make: String?, model: String?) -> String? {
        let make = (make ?? "").trimmingCharacters(in: .whitespaces)
        let model = (model ?? "").trimmingCharacters(in: .whitespaces)
        if model.isEmpty { return make.isEmpty ? nil : make }
        if make.isEmpty || model.lowercased().hasPrefix(make.lowercased()) { return model }
        return "\(make) \(model)"
    }

    static func dimensions(width: Int?, height: Int?, locale: Locale = .autoupdatingCurrent) -> String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        let megapixels = (Double(width) * Double(height) / 1_000_000)
            .formatted(.number.precision(.fractionLength(1)).locale(locale))
        return String(localized: "\(String(width)) × \(String(height)) (\(megapixels) MP)")
    }

    /// "0:12" or "1:02:03", rounded down to the second.
    static func duration(_ milliseconds: Int64?) -> String? {
        guard let milliseconds, milliseconds > 0 else { return nil }
        let total = milliseconds / 1000
        let (hours, minutes, seconds) = (total / 3600, total % 3600 / 60, total % 60)
        return hours > 0
            ? String(format: "%lld:%02lld:%02lld", hours, minutes, seconds)
            : String(format: "%lld:%02lld", minutes, seconds)
    }
}

/// The metadata of one server asset, plus "Save to iPhone" for server-only
/// and reclaimed assets.
@MainActor
struct ServerGalleryDetailView: View {
    let item: ServerAssetItem
    @StateObject private var detail: ServerAssetDetailViewModel
    @StateObject private var saver: ServerAssetSaveViewModel

    init(
        item: ServerAssetItem,
        detailing: ServerAssetDetailing = BranchDamCoreBridge.shared,
        saver: ServerAssetSaveViewModel? = nil
    ) {
        self.item = item
        _detail = StateObject(wrappedValue: ServerAssetDetailViewModel(detailing: detailing))
        _saver = StateObject(wrappedValue: saver ?? ServerAssetSaveViewModel())
    }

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
            if ServerAssetSaveViewModel.canSave(item: item) {
                Section {
                    saveControls
                }
                if let status = saver.permissionPromptStatus {
                    Section {
                        PhotoAuthorizationBanner(
                            status: status,
                            onDismiss: { saver.dismissPermissionPrompt() },
                            onAuthorizationChanged: { saver.handleAuthorizationChanged($0) }
                        )
                    }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                }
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
            // A row with no node on the server has nothing to ask for.
            if !item.nodeUuid.isEmpty {
                Section("Details") { detailRows }
            }
        }
        .navigationTitle(item.filename)
        .navigationBarTitleDisplayMode(.inline)
        .alert("Save to iPhone on mobile data?", isPresented: $saver.showCellularConfirm) {
            Button("Download") { saver.confirmCellularSave(item: item) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Sync on Mobile Data is turned off. Download this item using mobile data?")
        }
        .task {
            guard !item.nodeUuid.isEmpty else { return }
            await detail.load(nodeUuid: item.nodeUuid)
        }
    }

    @ViewBuilder
    private var saveControls: some View {
        switch saver.state {
        case .idle:
            Button {
                saver.requestSave(item: item)
            } label: {
                Label("Save to iPhone", systemImage: "square.and.arrow.down")
            }
        case .downloading(let bytes, let total):
            VStack(alignment: .leading, spacing: 8) {
                if total > 0 {
                    let fraction = min(max(Double(bytes) / Double(total), 0), 1)
                    let percent = Int((fraction * 100).rounded())
                    ProgressView(value: fraction)
                    HStack {
                        Text(String(localized: "Downloading… (\(percent)%)"))
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Cancel", role: .cancel) { saver.cancel() }
                            .font(.footnote)
                    }
                } else {
                    HStack {
                        ProgressView()
                        Text("Downloading…")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button("Cancel", role: .cancel) { saver.cancel() }
                            .font(.footnote)
                    }
                }
            }
        case .saving:
            HStack(spacing: 8) {
                ProgressView()
                Text("Saving to Photos…")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        case .saved:
            Label("Saved to iPhone", systemImage: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .cancelled:
            VStack(alignment: .leading, spacing: 6) {
                Text("Download cancelled.")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button {
                    saver.requestSave(item: item)
                } label: {
                    Label("Save to iPhone", systemImage: "square.and.arrow.down")
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 6) {
                Text(message)
                    .font(.footnote)
                    .foregroundColor(.red)
                Button {
                    saver.requestSave(item: item)
                } label: {
                    Label("Save to iPhone", systemImage: "square.and.arrow.down")
                }
            }
        }
    }

    @ViewBuilder
    private var detailRows: some View {
        switch detail.state {
        case .loading:
            ProgressView("Loading details…")
        case .failed(let note):
            Text(note)
                .font(.footnote)
                .foregroundColor(.secondary)
        case .loaded(let info):
            row("Capture Time", ServerAssetDetailFormat.capturedAt(info.capturedAt) ?? "")
            row("Camera", ServerAssetDetailFormat.camera(make: info.cameraMake, model: info.cameraModel) ?? "")
            row("Lens", info.lensModel ?? "")
            row("Dimensions", ServerAssetDetailFormat.dimensions(width: info.width, height: info.height) ?? "")
            if let duration = ServerAssetDetailFormat.duration(info.durationMs) {
                row("Duration", duration)
            }
            row("Tags", (info.tags ?? []).filter { !$0.isEmpty }.joined(separator: ", "))
        }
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
