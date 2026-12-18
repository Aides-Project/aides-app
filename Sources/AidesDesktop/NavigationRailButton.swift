import SwiftUI

struct NavigationRailButton: View {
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
        Button(action: action) {
            Image(systemName: icon)
                .desktopUIFont(.title3, weight: .medium)
                .foregroundStyle(tint ?? .primary)
                .frame(width: 36, height: 36)
                .background(highlighted ? palette.selection.background : hover && enabled ? palette.hover.background : .clear, in: .rect(cornerRadius: 8))
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .modifier(SidebarIconHint(title: title))
        .accessibilityLabel(title)
    }
}

struct SidebarIconHint: ViewModifier {
    let title: String
    @Environment(\.isEnabled) private var isEnabled
    @FocusState private var isFocused: Bool
    @ViewState private var isHovering = false

    private var isVisible: Bool { isEnabled && (isHovering || isFocused) }

    func body(content: Content) -> some View {
        content
            .focused($isFocused)
            .onHover { isHovering = $0 }
            .overlay {
                if isVisible {
                    GeometryReader { button in
                        Text(title)
                            .desktopUIFont(.callout, weight: .medium)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.92), in: .capsule)
                            .fixedSize()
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
