import AidesCore
import SwiftUI

struct MastoNativeWords {
    let chinese: Bool
    func callAsFunction(_ en: String, _ zh: String) -> String { chinese ? zh : en }

    func audience(_ key: String) -> String {
        switch key {
        case "public": self("Public (including public feeds)", "公开（含公共时间线）")
        case "unlisted": self("Unlisted (public on profile and by link)", "不列入公共时间线（主页和链接仍公开）")
        case "private": self("Followers and mentioned accounts","关注者和被提及的账号")
        case "direct": self("Mentioned accounts only (no end-to-end encryption)", "仅被提及的账号（无端到端加密）")
        default: self("Choose an audience","请选择受众")
        }
    }

    func notice(_ key: String) -> String {
        switch key {
        case "denied": self("Request declined. Preview again before publishing.","操作已拒绝。发布前请重新预览。")
        case "expired": self("Preview expired. Preview again before publishing.","预览已过期，请重新预览后再发布。")
        case "invalid": self("Check the instance limit, language and mentions, then preview again.","请核对实例字数限制、语言和提及对象，再重新预览。")
        case "offline": self("Instance unreachable. Check your connection.","无法连接到实例，请检查网络。")
        case "removed": self("This post was removed or is no longer visible.","此帖已删除或不可见。")
        case "rateLimited": self("Too many requests. Wait before trying again.","请求过多，请稍后再试。")
        case "empty": self("No matches on this page.","本页没有匹配的帖文。")
        case "partial": self("Partial results. The timeline may be incomplete.","仅返回部分结果，时间线可能不完整。")
        case "bookmark": self("Bookmark verified.","已回读并确认收藏。")
        case "unbookmark": self("Removal verified.","已回读并确认取消收藏。")
        case "cleanup": self("Published. Check the saved draft on this device before using it again.","已发布。请先核对本机存留的草稿，避免重复使用。")
        case "check": self("Activity shows completion, but the receipt is missing. Check your profile or bookmarks before trying again.",
                           "活动显示已完成，但回执缺失。请先核对原站个人主页或收藏。")
        case "unknown": self("Result unknown. Do not resend. Check Activity and your profile or bookmarks on the original instance.",
                             "结果未知，请勿重发。请查看活动并在原实例核对个人主页或收藏。")
        default: self("Reload the post and check this account’s access before continuing.","请重新读取原帖并核对当前账号权限。")
        }
    }
}

/// The only renderer for the Mastodon View. Never interpret package-supplied
/// buttons or invoke a data source when opening or refreshing this page.
struct MastoNativePanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let title: String
    @ViewState private var session: MastoNativeSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()

    private var words: MastoNativeWords {
        let languages = ComponentCopy.order(client.componentPreferences ?? ComponentCopy.preferred)
        return MastoNativeWords(chinese:languages.first { ["en","zh-Hans"].contains($0) } == "zh-Hans")
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(verbatim:title).desktopUIFont(.title2,weight:.semibold)
                Spacer()
                ComponentSourceButton(workspace:workspace,client:client,binding:binding)
            }
            if ChatSession(workspace) == nil {
                Text(L10n.text("Offline"))
            } else if let session, session.current {
                content(session).id(ObjectIdentifier(session))
                    .task {
                        try? await Task.sleep(for:.seconds(max(0,session.deadline.timeIntervalSinceNow)))
                        if !Task.isCancelled { session.close() }
                    }
            } else if failed || session != nil {
                if let session, session.deadline <= .now {
                    Text(words("This session expired. Reload to check access again.", "本次会话已过期，请重新载入以核实访问权限。"))
                } else {
                    Text(words("Couldn’t verify access. Reload or check this Mastodon account in Area Settings.",
                               "无法核实访问权限。请重新载入，或在领域设置中检查此 Mastodon 账号。"))
                }
                Button(L10n.text("Reload")) { reload = UUID() }
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .privacySensitive()
        .buttonStyle(.desktopFlat)
        .task(id: ChatSession(workspace)) { await load() }
        .id(reload)
        .onChange(of:session?.current) { if $1 == false { session?.close() } }
        .onDisappear { session?.close(); session = nil }
    }

    private func load() async {
        session?.close()
        session = nil
        failed = false
        guard !workspace.isPreview, let context = ChatSession(workspace), context.device != nil,
              workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID") else { failed = true; return }
        let epoch = client.epoch
        do {
            let response = try await client.pageRequest("page",binding:binding)
            let item = client.installations.first { $0["id"] == binding["installation"] }
            let page = try ComponentPage(response["page"] ?? .null,tables:item?["locales"]?.objectValue ?? [:],
                                         preferences:client.componentPreferences)
            try Task.checkCancellation()
            guard client.epoch == epoch, context == ChatSession(workspace) else { failed = true; return }
            session = MastoNativeSession(client:client,binding:binding,page:page,
                connected:{ [workspace,client] in
                    context == ChatSession(workspace) &&
                        workspace.currentWorkspaceID?.uuidString == client.catalog?.text("workspaceID")
                },
                linksFor:{ [workspace,client,binding] action,data,key in
                    let fields = page.resultNode(for:action.fieldID)?.strings("fields") ?? []
                    guard fields.contains("link") else { return nil }
                    return ComponentServiceLinks(workspace:workspace,client:client,binding:binding,
                                                 action:action,result:data,approval:key)
                },bookmarksChanged:{ [client,binding] status in
                    client.recordMastoBookmarks(view:binding,status:status)
                },posted:{ [client,binding] sent in
                    do {
                        try MastoDrafts.shared.discard(ifMatching:sent,client:client,binding:binding)
                        return true
                    } catch { return false }
                })
            failed = session == nil
        } catch { if !Task.isCancelled { failed = true } }
    }

    private func content(_ session: MastoNativeSession) -> some View {
        VStack(alignment:.leading,spacing:12) {
            if let grant = client.bindings.first(where: { $0["id"] == binding["connector"] }),
               let identity = client.connections.first(where: { $0["id"] == grant["connection"] }) {
                Text(verbatim: client.accountLabel(identity)).desktopUIFont(.headline)
            }
            Text(verbatim:session.access.account).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            if session.busy { ProgressView().controlSize(.small) }
            if session.unknown {
                Text(words.notice("unknown")).foregroundStyle(DesktopWarning())
                Button(words("I checked the original instance","我已核对原实例"),action:session.checkedOriginal)
            }
            if let key = session.notice, key != "unknown" {
                Text(words.notice(key))
                if let seconds = session.result?["retryAfter"]?.intValue {
                    Text(words("Retry after \(seconds) seconds.","请在 \(seconds) 秒后重试。"))
                }
            }
            if session.access.allowed.contains("preview") {
                MastoNativeComposer(session:session,words:words)
            }
            if session.operation == "post", let receipt = session.rows.first {
                VStack(alignment:.leading,spacing:6) {
                    Label(words("Published","已发布"),systemImage:"checkmark.circle").desktopUIFont(.headline)
                    Text(verbatim: receipt.text("title"))
                    DisclosureGroup(words("Post link and ID","帖文链接和编号")) {
                        ServiceFacts([receipt.text("link"), "#" + receipt.fieldID]).textSelection(.enabled)
                    }
                    Text(words.audience(receipt.text("visibility")))
                    switch receipt.text("readback") {
                    case "verified": Text(words("Verified by reading back the post.","已回读并核对帖文。"))
                    case "notAuthorized": Text(words("No read permission. Check the post on your profile.","无读取权限，请在个人主页核对帖文。"))
                    default: Text(words("Readback unavailable. Check the original before posting again.","无法回读，请在原站核对后再发帖。"))
                    }
                }
                .fixedSize(horizontal:false,vertical:true)
            }
            MastoNativeTimeline(session:session,words:words)
        }
        .disabled(session.locked)
        // Keep the timer alive when the composer is collapsed.
        .task(id:session.preview?.expiry) {
            guard let expiry = session.preview?.expiry else { return }
            try? await Task.sleep(for:.seconds(max(0,expiry.timeIntervalSinceNow)))
            if !Task.isCancelled { session.expirePreview() }
        }
        .sheet(isPresented:Binding(get:{ session.pending != nil },set:{ presented in
            if !presented, let pending = session.pending { session.decide(pending,allow:false) }
        })) {
            if let request = session.pending {
                ComponentApprovalSheet(source:client.pagePresentation(binding).label,summary:request.text("summary"),
                    detail:request["review"],devices:request["executionDevice"] == nil ? DecisionDevices.localReview(in:workspace) :
                        DecisionDevices(request).labels(in:workspace,reviewing:true)) { choice in
                            session.decide(request,allow:choice == true)
                        }
                    .interactiveDismissDisabled()
                    .task { await session.pickup(request) }
            }
        }
    }
}
