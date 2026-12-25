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
        guard !useToken, let workspaceID else { return nil }
        return service?.request(name:name,scopes:scopes,identity:identity,recovery:recovery,installation:item.fieldID,
                                workspace:workspaceID)
    }
    private var busy: Bool { saving || client.busy || signIn != nil }
    private var canSaveToken: Bool {
        useToken && recovery == nil && access != nil && workspaceID != nil &&
            !name.trimmed.isEmpty && ComponentAccountReview.validHTTPToken(token)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            Text(recovery == nil ? L10n.text("Connect GitHub") : L10n.text("Sign in again")).desktopUIFont(.title2)
            Text(verbatim:item.packageLabel + " · " + String(item.fieldID.prefix(8))).desktopUIFont(.caption)
            Text(verbatim:workspace.accountDevices).desktopUIFont(.callout).foregroundStyle(.secondary)
            if let challenge, let service, let code = challenge.visibleCode {
                GitHubCodePanel(service:service,name:name,code:code,deadline:challenge.deadline)
            } else if signIn != nil {
                ProgressView(L10n.text("Verifying sign-in on the workspace host…")).frame(maxHeight:.infinity)
            } else {
                Form {
                    if let access {
                        options(access)
                    } else if error == nil { ProgressView(L10n.text("Checking account options…")) }
                }.formStyle(.grouped).disabled(busy)
            }
            if let error { Text(error).desktopUIFont(.callout).foregroundStyle(DesktopWarning()) }
            actions
        }
        .padding(20).frame(width:540,height:605)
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
        .onChange(of:workspace.workspaceResetRevision) { stop(); dismiss() }
        .onChange(of:workspace.componentAccountChannel) { stop(); dismiss() }
        .onChange(of:workspace.deviceID) { stop(); dismiss() }
        .onChange(of:client.epoch) { if challenge != nil { stop(); dismiss() } }
        .onChange(of:challenge?.current()) { _,current in
            if current == false { stop(); dismiss() }
        }
        .onDisappear { stop() }
        .interactiveDismissDisabled(busy || !name.isEmpty || !token.isEmpty)
        .alert(L10n.text("Discard unsaved changes?"),isPresented:$discard) {
            Button(L10n.text("Keep editing"),role:.cancel) {}
            Button(L10n.text("Discard changes"),role:.destructive) { stop(); dismiss() }
        }
    }

    @ViewBuilder private func options(_ access: ComponentAccountAccess) -> some View {
        if let recovery {
            Text(L10n.text("Sign in with the account for connection \(recovery.accountTag). Review its permissions before continuing."))
                .desktopUIFont(.callout)
        } else {
            Picker(L10n.text("Connection method"),selection:$useToken) {
                Text(verbatim:"GitHub App").tag(false)
                Text(L10n.text("Fine-grained access token")).tag(true)
            }.desktopSelectionControl()
                .onChange(of:useToken) {
                    token = ""
                    identity = .undecided
                    name = ""
                    scopes = ["pulls.read"]
                    error = nil
                }
        }
        if useToken {
            GitHubTokenNotice()
            TextField("",text:$name).desktopInput(label:L10n.text("Account name"))
            SecureField("",text:$token).desktopInput(label:L10n.text("Access token"))
        } else if let service {
            GitHubAppDetails(service:service)
            let identities = ComponentSignInIdentity.choices(service.profile)
            if recovery == nil, !identities.isEmpty {
                ComponentSignInIdentityPicker(choices:identities,selected:$identity,showsProviderNotice:false)
                    .onChange(of:identity) {
                        name = identities.first { $0.id == identity.id }?.name ?? ""
                        scopes = ["pulls.read"]
                        error = nil
                    }
            }
            TextField("",text:$name).desktopInput(label:L10n.text("Account name"))
            Section {
                GitHubPermissions(offered:service.profile.strings("scopes"),scopes:$scopes)
            } header: { DesktopSectionHeader(L10n.text("Allow in Aides")) }
        } else {
            Text(access.availability == "missingReview" ?
                 L10n.text("GitHub App sign-in is not configured on this workspace host.") :
                 L10n.text("Update Aides and install the official GitHub component to use GitHub App sign-in."))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
        }
    }

    private var actions: some View {
        HStack {
            Button(L10n.text("Cancel")) {
                if signIn != nil { stop(); dismiss() }
                else if !name.isEmpty || !token.isEmpty { discard = true }
                else { dismiss() }
            }.keyboardShortcut(.cancelAction).disabled(saving)
            Spacer()
            if signIn != nil {
                ProgressView().controlSize(.small)
            } else if access == nil || (!useToken && service == nil) {
                Button(L10n.text("Reload")) { access = nil; reload = UUID() }.disabled(busy)
            } else if useToken {
                Button(L10n.text("Connect")) { connectToken() }
                    .disabled(busy || !canSaveToken)
            } else {
                Button(L10n.text("Sign in with GitHub")) { begin() }
                    .disabled(busy || request == nil)
                    .accessibilityIdentifier("github-device-sign-in")
            }
        }
    }

    private func discover() async {
        error = nil
        do {
            guard let channel = workspace.componentAccountChannel, let id = client.catalog?["workspaceID"]
            else { throw ComponentAccountAccess.Failure.offline }
            let options = try await ComponentAccountAccess.discover(client:client,installation:item.fieldID,
                entry:"repository",workspace:id,local:channel == .local,standard:false)
            try Task.checkCancellation()
            guard channel == workspace.componentAccountChannel else { throw CancellationError() }
            access = options
            if let service, !service.profile.strings("scopes").contains("pulls.read") { scopes = [] }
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
                try await client.signInToGitHub(request,at:revision,session:session) { challenge = $0 }
                try Task.checkCancellation()
                dismiss()
            } catch is ComponentSignInIdentity.Mismatch {
                error = L10n.text("The browser account did not match your selection. Sign in with the selected account or choose Add another account.")
            } catch {
                if !Task.isCancelled {
                    self.error = (error as? GitHubSignIn.Failure)?.message ?? ComponentAccountAccess.Failure.message(error,browser:true)
                }
            }
        }
    }

    private func stop() {
        challenge = nil
        token = ""
        signIn?.cancel()
    }

    private func connectToken() {
        guard !busy, canSaveToken, let workspaceID,
              let payload = GitHubSignIn.tokenRequest(name:name,token:token,item:item,workspace:workspaceID) else { return }
        saving = true
        token = ""
        error = nil
        Task {
            defer { saving = false }
            do {
                guard self.workspaceID == workspaceID else { throw CancellationError() }
                try await client.change("connect",payload,at:revision)
                dismiss()
            } catch { self.error = ComponentAccountAccess.Failure.message(error,browser:false) }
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
            .desktopUIFont(.caption).foregroundStyle(.secondary)
        ForEach(GitHubSignIn.permissions.filter(offered.contains),id:\.self) { scope in
            Toggle(Self.title(scope),isOn:Binding(get:{ scopes.contains(scope) },set:{ enabled in
                if enabled { scopes.insert(scope) } else { scopes.remove(scope) }
            })).toggleStyle(.switch)
        }
    }
}

struct GitHubAppDetails: View {
    let service: GitHubSignIn

    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(verbatim:service.profile.text("appName") + " · @" + service.profile.text("appOwner"))
                .desktopUIFont(.headline)
            Text(verbatim:"github.com/login/device → api.github.com").desktopUIFont(.callout)
            Link(L10n.text("Review the app and select repositories on GitHub"),destination:service.installationURL)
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
                LabeledContent(L10n.text("Account name"),value:name)
                Text(L10n.text("Only approve a request you just started here. Check the app and owner. Never use a code from a chat or another person."))
                    .desktopUIFont(.body,weight:.medium)
                Text(verbatim:code).desktopUIFont(.largeTitle,weight:.semibold,design:.monospaced)
                    .privacySensitive().textSelection(.disabled)
                TimelineView(.periodic(from:.now,by:1)) { _ in
                    let seconds = max(0,Int((deadline - .now).components.seconds))
                    Text(L10n.text("Code expires in \(seconds) seconds.")).desktopUIFont(.callout)
                }
                Link(L10n.text("Enter the code at github.com/login/device"),destination:GitHubSignIn.verification)
                    .accessibilityIdentifier("github-device-open")
                Text(L10n.text("Waiting for browser sign-in…")).desktopUIFont(.callout).foregroundStyle(.secondary)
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
                .desktopUIFont(.callout).foregroundStyle(.secondary)
            Link(L10n.text("Manage your GitHub authorization"),destination:URL(string:"https://github.com/settings/apps/authorizations")!)
            Link(L10n.text("Manage GitHub App installations"),destination:URL(string:"https://github.com/settings/installations")!)
        }
    }
}
