import AidesCore
import SwiftUI

private let newChatSymbol = "pencil.line"

struct ChatSidebar: View {
    @Environment(\.desktopTypography) private var typography

    let chats: [Chat]
    let selection: UUID?
    let canEdit: Bool
    let search: () -> Void
    var area: ChatSidebarArea? = nil
    let newChat: (UUID?) -> Void
    let archiveChat: (UUID) -> Void
    let openChat: (UUID) -> Void
    @ViewState private var listContentHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 0) {
                        sections
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listContentHeight = $0 }
                        SidebarContextMenu(items: contextMenuItems)
                        .frame(maxWidth: .infinity)
                        .frame(height: max(14, viewport.size.height - listContentHeight))
                        .accessibilityHidden(true)
                    }
                }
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
        VStack(alignment: .leading, spacing: 17) {
            if let area {
                AreaSidebar(
                    area: area, chats: chats, selection: selection, canEdit: canEdit,
                    newChat: newChat, archiveChat: archiveChat, openChat: openChat
                )
            }
            ChatSidebarSection(title: L10n.text("Chats")) {
                ChatSidebarAction(title: L10n.text("New Chat"), icon: newChatSymbol) { newChat(nil) }
                    .disabled(!canEdit)
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                ChatSidebarRows(
                    chats: area == nil ? chats : chats.filter { $0.projectID == nil }, selection: selection,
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
                        .foregroundStyle(.secondary)
                        .frame(width: 25, height: 25)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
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
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .desktopUIFont(.callout, weight: .medium)
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 8)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ChatSidebarAction: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .desktopUIFont(.body, weight: .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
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
    var selected = false
    let rowActions: SidebarRowActions?
    let labelHelp: String
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @ViewState private var isHovering = false
    @ViewState private var hoveredIcon: String?
    private enum Control: Hashable { case row, action }
    @FocusState private var focusedControl: Control?

    var body: some View {
        HStack(spacing: 0) {
            Button(action: action) {
                content()
                    .desktopUIFont(.body, weight: selected ? .medium : .regular)
                    .foregroundStyle(.primary)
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

            if let rowActions, isHovering || focusedControl != nil {
                HStack(spacing: 3) {
                    switch rowActions {
                    case let .project(enabled, settings, newChat):
                        rowButton("folder.badge.gearshape", title: "Project Settings", enabled: enabled, action: settings)
                        rowButton("ellipsis", title: "More actions", enabled: false, action: {})
                        rowButton(newChatSymbol, title: "New Chat", enabled: enabled, action: newChat)
                            .focused($focusedControl, equals: .action)
                    case let .archive(enabled, archive):
                        rowButton("archivebox", title: "Archive chat", enabled: enabled, action: archive)
                            .focused($focusedControl, equals: .action)
                            .accessibilityIdentifier("archive-chat-row")
                    }
                }
                .padding(.trailing, 4)
            }
        }
        .background(
            selected ? DesktopSurface.selection : isHovering ? DesktopSurface.selection.opacity(0.88) : .clear,
            in: .rect(cornerRadius: 7)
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
        return Button(action: action) {
            Image(systemName: icon)
                .desktopUIFont(.caption, weight: .medium)
                .foregroundStyle(hoveredIcon == icon ? Color.primary : Color.secondary)
                .frame(width: 21, height: 23)
                .contentShape(.rect)
        }
        .buttonStyle(SidebarIconButtonStyle())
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
            hoveredIcon == icon ? SidebarActionHint(caption: caption, bounds: bounds) : nil
        }
    }

    private struct SidebarIconButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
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
        return Text(caption)
            .desktopUIFont(.callout, weight: .medium)
            .foregroundStyle(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(.black.opacity(0.92), in: .capsule)
            .fixedSize()
            .frame(width: 0, height: 0, alignment: .bottom)
            .offset(x: point.midX, y: point.minY - 5)
    }
}

func chatTitle(_ chat: Chat) -> String {
    chat.hasLegacySecretaryTitle ? L10n.text("Chat") : chat.title
}
