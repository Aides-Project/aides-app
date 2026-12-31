import SwiftUI

/// The sheet owns scrolling. Its return/close controls stay outside the
/// scrolling content and have no default action that can commit an edit.
struct ReadingHeader: View {
    let title: String
    var symbol: String? = nil
    let identifier: String
    var back: (() -> Void)? = nil
    var cancelling = false
    var busy = false
    let close: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let back {
                Button(L10n.text("Back"), systemImage: "arrow.backward", action: back)
                    .buttonStyle(.desktopFlat).labelStyle(.iconOnly)
                    .help(L10n.text("Back")).keyboardShortcut("[", modifiers: .command)
                    .accessibilityIdentifier(identifier + "-back")
            } else if let symbol {
                Image(systemName: symbol).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            Text(verbatim: title).desktopUIFont(.body, weight: .semibold)
                .lineLimit(2).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityAddTraits(.isHeader).help(title)
            if busy { ProgressView().controlSize(.small) }
            Button(cancelling ? L10n.text("Cancel") : L10n.text("Close"), action: close)
                .fixedSize().buttonStyle(.desktopFlat).keyboardShortcut(.cancelAction)
                .disabled(busy).accessibilityIdentifier(identifier + "-close")
        }
        .frame(minHeight: 32)
        Divider()
    }
}
