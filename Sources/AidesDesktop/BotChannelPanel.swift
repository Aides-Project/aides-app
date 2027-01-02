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
        let language = AppLanguage.match(client.componentPreferences ?? ComponentCopy.preferred)
        let platform = entry == "discord" ? "Discord" : "Telegram"
        guard online else {
            return L10n.text("Reconnect to the same workspace in Settings → Server, then reopen the \(platform) inbox.",
                             id: "component.botChannel.recovery.offline", language: language)
        }
        let operation = entry == "discord"
            ? L10n.text("Review command deliveries", id: "component.operation.Review command deliveries", language: language)
            : L10n.text("Review private deliveries", id: "component.operation.Review private deliveries", language: language)
        let area = L10n.text("In Area Settings → Components, open Bot Channels. Choose and enable the \(platform) source, select “\(operation)” under Allowed operations, then save.",
                             id: "component.botChannel.recovery.area", language: language)
        let connector = client.bindings.first { $0["id"] == binding["connector"] && $0.text("entry") == entry }
        let account = client.connections.first {
            $0["id"] == connector?["connection"] && $0["entry"] == connector?["entry"] &&
                $0["installation"] == binding["installation"]
        }
        let accountStep: String
        if unavailableAccount {
            accountStep = L10n.text("Restore the existing \(platform) bot connection in Settings → Accounts and check “Receive commands from linked chats” (bot.receive).",
                                    id: "component.botChannel.recovery.restore", language: language)
        } else if account == nil || account?.strings("scopes").contains("bot.receive") != true {
            accountStep = L10n.text("In Settings → Accounts, connect a dedicated \(platform) bot and select “Receive commands from linked chats” (bot.receive). Choose Add account… for a new connection.",
                                    id: "component.botChannel.recovery.connect", language: language)
        } else if connector?.strings("operations").contains("inbox") == true &&
                    account?.strings("serviceOperations").contains("inbox") == true {
            return L10n.text("Reload first. If the inbox still won’t open, check bot.receive for the \(platform) bot in Settings → Accounts. In Area Settings → Components, check the Bot Channels source and display permission.",
                             id: "component.botChannel.recovery.reload", language: language)
        } else {
            accountStep = L10n.text("Check the dedicated \(platform) bot connection and bot.receive permission in Settings → Accounts.",
                                    id: "component.botChannel.recovery.checkAccess", language: language)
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
    var sourceActions: ComponentPageSourceActions? = nil
    @ViewState private var session: BotChannelSession?
    @ViewState private var failed = false
    @ViewState private var reload = UUID()

    private var online: Bool {
        workspace.isConnected && !workspace.hasPendingTransition && workspace.connectionError == nil && !workspace.isPreview
    }

    var body: some View {
        BotChannelSurface(workspace: workspace, client: client, binding: binding, alias: alias,
                          show: show, sourceActions: sourceActions, online: online, failed: failed,
                          session: session, retry: { reload = UUID() })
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

struct BotChannelSurface: View {
    let workspace: Workspace
    let client: ComponentClient
    let binding: ComponentJSON
    let alias: String
    let show: (WorkspacePage) -> Void
    let sourceActions: ComponentPageSourceActions?
    let online: Bool
    let failed: Bool
    let session: BotChannelSession?
    let retry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            surface
            if let sourceActions {
                ComponentPageFooter {
                    if online, let session, session.current {
                        BotChannelSourcePicker(session: session, open: sourceActions.open)
                    }
                    sourceActions.manage
                }
            }
        }
        .privacySensitive()
    }

    private var surface: some View {
        ComponentPageSurface(title: alias, spacing: 14) {
            EmptyView()
        } content: {
            if !online {
                Text(L10n.text("Offline")).foregroundStyle(DesktopSecondary())
                BotChannelRecovery(client: client, binding: binding, online: false)
            } else if let session, session.current {
                BotChannelForm(workspace: workspace, session: session, show: sourceActions == nil ? show : nil)
            } else if failed || session != nil {
                Text(L10n.text("Review required")).foregroundStyle(DesktopWarning())
                BotChannelRecovery(client: client, binding: binding, online: true)
                Button(L10n.text("Reload"), action: retry).buttonStyle(.desktopFlat)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A source switch navigates to another page of the same installation.
/// Revalidate the selected binding on acceptance, even for an open menu.
struct BotChannelSourcePicker: View {
    let session: BotChannelSession
    let open: (String) -> Void

    private var choices: [ComponentJSON] {
        session.client.pages("view").filter {
            $0["installation"] == session.binding["installation"] &&
                ["discord", "telegram"].contains($0.text("entry")) &&
                !session.client.pagePresentation($0).needsReview
        }
    }

    var body: some View {
        let displayed = choices
        if session.current, displayed.contains(session.binding), displayed.count > 1 {
            let title = L10n.text("Switch source", id: "component.botChannel.switchSource", language: session.language)
            let selection = Binding(get: { session.binding.fieldID }, set: { id in
                guard session.current, !session.busy, session.pending == nil, id != session.binding.fieldID,
                      let target = displayed.first(where: { $0.fieldID == id }), choices.contains(target) else { return }
                open(id)
            })
            // Presentation.label also contains the package provenance. Keep
            // that in the menu and help, not in the single-line trigger.
            let options = displayed.map { page in
                let presentation = session.client.pagePresentation(page)
                let name = session.client.entryTitle(page)
                let parts = [name, presentation.sourceSummary]
                    .flatMap { $0.split(whereSeparator: \.isNewline).map(String.init) }
                let unique = parts.reduce(into: [String]()) { names, part in
                    if !names.contains(where: { $0.caseInsensitiveCompare(part) == .orderedSame }) { names.append(part) }
                }
                let details = presentation.label.split(whereSeparator: \.isNewline).map(String.init)
                    .filter { !unique.contains($0) }
                return DesktopOption(page.fieldID, unique.joined(separator: "  "),
                                     detail: details.isEmpty ? nil : details.joined(separator: "\n"))
            }
            DesktopPicker(title, selection: selection, options: options, showsLabel: false, compactSource: true)
                .accessibilityIdentifier("bot-source-picker")
                .disabled(session.busy || session.pending != nil)
        }
    }
}

struct BotChannelForm: View {
    typealias JSON = ComponentJSON
    let workspace: Workspace
    let session: BotChannelSession
    let show: ((WorkspacePage) -> Void)?
    @ViewState private var tab = 0
    var data: BotChannelData { session.data }
    var discord: Bool { data.platform == "discord" }
    var platform: String { discord ? "Discord" : "Telegram" }

    private var botTitle: String? {
        (data.inbox ?? data.code).map {
            L10n.text("Bot \($0.text("bot"))", id: "component.botChannel.bot", language: session.language)
        }
    }

    private var origin: [String] {
        let area = workspace.state.areas.first { $0.id == session.client.area }?.name ?? data.area
        let areaTitle = L10n.text("Area \(area)", id: "component.botChannel.area", language: session.language)
        return [platform, session.client.accountLabel(session.account), areaTitle, botTitle ?? ""]
    }

    private var approvalSource: String {
        let operation = session.pending?["review"]?.text("operation") ?? ""
        let caption = [session.client.accountLabel(session.account), botTitle].compactMap { $0 }.joined(separator: "\n")
        return session.client.botReviewSource(caption, binding: session.binding, operation: operation)
    }

    var audience: String {
        discord ? L10n.text("Visible to everyone who can read this server channel.",
                            id: "component.botChannel.channelAudience", language: session.language) :
            L10n.text("Visible in this private chat.",
                      id: "component.botChannel.privateAudience", language: session.language)
    }

    private var sources: some View {
        VStack(alignment: .leading, spacing: 8) {
            ServiceFacts(origin)
            if let show {
                BotChannelSourcePicker(session: session) { show(.component($0)) }
            }
            if session.permits(.inbox), data.inbox == nil {
                Label(L10n.text("Receive commands",
                                id: "component.botChannel.receiveCommands", language: session.language),
                      systemImage: "tray.and.arrow.down")
            }
            if session.permits(.outbox) {
                Label(L10n.text("Sending requires chat consent and individual approval.",
                                id: "component.botChannel.sendAuthorization", language: session.language),
                      systemImage: "checkmark.shield")
            } else {
                Text(L10n.text("Receive only. To send, grant bot.send in Settings → Accounts and enable the corresponding operations in this area.",
                               id: "component.botChannel.receiveOnly", language: session.language))
            }
        }
    }

    private var sections: [DesktopOption<Int>] {
        var choices = [
            DesktopOption(0, session.inboxTitle),
            DesktopOption(1, L10n.text("Bindings", id: "component.botChannel.bindings", language: session.language))
        ]
        if session.permits(.outbox) {
            choices.append(DesktopOption(2, L10n.text("Notifications",
                                                      id: "component.botChannel.notifications", language: session.language)))
        }
        return choices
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
                DesktopPicker(L10n.text("Section", id: "component.botChannel.section", language: session.language),
                              selection: $tab, options: sections)
                VStack(alignment: .leading, spacing: 12) {
                    switch tab {
                    case 1: bindings
                    case 2: notifications
                    default: messages
                    }
                }.id(data.refreshID)
            }
            DisclosureGroup(L10n.text("Privacy and revocation",
                                      id: "component.botChannel.privacy", language: session.language)) {
                Text(L10n.text("Only explicit commands are accepted. Incoming text stays out of AI and search. The host encrypts messages and receipts for up to 24 hours. Remove a message or unlink a chat to clear it sooner. Disconnect this account in Settings → Accounts to revoke access.",
                               id: "component.botChannel.privacyInfo", language: session.language))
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
            Button(L10n.text("Create a one-time code", id: "component.botChannel.createCode", language: session.language)) {
                session.request(.bindcode)
            }
            .accessibilityIdentifier("bot-bindcode")
        }
        if session.permits(.inbox) {
            Button(L10n.text("Read inbox", id: "component.botChannel.readInbox", language: session.language)) {
                session.request(.inbox)
            }
            .buttonStyle(.desktopFlatProminent).accessibilityIdentifier("bot-inbox")
            if session.permits(.outbox), data.inbox != nil {
                Button(L10n.text("Read subscriptions and receipts",
                                 id: "component.botChannel.readOutbox", language: session.language)) {
                    session.request(.outbox)
                }
                .accessibilityIdentifier("bot-outbox")
            }
        } else {
            BotChannelRecovery(client: session.client, binding: session.binding, online: true)
        }
    }

    func date(_ row: JSON, _ key: String) -> String {
        guard let stamp = row[key]?.intValue, stamp > 0 else { return "—" }
        let format = Date.FormatStyle(date: .abbreviated, time: .standard)
            .locale(session.language.resolved.locale)
        return Date(timeIntervalSince1970: Double(stamp)).formatted(format)
    }

    private func challenge(_ row: JSON) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: (discord ? "/bind code:" : "/bind ") + row.text("code")).desktopCodeFont()
                .accessibilityIdentifier("bot-code")
            ServiceFacts([L10n.text("Expires",
                                    id: "component.botChannel.expires", language: session.language), date(row, "expires")])
            Text(discord ?
                L10n.text("Run this slash command in the intended chat. Only add notify:true to consent to posts in a server channel.",
                          id: "component.botChannel.discordCode", language: session.language) :
                L10n.text("Start a private chat first. Only append notify to consent to replies and notifications.",
                          id: "component.botChannel.telegramCode", language: session.language))
            Text(L10n.text("Then read the inbox to confirm. Reading hides this code. A new code replaces the old request.",
                           id: "component.botChannel.confirmCode", language: session.language))
        }.desktopUIFont(.callout)
    }

    @ViewBuilder private func diagnostics(_ row: JSON) -> some View {
        let status: String = switch row.text("status") {
        case "ready": L10n.text("Listening", id: "component.botChannel.listening", language: session.language)
        case "offline": L10n.text("Offline. Check the host or create a code to link a chat.",
                                  id: "component.botChannel.offline", language: session.language)
        case "conflict": L10n.text("Receiving paused. Check the webhook or other consumer, then reconnect this account.",
                                   id: "component.botChannel.conflict", language: session.language)
        case "paused": L10n.text("Paused. Verify the bot ID and token, then reconnect in Accounts.",
                                 id: "component.botChannel.paused", language: session.language)
        default: L10n.text("Connecting. Read the inbox again shortly.",
                           id: "component.botChannel.connecting", language: session.language)
        }
        Label(status, systemImage: data.ready ? "antenna.radiowaves.left.and.right" : "pause.circle")
            .desktopUIFont(.callout)
        ServiceFacts([L10n.text("Updated",
                                id: "component.botChannel.updated", language: session.language), date(row, "updated")])
        if row.flag("gap") {
            Text(L10n.text("Messages may be missing after a disconnect.",
                           id: "component.botChannel.missingMessages", language: session.language)).foregroundStyle(DesktopWarning())
        }
    }
}
