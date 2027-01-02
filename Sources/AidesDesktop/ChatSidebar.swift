import AidesCore
import SwiftUI

private let newChatSymbol = "pencil.line"

struct ChatSidebar: View {
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography

    let chats: [Chat]
    let selection: UUID?
    let canEdit: Bool
    let search: () -> Void
    var area: ChatSidebarArea? = nil
    var home: AideSidebar? = nil
    var lease: WorkspaceRouteLease? = nil
    let newChat: (UUID?) -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void
    @Binding var scroll: ScrollPosition
    @ViewState private var listContentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let home { home.padding(.horizontal, 8).padding(.bottom, 12) }

            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 0) {
                        sections
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listContentHeight = $0 }
                        SidebarContextMenu(items: contextMenuItems, scope: .init(lease: lease, area: area?.id))
                        .frame(maxWidth: .infinity)
                        .frame(height: max(14, viewport.size.height - listContentHeight))
                        .accessibilityHidden(true)
                    }
                }.scrollPosition($scroll)
            }
        }
    }

    private var contextMenuItems: [SidebarContextMenu.Item] {
        var items: [SidebarContextMenu.Item] = [
            .init(title: L10n.text("New Chat"), symbol: newChatSymbol,
                  action: canEdit ? { newChat(nil) } : nil)
        ]
        if let area {
            items.append(.init(title: L10n.text("New Project"), symbol: "folder.badge.plus",
                               action: canEdit ? area.newProject : nil))
        }
        return items
    }

    private var sections: some View {
        let standalone = chats.filter { !$0.isAide && (area == nil || $0.projectID == nil) }
        return VStack(alignment: .leading, spacing: 12) {
            if let area {
                AreaSidebar(
                    area: area, chats: chats, selection: selection, canEdit: canEdit,
                    newChat: newChat, archiveChat: archiveChat, openChat: openChat
                )
            }
            ChatSidebarSection(title: L10n.text("Chats"), add: canEdit ? { newChat(nil) } : nil,
                               addTitle: L10n.text("New Chat"), empty: !standalone.contains { $0.archivedAt == nil },
                               namedAdd: home != nil) {
                ChatSidebarRows(
                    chats: standalone, selection: selection,
                    canArchive: canEdit, archiveChat: archiveChat, openChat: openChat
                )
            }
        }
        .padding(.horizontal, 8)
    }

    private var header: some View {
        let name = area?.name ?? L10n.text("Home")
        return HStack(spacing: 4) {
            Text(name)
                .font(.system(size: typography.uiSize + 1, weight: .medium))
                .lineLimit(1).truncationMode(.middle)
                .help(name)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(area == nil ? "home-sidebar-heading" : "area-sidebar-heading")
            Spacer(minLength: 4)
            ChatSearchButton(action: search)
            if let area {
                Button(action: area.openSettings) {
                    Image(systemName: "gearshape")
                        .desktopUIFont(.callout)
                        .foregroundStyle(palette.glyph.color)
                        .frame(width: typography.controlHeight(25), height: typography.controlHeight(25))
                        .contentShape(.rect)
                }
                .buttonStyle(DesktopIconButtonStyle())
                .accessibilityLabel(L10n.text("Area Settings"))
                .help(L10n.text("Area Settings"))
                .accessibilityIdentifier("open-area-settings")
            }
        }
        .padding(.leading, 15)
        .padding(.trailing, 9)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }
}

struct ChatSidebarSection<Content: View>: View {
    @Environment(\.desktopPalette) private var palette
    let title: String
    var add: (() -> Void)?
    var addTitle: String
    var empty = false
    var namedAdd = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if empty {
                Button { add?() } label: {
                    Label(addTitle, systemImage: "plus")
                        .desktopUIFont(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.desktopFlat)
                .disabled(add == nil)
                .controlSize(.small)
                .padding(.leading, 4)
            } else if namedAdd {
                ViewThatFits(in: .horizontal) {
                    heading(showActionTitle: true)
                    heading(showActionTitle: false)
                }
            } else {
                heading(showActionTitle: false)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heading(showActionTitle: Bool) -> some View {
        HStack {
            Text(title).desktopUIFont(.callout, weight: .medium)
                .fixedSize(horizontal: showActionTitle, vertical: false)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            if showActionTitle {
                Button { add?() } label: {
                    Label(addTitle, systemImage: "plus").desktopUIFont(.callout).fixedSize()
                }
                .desktopLink()
                .frame(minHeight: 28)
                .disabled(add == nil)
                .accessibilityIdentifier("home-new-chat")
            } else if namedAdd {
                addIcon.accessibilityIdentifier("home-new-chat")
            } else {
                addIcon
            }
        }
        .foregroundStyle(palette.secondary.color).padding(.leading, 8).padding(.trailing, 2)
    }

    private var addIcon: some View {
        Button { add?() } label: {
            Image(systemName: "plus").desktopUIFont(.body, weight: .medium)
        }.buttonStyle(DesktopIconButtonStyle()).disabled(add == nil)
            .help(addTitle).accessibilityLabel(addTitle)
    }
}

struct ChatSidebarRows: View {
    let chats: [Chat]
    let selection: UUID?
    let canArchive: Bool
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void

    var body: some View {
        let active = chats.filter { $0.archivedAt == nil }
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(active.reversed(), content: chatRow)
        }
    }

    private func chatRow(_ chat: Chat) -> some View {
        ChatSidebarRow(
            chat: chat, selected: selection == chat.id,
            rowActions: .archive(enabled: canArchive) { archiveChat(chat.id) }
        ) { openChat(chat.id) }
    }
}

struct ChatSidebarRow: View {
    let chat: Chat
    let selected: Bool
    var icon: String? = nil
    var rowActions: SidebarRowActions? = nil
    let action: () -> Void

    var body: some View {
        SidebarListRow(selected: selected, rowActions: rowActions, labelHelp: chatTitle(chat), action: action) {
            if let icon {
                Label(chatTitle(chat), systemImage: icon)
            } else {
                Text(chatTitle(chat))
            }
        }
    }
}

enum SidebarRowActions {
    case project(enabled: Bool, id: UUID, settings: () -> Void, newChat: () -> Void)
    case archive(enabled: Bool, action: () -> Void)

    func showsActions(active: Bool, enabled: Bool, hovered: Bool,
                      keyboardFocused: Bool, readerFocused: Bool, selected: Bool) -> Bool {
        switch self {
        case .project:
            active && enabled && (hovered || keyboardFocused || readerFocused)
        case .archive:
            selected || (active && enabled && hovered) || keyboardFocused
        }
    }
}

struct SidebarListRow<Content: View>: View {
    @Environment(\.desktopTypography) private var typography
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.desktopPalette) private var palette
    var selected = false
    let rowActions: SidebarRowActions?
    let labelHelp: String
    let action: () -> Void
    var isPage = false
    @ViewBuilder let content: () -> Content

    @ViewState private var isHovering = false
    @ViewState private var hoveredIcon: String?
    private enum Control: Hashable { case row, settings, action }
    @FocusState private var focusedControl: Control?
    @AccessibilityFocusState private var readerControl: Control?

    private var isProject: Bool {
        if case .project = rowActions { return true }
        return false
    }

    private var hovered: Bool { isEnabled && active && isHovering }
    private var showsActions: Bool {
        rowActions?.showsActions(active: active, enabled: isEnabled, hovered: isHovering,
                                 keyboardFocused: focusedControl != nil, readerFocused: readerControl != nil,
                                 selected: selected) ?? false
    }

    var body: some View {
        HStack(spacing: 0) {
            let button = Button { perform(action, from: .row) } label: {
                content()
                    .desktopUIFont(.body, weight: selected ? .medium : .regular)
                    .foregroundStyle(selected ? palette.selection.foreground : palette.text.color)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(labelHelp)
            .accessibilityAddTraits(selected ? .isSelected : [])

            if case let .project(_, id, _, _) = rowActions {
                keyboardControl(button, control: .row, action: action)
                    .accessibilityIdentifier("project-settings-row-" + id.uuidString)
                    .task {
                        // AppKit may choose the first project as the initial
                        // key view before the user has navigated with Tab.
                        await Task.yield()
                        if !Task.isCancelled, focusedControl == .row, readerControl == nil {
                            focusedControl = nil
                        }
                    }
            } else if isPage {
                keyboardControl(button, control: .row, action: action)
                    .focusEffectDisabled()
                    .overlay(alignment: .leading) {
                        if active, focusedControl == .row, isEnabled {
                            SidebarPageFocus(palette: palette, selected: selected)
                        }
                    }
            } else {
                button.focused($focusedControl, equals: .row)
            }

            if let rowActions {
                HStack(spacing: 3) {
                    switch rowActions {
                    case let .project(enabled, id, settings, newChat):
                        projectButton("folder.badge.gearshape", title: "Project Settings", control: .settings,
                                      enabled: enabled, action: settings)
                            .accessibilityIdentifier("project-settings-" + id.uuidString)
                        projectButton(newChatSymbol, title: "New Chat", control: .action,
                                      enabled: enabled, action: newChat)
                            .accessibilityIdentifier("project-new-chat-" + id.uuidString)
                    case let .archive(enabled, archive):
                        rowButton("archivebox", title: "Archive chat", enabled: enabled, action: archive)
                            .focused($focusedControl, equals: .action)
                            .accessibilityIdentifier("archive-chat-row")
                    }
                }
                .padding(.trailing, 4)
                .opacity(isProject || showsActions ? 1 : 0.001)
                .allowsHitTesting(showsActions)
            }
        }
        .background(
            selected ? palette.selection.background : hovered ? palette.hover.background : .clear,
            in: .rect(cornerRadius: 8)
        )
        .contentShape(.rect)
        .onHover { inside in
            isHovering = inside
            if !inside { hoveredIcon = nil }
        }
        .onChange(of: active) { _, active in
            if !active, isProject {
                isHovering = false
                hoveredIcon = nil
            }
        }
    }

    private func perform(_ action: () -> Void, from control: Control) {
        // A click also focuses a focusable button. In a fast click the focus
        // change may land after the action. Never clear a different control.
        // Keyboard activation runs directly in onKeyPress.
        if isProject || isPage, readerControl == nil {
            if focusedControl == control {
                focusedControl = nil
            } else {
                Task { @MainActor in
                    if focusedControl == control, readerControl == nil { focusedControl = nil }
                }
            }
        }
        action()
    }

    private func keyboardControl(_ button: some View, control: Control, enabled: Bool = true,
                                action: @escaping () -> Void) -> some View {
        button
            .focusable(enabled && isEnabled)
            .focused($focusedControl, equals: control)
            .accessibilityFocused($readerControl, equals: control)
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard active, enabled, isEnabled, press.modifiers.isEmpty else { return .ignored }
                action()
                return .handled
            }
    }

    private func projectButton(_ icon: String, title: LocalizedText, control: Control,
                               enabled: Bool, action: @escaping () -> Void) -> some View {
        let button = rowButton(icon, title: title, enabled: enabled) { perform(action, from: control) }
        return keyboardControl(button, control: control, enabled: enabled, action: action)
    }

    private func rowButton(
        _ icon: String, title: LocalizedText, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        let caption = L10n.text(title)
        let highlighted = enabled && hovered && hoveredIcon == icon
        return Button(action: action) {
            let image = Image(systemName: icon)
                .desktopUIFont(.caption, weight: .medium)
                .foregroundStyle(highlighted ? palette.link : palette.secondary.color)
                .frame(width: typography.controlHeight(21), height: typography.controlHeight(23))
                .contentShape(.rect)
            if isProject {
                // Keep the buttons in the tab and accessibility order even
                // while the graphics are hidden and pointer hits are off.
                image.opacity(showsActions ? 1 : 0)
                    .animation(showsActions && !reduceMotion ? .easeOut(duration: 0.12) : nil, value: showsActions)
            } else {
                image
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(caption)
        .disabled(!enabled)
        .onHover { inside in
            if inside {
                hoveredIcon = icon
            } else if hoveredIcon == icon {
                hoveredIcon = nil
            }
        }
        .anchorPreference(key: SidebarActionHint.self, value: .bounds) { bounds in
            highlighted ? SidebarActionHint(caption: caption, bounds: bounds) : nil
        }
    }


}

struct SidebarActionHint: PreferenceKey {
    let caption: String
    let bounds: Anchor<CGRect>

    static var defaultValue: Self? { nil }

    static func reduce(value: inout Self?, nextValue: () -> Self?) {
        if let next = nextValue() { value = next }
    }

    @MainActor
    func overlay(in geometry: GeometryProxy) -> some View {
        let point = geometry[bounds]
        let below = point.minY < 44
        return SidebarHint(caption: caption)
            .frame(width: 0, height: 0, alignment: below ? .top : .bottom)
            .offset(x: point.midX, y: below ? point.maxY + 5 : point.minY - 5)
    }
}

func chatTitle(_ chat: Chat) -> String {
    chat.hasLegacySecretaryTitle ? L10n.text("Chat") : chat.title
}

struct SidebarPageFocus: View {
    let palette: DesktopPalette
    let selected: Bool

    var body: some View {
        Capsule()
            .fill(palette.focus)
            .frame(width: palette.increased ? 4 : 3, height: 16)
            .padding(1)
            .background {
                // Give the focus mark a known adjacent color even over
                // translucent material. The selection is already opaque.
                if !selected { Capsule().fill(palette.sidebar.color) }
            }
            .clipped()
            .padding(.leading, 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
