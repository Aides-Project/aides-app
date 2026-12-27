import AidesCore
import SwiftUI

struct MiroWords {
    let chinese: Bool

    init(_ preferences: [String]?) {
        chinese = ComponentCopy.order(preferences ?? ComponentCopy.preferred)
            .first { ["zh-Hans","en"].contains($0) } == "zh-Hans"
    }

    func callAsFunction(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    func state(_ key: String) -> String {
        switch key {
        case "frameMissing": self("Frame unavailable. Showing the entire board.", "画框不可用，已显示整个白板。")
        case "rateLimited": self("Too many requests. Try again later.", "请求过多，请稍后再试。")
        case "offline": self("Miro is offline. Reconnect and refresh.", "Miro 离线，请重新连接并刷新。")
        case "completed": self("Verified in Miro. Refresh to continue.", "已在 Miro 回读核对。请刷新后继续。")
        case "partialWrite": self("Stopped at the first problem. Refresh and review the remaining items.", "遇到问题已停止，请刷新并核对剩余项目。")
        case "denied": self("Request denied. Reopen the board to continue.", "请求被拒绝，请重新打开白板。")
        case "check": self("Could not confirm all changes. Check Activity and refresh before retrying.", "未能确认全部更改。重试前请先查看活动并刷新。")
        case "create": self("Created", "已新增")
        case "edit": self("Edited", "已编辑")
        case "moved": self("Moved", "已移动")
        case "conflict": self("Changed elsewhere", "已被更改")
        case "failed": self("Failed", "失败")
        case "skipped": self("Skipped", "已跳过")
        case "unknown": self("Unconfirmed", "未确认")
        default: self("Check your Miro account, board access and enabled operations in Area settings.", "请在领域设置中检查 Miro 账号、白板权限及已启用的操作。")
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
            let source = client.pagePresentation(binding).label
            if source != title { NativePanelFact(words("Source", "来源"), source) }
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline"))
            } else if let session, session.binding == binding, session.current {
                panel(session)
                    .id(ObjectIdentifier(session))
                    .task {
                        try? await Task.sleep(for:.seconds(max(0,session.deadline.timeIntervalSinceNow)))
                        if !Task.isCancelled { session.close() }
                    }
            } else if session != nil || failed {
                Text(words.state("unavailable"))
                Button(L10n.text("Reload")) { reload = UUID() }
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
            DesktopPicker(words("Team and board","团队与白板"), selection: Binding(
                get: { session.resource }, set: { session.choose(resource: $0) }),
                options: session.resources.map { root in
                    DesktopOption(root, root.dropFirst(5).replacingOccurrences(of: ".", with: "  /  "))
                })
            NativePanelActions {
                Button(session.board == nil && session.receipts.isEmpty ?
                       words("Open board","打开白板") : words("Refresh board","刷新白板"),action:session.read)
                    .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("miro-read")
                if session.busy { ProgressView().controlSize(.small) }
                if let context = session.links, let url = session.original, let target = context.destination(url) {
                    ServiceLinkButton(context:context,target:target)
                }
            }
            if let notice = session.notice { Text(words.state(notice)) }
            if let seconds = session.retryAfter {
                Text(words("Retry after \(seconds) seconds.","请在 \(seconds) 秒后重试。"))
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
