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

    init(_ card: ComponentChatCard? = nil, index: Int? = nil) {
        task = card?.task
        locator = card?.id
        expires = card?.expires
        self.index = index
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
            }.buttonStyle(.borderless)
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
    @ViewState private var destination: ChatCardOpen?
    @ViewState private var receipt: ChatCardReceipt?
    @Environment(\.colorScheme) private var scheme
    private var owner: ChatCardOwner? { ChatCardOwner(workspace, chat: chat) }

    private var open: (@MainActor (ChatCardOpen) -> Void)? {
        guard let captured = owner else { return nil }
        return { request in
            guard current == captured, captured == owner else { return }
            destination = request
        }
    }

    func body(content: Content) -> some View {
        let captured = owner
        content
            .environment(\.openChatCard, open)
            .environment(\.chatCardReceipt, { result in
                guard current == captured, captured == owner else { return }
                receipt = result
            })
            .onChange(of: owner, initial: true) {
                current = owner
                destination = nil
                receipt = nil
            }
            .overlay(alignment: .top) {
                if current == owner, let receipt {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(receipt.label).desktopUIFont(.body, weight:.medium)
                            let time = receipt.time?.formatted(.dateTime.year().month().day().hour().minute().second().locale(L10n.locale))
                            Text(verbatim: [time, receipt.id.uuidString].compactMap { $0 }.joined(separator:" · "))
                                .desktopUIFont(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        Button(L10n.text("Close"),systemImage:"xmark") { self.receipt = nil }
                            .buttonStyle(.borderless).labelStyle(.iconOnly)
                            .help(L10n.text("Close receipt"))
                    }
                    .padding(12)
                    .background(DesktopSurface.content(in:scheme),in:.rect(cornerRadius:12))
                    .overlay {
                        RoundedRectangle(cornerRadius:12).strokeBorder(.primary.opacity(0.18))
                            .allowsHitTesting(false)
                    }
                    .padding(.horizontal).padding(.top,52)
                    .accessibilityIdentifier("chat-component-receipt")
                }
            }
            .sheet(item:$destination) { request in
                if let owner, owner == current {
                    ChatComponentDestination(workspace: workspace, owner: owner, request: request)
                }
            }
    }
}

extension ComponentClient {
    func chatViews() -> [ComponentJSON] {
        pages("view") + bindings.filter {
            chatProjectContains($0) && $0.flag("enabled") && !pagePresentation($0).needsReview
        }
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
    @ViewState private var daySelection: WidgetDaySelection?
    @ViewState private var ready = false
    @ViewState private var failed = false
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
            HStack {
                if history.count > (request.locator == nil ? 0 : 1) {
                    Button(L10n.text("Back"),systemImage:"chevron.left") { history.removeLast() }
                }
                Spacer()
                Button(L10n.text("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if failed || !active {
                Text(L10n.text("The original component view is no longer available."))
            } else if !ready {
                ProgressView().controlSize(.small)
            } else if let page = history.last {
                if client.chatViews().contains(page) {
                    let account = client.inboxAccounts(for:page).first { $0.binding == page }
                    ScrollViewReader { proxy in
                        ScrollView {
                            BoundComponentPanel(workspace:workspace, client:client, item:page, inbox:account,
                                                scroll:proxy, daySelection:$daySelection) { target in
                                guard case let .component(id) = target,
                                      let next = client.pages("view").first(where: { $0.fieldID == id }),
                                      next["installation"] == page["installation"], next["connector"] == page["connector"]
                                else { return }
                                history.append(next)
                            }
                        }
                    }.id(page.fieldID)
                } else {
                    Text(L10n.text("The original component view is no longer available."))
                }
            } else {
                entries
            }
        }
        .desktopUIFont(.body).padding(20)
        .frame(minWidth:320, idealWidth:740, minHeight:300, idealHeight:580, alignment:.topLeading)
        .task(id:workspace.state.revision) { await load() }
        .task {
            if let expires = request.expires {
                do { try await Task.sleep(for:.seconds(max(0,expires.timeIntervalSinceNow))) } catch { return }
                dismiss()
            }
        }
        .onDisappear { client.invalidate() }
        .privacySensitive()
    }

    @ViewBuilder private var entries: some View {
        let items = client.chatEntries()
        if items.isEmpty {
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
                                history.append(item)
                            }.buttonStyle(.desktopFlat)
                        }
                        .padding(14).frame(maxWidth:.infinity,alignment:.leading)
                        .background(.quaternary.opacity(0.55),in:.rect(cornerRadius:10))
                    }
                }
            }
        }
    }

    private var active: Bool {
        owner.session == ChatSession(workspace) && owner.workspaceID == workspace.currentWorkspaceID &&
            (request.expires ?? .distantFuture) > .now
    }

    private func load() async {
        guard active, !failed else { return }
        await client.refresh()
        guard !Task.isCancelled, active else { return }
        do {
            guard client.revision != nil else { throw ServerError.invalidResponse }
            if !ready, let task = request.task, let locator = request.locator {
                let path = ["chat",task.uuidString,"cards",locator.uuidString]
                let server = try workspace.authenticated()
                let card: ComponentChatCard = try await server.get(path)
                guard card.accepts(task: task, locator: locator, privateUntil: nil),
                      let page = client.chatViews().first(where: card.matches) else { throw ServerError.invalidResponse }
                if let index = request.index {
                    let focus: ComponentJSON = try await server.get(path + ["view",String(index)])
                    guard let selection = NoticeSelection(focus), selection.view == page.fieldID,
                          selection.operation == card.operation else { throw ServerError.invalidResponse }
                    client.noticeSelection = selection
                }
                try Task.checkCancellation()
                guard active else { return }
                history = [page]
            }
            ready = true
        } catch {
            if !Task.isCancelled { failed = true; client.invalidate() }
        }
    }
}
