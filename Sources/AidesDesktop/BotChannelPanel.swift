import AidesCore
import SwiftUI

/// Recovery is display-only. It does not request a page, authorize an account
/// or re-enable an operation the user turned off.
struct BotChannelRecovery: View {
    let client: ComponentClient
    let binding: ComponentJSON
    let online: Bool
    var unavailableAccount = false

    var guidance: String? {
        let entry = binding.text("entry")
        guard ["discord","telegram"].contains(entry), client.botPackage(for: binding) != nil else { return nil }
        let languages = ComponentCopy.order(client.componentPreferences ?? ComponentCopy.preferred)
        let chinese = languages.first(where: { $0 == "en" || $0 == "zh-Hans" }) == "zh-Hans"
        let platform = entry == "discord" ? "Discord" : "Telegram"
        guard online else {
            return chinese ?
                "请在「设置 → 服务器」中重新连接到同一工作区，再打开 \(platform) 收件箱。" :
                "Reconnect to the same workspace in Settings → Server, then reopen the \(platform) inbox."
        }
        let operation = entry == "discord" ? "Review command deliveries" : "Review private deliveries"
        let area = chinese ?
            "在「领域设置 → 组件」中打开机器人频道，选择并启用 \(platform) 来源，在「允许的操作」中勾选“\(operation)”以读取收件箱，然后保存。" :
            "In Area Settings → Components, open Bot Channels. Choose and enable the \(platform) source, select “\(operation)” under Allowed operations, then save."
        let connector = client.bindings.first { $0["id"] == binding["connector"] && $0.text("entry") == entry }
        let account = client.connections.first {
            $0["id"] == connector?["connection"] && $0["entry"] == connector?["entry"] &&
                $0["installation"] == binding["installation"]
        }
        let accountStep: String
        if unavailableAccount {
            accountStep = chinese ?
                "请在「设置 → 账户」中恢复现有的 \(platform) 机器人连接，确认已授权「接收已绑定会话的指令」（bot.receive）。" :
                "Restore the existing \(platform) bot connection in Settings → Accounts and check “Receive commands from linked chats” (bot.receive)."
        } else if account == nil || account?.strings("scopes").contains("bot.receive") != true {
            accountStep = chinese ?
                "请在「设置 → 账户」中连接专用的 \(platform) 机器人，勾选「接收已绑定会话的指令」（bot.receive）。首次连接请选择「添加账户…」。" :
                "In Settings → Accounts, connect a dedicated \(platform) bot and select “Receive commands from linked chats” (bot.receive). Choose Add account… for a new connection."
        } else if connector?.strings("operations").contains("inbox") == true &&
                    account?.strings("serviceOperations").contains("inbox") == true {
            return chinese ?
                "请先重新加载。若仍无法读取收件箱，请在「设置 → 账户」中核对 \(platform) 机器人的 bot.receive 权限，再到「领域设置 → 组件」检查机器人频道的来源和显示权限。" :
                "Reload first. If the inbox still won’t open, check bot.receive for the \(platform) bot in Settings → Accounts. In Area Settings → Components, check the Bot Channels source and display permission."
        } else {
            accountStep = chinese ?
                "请在「设置 → 账户」中核对专用的 \(platform) 机器人连接和 bot.receive 权限。" :
                "Check the dedicated \(platform) bot connection and bot.receive permission in Settings → Accounts."
        }
        return accountStep + "\n\n" + area
    }

    var body: some View {
        if let guidance {
            Text(verbatim: guidance)
                .desktopUIFont(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("bot-channel-recovery")
        }
    }
}

struct BotChannelPanel: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let show: (WorkspacePage) -> Void
    @ViewState private var session: BotChannelSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()

    private var online: Bool {
        workspace.isConnected && !workspace.hasPendingTransition && workspace.connectionError == nil && !workspace.isPreview
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: alias).desktopUIFont(.title2, weight: .semibold)
            if !online {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
                BotChannelRecovery(client: client, binding: binding, online: false)
            } else if let session, session.current {
                BotChannelForm(workspace: workspace, session: session, show: show)
            } else if failed || session != nil {
                Text(L10n.text("Review required")).foregroundStyle(DesktopWarning())
                BotChannelRecovery(client: client, binding: binding, online: true)
                Button(L10n.text("Reload")) { reload = UUID() }.buttonStyle(.desktopFlat)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .privacySensitive()
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: online ? reload : nil) {
            clear()
            guard online else { return }
            let reset = workspace.workspaceResetRevision, device = workspace.deviceID
            let epoch = client.epoch, revision = workspace.connectionRevision
            do {
                let response = try await client.pageRequest("page", binding: binding)
                try Task.checkCancellation()
                guard epoch == client.epoch, let package = client.botPackage(for: binding) else { failed = true; return }
                let page = try ComponentPage(response["page"] ?? .null,
                    tables: package["locales"]?.objectValue ?? [:], preferences: client.componentPreferences)
                session = try BotChannelSession(client: client, binding: binding, page: page) { [workspace] in
                    workspace.isConnected && !workspace.hasPendingTransition && workspace.connectionError == nil &&
                        workspace.deviceID == device && workspace.workspaceResetRevision == reset &&
                        workspace.connectionRevision == revision
                }
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onChange(of: workspace.workspaceResetRevision) { clear(); reload = UUID() }
        .onChange(of: workspace.deviceID) { clear(); reload = UUID() }
        .onChange(of: workspace.connectionRevision) { clear(); reload = UUID() }
        .onChange(of: session?.current) { if session?.current == false { session?.close() } }
        .onDisappear { clear() }
    }

    private func clear() {
        session?.close()
        session = nil
        failed = false
    }
}

struct BotChannelForm: View {
    typealias JSON = ComponentJSON
    let workspace: Workspace
    let session: BotChannelSession
    let show: (WorkspacePage) -> Void
    @ViewState private var tab = 0
    var data: BotChannelData { session.data }
    var discord: Bool { data.platform == "discord" }
    var platform: String { discord ? "Discord" : "Telegram" }
    func label(_ en: String, _ zh: String) -> String { session.copy(en, zh) }

    private var origin: [String] {
        let area = workspace.state.areas.first { $0.id == session.client.area }?.name ?? data.area
        return [platform, session.client.accountLabel(session.account), label("Area", "领域") + " " + area,
                (data.inbox ?? data.code).map { label("Bot", "机器人") + " " + $0.text("bot") } ?? ""]
    }

    private var approvalSource: String {
        let operation = session.pending?["review"]?.text("operation") ?? ""
        let bot = (data.inbox ?? data.code).map { label("Bot", "机器人") + " " + $0.text("bot") }
        let caption = [session.client.accountLabel(session.account), bot].compactMap { $0 }.joined(separator: "\n")
        return session.client.botReviewSource(caption, binding: session.binding, operation: operation)
    }

    var audience: String {
        discord ? label("Visible to everyone who can read this server channel.", "所有能访问该服务器频道的成员都能看到。") :
            label("Visible in this private chat.", "仅此私聊可见。")
    }

    private var sources: some View {
        let client = session.client
        let others = client.pages("view").filter {
            $0["installation"] == session.binding["installation"] && $0["id"] != session.binding["id"] &&
                ["discord","telegram"].contains($0.text("entry")) && !client.pagePresentation($0).needsReview
        }
        return VStack(alignment: .leading, spacing: 8) {
            ServiceFacts(origin)
            if !others.isEmpty {
                DesktopPicker(label("Switch source", "切换来源"), selection: Binding(
                    get: { session.binding.fieldID }, set: { show(.component($0)) }),
                    options: others.map { DesktopOption($0.fieldID, client.pagePresentation($0).label) },
                    showsLabel: false)
            }
            if session.permits(.inbox), data.inbox == nil {
                Label(label("Receive commands", "接收指令"), systemImage: "tray.and.arrow.down")
            }
            if session.permits(.outbox) {
                Label(label("Sending requires chat consent and individual approval.", "外发须会话同意并逐次审批。"),
                      systemImage: "checkmark.shield")
            } else {
                Text(label("Receive only. To send, grant bot.send in Settings → Accounts and enable the corresponding operations in this area.",
                           "仅收件。如需外发，请在「设置 → 账户」中授权 bot.send，并在此领域启用对应操作。"))
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            sources
            if let notice = session.notice {
                Text(verbatim: notice).desktopUIFont(.callout).accessibilityIdentifier("bot-notice")
            }
            if session.busy { ProgressView().controlSize(.small) }
            readControls
            if let code = data.code { challenge(code) }
            if let inbox = data.inbox {
                diagnostics(inbox)
                if let last = data.lastDelivery { receipt(last) }
                DesktopPicker(label("Section", "分区"), selection: $tab, options: [
                    DesktopOption(0, label("Inbox", "收件箱")),
                    DesktopOption(1, label("Bindings", "绑定"))
                ] + (session.permits(.outbox) ? [DesktopOption(2, label("Notifications", "通知"))] : []))
                VStack(alignment: .leading, spacing: 12) {
                    switch tab {
                    case 1: bindings
                    case 2: notifications
                    default: messages
                    }
                }.id(data.refreshID)
            }
            DisclosureGroup(label("Privacy and revocation", "隐私与撤销")) {
                Text(label("Only explicit commands are accepted. Incoming text stays out of AI and search. The host encrypts messages and receipts for up to 24 hours. Remove a message or unlink a chat to clear it sooner. Disconnect this account in Settings → Accounts to revoke access.",
                           "仅接收明确指令，来信不交给 AI 或搜索。主机加密保管来信与回执，最多 24 小时。删除来信或解除绑定可提前清退。在「设置 → 账户」中断开此账户可撤权。"))
            }.desktopUIFont(.callout)
        }
        .buttonStyle(.desktopFlat)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(session.busy || session.pending != nil)
        .environment(\.openURL, OpenURLAction { _ in .discarded })
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bot-channel-" + data.platform)
        .task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                session.tick()
            }
        }
        .onChange(of: data.refreshID) {
            if !data.proposals.isEmpty { tab = 1 }
            else if data.outbox != nil { tab = 2 }
            else if data.inbox == nil { tab = 0 }
        }
        .sheet(isPresented: Binding(get: { session.pending != nil }, set: { visible in
            if !visible, let pending = session.pending { session.decide(pending, allow: false) }
        })) {
            if let pending = session.pending {
                ComponentApprovalSheet(source: approvalSource, summary: pending.text("summary"), detail: pending["review"],
                    devices: DecisionDevices.localReview(in: workspace)) { decision in
                        session.decide(pending, allow: decision == true)
                    }
                    .interactiveDismissDisabled()
                    .task { await session.pickup(pending) }
            }
        }
    }

    @ViewBuilder private var readControls: some View {
        if session.permits(.bindcode) {
            Button(label("Create a one-time code", "生成一次性绑定码")) { session.request(.bindcode) }
                .accessibilityIdentifier("bot-bindcode")
        }
        if session.permits(.inbox) {
            Button(label("Read inbox", "读取收件箱")) { session.request(.inbox) }
                .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("bot-inbox")
            if session.permits(.outbox), data.inbox != nil {
                Button(label("Read subscriptions and receipts", "读取订阅与回执")) { session.request(.outbox) }
                    .accessibilityIdentifier("bot-outbox")
            }
        } else {
            BotChannelRecovery(client: session.client, binding: session.binding, online: true)
        }
    }

    func date(_ row: JSON, _ key: String) -> String {
        guard let stamp = row[key]?.intValue, stamp > 0 else { return "—" }
        let format = Date.FormatStyle(date: .abbreviated, time: .standard)
            .locale(Locale(identifier: label("en", "zh-Hans")))
        return Date(timeIntervalSince1970: Double(stamp)).formatted(format)
    }

    private func challenge(_ row: JSON) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: (discord ? "/bind code:" : "/bind ") + row.text("code")).desktopCodeFont()
                .accessibilityIdentifier("bot-code")
            ServiceFacts([label("Expires", "有效期至"), date(row, "expires")])
            Text(discord ?
                label("Run this slash command in the intended chat. Only add notify:true to consent to posts in a server channel.",
                      "请在目标会话中执行此斜杠指令。仅同意向服务器频道发帖时添加 notify:true。") :
                label("Start a private chat first. Only append notify to consent to replies and notifications.",
                      "请先启动私聊，仅在同意接收回复和通知时追加 notify。"))
            Text(label("Then read the inbox to confirm. Reading hides this code. A new code replaces the old request.",
                       "随后读取收件箱确认。读取后将隐藏此码，新码会替换旧请求。"))
        }.desktopUIFont(.callout)
    }

    @ViewBuilder private func diagnostics(_ row: JSON) -> some View {
        let status: String = switch row.text("status") {
        case "ready": label("Listening", "接收中")
        case "offline": label("Offline. Check the host or create a code to link a chat.", "离线。请检查主机或生成绑定码连接会话。")
        case "conflict": label("Receiving paused. Check the webhook or other consumer, then reconnect this account.",
                               "接收暂停。请检查 webhook 或其他接收端，处理冲突后重新连接账户。")
        case "paused": label("Paused. Verify the bot ID and token, then reconnect in Accounts.", "已暂停。请核对机器人 ID 和令牌，然后在账户中重连。")
        default: label("Connecting. Read the inbox again shortly.", "连接中，请稍后重新读取收件箱。")
        }
        Label(status, systemImage: data.ready ? "antenna.radiowaves.left.and.right" : "pause.circle")
            .desktopUIFont(.callout)
        ServiceFacts([label("Updated", "更新于"), date(row, "updated")])
        if row.flag("gap") {
            Text(label("Messages may be missing after a disconnect.", "断线后可能有消息漏收。")).foregroundStyle(DesktopWarning())
        }
    }
}
