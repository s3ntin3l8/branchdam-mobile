import SwiftUI

struct GalleryFilterSheet: View {
    @Binding var filters: GalleryFilters
    let albums: [GalleryAlbum]
    let unavailableAlbumIds: [String]
    let collectionsState: CollectionsState
    let onLoadCollections: () -> Void
    let onSelectCollection: (ServerCollection) -> Void
    let onSetDateRange: (GalleryDateRange?) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("Media Type")) {
                    ForEach(GalleryMediaTypeFilter.allCases, id: \.self) { type in
                        row(Text(type.title), isOn: filters.mediaTypes.contains(type)) {
                            filters.mediaTypes.formSymmetricDifference([type])
                        }
                    }
                }
                Section(header: Text("Backup Status")) {
                    ForEach(GalleryBackupStatusFilter.allCases, id: \.self) { status in
                        row(Text(status.title), isOn: filters.statuses.contains(status)) {
                            filters.statuses.formSymmetricDifference([status])
                        }
                    }
                }
                if !albums.isEmpty || !unavailableAlbumIds.isEmpty {
                    Section(header: Text("Albums")) {
                        ForEach(albums) { album in
                            row(Text(verbatim: album.title), isOn: filters.albumIds.contains(album.id)) {
                                filters.albumIds.formSymmetricDifference([album.id])
                            }
                        }
                        ForEach(unavailableAlbumIds, id: \.self) { id in
                            row(Text("Unavailable album"), isOn: true) {
                                filters.albumIds.remove(id)
                            }
                        }
                    }
                }
                Section(header: Text("Server collection")) {
                    collectionSectionContent
                }
                Section(header: Text("Date")) {
                    Toggle("Filter by date", isOn: isDateFiltered)
                    if let range = filters.dateRange, filters.selectedCollection == nil, range.isBounded {
                        // Moving one end past the other drags the other along.
                        DatePicker("From", selection: Binding(
                            get: { range.from },
                            set: { setDays(first: $0, last: max($0, range.lastInstant)) }
                        ), displayedComponents: .date)
                        DatePicker("To", selection: Binding(
                            get: { range.lastInstant },
                            set: { setDays(first: min($0, range.from), last: $0) }
                        ), displayedComponents: .date)
                    }
                }
                Section {
                    Toggle("Favorites only", isOn: $filters.favoritesOnly)
                    Toggle("RAW+JPEG pairs only", isOn: $filters.pairsOnly)
                }
            }
            .navigationTitle("Filter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Reset") {
                        filters = GalleryFilters()
                    }
                    .disabled(!filters.isActive)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { onLoadCollections() }
    }

    @ViewBuilder
    private var collectionSectionContent: some View {
        switch collectionsState {
        case .idle, .loading:
            HStack {
                ProgressView()
                Text("Loading collections")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
        case .unsupported:
            Text("Update the branchDAM server to use collections")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .accountDisabled:
            Text("Account disabled — ask your branchDAM admin to re-enable it")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .authFailed:
            Text("Device not authorised — re-pair it in Settings")
                .font(.subheadline)
                .foregroundColor(.secondary)
        case .failed(let message):
            HStack {
                Text("Could not load collections: \(message)")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                Button("Retry", action: onLoadCollections)
            }
        case .loaded(let collections):
            if collections.isEmpty {
                Text("No collections on the server")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            } else {
                ForEach(collections) { collection in
                    let usable = collection.hasDateRange
                    let isSelected = filters.selectedCollection?.id == collection.id
                    Button {
                        onSelectCollection(collection)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: collection.name)
                                    .foregroundColor(usable ? .primary : .secondary)
                                if !usable {
                                    Text("No date range")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            Spacer()
                            if isSelected {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .disabled(!usable)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    /// Turning it on starts with the past month; either way clears any selected collection.
    private var isDateFiltered: Binding<Bool> {
        Binding(
            get: { filters.dateRange != nil && filters.selectedCollection == nil },
            set: { isOn in
                if isOn {
                    let now = Date()
                    setDays(first: Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now, last: now)
                } else {
                    onSetDateRange(nil)
                }
            }
        )
    }

    private func setDays(first: Date, last: Date) {
        onSetDateRange(.ofLocalDays(first: first, last: last, calendar: .current))
    }

    private func row(_ title: Text, isOn: Bool, toggle: @escaping () -> Void) -> some View {
        Button(action: toggle) {
            HStack {
                title
                    .foregroundColor(.primary)
                Spacer()
                if isOn {
                    Image(systemName: "checkmark")
                }
            }
        }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
