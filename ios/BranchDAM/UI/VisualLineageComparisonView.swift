import SwiftUI
import Photos

/// One side of the comparison.
struct LineageSide {
    enum State {
        case loading
        case loaded(UIImage)
        case failed
    }

    var state: State = .loading
    var label: String
    /// Set when the side is a video: `state` then holds its poster.
    var video: LineageVideoSource? = nil
}

@MainActor
final class LineageComparisonViewModel: ObservableObject {
    @Published private(set) var master = LineageSide(label: String(localized: "Master"))
    @Published private(set) var derivative = LineageSide(label: String(localized: "Derivative"))

    private let library: LineageMediaLibrary

    init(library: LineageMediaLibrary = PhotoKitLineageMediaLibrary()) {
        self.library = library
    }

    /// `derivativeLocalId` names a separate paired asset; without it the
    /// other side is a companion resource of the item itself. Every path
    /// ends loaded or failed.
    func load(itemId: String, derivativeLocalId: String?, isRaw: Bool) async {
        async let masterDone: Void = loadMaster(localId: itemId)
        if let derivativeLocalId {
            await loadDerivativeAsset(localId: derivativeLocalId)
        } else {
            await loadCompanion(localId: itemId, isRaw: isRaw)
        }
        await masterDone
    }

    private func loadMaster(localId: String) async {
        master = await assetSide(localId: localId, fallback: master)
    }

    private func loadDerivativeAsset(localId: String) async {
        derivative = await assetSide(localId: localId, fallback: derivative)
    }

    private func assetSide(localId: String, fallback: LineageSide) async -> LineageSide {
        var side = fallback
        guard let info = library.assetInfo(localId: localId) else {
            side.state = .failed
            return side
        }
        let primary = info.resources.first(where: {
            $0.type == .photo || $0.type == .video || $0.type == .alternatePhoto
        }) ?? info.resources.first
        if let primary {
            side.label = LineageLabels.side(filename: primary.filename, isVideo: info.isVideo)
        }
        if info.isVideo {
            side.video = .asset(localId: localId)
        }
        side.state = await library.image(localId: localId).map { .loaded($0) } ?? .failed
        return side
    }

    private func loadCompanion(localId: String, isRaw: Bool) async {
        var side = derivative
        defer { derivative = side }
        guard let info = library.assetInfo(localId: localId),
              let index = Self.companionIndex(in: info, isRaw: isRaw) else {
            side.state = .failed
            return
        }
        let companion = info.resources[index]
        side.label = LineageLabels.side(filename: companion.filename, isVideo: companion.isVideo)
        let image: UIImage?
        if companion.isVideo {
            // A video is not an image: show the parent's poster and play the resource.
            side.video = .resource(localId: localId, index: index)
            image = await library.image(localId: localId)
        } else {
            image = await library.requestData(localId: localId, resourceIndex: index).flatMap(UIImage.init(data:))
        }
        side.state = image.map { .loaded($0) } ?? .failed
    }

    /// A second still if there is one, else a second video.
    static func companionIndex(in info: LineageAssetInfo, isRaw: Bool) -> Int? {
        info.resources.firstIndex(where: { $0.type == .alternatePhoto || ($0.type == .photo && isRaw) })
            ?? info.resources.firstIndex(where: { $0.isVideo && !(info.isVideo && $0.type == .video) })
    }
}

@MainActor
public struct VisualLineageComparisonView: View {
    public let item: GalleryItem
    @Environment(\.dismiss) private var dismiss

    @StateObject private var viewModel = LineageComparisonViewModel()
    @State private var playing: LineageVideoSource? = nil
    @State private var viewMode: Int = 0 // 0: Side-by-Side, 1: Master, 2: Derivative

    // Synchronized Zoom & Offset
    @State private var syncScale: CGFloat = 1.0
    @State private var syncOffset: CGSize = .zero

    public init(item: GalleryItem) {
        self.item = item
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // View Mode Selector
                Picker("View Mode", selection: $viewMode) {
                    Text("Side by Side").tag(0)
                    Text("Master").tag(1)
                    Text("Derivative").tag(2)
                }
                .pickerStyle(.segmented)
                .padding()

                // Media Comparison Canvas
                GeometryReader { geometry in
                    if viewMode == 0 {
                        HStack(spacing: 2) {
                            // Left: Master (RAW/Original)
                            sideView(viewModel.master, color: .orange)
                                .frame(width: geometry.size.width / 2 - 1)

                            Divider()

                            // Right: Derivative (JPEG/Edit)
                            sideView(viewModel.derivative, color: .blue)
                                .frame(width: geometry.size.width / 2 - 1)
                        }
                    } else if viewMode == 1 {
                        sideView(viewModel.master, color: .orange)
                    } else {
                        sideView(viewModel.derivative, color: .blue)
                    }
                }
                .background(Color.black)
            }
            .navigationTitle("Lineage Comparison")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await viewModel.load(
                    itemId: item.id, derivativeLocalId: item.derivativeLocalId, isRaw: item.isRaw)
            }
            .sheet(item: $playing) { source in
                LineageVideoSheet(source: source)
            }
        }
    }

    private func sideView(_ side: LineageSide, color: Color) -> some View {
        VStack(spacing: 4) {
            Text(side.label)
                .font(.caption.bold())
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
                .background(color.opacity(0.85))
                .foregroundColor(.white)

            ImageContainerView(state: side.state, scale: syncScale, offset: syncOffset)
                .overlay {
                    if let video = side.video {
                        Button {
                            playing = video
                        } label: {
                            LineagePlayBadge()
                        }
                    }
                }
        }
    }
}

private struct ImageContainerView: View {
    let state: LineageSide.State
    let scale: CGFloat
    let offset: CGSize

    var body: some View {
        Group {
            switch state {
            case .loaded(let image):
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(scale)
                    .offset(offset)
            case .failed:
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                    Text("Could not load")
                        .font(.caption)
                }
                .foregroundColor(.white)
            case .loading:
                ProgressView()
                    .tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}
