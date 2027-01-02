import AidesCore
import SwiftUI

struct ChatSearchButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "magnifyingglass")
                .desktopUIFont(.title3)
        }
        .buttonStyle(DesktopIconButtonStyle())
        .help(L10n.text("Search chats"))
        .accessibilityLabel(L10n.text("Search chats"))
        .accessibilityIdentifier("open-chat-search")
    }
}

struct ChatSearchOverlay: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let chat: Chat?
    let area: UUID?
    let chats: [Chat]
    let scope: String
    let close: () -> Void
    let openChat: (UUID) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.desktopTypography) private var type
    @ViewState private var entireWorkspace = false
    @ViewState private var query = ""
    @ViewState private var selected: UUID?
    @FocusState private var searchFocused: Bool

    var body: some View {
        let results = matchingChats(chats, query: query)
        let current = results.first(where: { $0.id == selected }) ?? results.first
        GeometryReader { geometry in
            let compact = geometry.size.width < 420 + max(0, type.uiSize - 13) * 12
            ZStack {
                DesktopSurface.modalBackdrop(in: colorScheme)
                    .accessibilityHidden(true)

                VStack(spacing: 0) {
                    HStack {
                        if compact {
                            DesktopPicker(L10n.text("Search scope"), selection: $entireWorkspace, options: [
                                .init(false, L10n.text("Chats")), .init(true, L10n.text("Entire workspace"))
                            ], showsLabel: false)
                            .accessibilityIdentifier("chat-search-scope")
                            Spacer(minLength: 0)
                        } else {
                            scopePicker.pickerStyle(.segmented)
                        }
                        Button(action: close) {
                            Image(systemName: "xmark")
                        }
                        .buttonStyle(DesktopIconButtonStyle())
                        .accessibilityLabel(L10n.text("Close search"))
                    }
                    .padding(.horizontal, 14).padding(.top, 12)
                    .onExitCommand(perform: close)
                    if entireWorkspace {
                        WorkspaceLookupPanel(workspace: workspace, chat: chat, area: area,
                                             close: close, openChat: openChat)
                            .id(ChatSession(workspace))
                    } else {
                        chatResults(results, current: current, compact: compact)
                            .defaultFocus($searchFocused, true)
                            .task {
                                await Task.yield()
                                if !Task.isCancelled { searchFocused = true }
                            }
                            .onExitCommand(perform: close)
                    }
                }
                .frame(width: min(680, max(0, geometry.size.width - 24)),
                       height: min(540, max(0, geometry.size.height - 46)))
                .desktopModalCard(in: colorScheme, material: .regular)
                .workspaceBackdrop(lease: WorkspaceRouteLease(workspace)) { close() }
                .offset(y: -min(16, geometry.size.height * 0.025))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("chat-search-overlay")
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    private var scopePicker: some View {
        Picker(L10n.text("Search scope"), selection: $entireWorkspace) {
            Text(L10n.text("Chats")).tag(false)
            Text(L10n.text("Entire workspace")).tag(true)
        }
        .labelsHidden()
        .accessibilityIdentifier("chat-search-scope")
    }

    private func chatResults(_ results: [Chat], current: Chat?, compact: Bool) -> some View {
        let context = ChatSearchContext(chats: results, projects: workspace.state.projects)
        let arrangement = compact ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                                  : AnyLayout(HStackLayout(spacing: 10))
        return VStack(spacing: 0) {
            arrangement {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary())
                        .accessibilityHidden(true)
                    TextField(L10n.text("Search chats"), text: $query)
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .accessibilityIdentifier("chat-search-input")
                        .onSubmit {
                            // AppKit can retain the original field action across
                            // highlight changes. Resolve the current state here.
                            let live = matchingChats(chats, query: query)
                            if let id = live.first(where: { $0.id == selected })?.id ?? live.first?.id {
                                openChat(id)
                            }
                        }
                        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                            let live = matchingChats(chats, query: query)
                            guard !live.isEmpty,
                                  (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true
                            else { return .ignored }
                            let offset = press.key == .upArrow ? -1 : 1
                            let index = live.firstIndex { $0.id == selected } ?? 0
                            selected = live[min(live.count - 1, max(0, index + offset))].id
                            return .handled
                        }
                    DesktopClearSearch(text: $query) { searchFocused = true }
                }.desktopInput(.search).layoutPriority(1)
                Text(verbatim: scope).lineLimit(1).help(scope).desktopUIFont(.callout, weight: .medium)
                    .frame(minWidth: compact ? nil : 62, maxWidth: compact ? nil : 156, alignment: .leading)
                    .foregroundStyle(DesktopSecondary()).padding(.horizontal, 9).padding(.vertical, 4)
                    .background(palette.shade.color, in: .capsule)
            }
            .desktopUIFont(.title3)
            .padding(compact ? 10 : 16)

            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 4) {
                        if results.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(L10n.text(query.trimmed.isEmpty ? "No chats yet." : "No matching chats"))
                                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                if !query.trimmed.isEmpty {
                                    Button(L10n.text("Clear search")) { query = ""; searchFocused = true }
                                        .desktopLink()
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                        }
                        ForEach(results) { chat in
                            searchRow(chat, detail: context[chat], selected: chat.id == current?.id)
                                .id(chat.id)
                        }
                    }
                    .padding(8)
                }
                .defaultScrollAnchor(.top)
                .id(query)
                .onChange(of: query) { selected = nil }
                .onChange(of: selected, initial: true) { if let selected { proxy.scrollTo(selected) } }
            }
        }
    }

    private func searchRow(_ chat: Chat, detail: String?, selected: Bool) -> some View {
        let title = chatTitle(chat)
        return SidebarListRow(selected: selected, rowActions: nil,
                              labelHelp: [title, detail].compactMap { $0 }.joined(separator: "\n"),
                              action: { openChat(chat.id) }) {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).lineLimit(2)
                    if let detail {
                        Text(verbatim: detail).desktopUIFont(.callout)
                            .foregroundStyle(DesktopSecondary()).lineLimit(nil)
                    }
                }
            } icon: {
                if chat.isAide {
                    AidesMark()
                        .fill(.foreground)
                        .frame(width: type.uiSize + 1, height: type.uiSize + 1)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: chat.icon)
                }
            }
        }
    }
}

func matchingChats(_ chats: [Chat], query: String) -> [Chat] {
    let text = query.trimmed
    return chats.reversed().filter { chat in
        chat.archivedAt == nil && (text.isEmpty || chatTitle(chat).localizedStandardContains(text))
    }
}

#if DEBUG
#Preview("Search chats") {
    WorkspaceCanvas(page: .chat(CanvasExamples.homeChat.id), search: true)
}
#endif
