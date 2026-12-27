import AidesCore
import AppKit
import SwiftUI

struct GitHubAccountEditor: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let recovery: UUID?
    let label: String?
    var connected: (UUID) -> Void = { _ in }
    var finish: (() -> Void)?
    @ViewState private var closed = false

    @Environment(\.dismiss) private var dismiss
    @ViewState private var access: ComponentAccountAccess?
    @ViewState private var name = ""
    @ViewState private var useToken = false
    @ViewState private var token = ""
    @ViewState private var scopes: Set<String> = ["pulls.read"]
    @ViewState private var identity = ComponentSignInIdentity.Target.undecided
    @ViewState private var reload = UUID()
    @ViewState private var error: String?
    @ViewState private var discard = false
    @ViewState private var signIn: Task<Void,Never>?
    @ViewState private var challenge: GitHubSignIn.Challenge?
    @ViewState private var saving = false
    @ViewState private var unconfirmed = false

    private var service: GitHubSignIn? { GitHubSignIn(item:item,access:access) }
    private var workspaceID: ComponentJSON? {
        guard let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"],
              let uuid = UUID(uuidString:id.stringValue ?? ""),
              workspace.currentWorkspaceID == uuid || (channel == .local && workspace.currentWorkspaceID == nil),
              channel == .local || access?.pairedCallbacks == true,
              client.revision == revision, client.installations.contains(item) else { return nil }
        return id
    }
    private var request: GitHubSignIn.Request? {
        guard !useToken, !unconfirmed, let workspaceID else { return nil }
        return service?.request(name:name,scopes:scopes,identity:identity,recovery:recovery,installation:item.fieldID,
                                workspace:workspaceID)
    }
    private var busy: Bool { saving || client.busy || signIn != nil }
    private var stale: Bool { client.revision != revision }
    private var initialScopes: Set<String> {
        service?.profile.strings("scopes").contains("pulls.read") == false ? [] : ["pulls.read"]
    }
    private var dirty: Bool {
        !unconfirmed && (name != (label ?? "") || !token.isEmpty || identity != .undecided || useToken || scopes != initialScopes)
    }

    private var canSaveToken: Bool {
        !unconfirmed && useToken && recovery == nil && access != nil && workspaceID != nil &&
            !name.trimmed.isEmpty && ComponentAccountReview.validHTTPToken(token)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            if let challenge, let service, let code = challenge.visibleCode {
                GitHubCodePanel(service:service,name:name,code:code,deadline:challenge.deadline)
            } else if signIn != nil {
                ProgressView(L10n.text("Verifying sign-in on the workspace host…")).frame(maxHeight:.infinity)
            } else {
                Form {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            ComponentLabel(item: item)
                            Text(verbatim:workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                .fixedSize(horizontal:false, vertical:true)
                            if let error { Text(error).desktopUIFont(.callout).foregroundStyle(DesktopWarning()) }
                        }
                    } header: {
                        DesktopSectionHeader(recovery == nil ? L10n.text("Connect GitHub") : L10n.text("Sign in again"))
                    }
                    if !unconfirmed && !stale {
                        if let access {
                            options(access)
                        } else if error == nil { ProgressView(L10n.text("Checking account options…")) }
                    }
                }.formStyle(.desktopSettings).disabled(busy)
            }
            actions
        }
        .padding(12)
        .accountPanel(inline: finish != nil)
        .preference(key: SettingsDraftKey.self, value: dirty)
        .preference(key: SettingsBusyKey.self, value: busy || discard)
        .managementFocusRestore(coveredBy: discard)
        .onAppear { if let label { name = label } }
        .task(id:reload) { await discover() }
        .task(id:challenge?.deadline) {
            guard let challenge else { return }
            do {
                try await Task.sleep(until:challenge.deadline,clock:.continuous)
                stop()
                error = GitHubSignIn.Failure.expired.message
            } catch {}
        }
        .onChange(of: ChatSession(workspace)) { close() }
        .onChange(of:workspace.componentAccountChannel) { close() }
        .onChange(of:client.epoch) { if challenge != nil { close() } }
        .onChange(of: !busy && stale, initial: true) {
            guard !busy, stale, !closed, !unconfirmed else { return }
            token = ""
            guard CenterAreaStatus.current(item, in: client)?.canJoinArea == true,
                  recovery == nil else { close(); return }
            error = L10n.text("Access changed or the host is unavailable. Close and review again.")
        }
        .onChange(of:challenge?.current()) { _,current in
            if current == false { close() }
        }
        .onDisappear { stop() }
        .accountEditorExit(inline: finish != nil, blocked: busy || discard, dirty: dirty, requestClose: requestClose)
        .alert(L10n.text("Discard unsaved changes?"),isPresented:$discard) {
            Button(L10n.text("Keep editing"),role:.cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Discard changes"),role:.destructive) { close() }
        } message: {
            Text(useToken ? ccText("The unsaved GitHub account name and token will be discarded.",
                                   "将放弃未保存的 GitHub 账户名称和令牌。") :
                            ccText("The unsaved GitHub account details and permissions will be discarded.",
                                   "将放弃未保存的 GitHub 账户资料和权限选择。"))
        }
    }

    @ViewBuilder private func options(_ access: ComponentAccountAccess) -> some View {
        if let recovery {
            let peers = client.connections.filter {
                $0["installation"] == item["id"] && $0.text("entry") == "repository"
            }
            let title = Self.recoveryTitle(recovery, label: label, peers: peers)
            Text(L10n.text("Sign in with the account for connection \(title). Review its permissions before continuing."))
                .desktopUIFont(.callout)
        } else {
            DesktopPicker(L10n.text("Connection method"), selection: $useToken, options: [
                .init(false, "GitHub App"), .init(true, L10n.text("Fine-grained access token"))
            ])
                .onChange(of:useToken) {
                    token = ""
                    identity = .undecided
                    name = ""
                    scopes = initialScopes
                    error = nil
                }
        }
        if useToken {
            GitHubTokenNotice()
            DesktopEditableField(L10n.text("Account name"), text: $name, kind: .name)
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("Access token"), text: $token, secure: true)
                if let issue = ComponentAccountReview.httpTokenIssue(token) {
                    Text(issue).desktopUIFont(.caption).foregroundStyle(DesktopWarning())
                }
            }
        } else if let service {
            GitHubAppDetails(service:service)
            let identities = ComponentSignInIdentity.choices(service.profile)
            if recovery == nil, !identities.isEmpty {
                ComponentSignInIdentityPicker(choices:identities,selected:$identity,showsProviderNotice:false)
                    .onChange(of:identity) {
                        name = identities.first { $0.id == identity.id }?.name ?? ""
                        scopes = initialScopes
                        error = nil
                    }
            }
            DesktopEditableField(L10n.text("Account name"), text: $name, kind: .name)
            Section {
                GitHubPermissions(offered:service.profile.strings("scopes"),scopes:$scopes)
            } header: { DesktopSectionHeader(L10n.text("Allow in Aides")) }
        } else {
            Text(Self.unavailable(access))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    static func recoveryTitle(_ id: UUID, label: String?, peers: [ComponentJSON]) -> String {
        let name = label?.trimmed.isEmpty == false ? label : peers.first { $0.fieldID == id.uuidString }?["name"]?.stringValue
        guard let name, !name.trimmed.isEmpty else { return id.accountTag }
        let target = ComponentJSON.object(["id": .string(id.uuidString), "name": .string(name)])
        return ComponentConfiguration.choiceLabel(target, in: peers.filter { $0.fieldID != id.uuidString } + [target])
    }

    static func unavailable(_ access: ComponentAccountAccess) -> String {
        guard access.pairedCallbacks else {
            return L10n.text("Update Aides and install the official GitHub component to use GitHub App sign-in.")
        }
        return ComponentAccountAccess.Failure.unavailable(standard: false, status: access.availability)
    }

    private var actions: some View {
        SettingsActions(alignment: .trailing) {
            Button(unconfirmed ? L10n.text("Done") : L10n.text("Cancel")) {
                if signIn != nil { stop() }
                else { requestClose() }
            }.keyboardShortcut(.cancelAction).disabled(busy && signIn == nil)
            if signIn != nil || saving {
                ProgressView().controlSize(.small)
            } else if !stale && !unconfirmed {
                if (access == nil && error != nil) || (access != nil && !useToken && service == nil) {
                    Button(L10n.text("Reload")) { access = nil; reload = UUID() }.disabled(busy)
                } else if useToken {
                    Button(L10n.text("Connect")) { connectToken() }
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(busy || !canSaveToken)
                } else if access != nil {
                    Button(L10n.text("Sign in with GitHub")) { begin() }
                        .buttonStyle(.desktopFlatProminent)
                        .disabled(busy || request == nil)
                        .accessibilityIdentifier("github-device-sign-in")
                }
            }
        }
    }

    private func discover() async {
        guard !closed, !stale else { return }
        error = nil
        do {
            guard let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"]
            else { throw ComponentAccountAccess.Failure.offline }
            let options = try await ComponentAccountAccess.discover(client:client,installation:item.fieldID,
                entry:"repository",workspace:id,local:channel == .local,standard:false)
            try Task.checkCancellation()
            guard !closed, !stale, channel == workspace.componentAccountChannel else { throw CancellationError() }
            access = options
            scopes = initialScopes
        } catch {
            if !Task.isCancelled { self.error = ComponentAccountAccess.Failure.message(error,browser:true) }
        }
    }

    private func begin() {
        guard !busy, let request, let workspaceID else { return }
        error = nil
        signIn = Task {
            defer { signIn = nil; challenge = nil }
            do {
                let session = try ComponentOAuthSession.capture(workspace,id:workspaceID)
                let receipt = try await client.signInToGitHub(request,at:revision,session:session) { challenge = $0 }
                try Task.checkCancellation()
                guard !closed else { return }
                connected(receipt)
                close()
            } catch ComponentAccountAccess.Failure.unknownResult {
                if !Task.isCancelled && !closed { requireAccountCheck() }
            } catch is ComponentSignInIdentity.Mismatch {
                error = L10n.text("The browser account did not match your selection. Sign in with the selected account or choose Add another account.")
            } catch {
                if !Task.isCancelled {
                    self.error = (error as? GitHubSignIn.Failure)?.message ?? ComponentAccountAccess.Failure.message(error,browser:true)
                }
            }
        }
    }

    private func requireAccountCheck() {
        token = ""
        unconfirmed = true
        error = ccText("The host did not confirm this connection. Check Settings → Accounts before trying again.",
                       "主机未确认此连接。请先在「设置 → 账户」中核对结果，再决定是否重试。")
    }

    private func requestClose() {
        guard !busy, !closed, !discard else { return }
        if dirty { discard = true } else { close() }
    }

    private func close() {
        guard !closed else { return }
        closed = true
        stop()
        if let finish { finish() } else { dismiss() }
    }

    private func stop() {
        challenge = nil
        token = ""
        signIn?.cancel()
    }

    private func connectToken() {
        guard !busy, canSaveToken, let workspaceID,
              let payload = GitHubSignIn.tokenRequest(name:name,token:token,item:item,workspace:workspaceID) else { return }
        let session = ChatSession(workspace)
        saving = true
        token = ""
        error = nil
        Task {
            defer { saving = false }
            do {
                guard self.workspaceID == workspaceID else { throw CancellationError() }
                let result = try await client.change("connect",payload,at:revision)
                guard !closed, session == ChatSession(workspace), !Task.isCancelled else { return }
                guard let receipt = UUID(uuidString: result.text("connection")) else {
                    throw ComponentAccountAccess.Failure.unknownResult
                }
                connected(receipt)
                close()
            } catch {
                guard !closed, session == ChatSession(workspace), !Task.isCancelled else { return }
                if case ServerError.response(let status, _) = error, (400..<500).contains(status), status != 408 {
                    self.error = ComponentAccountAccess.Failure.message(error, browser: false)
                } else {
                    requireAccountCheck()
                }
            }
        }
    }
}

struct GitHubPermissions: View {
    let offered: [String]
    @Binding var scopes: Set<String>

    nonisolated static func title(_ scope: String) -> String {
        switch scope {
        case "pulls.read": L10n.text("Read pull requests and comments")
        case "pulls.write": L10n.text("Post comments with approval")
        case "checks.read": L10n.text("Read check runs")
        default: scope
        }
    }

    var body: some View {
        Text(L10n.text("These limits apply in Aides. Review GitHub’s permissions separately and select repositories for the app installation."))
            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        let permissions = GitHubSignIn.permissions.filter(offered.contains)
        ForEach(permissions, id: \.self) { scope in
            Toggle(Self.title(scope),isOn:Binding(get:{ scopes.contains(scope) },set:{ enabled in
                if enabled { scopes.insert(scope) } else { scopes.remove(scope) }
            })).toggleStyle(.switch)
                .accessibilityIdentifier("github-permission-" + scope)
        }
        if scopes.isEmpty {
            Text(ccText("Select at least one permission to continue.", "请至少选择一项权限。"))
                .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
        }
        DisclosureGroup(ccText("Permission codes", "权限代码")) {
            ForEach(permissions, id: \.self) { scope in SettingsDetail(Self.title(scope), value: scope) }
        }
    }
}

struct GitHubAppDetails: View {
    let service: GitHubSignIn

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(verbatim: service.profile.text("appName")).desktopUIFont(.headline)
            SettingsDetail(ccText("App owner", "应用所有者"), value: "@" + service.profile.text("appOwner"))
            SettingsDetail(ccText("Sign in at", "登录地址"), value: GitHubSignIn.verification.absoluteString)
            SettingsDetail(ccText("Service", "服务"), value: GitHubSignIn.origin)
            Link(L10n.text("Review the app and select repositories on GitHub"),destination:service.installationURL)
                .desktopLink().fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct GitHubCodePanel: View {
    let service: GitHubSignIn
    let name: String
    let code: String
    let deadline: ContinuousClock.Instant

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:15) {
                GitHubAppDetails(service:service)
                SettingsDetail(L10n.text("Account name"), value: name)
                Text(L10n.text("Only approve a request you just started here. Check the app and owner. Never use a code from a chat or another person."))
                    .desktopUIFont(.body,weight:.medium)
                Text(verbatim:code).desktopUIFont(.largeTitle,weight:.semibold,design:.monospaced)
                    .privacySensitive().textSelection(.disabled)
                TimelineView(.periodic(from:.now,by:1)) { _ in
                    let seconds = max(0,Int((deadline - .now).components.seconds))
                    Text(L10n.text("Code expires in \(seconds) seconds.")).desktopUIFont(.callout)
                }
                Link(L10n.text("Enter the code at github.com/login/device"),destination:GitHubSignIn.verification)
                    .desktopLink().fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("github-device-open")
                Text(L10n.text("Waiting for browser sign-in…")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,8)
        }
    }
}

struct GitHubTokenNotice: View {
    var body: some View {
        Text(L10n.text("Use a fine-grained token for selected repositories. Grant Pull requests read access, or write access to post comments. Connect the GitHub App to see checks in private repositories."))
            .desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
    }
}

struct GitHubAuthorizationManagement: View {
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(L10n.text("Disconnecting stops access in Aides. Revoke your own authorization on GitHub. Suspending an installation blocks the app for everyone using it on that account."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            Link(L10n.text("Manage your GitHub authorization"),destination:URL(string:"https://github.com/settings/apps/authorizations")!)
                .desktopLink().fixedSize(horizontal: false, vertical: true)
            Link(L10n.text("Manage GitHub App installations"),destination:URL(string:"https://github.com/settings/installations")!)
                .desktopLink().fixedSize(horizontal: false, vertical: true)
        }
    }
}
