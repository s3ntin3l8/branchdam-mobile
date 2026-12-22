import SwiftUI
import UIKit

/// Draggable Google Photos-style date scrubber overlaid on the trailing edge of
/// the Gallery `ScrollView`.
///
/// The date bubble is laid out in the full-width `GeometryReader` alongside the
/// narrow touch strip rather than inside it, so it always renders on a single
/// line and never wraps inside the strip's width.
struct GalleryDateScrubber: View {
    let sections: [GallerySection]
    @Binding var activeSectionIndex: Int
    @Binding var isDragging: Bool
    let scrollActivityToken: Int
    let onJumpToSection: (GallerySection) -> Void

    static let touchWidth: CGFloat = 48
    static let thumbWidth: CGFloat = 32
    static let thumbHeight: CGFloat = 56
    static let thumbDragScale: CGFloat = 1.1
    static let bubbleGap: CGFloat = 8
    static let trackWidth: CGFloat = 3
    static let tickWidth: CGFloat = 9
    static let tickHeight: CGFloat = 2
    static let trackTrailingPadding: CGFloat = thumbWidth + 4
    static let hideDelayNanoseconds: UInt64 = 1_500_000_000

    @State private var isVisible = false
    @State private var dragThumbY: CGFloat?
    @State private var bubbleHeight: CGFloat = 32
    @State private var hideTask: Task<Void, Never>?
    @State private var haptics: UISelectionFeedbackGenerator?

    /// Linearly maps a vertical position `y` on a track of `height` to a valid
    /// section index in `0..<count`.
    nonisolated static func index(forY y: CGFloat, height: CGFloat, count: Int) -> Int {
        guard height > 0, count > 1 else { return 0 }
        let clamped = min(max(y, 0), height)
        return Int((clamped / height * CGFloat(count - 1)).rounded())
    }

    /// The abbreviated bubble label shown for a section while dragging (e.g. "Aug 2026").
    nonisolated static func bubbleLabel(for section: GallerySection) -> String {
        section.bubbleLabel
    }

    /// Year tick marks for the first section of each year when sections span
    /// more than one year.
    nonisolated static func yearTicks(for sections: [GallerySection]) -> [(year: Int, fraction: CGFloat)] {
        GalleryViewModel.yearMarks(for: sections)
    }

    /// Determines the index of the first visible section from each rendered
    /// header's `minY` in the scroll view's coordinate space.
    nonisolated static func firstVisibleSectionIndex(
        headerMinYs: [String: CGFloat],
        sections: [GallerySection]
    ) -> Int? {
        guard !headerMinYs.isEmpty, !sections.isEmpty else { return nil }
        var lastAtOrAboveTop: Int?
        var topmostVisible: (index: Int, minY: CGFloat)?

        for (index, section) in sections.enumerated() {
            guard let minY = headerMinYs[section.id] else { continue }
            if minY <= 1 {
                lastAtOrAboveTop = index
            } else if topmostVisible == nil || minY < topmostVisible!.minY {
                topmostVisible = (index, minY)
            }
        }
        return lastAtOrAboveTop ?? topmostVisible?.index
    }

    var body: some View {
        if sections.count > 1 {
            let clampedIndex = min(max(activeSectionIndex, 0), sections.count - 1)
            let activeLabel = Self.bubbleLabel(for: sections[clampedIndex])
            let yearMarks = Self.yearTicks(for: sections)
            let thumbScale: CGFloat = isDragging ? Self.thumbDragScale : 1.0
            let halfThumb = Self.thumbHeight / 2

            GeometryReader { geo in
                let height = geo.size.height
                let travelHeight = max(height - Self.thumbHeight, 1)
                let sectionFraction = CGFloat(clampedIndex) / CGFloat(sections.count - 1)
                let restingThumbY = halfThumb + sectionFraction * travelHeight
                let thumbCenterY = isDragging ? (dragThumbY ?? restingThumbY) : restingThumbY

                ZStack(alignment: .topTrailing) {
                    // Narrow trailing touch strip: track, year ticks, and thumb pill.
                    ZStack(alignment: .topTrailing) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.35))
                            .frame(width: Self.trackWidth, height: max(height - 16, 1))
                            .padding(.top, 8)
                            .padding(.trailing, Self.trackTrailingPadding)

                        ForEach(yearMarks, id: \.year) { mark in
                            let markY = halfThumb + mark.fraction * travelHeight
                            Rectangle()
                                .fill(Color.secondary)
                                .frame(width: Self.tickWidth, height: Self.tickHeight)
                                .padding(.trailing, Self.trackTrailingPadding)
                                .offset(y: markY - Self.tickHeight / 2)
                        }

                        thumbPill
                            .scaleEffect(thumbScale, anchor: .trailing)
                            .animation(.easeOut(duration: 0.12), value: isDragging)
                            .offset(y: thumbCenterY - halfThumb)
                    }
                    .frame(width: Self.touchWidth, height: height, alignment: .topTrailing)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                hideTask?.cancel()
                                isVisible = true
                                let wasDragging = isDragging
                                if !wasDragging {
                                    isDragging = true
                                    let generator = haptics ?? UISelectionFeedbackGenerator()
                                    haptics = generator
                                    generator.prepare()
                                }
                                let clampedY = min(max(value.location.y, halfThumb), max(height - halfThumb, halfThumb))
                                dragThumbY = clampedY
                                let index = Self.index(
                                    forY: value.location.y - halfThumb,
                                    height: travelHeight,
                                    count: sections.count
                                )
                                if index != activeSectionIndex || !wasDragging {
                                    if index != activeSectionIndex {
                                        haptics?.selectionChanged()
                                    }
                                    activeSectionIndex = index
                                    onJumpToSection(sections[index])
                                }
                            }
                            .onEnded { _ in
                                isDragging = false
                                dragThumbY = nil
                                scheduleHide()
                            }
                    )
                    .opacity(isVisible || isDragging ? 1 : 0)
                    .allowsHitTesting(isVisible || isDragging)
                    .animation(.easeInOut(duration: 0.2), value: isVisible || isDragging)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Date scrubber")
                    .accessibilityValue(activeLabel)
                    .accessibilityAdjustableAction { direction in
                        let delta = direction == .increment ? 1 : -1
                        let target = GalleryViewModel.stepMonth(from: clampedIndex, direction: delta, in: sections)
                        guard target != clampedIndex else { return }
                        activeSectionIndex = target
                        isVisible = true
                        onJumpToSection(sections[target])
                        scheduleHide()
                    }

                    // Date bubble laid out in the full grid width, 8 pt left of the thumb.
                    if isDragging {
                        let halfBubble = bubbleHeight / 2
                        let clampedBubbleCenterY = min(
                            max(thumbCenterY, halfBubble),
                            max(height - halfBubble, halfBubble)
                        )
                        Text(activeLabel)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.ultraThickMaterial, in: Capsule())
                            .shadow(color: Color.black.opacity(0.15), radius: 4, y: 2)
                            .background(
                                GeometryReader { bubbleGeo in
                                    Color.clear.preference(
                                        key: GalleryBubbleHeightKey.self,
                                        value: bubbleGeo.size.height
                                    )
                                }
                            )
                            .padding(.leading, 8)
                            .padding(.trailing, Self.thumbWidth * thumbScale + Self.bubbleGap)
                            .offset(y: clampedBubbleCenterY - halfBubble)
                            .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: height, alignment: .topTrailing)
            }
            .onPreferenceChange(GalleryBubbleHeightKey.self) { measured in
                if measured > 0 {
                    bubbleHeight = measured
                }
            }
            .onChange(of: scrollActivityToken) { _, _ in
                guard !isDragging else { return }
                hideTask?.cancel()
                isVisible = true
                scheduleHide()
            }
            .onDisappear {
                hideTask?.cancel()
                hideTask = nil
                isVisible = false
                isDragging = false
                dragThumbY = nil
            }
        }
    }

    private var thumbPill: some View {
        UnevenRoundedRectangle(
            topLeadingRadius: Self.thumbHeight / 2,
            bottomLeadingRadius: Self.thumbHeight / 2,
            bottomTrailingRadius: 0,
            topTrailingRadius: 0
        )
        .fill(Color.accentColor)
        .frame(width: Self.thumbWidth, height: Self.thumbHeight)
        .overlay {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
        }
        .shadow(color: Color.black.opacity(0.18), radius: 3, x: -1, y: 1)
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: Self.hideDelayNanoseconds)
            guard !Task.isCancelled else { return }
            isVisible = false
        }
    }
}

private struct GalleryBubbleHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 {
            value = next
        }
    }
}
