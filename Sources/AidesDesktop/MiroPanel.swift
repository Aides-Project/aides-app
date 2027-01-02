import AidesCore
import SwiftUI

struct MiroWords {
    let language: AppLanguage

    init(_ preferences: [String]?) {
        language = AppLanguage.match(preferences ?? ComponentCopy.preferred)
    }

    func state(_ key: String) -> String {
        switch key {
        case "frameMissing": L10n.text("Frame unavailable. Showing the entire board.", language: language)
        case "rateLimited": L10n.text("Too many requests. Try again later.", language: language)
        case "offline": L10n.text("Miro is offline. Reconnect and refresh.", language: language)
        case "completed": L10n.text("Verified in Miro. Refresh to continue.", language: language)
        case "partialWrite": L10n.text("Stopped at the first problem. Refresh and review the remaining items.", language: language)
        case "denied": L10n.text("Request denied. Reopen the board to continue.", language: language)
        case "check": L10n.text("Could not confirm all changes. Check the board and refresh before retrying.", language: language)
        case "create": L10n.text("Created", id: "component.miro.created", language: language)
        case "edit": L10n.text("Edited", id: "component.miro.edited", language: language)
        case "moved": L10n.text("Moved", id: "component.miro.moved", language: language)
        case "conflict": L10n.text("Changed elsewhere", language: language)
        case "failed": L10n.text("Failed", language: language)
        case "skipped": L10n.text("Skipped", id: "component.miro.skipped", language: language)
        case "unknown": L10n.text("Unconfirmed", id: "component.miro.unconfirmed", language: language)
        default: L10n.text("Check your Miro account, board access and enabled operations in Area settings.", language: language)
        }
    }
}

struct MiroPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    let focus: MiroWidgetFocus?
    @ViewState private var session: MiroSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()
    private var words: MiroWords { MiroWords(client.componentPreferences) }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(verbatim:title).desktopUIFont(.title2,weight:.semibold)
            let source = client.pagePresentation(binding).sourceSummary
            NativePanelFact(L10n.text("Source", language: words.language), source)
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline", language: words.language))
            } else if let session, session.binding == binding, session.current {
                panel(session)
                    .id(ObjectIdentifier(session))
                    .task {
                        try? await Task.sleep(for:.seconds(max(0,session.deadline.timeIntervalSinceNow)))
                        if !Task.isCancelled { session.close() }
                    }
            } else if session != nil || failed {
                Text(words.state("unavailable"))
                Button(L10n.text("Reload", language: words.language)) { reload = UUID() }
            } else { ProgressView().controlSize(.small) }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .privacySensitive()
        .buttonStyle(.desktopFlat)
        .task(id: ReadContext(chat: ChatSession(workspace), binding: binding, epoch: client.epoch, reload: reload)) { await load() }
        .onChange(of:session?.current) { if $1 == false { session?.close() } }
        .onDisappear { session?.close(); session = nil }
    }

    private struct ReadContext: Equatable {
        let chat: ChatSession?
        let binding: ComponentJSON
        let epoch, reload: UUID
    }

    private func load() async {
        guard !Task.isCancelled else { return }
        session?.close()
        session = nil
        failed = false
        guard let context = ChatSession(workspace), let device = context.device else { failed = true; return }
        let epoch = client.epoch
        do {
            let response = try await client.pageRequest("page",binding:binding)
            let item = client.installations.first { $0["id"] == binding["installation"] }
            let page = try ComponentPage(response["page"] ?? .null,tables:item?["locales"]?.objectValue ?? [:],
                                         preferences:client.componentPreferences)
            guard !Task.isCancelled, epoch == client.epoch, context == ChatSession(workspace) else { return }
            let location = focus?.consume(binding,client:client,device:device)
            session = MiroSession(client:client,binding:binding,page:page,location:location,
                connected:{ [workspace] in context == ChatSession(workspace) },
                makeLinks:{ [workspace,client,binding] action,result,key in
                    ComponentServiceLinks(workspace:workspace,client:client,binding:binding,
                                          action:action,result:result,approval:key)
                })
            failed = session == nil
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }

    private func panel(_ session: MiroSession) -> some View {
        VStack(alignment:.leading,spacing:12) {
            DesktopPicker(L10n.text("Team and board", id: "component.miro.teamAndBoard", language: words.language), selection: Binding(
                get: { session.resource }, set: { session.choose(resource: $0) }),
                options: session.resources.map { root in
                    DesktopOption(root, root.dropFirst(5).replacingOccurrences(of: ".", with: "  /  "))
                })
            NativePanelActions {
                Button(session.board == nil && session.receipts.isEmpty ?
                       L10n.text("Open board", id: "component.miro.openBoard", language: words.language)
                           : L10n.text("Refresh board", language: words.language),action:session.read)
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("miro-read")
                if session.busy { ProgressView().controlSize(.small) }
                if let context = session.links, let url = session.original, let target = context.destination(url) {
                    ServiceLinkButton(context:context,target:target)
                }
            }
            if let notice = session.notice { Text(words.state(notice)) }
            if let seconds = session.retryAfter {
                Text(L10n.plural("component.miro.retryAfter", count: seconds, language: words.language))
            }
            ForEach(session.receipts,id:\.fieldID) { receipt in
                NativePanelFact("#" + receipt.fieldID, words.state(receipt.text("state")))
            }
            if let board = session.board {
                MiroWorkbench(session:session,board:board,words:words).id(session.revision)
            }
        }
        .disabled(session.locked)
        .sheet(isPresented:Binding(get:{ session.pending != nil },set:{ presented in
            if !presented, let pending = session.pending { session.decide(pending,allow:false) }
        })) {
            if let pending = session.pending {
                ComponentApprovalSheet(source:client.pagePresentation(binding).label,
                    summary:pending.text("summary"),detail:pending["review"],
                    devices:pending["executionDevice"] == nil ? DecisionDevices.localReview(in:workspace) :
                        DecisionDevices(pending).labels(in:workspace,reviewing:true)) { choice in
                        session.decide(pending,allow:choice == true)
                    }
                    .interactiveDismissDisabled()
                    .task { await session.pickup(pending) }
            }
        }
    }
}
