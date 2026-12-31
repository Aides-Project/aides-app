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
                    ProgressView(opened ? L10n.text("Waiting for browser confirmation…") :
                                    L10n.text("Contacting Nextcloud…"))
                    Text(L10n.text("Approve only this request. Sign-in stops after 20 minutes.")).desktopUIFont(.callout)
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
                    Button(L10n.text("Sign in with Nextcloud")) { start() }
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
            Text(L10n.text("Your unsaved account details and permissions will be discarded."))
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
            .init(.new, L10n.text("Add a separate account"))
        ]
        for account in options.identities {
            let name = account.displayName(in: options.directory.accounts)
            rows.append(.init(.identity(account.id), L10n.text("Add a connection for \(name)")))
        }
        for row in options.recoverable {
            let name = options.recoveryTitle(row)
            rows.append(.init(.reconnect(row.id), L10n.text("Reconnect \(name)")))
        }
        return rows
    }

    @ViewBuilder private func account(_ options: NextcloudSignIn) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                if recovery == nil {
                    DesktopPicker(L10n.text("Workspace account"), selection: $target,
                                  options: accountOptions(options))
                        .onChange(of: target) { configure(options) }
                }
                if case .reconnect(let id) = target {
                    if recovery != nil, let row = options.recoverable.first(where: { $0.id == id }) {
                        Text(verbatim: options.recoveryTitle(row)).desktopUIFont(.body, weight: .medium)
                    }
                    Text(L10n.text("Use the original instance, network access and account. Select resources again after signing in."))
                } else if case .identity = target {
                    Text(L10n.text("Sign in to the same instance and account to add a separate connection."))
                }
            }
            DesktopEditableField(L10n.text("Account name"), text: $name, kind: .name)
                .onChange(of: name) { confirmed = false }
            VStack(alignment: .leading, spacing: 6) {
                DesktopEditableField(L10n.text("HTTPS instance URL"), text: $address)
                    .accessibilityIdentifier("nextcloud-instance")
                    .onChange(of: address) { confirmed = false }
                Text(L10n.text("Include the port and deployment path, for example https://cloud.example:8443/work. Leave out the DAV endpoint."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L10n.text("Allow this instance on a private network"), isOn: $privateNetwork)
                    .toggleStyle(.switch)
                    .onChange(of: privateNetwork) { confirmed = false }
                if !address.isEmpty {
                    if NextcloudSignIn.valid(address.trimmed, privateNetwork: privateNetwork),
                       let url = URLComponents(string: address.trimmed), let host = url.host {
                        let network = privateNetwork ? L10n.text("Private network") : L10n.text("Public network")
                        SettingsDetail(network, value: "https://" + host + ":\(url.port ?? 443)" + (url.path.isEmpty ? "/" : url.path))
                    } else {
                        Text(L10n.text("Check the HTTPS root, port and network access."))
                            .foregroundStyle(DesktopWarning())
                    }
                }
            }
        }
    }

    @ViewBuilder private func permissions(_ options: NextcloudSignIn) -> some View {
        Section {
            Text(L10n.text("Each connection gets its own app password, which may grant full account access on Nextcloud. The workspace host keeps it and limits files, calendars and address books separately."))
                .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
            ForEach(options.scopes(target), id: \.self) { scope in
                Toggle(isOn: Binding(get: { selected.contains(scope) }, set: { enabled in
                    if enabled { selected.insert(scope) } else { selected.remove(scope) }
                    confirmed = false
                })) {
                    Text(verbatim: NextcloudCopy.permission(scope) +
                         (scope == options.required ? L10n.text(" (required)") : ""))
                }
                .toggleStyle(.switch)
                .help(scope).accessibilityIdentifier("nextcloud-scope-" + scope)
            }
            if entry == "nextcloud", selected.contains("dav.agent") != selected.contains("dav.local") {
                Text(L10n.text("For file queries in chat, allow both metadata queries and local model access."))
                    .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
            }
            DisclosureGroup(L10n.text("Permission codes")) {
                ForEach(options.scopes(target), id: \.self) { scope in
                    SettingsDetail(NextcloudCopy.permission(scope), value: scope)
                }
            }
            Toggle(L10n.text("I confirm the instance, port, path, network and permissions."), isOn: $confirmed)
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
                self.error = L10n.text("Nextcloud login is unavailable. Check the installation, host version and original connection, then reload.")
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
                case .elapsed: self.error = L10n.text("Sign-in expired. Confirm the instance again.")
                case .browser: self.error = L10n.text("Could not open the verified login page. Check the instance address.")
                default: self.error = L10n.text("Sign-in was not confirmed. Check Accounts before retrying with the same instance and user.")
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
        case "caldav": L10n.text("Nextcloud calendars")
        case "carddav": L10n.text("Nextcloud address books")
        default: L10n.text("Nextcloud files")
        }
    }

    static func permission(_ scope: String) -> String {
        switch scope {
        case "dav.list": L10n.text("List files and folders")
        case "dav.read": L10n.text("Read file contents")
        case "dav.create": L10n.text("Create files and folders")
        case "dav.replace": L10n.text("Replace existing files")
        case "dav.move": L10n.text("Move and rename items")
        case "dav.versions": L10n.text("List file versions")
        case "dav.agent": L10n.text("Allow metadata queries in chat")
        case "dav.local": L10n.text("Allow metadata for local models")
        case "cal.read": L10n.text("Read events")
        case "cal.create": L10n.text("Create events")
        case "cal.move": L10n.text("Reschedule events")
        case "cal.cancel": L10n.text("Cancel events")
        case "cal.reply": L10n.text("Respond to invitations")
        case "cal.agent": L10n.text("Use agenda details with local models")
        case "card.read": L10n.text("Read names and organizations")
        case "card.phone": L10n.text("Access phone numbers")
        case "card.email": L10n.text("Access email addresses")
        case "card.create": L10n.text("Create contacts")
        case "card.update": L10n.text("Edit contacts")
        case "card.agent": L10n.text("Use names and organizations with local models")
        case "dav.sync", "cal.sync", "card.sync": L10n.text("Sync metadata")
        default: scope
        }
    }
}
