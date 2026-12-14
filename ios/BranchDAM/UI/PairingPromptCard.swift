import SwiftUI

/// Shared prompt card shown when a device is unpaired or requires re-pairing.
public struct PairingPromptCard: View {
    public let title: LocalizedStringKey
    public let message: LocalizedStringKey
    public let systemImage: String
    public let titleColor: Color

    public init(
        title: LocalizedStringKey,
        message: LocalizedStringKey,
        systemImage: String = "link.badge.plus",
        titleColor: Color = .primary
    ) {
        self.title = title
        self.message = message
        self.systemImage = systemImage
        self.titleColor = titleColor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .foregroundColor(titleColor)
            Text(message)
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
    }
}
