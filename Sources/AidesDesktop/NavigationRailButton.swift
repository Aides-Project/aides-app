import SwiftUI

struct NavigationRailButton: View {
    @Environment(\.appearsActive) private var active
    @Environment(\.desktopTypography) private var typography
    @Environment(\.desktopPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    let title: String
    let icon: String
    let highlighted: Bool
    private let tint: Color?
    let action: () -> Void
    @ViewState private var hover = false

    init(_ title: String, icon: String, highlighted: Bool = false, tint: Color? = nil, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.highlighted = highlighted
        self.action = action
        self.tint = tint
    }

    var body: some View {
        let side = typography.controlHeight(36)
        let fill = highlighted ? palette.selection.background
            : active && hover && enabled ? palette.hover.background : .clear
        Button(action: action) {
            Image(systemName: icon)
                .desktopUIFont(.title3, weight: highlighted ? .semibold : .medium)
                .foregroundStyle(enabled ? (tint ?? (highlighted ? palette.selection.foreground : palette.glyph.color)) :
                                 palette.action(enabled: false).foreground)
                .frame(width: side, height: side)
                .background(fill, in: .rect(cornerRadius: DesktopSurface.rowRadius))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .modifier(SidebarIconHint(title: title))
        .accessibilityLabel(title)
    }
}

struct SidebarIconHint: ViewModifier {
    @Environment(\.appearsActive) private var active
    let title: String
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @ViewState private var isHovering = false

    private var isVisible: Bool { active && isEnabled && (isHovering || isFocused) }

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .onHover { isHovering = $0 }
            .overlay {
                if isVisible {
                    GeometryReader { button in
                        SidebarHint(caption: title)
                            .frame(height: button.size.height)
                            .offset(x: button.size.width + 6)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .zIndex(isVisible ? 1 : 0)
    }
}

struct SidebarHint: View {
    @Environment(\.desktopPalette) private var palette
    let caption: String

    var body: some View {
        Text(verbatim: caption)
            .desktopUIFont(.callout)
            .foregroundStyle(palette.surface.color)
            .lineLimit(2).truncationMode(.middle)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 246)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(palette.text.color, in: .capsule)
            .fixedSize()
    }
}
