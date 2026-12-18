import SwiftUI

enum DesktopInputKind {
    case name, regular, search, multiline

    var height: CGFloat {
        switch self {
        case .name: 40
        case .regular, .multiline: 32
        case .search: 28
        }
    }
}

private struct DesktopInputSurface: ViewModifier {
    let kind: DesktopInputKind
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.isEnabled) private var enabled
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: kind == .name ? 10 : 8, style: .continuous)
        let active = enabled && focused
        let fill = palette.surface.mix(palette.text, active ? 0 : kind == .search ? 0.065 : 0.038)
        let edge = palette.text.color.opacity(palette.increased ? 0.58 : kind == .search ? 0 : 0.14)
        content
            .textFieldStyle(.plain)
            .focused($focused)
            .padding(.horizontal, kind == .name ? 12 : 8)
            .padding(.vertical, kind == .search ? 3 : 5)
            .frame(minHeight: kind.height + max(0, typography.uiSize - 15), alignment: .leading)
            .background(fill.color, in: shape)
            .overlay {
                shape.strokeBorder(active ? palette.focus : edge, lineWidth: active || palette.increased ? 1.5 : 1)
                    .allowsHitTesting(false)
            }
    }
}

extension View {
    /// Apply to a native editor, or to the row containing its icon and clear action.
    func desktopInput(_ kind: DesktopInputKind = .regular) -> some View {
        modifier(DesktopInputSurface(kind: kind))
    }

    /// Grouped Forms normally put the field's label and a trailing editor
    /// inside one row. Keep the label outside the shared editing surface.
    func desktopInput(_ kind: DesktopInputKind = .regular, label: String) -> some View {
        SettingsField(label) {
            self.labelsHidden().multilineTextAlignment(.leading).desktopInput(kind)
        }
    }

    /// Keep native indicators, keyboard handling and focus rings for pickers,
    /// date fields and menus. Match regular form density without a second bezel.
    func desktopSelectionControl() -> some View {
        frame(minHeight: DesktopInputKind.regular.height)
    }
}

struct DesktopClearSearch: View {
    @Binding var text: String
    var restore: () -> Void

    var body: some View {
        if !text.isEmpty {
            Button { text = ""; restore() } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text("Clear search"))
        }
    }
}
