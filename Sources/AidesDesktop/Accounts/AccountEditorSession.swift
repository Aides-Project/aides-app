import AidesCore
import SwiftUI

/// A credential step belongs to a single presentation. Only the returned
/// connection ID can become a history entry. No draft or approval is replayed.
struct AccountEditorSession: Identifiable {
    let id = UUID()
    let target: AccountConnectTarget
    var replacing: ComponentJSON?
    var recovery: UUID?
    var label: String?

    func matches(_ row: ComponentJSON, connection: UUID) -> Bool {
        row.fieldID == connection.uuidString && row.text("installation") == target.item.fieldID &&
        row.text("entry") == target.entry.fieldID && (recovery == nil || recovery == connection) &&
        (replacing == nil || replacing?.fieldID == row.fieldID)
    }
}

extension View {
    /// The same editor can run as a temporary step in settings or as a
    /// separate credential prompt while a binding draft is still mounted.
    @ViewBuilder
    func accountPanel(inline: Bool = false, width: CGFloat = 600, height: CGFloat = 650) -> some View {
        if inline {
            self.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            self.modifier(AccountPanelSize(width: width, height: height))
        }
    }
}

private struct AccountPanelSize: ViewModifier {
    @Environment(\.desktopPalette) private var palette
    @ViewState private var preferred: CGSize

    init(width: CGFloat, height: CGFloat) {
        let bounds = ManagementLayout.preferred(NSApp?.keyWindow?.sheetParent ?? NSApp?.keyWindow)
        _preferred = ViewState(initialValue: CGSize(width: min(bounds.width, width), height: min(bounds.height, height)))
    }

    func body(content: Content) -> some View {
        content.managementSheetSize(preferred)
            .buttonStyle(.desktopFlat)
            .foregroundStyle(palette.text.color, palette.secondary.color)
            .background(palette.surface.color)
    }
}
