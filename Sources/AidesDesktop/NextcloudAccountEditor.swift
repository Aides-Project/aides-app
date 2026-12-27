import AidesCore
import AppKit
import SwiftUI

struct NextcloudAccountEditor: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let entry: String
    let recovery: UUID?
    let connected: (UUID) -> Void
    let finish: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @ViewState private var options: NextcloudSignIn?
    @ViewState private var target = NextcloudSignIn.Target.new
    @ViewState private var address = ""
    @ViewState private var privateNetwork = false
    @ViewState private var name = ""
    @ViewState private var selected = Set<String>()
    @ViewState private var confirmed = false
    @ViewState private var discard = false
    @ViewState private var initialName = ""
    @ViewState private var initialTarget = NextcloudSignIn.Target.new
    @ViewState private var attempt: Task<Void, Never>?
    @ViewState private var opened = false
    @ViewState private var closed = false
    @ViewState private var error: String?
    @ViewState private var reload = UUID()

    private var busy: Bool { attempt != nil || client.busy }
    private var dirty: Bool {
        target != initialTarget || name != initialName ||
            !address.isEmpty || privateNetwork || !selected.isEmpty || confirmed
    }
    private var fields: ComponentClient.Payload? {
        guard client.revision == revision, client.installations.contains(item),
              recovery.map({ target == .reconnect($0) }) ?? true else { return nil }
        return options?.fields(target: target, address: address.trimmed, privateNetwork: privateNetwork,
                               name: name, selected: selected, confirmed: confirmed)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        ComponentLabel(item: item, title: item.componentName)
                        if !item.isOfficial {
                            Text(verbatim: item.packageOrigin).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                            if item.text("source") == "github" {
                                Text(verbatim: item.text("repository")).desktopUIFont(.callout).textSelection(.enabled)
                            }
                        }
                        Text(verbatim: workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        DisclosureGroup(L10n.text("Technical details")) { item.packageDetails }
                        if let error {
                            Text(verbatim: error).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    DesktopSectionHeader(NextcloudCopy.title(entry))
                }
                if attempt != nil {
                    ProgressView(opened ? ccText("Waiting for browser confirmation…", "等待浏览器确认…") :
                                    ccText("Contacting Nextcloud…", "正在连接 Nextcloud…"))
                    Text(ccText("Approve only this request. Sign-in stops after 20 minutes.",
                                "只批准刚刚发起的请求。登录会在 20 分钟后停止。")).desktopUIFont(.callout)
                } else if let options {
                    account(options)
                    permissions(options)
                } else if error == nil {
                    ProgressView(L10n.text("Checking account options…"))
                }
            }
            .formStyle(.desktopSettings).disabled(busy || client.revision != revision)
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) {
                    if let attempt {
                        attempt.cancel()
                        confirmed = false
                    } else { requestClose() }
                }.keyboardShortcut(.cancelAction).disabled(busy && attempt == nil)
                    .accessibilityIdentifier("nextcloud-cancel")
                if options == nil, error != nil, client.revision == revision {
                    Button(L10n.text("Reload")) { reload = UUID() }
                } else if attempt == nil {
                    Button(ccText("Sign in with Nextcloud", "登录 Nextcloud")) { start() }
                        .disabled(busy || fields == nil)
                        .buttonStyle(.desktopFlatProminent)
                        .accessibilityIdentifier("nextcloud-sign-in-" + entry)
                }
            }
        }
        .padding(12)
        .accountPanel(inline: finish != nil)
        .preference(key: SettingsBusyKey.self, value: busy || discard)
        .preference(key: SettingsDraftKey.self, value: dirty)
        .managementFocusRestore(coveredBy: discard)
        .accountEditorExit(inline: finish != nil, blocked: busy || discard, dirty: dirty, requestClose: requestClose)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $discard) {
            Button(L10n.text("Keep editing"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Discard changes"), role: .destructive) { close() }
        } message: {
            Text(ccText("Your unsaved account details and permissions will be discarded.",
                        "将放弃尚未保存的账户资料和权限选择。"))
        }
        .task(id: reload) { await discover() }
        .onChange(of: ChatSession(workspace)) { close() }
        .onChange(of: workspace.componentAccountChannel) { close() }
        .onChange(of: workspace.connectionRevision) { close() }
        .onChange(of: client.revision) {
            if client.revision != revision && attempt == nil { close() }
        }
        .onDisappear { attempt?.cancel() }
    }

    private func accountOptions(_ options: NextcloudSignIn) -> [DesktopOption<NextcloudSignIn.Target>] {
        var rows: [DesktopOption<NextcloudSignIn.Target>] = [
            .init(.new, ccText("Add a separate account", "另建账户"))
        ]
        for account in options.identities {
            let name = account.displayName(in: options.directory.accounts)
            rows.append(.init(.identity(account.id), ccText("Add a connection for \(name)", "为「\(name)」新增连接")))
        }
        for row in options.recoverable {
            let name = options.recoveryTitle(row)
            rows.append(.init(.reconnect(row.id), ccText("Reconnect \(name)", "恢复连接「\(name)」")))
        }
        return rows
    }

    @ViewBuilder private func account(_ options: NextcloudSignIn) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                if recovery == nil {
                    DesktopPicker(ccText("Workspace account", "工作区账户"), selection: $target,
                                  options: accountOptions(options))
                        .onChange(of: target) { configure(options) }
                }
                if case .reconnect(let id) = target {
                    if recovery != nil, let row = options.recoverable.first(where: { $0.id == id }) {
                        Text(verbatim: options.recoveryTitle(row)).desktopUIFont(.body, weight: .medium)
                    }
                    Text(ccText("Use the original instance, network access and account. Select resources again after signing in.",
                                "请使用原实例、网络范围和账户登录。登录后需重新选择资源。"))
                } else if case .identity = target {
                    Text(ccText("Sign in to the same instance and account to add a separate connection.",
                                "请登录相同实例和账户，以添加独立连接。"))
                }
            }
            DesktopEditableField(L10n.text("Account name"), text: $name, kind: .name)
                .onChange(of: name) { confirmed = false }
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(ccText("HTTPS instance URL", "HTTPS 实例地址"), text: $address)
                    .accessibilityIdentifier("nextcloud-instance")
                    .onChange(of: address) { confirmed = false }
                Text(ccText("Include the port and deployment path, for example https://cloud.example:8443/work. Leave out the DAV endpoint.",
                            "请包含端口和部署子路径，例如 https://cloud.example:8443/work。省略 DAV 接口路径。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle(ccText("Allow this instance on a private network", "允许此实例使用私有网络"), isOn: $privateNetwork)
                    .toggleStyle(.switch)
                    .onChange(of: privateNetwork) { confirmed = false }
                if !address.isEmpty {
                    if NextcloudSignIn.valid(address.trimmed, privateNetwork: privateNetwork),
                       let url = URLComponents(string: address.trimmed), let host = url.host {
                        let network = privateNetwork ? ccText("Private network", "私有网络") : ccText("Public network", "公网")
                        SettingsDetail(network, value: "https://" + host + ":\(url.port ?? 443)" + (url.path.isEmpty ? "/" : url.path))
                    } else {
                        Text(ccText("Check the HTTPS root, port and network access.", "请检查 HTTPS 根地址、端口和网络范围。"))
                            .foregroundStyle(DesktopWarning())
                    }
                }
            }
        }
    }

    @ViewBuilder private func permissions(_ options: NextcloudSignIn) -> some View {
        Section {
            Text(ccText("Each connection gets its own app password, which may grant full account access on Nextcloud. The workspace host keeps it and limits files, calendars and address books separately.",
                        "每条连接使用独立的应用密码。它在 Nextcloud 上可能拥有整个账户的权限。工作区主机保管密码，分别限制文件、日历和通讯录的使用。"))
                .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            ForEach(options.scopes(target), id: \.self) { scope in
                Toggle(isOn: Binding(get: { selected.contains(scope) }, set: { enabled in
                    if enabled { selected.insert(scope) } else { selected.remove(scope) }
                    confirmed = false
                })) {
                    Text(verbatim: NextcloudCopy.permission(scope) +
                         (scope == options.required ? ccText(" (required)", "（必选）") : ""))
                }
                .toggleStyle(.switch)
                .help(scope).accessibilityIdentifier("nextcloud-scope-" + scope)
            }
            if entry == "nextcloud", selected.contains("dav.agent") != selected.contains("dav.local") {
                Text(ccText("For file queries in chat, allow both metadata queries and local model access.",
                            "如需在聊天中查询文件，请同时允许元数据查询和本地模型访问。"))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            DisclosureGroup(ccText("Permission codes", "权限代码")) {
                ForEach(options.scopes(target), id: \.self) { scope in
                    SettingsDetail(NextcloudCopy.permission(scope), value: scope)
                }
            }
            Toggle(ccText("I confirm the instance, port, path, network and permissions.",
                          "我已核实实例、端口、路径、网络和权限。"), isOn: $confirmed)
                .toggleStyle(.checkbox)
                .disabled(!NextcloudSignIn.valid(address.trimmed, privateNetwork: privateNetwork) ||
                          name.trimmed.isEmpty || !selected.contains(options.required))
                .accessibilityIdentifier("nextcloud-confirm-instance")
        } header: { DesktopSectionHeader(L10n.text("Allow in Aides")) }
    }

    private func configure(_ options: NextcloudSignIn) {
        selected.removeAll()
        confirmed = false
        address = ""
        privateNetwork = false
        switch target {
        case .new: name = ""
        case .identity(let id): name = options.identities.first { $0.id == id }?.name ?? ""
        case .reconnect(let id): name = options.recoverable.first { $0.id == id }?.name ?? ""
        }
    }

    private func discover() async {
        error = nil
        do {
            guard let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"],
                  let uuid = UUID(uuidString: id.stringValue ?? ""), client.revision == revision,
                  client.installations.contains(item) else { throw NextcloudSignIn.Failure.invalid }
            let session = try ComponentOAuthSession.capture(workspace, id: id)
            let access = try await ComponentAccountAccess.discover(client: client, installation: item.fieldID,
                entry: entry, workspace: id, local: channel == .local, standard: false)
            try session.check()
            let response = try await client.request("accounts", ["workspaceID": id])
            try session.check()
            let snapshot = try AccountsSnapshot(response, workspace: uuid, revision: revision)
            let initial = recovery.map(NextcloudSignIn.Target.reconnect) ?? .new
            guard client.revision == revision, let options = NextcloudSignIn(entry: entry, item: item, access: access,
                directory: snapshot.directory, connections: client.connections),
                options.scopes(initial).contains(options.required) else { throw NextcloudSignIn.Failure.invalid }
            initialTarget = initial
            target = initial
            configure(options)
            initialName = name
            self.options = options
        } catch {
            if !Task.isCancelled {
                self.error = ccText("Nextcloud login is unavailable. Check the installation, host version and original connection, then reload.",
                                    "暂时无法登录 Nextcloud。请检查组件安装、主机版本和原连接，然后重新加载。")
            }
        }
    }

    private func start() {
        guard !busy, !closed, let fields, let id = fields["workspaceID"] else { return }
        opened = false
        error = nil
        attempt = Task {
            defer { attempt = nil }
            do {
                let session = try ComponentOAuthSession.capture(workspace, id: id, nextcloudRevision: revision)
                let receipt = try await client.signInToNextcloud(fields, session: session) { url in
                    guard !closed, NSWorkspace.shared.open(url) else { return false }
                    opened = true
                    return true
                }
                guard !closed, !Task.isCancelled else { return }
                connected(receipt)
                close()
            } catch {
                guard !closed, !Task.isCancelled else { return }
                confirmed = false
                if client.revision != revision { options = nil }
                switch error as? NextcloudSignIn.Failure {
                case .elapsed: self.error = ccText("Sign-in expired. Confirm the instance again.", "登录已过期，请再次确认实例。")
                case .browser: self.error = ccText("Could not open the verified login page. Check the instance address.",
                                                   "无法打开已核验的登录页，请检查实例地址。")
                default: self.error = ccText("Sign-in was not confirmed. Check Accounts before retrying with the same instance and user.",
                                             "未确认登录结果。请先核对账户列表，再使用相同实例和用户重试。")
                }
            }
        }
    }

    private func requestClose() {
        guard !busy, !closed, !discard else { return }
        if dirty { discard = true } else { close() }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        attempt?.cancel()
        if let finish { finish() } else { dismiss() }
    }
}

extension NextcloudSignIn {
    func recoveryTitle(_ row: AccountConnectionSummary) -> String {
        let name = row.displayName(in: recoverable)
        guard let owner = identities.first(where: { $0.connections.contains(row) }) else { return name }
        let alias = owner.displayName(in: directory.accounts)
        return alias == name ? name : alias + " (" + name + ")"
    }
}

enum NextcloudCopy {
    static func title(_ entry: String) -> String {
        switch entry {
        case "caldav": ccText("Nextcloud calendars", "Nextcloud 日历")
        case "carddav": ccText("Nextcloud address books", "Nextcloud 通讯录")
        default: ccText("Nextcloud files", "Nextcloud 文件")
        }
    }

    static func permission(_ scope: String) -> String {
        switch scope {
        case "dav.list": ccText("List files and folders", "列出文件和文件夹")
        case "dav.read": ccText("Read file contents", "读取文件内容")
        case "dav.create": ccText("Create files and folders", "新建文件和文件夹")
        case "dav.replace": ccText("Replace existing files", "覆盖已有文件")
        case "dav.move": ccText("Move and rename items", "移动和重命名项目")
        case "dav.versions": ccText("List file versions", "列出文件版本")
        case "dav.agent": ccText("Allow metadata queries in chat", "允许在聊天中查询元数据")
        case "dav.local": ccText("Allow metadata for local models", "允许本地模型使用元数据")
        case "cal.read": ccText("Read events", "读取日程")
        case "cal.create": ccText("Create events", "创建日程")
        case "cal.move": ccText("Reschedule events", "改期")
        case "cal.cancel": ccText("Cancel events", "取消日程")
        case "cal.reply": ccText("Respond to invitations", "回复邀请")
        case "cal.agent": ccText("Use agenda details with local models", "允许本地模型使用议程信息")
        case "card.read": ccText("Read names and organizations", "读取姓名和组织")
        case "card.phone": ccText("Access phone numbers", "访问电话号码")
        case "card.email": ccText("Access email addresses", "访问电子邮件地址")
        case "card.create": ccText("Create contacts", "新建联系人")
        case "card.update": ccText("Edit contacts", "编辑联系人")
        case "card.agent": ccText("Use names and organizations with local models", "允许本地模型使用姓名和组织")
        case "dav.sync", "cal.sync", "card.sync": ccText("Sync metadata", "同步元数据")
        default: scope
        }
    }
}
