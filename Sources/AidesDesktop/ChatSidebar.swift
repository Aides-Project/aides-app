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
    var lease: WorkspaceRouteLease? = nil
    let newChat: (UUID?) -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void
    @Binding var scroll: ScrollPosition
    @ViewState private var listContentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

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
            if let area {
                area.activityButton(palette: palette).padding(.horizontal, 8).padding(.vertical, 10)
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
        let standalone = area == nil ? chats : chats.filter { $0.projectID == nil }
        return VStack(alignment: .leading, spacing: 12) {
            if let area {
                AreaSidebar(
                    area: area, chats: chats, selection: selection, canEdit: canEdit,
                    newChat: newChat, archiveChat: archiveChat, openChat: openChat
                )
            }
            ChatSidebarSection(title: L10n.text("Chats"), add: canEdit ? { newChat(nil) } : nil,
                               addTitle: L10n.text("New Chat"), empty: !standalone.contains { $0.archivedAt == nil }) {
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
                .lineLimit(1)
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
            } else {
                HStack {
                    Text(title).desktopUIFont(.callout, weight: .medium).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    Button { add?() } label: {
                        Image(systemName: "plus").desktopUIFont(.body, weight: .medium)
                    }.buttonStyle(DesktopIconButtonStyle()).disabled(add == nil)
                        .help(addTitle).accessibilityLabel(addTitle)
                }.foregroundStyle(palette.secondary.color).padding(.leading, 8).padding(.trailing, 2)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
    case project(enabled: Bool, settings: () -> Void, newChat: () -> Void)
    case archive(enabled: Bool, action: () -> Void)
}

struct SidebarListRow<Content: View>: View {
    @Environment(\.desktopTypography) private var typography
    @Environment(\.appearsActive) private var active
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.desktopPalette) private var palette
    var selected = false
    let rowActions: SidebarRowActions?
    let labelHelp: String
    let action: () -> Void
    var shortcut: SidebarPageShortcut? = nil
    @ViewBuilder let content: () -> Content

    @ViewState private var isHovering = false
    @ViewState private var hoveredIcon: String?
    private enum Control: Hashable { case row, settings, action }
    @FocusState private var focusedControl: Control?

    private var hovered: Bool { isEnabled && active && isHovering }
    private var showsActions: Bool {
        if case .project = rowActions { return true }
        return selected || hovered || focusedControl != nil
    }

    var body: some View {
        HStack(spacing: 0) {
            let button = Button(action: action) {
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
            .focused($focusedControl, equals: .row)
            .accessibilityAddTraits(selected ? .isSelected : [])

            if let shortcut {
                button.focusable(true, interactions: .activate).modifier(shortcut)
            } else {
                button
            }

            if let rowActions {
                HStack(spacing: 3) {
                    switch rowActions {
                    case let .project(enabled, settings, newChat):
                        rowButton("folder.badge.gearshape", title: "Project Settings", enabled: enabled, action: settings)
                            .focused($focusedControl, equals: .settings)
                        rowButton(newChatSymbol, title: "New Chat", enabled: enabled, action: newChat)
                            .focused($focusedControl, equals: .action)
                    case let .archive(enabled, archive):
                        rowButton("archivebox", title: "Archive chat", enabled: enabled, action: archive)
                            .focused($focusedControl, equals: .action)
                            .accessibilityIdentifier("archive-chat-row")
                    }
                }
                .padding(.trailing, 4)
                .opacity(showsActions ? 1 : 0.001)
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
    }

    private func rowButton(
        _ icon: String, title: LocalizedText, enabled: Bool, action: @escaping () -> Void
    ) -> some View {
        let caption = L10n.text(title)
        let highlighted = enabled && hovered && hoveredIcon == icon
        return Button(action: action) {
            Image(systemName: icon)
                .desktopUIFont(.caption, weight: .medium)
                .foregroundStyle(highlighted ? palette.link : palette.secondary.color)
                .frame(width: typography.controlHeight(21), height: typography.controlHeight(23))
                .contentShape(.rect)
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
