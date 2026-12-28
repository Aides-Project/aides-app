import AppKit
import SwiftUI

extension EnvironmentValues {
    /// Opt in when a scroll view has a reading inset beyond its visible controls.
    @Entry var actionMenuFocusInset: CGFloat? = nil
}

/// Use for commands, not for selecting a persistent value. Menu content keeps
/// its SwiftUI identities (especially ForEach IDs) and the original actions.
/// Leave the Button styling inside the menu to this control.
struct DesktopActionMenu<Content: View, Label: View>: View {
    private let content: Content
    private let label: Label
    private let iconOnly: Bool
    private let showTrigger: Bool
    private let focusedKey: (@MainActor (NSEvent) -> Bool)?
    @ViewState private var owner = DesktopActionMenuOwner()
    @Environment(\.actionMenuFocusInset) private var focusInset

    init(iconOnly: Bool = false, showTrigger: Bool = true,
         focusedKey: (@MainActor (NSEvent) -> Bool)? = nil,
         @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.showTrigger = showTrigger
        self.focusedKey = focusedKey
        self.content = content()
        self.label = label()
        self.iconOnly = iconOnly
    }

    init(_ title: String, @ViewBuilder content: () -> Content) where Label == Text {
        self.init(content: content) { Text(verbatim: title) }
    }

    var body: some View {
        // Keep the native keyboard anchor mounted and reachable by Tab even
        // when the pointer-only affordance is hidden.
        let visible = showTrigger || owner.focused || owner.expanded
        Button {
            if owner.expanded {
                owner.anchor?.dismiss()
            } else {
                owner.anchor?.open(fromKeyboard: false)
            }
        } label: {
            HStack(spacing: 8) {
                if iconOnly {
                    label.labelStyle(.iconOnly)
                } else {
                    label.labelStyle(.titleAndIcon)
                    Image(systemName: owner.expanded ? "chevron.up" : "chevron.down")
                        .desktopUIFont(.callout, weight: .regular).accessibilityHidden(true)
                }
            }
            .desktopUIFont(.body, weight: .regular).fontWeight(.regular)
            .opacity(visible ? 1 : 0)
        }
        .buttonStyle(ActionMenuButtonStyle(iconOnly: iconOnly, expanded: owner.expanded, focused: owner.focused))
        .allowsHitTesting(visible)
        .focusable(false)
        .focusEffectDisabled()
        .onChange(of: owner.focused) { _, focused in
            guard focused, let focusInset, let anchor = owner.anchor,
                  anchor.window?.firstResponder === anchor else { return }
            anchor.scrollToVisible(anchor.bounds.insetBy(dx: 0, dy: -focusInset))
        }
        .accessibilityValue(L10n.text(owner.expanded ? "Expanded" : "Collapsed"))
        .accessibilityAction {
            if owner.expanded { owner.anchor?.dismiss() }
            else { owner.anchor?.open(fromKeyboard: true) }
        }
        .background {
            DesktopActionMenuBridge(owner: owner, content: content, focusedKey: focusedKey)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

private struct ActionMenuButtonStyle: ButtonStyle {
    let iconOnly: Bool
    let expanded: Bool
    let focused: Bool
    @Environment(\.desktopPalette) private var palette
    @Environment(\.isEnabled) private var enabled
    @Environment(\.desktopTypography) private var type
    @Environment(\.controlSize) private var size
    @ViewState private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let active = enabled && (expanded || configuration.isPressed)
        let compact = size == .small || size == .mini
        let height = type.controlHeight(compact ? 24 : iconOnly ? 32 : 28)
        let fill = active ? palette.selection.background : enabled && hovered ? palette.hover.background :
            iconOnly ? Color.clear : palette.shade.color
        configuration.label
            .foregroundStyle(enabled ? (iconOnly && !active ? palette.glyph.color : palette.link)
                             : palette.action(enabled: false).foreground)
            .padding(.horizontal, iconOnly ? 0 : compact ? 8 : 10)
            .frame(minWidth: height, minHeight: height)
            .background(fill, in: shape)
            .overlay {
                if enabled && focused { shape.strokeBorder(palette.focus, lineWidth: 1).allowsHitTesting(false) }
            }
            .contentShape(shape)
            .onHover { hovered = $0 }
    }
}

private struct DesktopActionMenuBridge<Content: View>: NSViewRepresentable {
    let owner: DesktopActionMenuOwner
    let content: Content
    let focusedKey: (@MainActor (NSEvent) -> Bool)?

    func makeNSView(context: Context) -> DesktopActionMenuAnchor {
        let view = DesktopActionMenuAnchor()
        view.owner = owner
        owner.anchor = view
        return view
    }

    func updateNSView(_ view: DesktopActionMenuAnchor, context: Context) {
        let env = context.environment
        let style = DesktopPickerStyle(palette: env.desktopPalette, typography: env.desktopTypography,
                                       rtl: env.layoutDirection == .rightToLeft)
        view.configure(enabled: env.isEnabled, style: style, focusedKey: focusedKey) { selection in
            AnyView(VStack(alignment: .leading, spacing: 0) {
                Group(sections: content) { sections in
                    ForEach(sections) { section in
                        if !section.header.isEmpty {
                            section.header.desktopUIFont(.callout, weight: .regular)
                                .foregroundStyle(style.palette.secondary.color)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(section.content) { row in
                            ActionMenuRow(selection: selection, row: row)
                        }
                        section.footer
                    }
                }
            }
                .labelStyle(.titleAndIcon)
                .buttonStyle(ActionMenuCommands(selection: selection))
                .toggleStyle(ActionMenuToggle())
                .desktopUIFont(.body, weight: .regular).fontWeight(.regular)
                .foregroundStyle(style.palette.text.color)
                .multilineTextAlignment(.leading)
                .environment(\.desktopTypography, style.typography)
                .environment(\.desktopAccent, env.desktopAccent)
                .environment(\.locale, env.locale)
                .environment(\.layoutDirection, env.layoutDirection)
                .environment(\.colorScheme, env.colorScheme)
                .environment(\.openURL, env.openURL))
        }
    }

    static func dismantleNSView(_ view: DesktopActionMenuAnchor, coordinator: ()) { view.detach() }
}

private struct ActionMenuToggle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                configuration.label
                Spacer(minLength: 8)
                Image(systemName: "checkmark").opacity(configuration.isOn ? 1 : 0).accessibilityHidden(true)
            }
        }
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

/// VoiceOver activates the original Button, bypassing its primitive style.
/// Route its outer accessibility action through the same live command.
private struct ActionMenuID: PreferenceKey {
    static var defaultValue: UUID? { nil }

    static func reduce(value: inout UUID?, nextValue: () -> UUID?) {
        value = nextValue() ?? value
    }
}

private struct ActionMenuRow: View {
    let selection: DesktopActionMenuSelection
    let row: Subview
    @ViewState private var id: UUID?
    @AccessibilityFocusState private var reading: Bool

    var body: some View {
        row.onPreferenceChange(ActionMenuID.self) { id = $0 }
            .accessibilityAction { if let id { selection.choose(id) } }
            .accessibilityFocused($reading)
            .onChange(of: selection.keyboard && selection.target == id) { if $1 { reading = true } }
    }
}

private struct ActionMenuCommands: PrimitiveButtonStyle {
    let selection: DesktopActionMenuSelection

    func makeBody(configuration: Configuration) -> some View {
        ActionMenuItem(selection: selection, configuration: configuration)
    }
}

private struct ActionMenuItem: View {
    let selection: DesktopActionMenuSelection
    let configuration: PrimitiveButtonStyleConfiguration
    @ViewState private var id = UUID()
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        let highlighted = selection.target == id
        let focused = highlighted && selection.keyboard
        Button(role: configuration.role) {
            if enabled { selection.choose(id) }
        } label: {
            configuration.label
        }
        .buttonStyle(ActionMenuItemStyle(highlighted: highlighted, focused: focused))
        .background {
            ActionMenuMarker(id: id, enabled: enabled, selection: selection) { configuration.trigger() }
                .allowsHitTesting(false).accessibilityHidden(true)
        }
        .preference(key: ActionMenuID.self, value: id)
        .onHover { over in selection.hover(id, over: over && enabled) }
    }
}

private struct ActionMenuItemStyle: ButtonStyle {
    let highlighted: Bool
    let focused: Bool
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let style = DesktopPickerStyle(palette: palette, typography: type, rtl: false)
        let ink = configuration.role == .destructive ? palette.deletion :
            highlighted ? palette.link : palette.text.color
        configuration.label
            .desktopUIFont(.body, weight: .regular).fontWeight(.regular)
            .foregroundStyle(enabled ? ink : palette.action(enabled: false).foreground)
            .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: style.triggerHeight + 3, alignment: .leading)
            .background(enabled && configuration.isPressed ? palette.selection.background :
                        enabled && highlighted ? palette.hover.background : .clear, in: shape)
            .overlay {
                if enabled && focused { shape.strokeBorder(palette.focus, lineWidth: 1).allowsHitTesting(false) }
            }
            .contentShape(shape)
    }
}

/// Keep a live command for keyboard activation without extracting or
/// interpreting Button labels. The marker itself never handles clicks.
private struct ActionMenuMarker: NSViewRepresentable {
    let id: UUID
    let enabled: Bool
    let selection: DesktopActionMenuSelection
    let action: @MainActor () -> Void

    func makeNSView(context: Context) -> DesktopActionMenuCommand {
        let command = DesktopActionMenuCommand(id: id)
        command.selection = selection
        selection.commands.add(command)
        return command
    }

    func updateNSView(_ command: DesktopActionMenuCommand, context: Context) {
        command.action = enabled ? action : nil
    }

    static func dismantleNSView(_ command: DesktopActionMenuCommand, coordinator: ()) {
        command.action = nil
        command.selection?.commands.remove(command)
    }
}
