import AidesCore
import SwiftUI

/// Navigation belongs to this chat, not a lazy row. A successful write
/// invalidates the row immediately but its non-business receipt survives.
struct ChatCardOpen: Identifiable {
    let id = UUID()
    let task: UUID?
    let locator: UUID?
    let index: Int?
    let expires: Date?
    private let installation: UUID?
    private let binding: UUID?
    private let page: UUID?
    private let operation: String?
    let reading: Bool
    private let readingPin: String?

    init(_ card: ComponentChatCard? = nil, index: Int? = nil) {
        task = card?.task
        locator = card?.id
        expires = card?.expires
        installation = card?.installation
        binding = card?.binding
        page = card?.page
        operation = card?.operation
        self.index = index
        reading = card?.reading != nil
        readingPin = index.flatMap { card?.readingPin(at: $0) }
    }

    func matches(_ card: ComponentChatCard) -> Bool {
        guard let task, let locator, let page,
              card.accepts(task: task, locator: locator, privateUntil: nil),
              installation == card.installation, binding == card.binding,
              page == card.page, operation == card.operation, reading == (card.reading != nil) else { return false }
        if reading {
            guard let expires, expires > .now else { return false }
            guard let index else { return true }
            return readingPin != nil && readingPin == card.readingPin(at: index)
        }
        guard expires == card.expires else { return false }
        return index.map(card.rows.indices.contains) ?? true
    }

    func selection(_ focus: ComponentJSON, card: ComponentChatCard) -> NoticeSelection? {
        guard index != nil, matches(card),
              let selection = NoticeSelection(focus, readingPin: readingPin),
              selection.view == page?.uuidString,
              selection.operation == (reading ? card.reading?.operation : card.operation) else { return nil }
        return selection
    }
}

private struct ChatCardOpenKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatCardOpen) -> Void)? = nil
}
private struct ChatCardReceiptKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatCardReceipt) -> Void)? = nil
}

extension EnvironmentValues {
    var openChatCard: (@MainActor (ChatCardOpen) -> Void)? {
        get { self[ChatCardOpenKey.self] }
        set { self[ChatCardOpenKey.self] = newValue }
    }
    var chatCardReceipt: (@MainActor (ChatCardReceipt) -> Void)? {
        get { self[ChatCardReceiptKey.self] }
        set { self[ChatCardReceiptKey.self] = newValue }
    }
}

struct ChatComponentEntryButton: View {
    let close: () -> Void
    @Environment(\.openChatCard) private var open

    var body: some View {
        if let open {
            Button {
                close()
                open(ChatCardOpen())
            } label: {
                Label(L10n.text("Open a component…"), systemImage:ComponentSymbol.fallback)
            }.desktopLink()
        }
    }
}

struct ChatCardOwner: Hashable {
    let session: ChatSession
    let workspaceID: UUID
    let chatID: UUID
    let area: UUID
    let project: UUID?

    @MainActor init?(_ workspace: Workspace, chat: Chat) {
        guard chat.archivedAt == nil, let session = ChatSession(workspace), let workspaceID = workspace.currentWorkspaceID
        else { return nil }
        if let project = chat.projectID {
            guard let id = workspace.state.projects.first(where: { $0.id == project })?.areaID else { return nil }
            area = id
        } else {
            guard let id = chat.areaID else { return nil }
            area = id
        }
        self.session = session
        self.workspaceID = workspaceID
        chatID = chat.id
        self.project = chat.projectID
    }
}

struct ChatComponentHost: ViewModifier {
    let workspace: Workspace
    let chat: Chat
    @ViewState private var current: ChatCardOwner?
    @ViewState private var visit = UUID()
    @ViewState private var destination: ChatCardOpen?
    @ViewState private var receipt: ChatCardReceipt?
    @Environment(\.desktopPalette) private var palette
    private var owner: ChatCardOwner? { ChatCardOwner(workspace, chat: chat) }

    private var open: (@MainActor (ChatCardOpen) -> Void)? {
        guard let captured = owner else { return nil }
        let token = visit
        return { request in
            guard current == captured, captured == owner, token == visit, destination == nil,
                  (request.expires ?? .distantFuture) > .now else { return }
            receipt = nil
            visit = UUID()
            destination = request
        }
    }

    func body(content: Content) -> some View {
        let captured = owner
        let token = visit
        content
            .environment(\.openChatCard, open)
            .environment(\.chatCardReceipt, { result in
                guard let captured, current == captured, captured == owner, visit == token else { return }
                receipt = result
            })
            .onChange(of: owner, initial: true) {
                current = owner
                visit = UUID()
                destination = nil
                receipt = nil
            }
            .overlay(alignment: .top) {
                if current != nil, current == owner, let receipt {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(receipt.label).desktopUIFont(.body, weight:.medium)
                            let time = receipt.time?.formatted(.dateTime.year().month().day().hour().minute().second().locale(L10n.locale))
                            if let time {
                                Text(verbatim: time).desktopUIFont(.caption).foregroundStyle(.secondary)
                            }
                            DisclosureGroup(ccText("Receipt ID", "回执编号")) {
                                Text(verbatim: receipt.id.uuidString)
                                    .desktopUIFont(.caption, design: .monospaced)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            .desktopUIFont(.caption)
                        }
                        Button(L10n.text("Close"),systemImage:"xmark") { self.receipt = nil }
                            .buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly)
                            .help(L10n.text("Close receipt"))
                            .accessibilityIdentifier("chat-component-receipt-close")
                    }
                    .padding(12)
                    .background(palette.surface.color,in:.rect(cornerRadius:12))
                    .overlay {
                        RoundedRectangle(cornerRadius:12).strokeBorder(palette.edge.color)
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal).padding(.top,52)
                    .accessibilityIdentifier("chat-component-receipt")
                }
            }
            .preference(key:ChatOpenBlockKey.self, value:destination != nil)
            .managementFocusRestore(coveredBy:destination != nil)
            .onDisappear { visit = UUID(); receipt = nil; destination = nil }
            .sheet(item:$destination) { request in
                if let owner, owner == current {
                    ChatComponentDestination(workspace: workspace, owner: owner, request: request)
                        .managementSheetSize()
                }
            }
    }
}

extension ComponentClient {
    func chatViews() -> [ComponentJSON] {
        guard areaEnabled else { return [] }
        let candidates = pages("view") + bindings.filter {
            chatProjectContains($0) && $0.flag("enabled") && !pagePresentation($0).needsReview
        }
        let usable = Set(members.filter { $0.canJoinArea && canUseComponents(for: $0) }.map(\.fieldID))
        return candidates.filter { usable.contains($0.text("installation")) }
    }

    /// Entry cards are a user-selected shortcut, never a way to fetch a View
    /// for an assistant message. Widget targets must resolve without ambiguity.
    func chatEntries() -> [ComponentJSON] {
        let views = chatViews()
        let available = views + pages("widget").filter { $0["widgetLayout"]?.flag("hidden") != true }
        var seen = Set<String>()
        return available.compactMap { item in
            let key = item.text("kind") + "." + item.text("entry")
            guard let package = installations.first(where: { $0["id"] == item["installation"] }),
                  let descriptor = package["pageNames"]?[key], descriptor.flag("chatEntry") else { return nil }
            let id = item.text("kind") == "view" ? item.fieldID : pageDestination(descriptor.text("target"), from:item)
            guard let id, let selected = views.first(where: { $0.fieldID == id }), seen.insert(id).inserted else { return nil }
            return selected
        }
    }
}

private struct ChatComponentDestination: View {
    let workspace: Workspace
    let owner: ChatCardOwner
    let request: ChatCardOpen
    @ViewState private var client: ComponentClient
    @ViewState private var history = [ComponentJSON]()
    @ViewState private var exit = ChatSheetExit()
    @ViewState private var daySelection: WidgetDaySelection?
    @ViewState private var positions = [ScrollPosition(edge:.top)]
    @ViewState private var openedEpoch: UUID?
    private var ready: Bool { openedEpoch != nil }
    @ViewState private var failed = false
    @ViewState private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    init(workspace: Workspace, owner: ChatCardOwner, request: ChatCardOpen) {
        self.workspace = workspace
        self.owner = owner
        self.request = request
        let lease = ComponentClient(workspace: workspace, area: owner.area)
        lease.chatProject = owner.project
        _client = ViewState(initialValue:lease)
    }

    var body: some View {
        VStack(alignment:.leading, spacing:14) {
            heading
            if failed || !active {
                Text(ccText("Couldn’t verify the component view. Check access and the connection.",
                            "无法核验组件页面，请检查权限与连接。"))
                if active {
                    Button(L10n.text("Retry")) { failed = false; attempt += 1 }.desktopLink()
                }
            } else if !ready {
                ProgressView().controlSize(.small)
            } else if let page = history.last {
                if client.chatViews().contains(page) {
                    let account = client.inboxAccounts(for:page).first { $0.binding == page }
                    ScrollViewReader { proxy in
                        ScrollView {
                            BoundComponentPanel(workspace:workspace, client:client, item:page, inbox:account,
                                                scroll:proxy, daySelection:$daySelection) { target in
                                guard active, history.last == page, case let .component(id) = target,
                                      let next = client.pages("view").first(where: { $0.fieldID == id }),
                                      next["installation"] == page["installation"], next["connector"] == page["connector"]
                                else { return }
                                push(next)
                            }
                        }
                        .scrollPosition(position)
                    }.id(page.fieldID)
                } else {
                    Text(L10n.text("The original component view is no longer available."))
                }
            } else {
                entries
            }
        }
        .desktopUIFont(.body).padding(16)
        .chatSheetExit($exit)
        .onChange(of:active) { if !active { dismiss() } }
        .onChange(of:client.epoch) {
            // Do not carry data or page-specific actions onto a new lease.
            if let openedEpoch, openedEpoch != client.epoch && !history.isEmpty { dismiss() }
        }
        .task(id:[workspace.state.revision, attempt]) { await load() }
        .task {
            if let expires = request.expires {
                do { try await Task.sleep(for:.seconds(max(0,expires.timeIntervalSinceNow))) } catch { return }
                dismiss()
            }
        }
        .onDisappear { openedEpoch = nil; client.invalidate() }
        .privacySensitive()
    }

    private var heading: some View {
        let title = history.last.map { client.entryTitle($0) } ?? L10n.text("Components")
        let back: (() -> Void)? = canGoBack ? { goBack() } : nil
        return ReadingHeader(title:title, symbol:ComponentSymbol.fallback,
                             identifier:"chat-component-reader", back:back, busy:exit.blocked) { exit.request(dismiss) }
    }

    private var canGoBack: Bool { history.count > (request.locator == nil ? 0 : 1) }

    // Bind each visit to its own scroll state so a disappearing page cannot
    // write the next page's scroll position during a navigation transition.
    private var position: Binding<ScrollPosition> {
        let index = history.count
        return Binding(get: {
            positions.indices.contains(index) ? positions[index] : ScrollPosition(edge:.top)
        }, set: {
            if history.count == index && positions.indices.contains(index) { positions[index] = $0 }
        })
    }

    private func push(_ page: ComponentJSON) {
        guard history.last != page else { return }
        positions.append(ScrollPosition(edge:.top))
        history.append(page)
    }

    private func goBack() {
        guard canGoBack else { return }
        history.removeLast()
        positions.removeLast()
    }

    @ViewBuilder private var entries: some View {
        let items = client.chatEntries()
        if !client.areaEnabled || (items.isEmpty && client.members.contains(where: { client.isPaused($0) })) {
            Text(verbatim: ComponentClient.hostUpdateHint).foregroundStyle(.secondary)
            Button(L10n.text("Reload")) { attempt += 1 }.desktopLink()
        } else if items.isEmpty {
            Text(L10n.text("No component shortcuts are available in this Area.")).foregroundStyle(.secondary)
        } else {
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    ForEach(items,id:\.fieldID) { item in
                        VStack(alignment:.leading, spacing:6) {
                            let package = client.installations.first { $0["id"] == item["installation"] }
                            Label(client.entryTitle(item),systemImage:package?.componentSymbol ?? ComponentSymbol.fallback)
                                .desktopUIFont(.headline)
                            Text(verbatim:client.pagePresentation(item).label).desktopUIFont(.caption).foregroundStyle(.secondary)
                            Button(L10n.text("Open in component")) {
                                guard active, client.chatEntries().contains(item) else { failed = true; return }
                                push(item)
                            }.buttonStyle(.desktopFlat)
                        }
                        .padding(.vertical,8).frame(maxWidth:.infinity,alignment:.leading)
                        Divider()
                    }
                }
            }
            .scrollPosition(position)
        }
    }

    private var active: Bool {
        guard owner.session == ChatSession(workspace), owner.workspaceID == workspace.currentWorkspaceID,
              (request.expires ?? .distantFuture) > .now else { return false }
        guard request.reading else { return true }
        guard let task = request.task, let locator = request.locator,
              let chat = workspace.state.chats.first(where: { $0.id == owner.chatID && $0.archivedAt == nil }),
              let message = chat.messages.first(where: { $0.id == task && $0.role == .assistant }) else { return false }
        return message.presentation?.blocks.contains(.componentChat(locator)) == true
    }

    private func load() async {
        guard active, !failed else { return }
        await client.refresh(force: attempt > 0)
        guard !Task.isCancelled, active else { return }
        do {
            guard client.revision != nil else { throw ServerError.invalidResponse }
            if !ready || request.reading, let task = request.task, let locator = request.locator {
                let path = ["chat",task.uuidString,"cards",locator.uuidString]
                let server = try workspace.authenticated()
                let card: ComponentChatCard = try await server.get(path)
                guard !Task.isCancelled, active, request.matches(card),
                      let page = client.chatViews().first(where: card.matches) else { throw ServerError.invalidResponse }
                if !ready, let index = request.index {
                    let focus: ComponentJSON = try await server.get(path + ["view",String(index)])
                    guard !Task.isCancelled, active, let selection = request.selection(focus, card: card) else { throw ServerError.invalidResponse }
                    client.noticeSelection = selection
                }
                try Task.checkCancellation()
                guard active else { return }
                if !ready { push(page) }
            }
            if ready && !history.isEmpty && openedEpoch != client.epoch { dismiss(); return }
            openedEpoch = client.epoch
        } catch {
            if !Task.isCancelled { failed = true; client.invalidate() }
        }
    }
}
