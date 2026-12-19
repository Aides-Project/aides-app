import AidesCore
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ComponentSettings: View {
    let workspace: Workspace
    @ViewState private var client: ComponentClient
    @ViewState private var selected = ""
    private let setup: ComponentSetupTarget?
    private let open: ((WorkspacePage) -> Void)?
    @ViewState private var error: String?
    @ViewState private var confirmation: ComponentConfirmation?

    init(workspace: Workspace, areaID: UUID? = nil, projectID: UUID? = nil, installationID: String? = nil,
         setup: ComponentSetupTarget? = nil, open: ((WorkspacePage) -> Void)? = nil) {
        self.setup = setup
        self.open = open
        self.workspace = workspace
        _selected = ViewState(initialValue: installationID ?? "")
        _client = ViewState(initialValue: ComponentClient(workspace: workspace, area: areaID, project: projectID))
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
                        ComponentNextStep(client: client, target: setup, open: open)
                        entries(item, revision: revision)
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
                Task { await client.refresh(force: true) }
            }
        }
        .formStyle(.grouped)
        .disabled(client.busy)
        .task(id: workspace.state.revision) {
            guard workspace.isConnected, workspace.connectionError == nil else { client.invalidate(); return }
            await client.refresh()
        }
        .onChange(of: workspace.isConnected && workspace.connectionError == nil) {
            client.invalidate()
            confirmation = nil
            if workspace.isConnected && workspace.connectionError == nil { Task { await client.refresh() } }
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
        Section {
            if client.installations.isEmpty {
                Text(L10n.text("Install components in Settings → Components.")).foregroundStyle(.secondary)
            } else {
                Picker(L10n.text("Components"), selection: $selected) {
                    Text(L10n.text("Enabled in this Area")).tag("")
                    ForEach(client.installations, id: \.fieldID) { item in
                        Text(item.packageLabel).tag(item.fieldID)
                    }
                }.desktopSelectionControl()
            }
        }
        ForEach(client.installations, id: \.fieldID) { item in
            let bound = client.bindings.filter { $0.text("installation") == item.fieldID }
            if selected == item.fieldID || (selected.isEmpty && !bound.isEmpty) {
                Section {
                    if item.flag("invalid") {
                        Text(L10n.text("Invalid package. Reinstall it.")).foregroundStyle(DesktopWarning())
                    } else {
                        entries(item, revision: revision)
                    }
                } header: {
                    DesktopSectionHeader(item.packageLabel)
                }
            }
        }
        if client.project == nil {
            ComponentDataSettings(client: client, revision: revision, confirmation: $confirmation, error: $error)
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
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    @Environment(\.reviewOfficialComponent) private var reviewOfficialComponent
    @ViewState private var index: ComponentJSON?
    @ViewState private var loading = false
    @ViewState private var setup: ComponentSetupTarget?
    @Environment(\.componentSetupNavigation) private var setupNavigation
    @ViewState private var repo = ""
    @ViewState private var version = ""
    @ViewState private var notices: [ComponentJSON] = []

    private var updateKey: [String] {
        client.installations.filter { $0.text("source") == "github" && $0.text("updatePolicy") != "manual" }
            .map { $0.fieldID + "|" + $0.text("digest") + "|" + $0.text("updatePolicy") }
    }

    private func checkUpdates() async {
        notices = []
        guard !updateKey.isEmpty else { return }
        do {
            let response = try await client.request("updates")
            notices = response.items("updates")
            if response["revision"]?.intValue != revision { await client.refresh(force: true) }
        } catch is CancellationError {
            return
        } catch { self.error = L10n.error(error.localizedDescription) }
    }

    var body: some View {
        Section {
            Label(workspace.isLocalMode ? L10n.text("Runs on this Mac") :
                    L10n.text("Runs on the remote Mac · \(workspace.address)"),
                  systemImage: workspace.isLocalMode ? "desktopcomputer" : "network")
                .textSelection(.enabled)
            SettingsActions {
                Button(L10n.text("Official catalog")) { loadIndex() }.disabled(loading)
                Button(L10n.text("Import ZIP or folder…")) { pick(nil) }
                Link(L10n.text("Marketplace"), destination: AidesSite.page("marketplace")).desktopLink()
                if loading { ProgressView().controlSize(.small) }
            }
            if let index {
                if index.flag("cached") {
                    Text(L10n.text("Offline catalog · Read only")).foregroundStyle(DesktopWarning())
                    Text(L10n.error(index.text("reason"))).foregroundStyle(.secondary)
                    Text(L10n.text("Catalog issued at \(index.text("issuedAt"))")).desktopUIFont(.caption)
                }
                if index.items("entries").isEmpty { Text(L10n.text("No published components yet.")).foregroundStyle(.secondary) }
                ForEach(index.items("entries"), id: \.fieldID) { entry in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(entry.fieldName + " · " + entry.text("version"))
                            Text(entry.text("description")).desktopUIFont(.caption).foregroundStyle(.secondary)
                            if let url = AidesSite.marketplace(entry.fieldID) {
                                Link(L10n.text("View in Marketplace"), destination: url).desktopUIFont(.caption).desktopLink()
                            }
                        }
                        Spacer()
                        Button(L10n.text("Review component…")) {
                            reviewOfficialComponent.wrappedValue = OfficialInstallRequest(id: entry.fieldID)
                        }.disabled(index["cached"] != .bool(false))
                    }
                }
            }
            DisclosureGroup(L10n.text("Install directly from GitHub")) {
                TextField("", text: $repo, prompt: Text("owner/repository")).desktopInput(label: L10n.text("Repository"))
                TextField("", text: $version, prompt: Text(L10n.text("Latest release"))).desktopInput(label: L10n.text("Version"))
                Button(L10n.text("Install")) { install(repo: repo.trimmed, version: version.trimmed) }
                    .disabled(repo.trimmed.isEmpty)
            }
            Text(L10n.text("Installation grants no access. Choose resources and permissions in Area Settings."))
                .desktopUIFont(.caption).foregroundStyle(.secondary)
        } header: {
            DesktopSectionHeader(L10n.text("Install"))
        }
        .preference(key: SettingsDraftKey.self, value: !repo.trimmed.isEmpty || !version.trimmed.isEmpty)
        .sheet(item: $setup) { target in
            ComponentSetupFlow(workspace: workspace, target: target, close: { setup = nil }) { area, page in
                setup = nil
                setupNavigation?.open(area, page)
            }.frame(width: 610, height: 500)
        }
        .task(id: updateKey) { await checkUpdates() }
        if client.installations.isEmpty { Text(L10n.text("No components added")) }
        ForEach(client.installations, id: \.fieldID) { item in
            Section {
                Text(item.sourceLabel + " · " + (item["manifest"]?.text("version") ?? ""))
                    .desktopUIFont(.callout).textSelection(.enabled)
                if let target = ComponentSetupTarget(item, device: workspace.deviceID, reset: workspace.workspaceResetRevision) {
                    Button(L10n.text("Set up in an Area")) { setup = target }
                        .accessibilityIdentifier("setup-installation-" + item.fieldID)
                }
                if item.flag("invalid") { Text(L10n.text("Invalid package. Reinstall it.")).foregroundStyle(DesktopWarning()) }
                if item.text("source") == "github" {
                    if let notice = notices.first(where: { $0.text("installation") == item.fieldID }) {
                        switch notice.text("status") {
                        case "available": Text(L10n.text("Update available · \(notice.text("version"))")).foregroundStyle(palette.link)
                        case "withdrawn": Text(L10n.text("No longer listed. Your existing data is unchanged.")).foregroundStyle(DesktopWarning())
                        case "incompatible": Text(L10n.text("Update the App Server before installing this version.")).foregroundStyle(DesktopWarning())
                        case "blocked": Text(L10n.text("Update paused. Check the repository owner and release integrity.")).foregroundStyle(DesktopWarning())
                        case "unavailable": Text(L10n.text("Could not check for updates.")).foregroundStyle(.secondary)
                        default: EmptyView()
                        }
                    }
                    Picker(L10n.text("Updates"), selection: Binding(get: { item["updatePolicy"]?.stringValue ?? "notify" },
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
                    if item.text("updatePolicy") == "auto" {
                        Text(L10n.text("Only version changes with no active grants can install automatically."))
                            .desktopUIFont(.caption).foregroundStyle(.secondary)
                    }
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
                    Button(item.flag("invalid") ? L10n.text("Repair…") : L10n.text("Update…")) {
                        if item.isOfficial {
                            guard let target = OfficialInstallRequest.installed(item) else {
                                error = L10n.text("Update the App Server before installing this version.")
                                return
                            }
                            reviewOfficialComponent.wrappedValue = target
                        } else if item.text("source") == "github" {
                            let notice = notices.first { $0.text("installation") == item.fieldID && $0.text("status") == "available" }
                            install(repo: item.text("repository"), version: notice?.text("version") ?? "",
                                    digest: notice?["digest"]?.stringValue, target: item)
                        } else { pick(item) }
                    }
                    Spacer()
                    Button(L10n.text("Uninstall…"), role: .destructive) {
                        let areas = item.strings("areas").map { id in
                            let name = workspace.state.areas.first { $0.id.uuidString == id }?.name ?? id
                            return L10n.text("Area") + " · " + name
                        }.sorted()
                        let summary = [item.trustedPackageLabel] + areas + [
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
                DesktopSectionHeader(item.componentCopy.message("component.name") ?? item["manifest"]?.fieldName ?? item.fieldID)
            }
        }
        if !client.connections.isEmpty {
            Section {
                ForEach(client.connections, id: \.fieldID) { connection in
                    HStack {
                        Text(connection.fieldName + " · " + connection.text("origin"))
                        Spacer()
                        Button(L10n.text("Disconnect"), role: .destructive) {
                            confirmation = ComponentConfirmation(title: L10n.text("Disconnect account?"),
                                summary: connection.fieldName + " · " + connection.text("origin"),
                                button: L10n.text("Disconnect"), destructive: true) {
                                try await client.change("disconnect", ["connection": .string(connection.fieldID)], at: revision)
                            }
                        }
                    }
                }
            } header: {
                DesktopSectionHeader(L10n.text("Connected accounts"))
            }
        }
    }

    private func installAndLocate(_ payload: ComponentClient.Payload) async throws {
        let device = workspace.deviceID
        let reset = workspace.workspaceResetRevision
        let receipt = try await client.change("install", payload, at: revision)
        guard device == workspace.deviceID, reset == workspace.workspaceResetRevision else { return }
        // Older servers return no receipt. Leave their verified installation list
        // available for explicit selection instead of guessing from the short ID.
        setup = ComponentSetupTarget.resolve(receipt, in: client.installations, device: device, reset: reset)
    }

    private func loadIndex() {
        loading = true
        Task {
            defer { loading = false }
            index = nil
            do {
                let verified = try await client.request("index")
                guard verified["catalogRevision"]?.intValue != nil, verified["cached"]?.boolValue != nil else {
                    error = L10n.text("Update the App Server before installing this version.")
                    return
                }
                index = verified
                error = nil
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }

    private var hostSummary: String {
        let host = workspace.isLocalMode ? L10n.text("This Mac") : workspace.address
        return host + "\n" + L10n.text("Installation grants no access. Choose resources and permissions in Area Settings.")
    }

    private func install(repo input: String, version: String, digest: String? = nil, target: ComponentJSON? = nil) {
        var repo = input
        if repo.lowercased().hasPrefix("https://github.com/") {
            repo.removeFirst("https://github.com/".count)
            if repo.hasSuffix("/") { repo.removeLast() }
            if repo.hasSuffix(".git") { repo.removeLast(4) }
        }
        if target == nil, let candidate = OfficialInstallRequest.repository(repo, version: version) {
            reviewOfficialComponent.wrappedValue = candidate
            return
        }
        var body: ComponentClient.Payload = ["repository": .string(repo)]
        if !version.isEmpty { body["version"] = .string(version) }
        if let digest { body["expectedDigest"] = .string(digest) }
        body["installation"] = target?["id"]
        confirmation = ComponentConfirmation(title: L10n.text("Install component?"),
            summary: [repo, version, digest, target?.trustedPackageLabel, hostSummary,
                      target == nil ? nil : L10n.text("Updating pauses affected bindings until you review them.")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"),
            button: L10n.text("Install")) {
            try await installAndLocate(body)
            if target == nil, self.repo.trimmed == input, self.version.trimmed == version {
                self.repo = ""
                self.version = ""
            }
        }
    }

    private func pick(_ target: ComponentJSON?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = workspace.isLocalMode
        panel.allowedContentTypes = [.zip]
        panel.resolvesAliases = false
        panel.begin { result in
            guard result == .OK, let url = panel.url else { return }
            Task {
                do {
                    let summary = url.lastPathComponent + "\n" + (target?.trustedPackageLabel ?? L10n.text("New installation")) + "\n" + hostSummary
                    if url.hasDirectoryPath {
                        let batch = try await Task.detached { try LocalImport(at: url) }.value
                        confirmation = ComponentConfirmation(title: L10n.text("Import selected folder?"),
                            summary: summary + "\n" + batch.summary, button: L10n.text("Import")) {
                            let workspace = try await workspace.componentHandoff()
                            let token = UUID()
                            try batch.stage(in: workspace, id: token)
                            var body: ComponentClient.Payload = ["token": .string(token.uuidString)]
                            body["installation"] = target?["id"]
                            try await installAndLocate(body)
                        }
                    } else {
                        let bytes = try LocalImport.read(url, limit: 5_242_880)
                        confirmation = ComponentConfirmation(title: L10n.text("Send ZIP to the App Server?"),
                            summary: summary + "\nSHA-256 · " + LocalImport.digest(bytes), button: L10n.text("Install")) {
                            var body: ComponentClient.Payload = ["zip": .string(bytes.base64EncodedString())]
                            body["installation"] = target?["id"]
                            try await installAndLocate(body)
                        }
                    }
                } catch { self.error = L10n.error(error.localizedDescription) }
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
        [fieldName, ComponentImpact.labels(strings("effects")).joined(separator: ", "), self["execution"]?.text("url") ?? ""]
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
