import SwiftUI

/// A decoration above the existing editor. Shrink this block before giving
/// up space needed by attachments, setup warnings, or a long draft.
struct ChatWelcome: View {
    @Environment(\.desktopPalette) private var palette

    var body: some View {
        ViewThatFits {
            welcome(compact: false).fixedSize()
            welcome(compact: true).fixedSize()
            welcome(compact: true).fixedSize(horizontal: false, vertical: true)
            Color.clear.frame(height: 0)
        }
    }

    private func welcome(compact: Bool) -> some View {
        let size: CGFloat = compact ? 36 : 48
        return VStack(spacing: compact ? 6 : 10) {
            AidesMark()
                .fill(palette.text.color)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
            Text(verbatim: L10n.text("What can I help you with?"))
                .desktopUIFont(compact ? .title3 : .title2, weight: .medium)
                .multilineTextAlignment(.center)
                .accessibilityIdentifier("chat-welcome")
        }
        .padding(.bottom, compact ? 6 : 14) // The composer contributes another 8 pt.
    }
}
