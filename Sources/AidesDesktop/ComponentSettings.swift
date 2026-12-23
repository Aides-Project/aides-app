import AidesCore
import AppKit
import SwiftUI

struct ComponentSettings: View {
    let workspace: Workspace
    @ViewState private var client: ComponentClient
    @ViewState private var selected = ""
    private let setup: ComponentSetupTarget?
    private let open: ((WorkspacePage) -> Void)?
    @ViewState private var error: String?
    @ViewState private var confirmation: ComponentConfirmation?

    init(workspace: Workspace, areaID: UUID? = nil, projectID: UUID? = nil, installationID: String? = nil,
         setup: ComponentSetupTarget? = nil, client: ComponentClient? = nil, open: ((WorkspacePage) -> Void)? = nil) {
        self.setup = setup
        self.open = open
        self.workspace = workspace
        _selected = ViewState(initialValue: installationID ?? "")
        _client = ViewState(initialValue: client ?? ComponentClient(workspace: workspace, area: areaID, project: projectID))
    }

    var body: some View {
        Form {
            if let warning = error ?? client.message {
                Text(warning).foregroundStyle(DesktopWarning()).textSelection(.enabled)
            }
            if let revision = client.revision {
                if client.area == nil {
                    ComponentSources(workspace: workspace, client: client, revision: revision, confirmation: $confirmation, error: $error)
                } else if let setup, let open {
                    if setup.valid(in: workspace), let item = client.installations.first(where: setup.matches) {
                        if client.isMember(item) {
                            if client.areaEnabled {
                                ComponentNextStep(client: client, target: setup, open: open)
                            } else { Text(L10n.text("Components are paused in this Area.")) }
                            entries(item, revision: revision)
                        } else if client.supportsMembership {
                            Text(L10n.text("Adding a component grants no access. Configure features and permissions separately."))
                            Button(L10n.text("Add to Area")) {
                                Task {
                                    do { try await client.setMembership(item, joined: true, at: revision) }
                                    catch { self.error = L10n.error(error.localizedDescription) }
                                }
                            }.buttonStyle(.desktopFlatProminent)
                        } else { Text(L10n.text("Update the App Server to manage Area components.")) }
                    } else {
                        Label(L10n.text("This installation changed. Reopen the component to continue."),
                              systemImage: "exclamationmark.triangle")
                    }
                } else {
                    areaContents(revision)
                }
            } else if client.message == nil { ProgressView() }
            Button(L10n.text("Reload")) {
                error = nil
                Task { await client.refresh(force: true); client.activityChanged() }
            }
        }
        .formStyle(.grouped)
        .disabled(client.busy)
        .task(id: workspace.state.revision) {
            guard workspace.isConnected, workspace.connectionError == nil else { client.invalidate(); return }
            if !client.busy { await client.refresh() }
        }
        .onChange(of: workspace.isConnected && workspace.connectionError == nil) {
            client.invalidate()
            confirmation = nil
            if workspace.isConnected && workspace.connectionError == nil { Task { await client.refresh() } }
        }
        .onChange(of: client.members.map(\.fieldID)) {
            if client.revision != nil, !selected.isEmpty, !client.members.contains(where: { $0.fieldID == selected }) {
                selected = ""
            }
        }
        .onDisappear { client.invalidate() }
        .alert(confirmation?.title ?? "Aides", isPresented: Binding(get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }), presenting: confirmation) { change in
            Button(change.button, role: change.destructive ? .destructive : nil) {
                Task {
                    error = nil
                    do { try await change.perform() }
                    catch { self.error = L10n.error(error.localizedDescription) }
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { Text($0.summary) }
    }

    private func entries(_ item: ComponentJSON, revision: Int) -> some View {
        ForEach(ComponentSettingsEntry.list(in: item)) { entry in
            ComponentEntrySettings(workspace: workspace, client: client, revision: revision, item: item,
                entry: entry.definition, kind: entry.kind, confirmation: $confirmation, error: $error)
        }
    }

    @ViewBuilder
    private func areaContents(_ revision: Int) -> some View {
        let members = client.members
        Section {
            if !client.areaEnabled { Text(L10n.text("Components are paused in this Area.")) }
            if members.isEmpty {
                Text(L10n.text("Add a component in Area Settings → Manage components.")).foregroundStyle(.secondary)
            } else {
                Picker(L10n.text("Components"), selection: $selected) {
                    Text(L10n.text("All added components")).tag("")
                    ForEach(members, id: \.fieldID) { item in
                        Label(item.packageLabel, systemImage: item.componentSymbol).tag(item.fieldID)
                    }
                }.desktopSelectionControl()
            }
        }
        ForEach(members, id: \.fieldID) { item in
            if selected == item.fieldID || selected.isEmpty {
                Section {
                    if !item.canJoinArea {
                        Text(item.componentSummary).foregroundStyle(DesktopWarning())
                    } else {
                        entries(item, revision: revision)
                    }
                } header: {
                    ComponentSectionHeader(item: item, title: item.packageLabel)
                }
            }
        }
        if client.project == nil {
            ComponentDataSettings(workspace:workspace, client: client, revision: revision, confirmation: $confirmation, error: $error)
            DatasetSharingSettings(areas: workspace.state.areas, client: client, revision: revision, confirmation: $confirmation)
                .id(client.epoch)
            ComponentRules(workspace: workspace, client: client, revision: revision, confirmation: $confirmation, error: $error)
        } else { Text(L10n.text("Change project access in Area Settings.")).foregroundStyle(.secondary) }
    }
}

struct ComponentConfirmation {
    let title: String
    let summary: String
    let button: String
    var destructive = false
    let perform: @MainActor () async throws -> Void
}

extension ComponentJSON {
    var trustedPackageLabel: String {
        [self["manifest"]?.fieldName, self["manifest"]?["version"]?.stringValue, sourceLabel]
            .compactMap { $0 }.joined(separator: " · ")
    }
    var packageLabel: String {
        [componentCopy.message("component.name") ?? self["manifest"]?.fieldName, self["manifest"]?["version"]?.stringValue, sourceLabel]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

extension Workspace {
    func componentHandoff() async throws -> URL {
        guard isLocalMode, try authenticated().endpoint.isLoopback else { throw ServerError.invalidAddress }
        if let previewHost { return previewHost }
        return URL(fileURLWithPath: try await LocalService.run("workspace-location"))
    }
}

struct ComponentSources: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    @Environment(\.reviewOfficialComponent) private var reviewOfficialComponent
    @Environment(\.componentSetupNavigation) private var setupNavigation
    @ViewState private var setup: ComponentSetupTarget?
    @ViewState private var disconnectedMail: MailDisconnectReceipt?
    @ViewState private var notices: [ComponentJSON] = []
    @Environment(DesktopUpdates.self) private var updates: DesktopUpdates?

    private struct NoticeKey: Equatable {
        let revision: Int
        let reload: UUID
        let manual: UUID?
    }

    private func readUpdateNotices() async {
        notices = []
        do {
            notices = try await ComponentUpdateResult.cached(client)
        } catch is CancellationError {
            return
        } catch { self.error = L10n.error(error.localizedDescription) }
    }

    var body: some View {
        Section {
            Text(L10n.text("Installation grants no access. Add a component to an Area before configuring it."))
                .desktopUIFont(.callout).foregroundStyle(.secondary)
        }
        .sheet(item: $setup) { target in
            ComponentSetupFlow(workspace: workspace, target: target, close: { setup = nil }) { area, page in
                setup = nil
                setupNavigation?.open(area, page)
            }.frame(width: 610, height: 500)
        }
        .task(id: NoticeKey(revision: revision, reload: client.activityStamp, manual: updates?.noticeStamp)) {
            await readUpdateNotices()
        }
        if client.installations.isEmpty { Text(L10n.text("No components added")) }
        ForEach(client.installations, id: \.fieldID) { item in
            Section {
                Text(item.sourceLabel + " · " + (item["manifest"]?.text("version") ?? ""))
                    .desktopUIFont(.callout).textSelection(.enabled)
                if let target = ComponentSetupTarget(item, device: workspace.deviceID, reset: workspace.workspaceResetRevision) {
                    Button(L10n.text("Set up in an Area")) { setup = target }
                        .accessibilityIdentifier("setup-installation-" + item.fieldID)
                }
                if item.flag("incompatible") {
                    Text(item.componentSummary).foregroundStyle(DesktopWarning())
                } else if item.flag("invalid") {
                    Text(item.isOfficial ? L10n.text("Invalid package. Reinstall it.") :
                         L10n.text("This package is unavailable. Your data stays in the workspace.")).foregroundStyle(DesktopWarning())
                }
                if item.isOfficial {
                    if let notice = notices.first(where: { $0.text("installation") == item.fieldID }) {
                        ComponentUpdateLabel(notice: notice)
                    }
                    Picker(L10n.text("Updates"), selection: Binding(get: { item.componentUpdatePolicy },
                        set: { policy in
                            Task {
                                do { try await client.change("policy", ["installation": .string(item.fieldID), "updatePolicy": .string(policy)], at: revision) }
                                catch { self.error = L10n.error(error.localizedDescription) }
                            }
                        })) {
                        Text(L10n.text("Manual")).tag("manual")
                        Text(L10n.text("Notify")).tag("notify")
                        Text(L10n.text("Automatic")).tag("auto")
                    }.desktopSelectionControl()
                    .accessibilityIdentifier("component-update-policy-" + item.fieldID)
                    Text(item.componentUpdatePolicyDescription)
                        .desktopUIFont(.caption).foregroundStyle(.secondary)
                }
                DisclosureGroup(L10n.text("Package details")) {
                    Text(item.fieldID).textSelection(.enabled)
                    if let target = OfficialInstallRequest.installed(item), let url = AidesSite.marketplace(target.id) {
                        Link(L10n.text("View in Marketplace"), destination: url).desktopLink()
                    }
                    if item.text("source") == "github", let url = AidesSite.source(item.text("repository")) {
                        Link(item.text("repository"), destination: url).desktopLink()
                    }
                    Text("SHA-256 · " + item.text("digest")).textSelection(.enabled)
                    ForEach(ComponentSettingsEntry.list(in: item)) { entry in
                        Text(L10n.lookup(entry.kind == "view" ? "Page" : entry.kind.capitalized) + " · " + item.displayName(entry.kind,entry.definition))
                        if entry.kind == "connector" {
                            ForEach(item["connectors"]?[entry.definition.fieldID]?.items("operations") ?? [], id: \.fieldID) { op in
                                Text(op.permissionLabel).desktopUIFont(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                HStack {
                    if item.isOfficial {
                        Button(item.flag("invalid") ? L10n.text("Repair…") : L10n.text("Update…")) {
                            guard let target = OfficialInstallRequest.installed(item) else {
                                error = L10n.text("Update the App Server before installing this version.")
                                return
                            }
                            reviewOfficialComponent.wrappedValue = target
                        }
                    } else {
                        Text(L10n.text("Existing package · Updates unavailable"))
                            .desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(L10n.text("Uninstall…"), role: .destructive) {
                        let areas = Set(item.strings("areas") + item.strings("memberAreas")).map { id in
                            let name = workspace.state.areas.first { $0.id.uuidString == id }?.name ?? id
                            return L10n.text("Area") + " · " + name
                        }.sorted()
                        let summary = [item.trustedPackageLabel] + areas + [
                            L10n.text("Bindings") + " · " + String(item["bindingCount"]?.intValue ?? 0),
                            L10n.text("Bindings will be removed. Your data stays in the workspace.")
                        ]
                        confirmation = ComponentConfirmation(title: L10n.text("Uninstall component?"),
                            summary: summary.joined(separator: "\n"),
                            button: L10n.text("Uninstall"), destructive: true) {
                            try await client.change("uninstall", ["installation": .string(item.fieldID)], at: revision)
                        }
                    }
                }
            } header: {
                ComponentSectionHeader(item: item, title: item.componentName)
            }
        }
        if let receipt = disconnectedMail {
            Section {
                Text(verbatim:receipt.label)
                Label(L10n.text("Disconnected on the workspace host."),systemImage:"checkmark.circle")
                Text(receipt.message).desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                ForEach(receipt.links.indices,id:\.self) { index in
                    let link = receipt.links[index]
                    Link(link.name,destination:link.url).desktopLink()
                }
                Button(L10n.text("Done")) { disconnectedMail = nil }
            }
        }
        if !client.connections.isEmpty {
            Section {
                ForEach(client.connections, id: \.fieldID) { connection in
                    HStack {
                        VStack(alignment:.leading) {
                            Text(verbatim: connection.fieldName + " · " + String(connection.fieldID.prefix(8)))
                            Text(verbatim: connection.accountDetail).desktopUIFont(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if workspace.isLocalMode, ["token","appPassword"].contains(connection.text("method")),
                           let item = client.installations.first(where: { $0["id"] == connection["installation"] }) {
                            ReplaceComponentAccount(workspace:workspace,client:client,revision:revision,item:item,account:connection)
                        }
                        Button(L10n.text("Disconnect"), role: .destructive) {
                            confirmation = ComponentConfirmation(title: L10n.text("Disconnect account?"),
                                summary: connection.disconnectSummary,
                                button: L10n.text("Disconnect"), destructive: true) {
                                let result = try await client.disconnectAccount(connection, at:revision)
                                disconnectedMail = MailDisconnectReceipt(account:connection,result:result)
                                if disconnectedMail == nil, connection.text("method") == "oauth", result.text("provider") != "accepted" {
                                    error = L10n.text("Disconnected locally. Revocation was not confirmed. Revoke access with the provider.")
                                }
                            }
                        }
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("Connected accounts"))
            }
        }
    }

}

extension LocalImport {
    var summary: String {
        let size = Int64(bytes).formatted(.byteCount(style: .file).locale(L10n.locale))
        let files = L10n.text("files")
        let excluded = L10n.text("Excluded links, unsupported or oversized items")
        return "\(self.files.count) \(files) · \(size)\n\(excluded) · \(skipped)"
    }
}

extension ComponentJSON {
    var permissionLabel: String {
        var title = GitPermission(self)?.label ?? fieldName
        let provider = text("connection")
        if MailOAuthProvider(rawValue:provider) != nil || ComponentMailProfile(rawValue:provider)?.sending == false {
            if fieldID == "refresh", MailWidgetCounter.isService(self,provider:provider,action:"refresh",caller:"automation") {
                title = ComponentMailProfile.permissionLabel("mail.sync",sending:false)
            } else if let counter = MailWidgetCounter(rawValue:fieldID),
                      MailWidgetCounter.isService(self,provider:provider,action:"read",caller:"widget") {
                title = counter.label
            }
        }
        return [title, ComponentImpact.labels(strings("effects")).joined(separator: ", "), self["execution"]?.text("url") ?? ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

/// A Form flattens its child rows. Connector and page IDs are only unique
/// inside their own kind and installation, and can legitimately be identical.
struct ComponentSettingsEntry: Identifiable {
    let installation: String
    let kind: String
    let definition: ComponentJSON
    var id: String { installation + ":" + kind + ":" + definition.fieldID }
    var title: String {
        L10n.lookup(kind == "view" ? "Page" : kind.capitalized) + " · " + definition.fieldName
    }

    static func list(in item: ComponentJSON) -> [Self] {
        ["connector","skill","view","widget"].flatMap { kind in
            (item["manifest"]?.items(kind + "s") ?? []).map {
                Self(installation: item.fieldID, kind: kind, definition: $0)
            }
        }
    }
}
