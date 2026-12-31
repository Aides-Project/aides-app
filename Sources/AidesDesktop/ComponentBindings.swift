import AidesCore
import AppKit
import SwiftUI

/// A feature filter may temporarily remove a source from the SwiftUI tree.
/// The settings page retains its draft, including the in-flight create flag.
struct ComponentEntryDraft {
    var collection = AreaCollectionDraft()
    var creating = false
    var dataset: String?
    var schemaID = ""
    var expanded = false
    var dirty: Bool { !collection.name.isEmpty || !schemaID.isEmpty }
}

struct ComponentEntrySettings: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let entry: ComponentJSON
    let kind: String
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    let edit: (ComponentJSON?) -> Void
    var services = ComponentCapabilityServices()
    var pending: [ComponentJSON]?
    var storedDraft: Binding<ComponentEntryDraft>? = nil
    var inline = false
    private struct AccountRequest: Identifiable {
        let id = UUID()
        let revision: Int
    }
    @ViewState private var creatingAccount: AccountRequest?
    @ViewState private var connected: UUID?
    @Environment(\.accountNavigation) private var accounts
    @ViewState private var localDraft = ComponentEntryDraft()
    @FocusState private var editingCollection: Bool
    private var draftBinding: Binding<ComponentEntryDraft> { storedDraft ?? $localDraft }
    private var draft: ComponentEntryDraft {
        get { draftBinding.wrappedValue }
        nonmutating set { draftBinding.wrappedValue = newValue }
    }

    private var bound: [ComponentJSON] {
        client.bindings.filter { $0.text("installation") == item.fieldID &&
            $0.text("kind") == kind && $0.text("entry") == entry.fieldID }
    }
    private var connector: ComponentJSON? { kind == "connector" ? item["connectors"]?[entry.fieldID] : nil }
    var disclosureTitle: String? {
        let manages = client.canUseComponents(for: item) && client.project == nil && !item.isRetiredInstallation
        if kind == "connector" && (manages || !bound.isEmpty) { return ccText("Sources", "来源") }
        let previewOnly = VercelBinding.previewOnly(item, kind: kind)
        if !bound.isEmpty || draft.dirty || draft.creating || (manages && !previewOnly && hasDependency) {
            return ccText("Setup", "配置")
        }
        if !entry.text("description").isEmpty || previewOnly || manages { return ccText("Details", "详情") }
        return nil
    }

    private var documents: Bool {
        connector?.flag("supportsDocuments") == true ||
            connector?.items("resources").contains { $0.text("type") == "documents" } == true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !inline {
                Text(verbatim: kind == "connector" ? item.sourceTitle(entry) : item.displayName(kind, entry))
                    .desktopUIFont(.body).fixedSize(horizontal: false, vertical: true)
            }
            if !entry.text("description").isEmpty {
                ComponentSettingText(item.componentCopy.message(kind + "." + entry.fieldID + ".description")
                                     ?? entry.text("description"), .detail)
            }
            if inline, kind == "skill", bound.contains(where: { $0.flag("enabled") }) {
                ComponentSettingText(L10n.text("Type / in a new chat in this Area to choose a skill."), .detail)
            }
            if VercelBinding.previewOnly(item, kind: kind) {
                Text(VercelAccess.purpose).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(bound, id: \.fieldID) { binding in
                bindingRow(binding)
                if documents && client.canUseComponents(for: item) && client.project == nil && binding["slots"] == nil {
                    copies(binding)
                }
            }
            if client.canUseComponents(for: item) && client.project == nil && !item.isRetiredInstallation {
                if kind == "connector" {
                    sourceActions
                } else if !VercelBinding.previewOnly(item, kind: kind) && (bound.isEmpty || kind != "skill") {
                    if hasDependency { advanced }
                    else if bound.isEmpty {
                        Text(ccText("Set up the required source first.", "请先设置所需来源。"))
                            .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    }
                }
            }
        }
        .buttonStyle(.desktopFlat)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("component-entry-" + item.fieldID + "-" + kind + "-" + entry.fieldID)
        .preference(key: SettingsDraftKey.self, value: draft.dirty)
        .preference(key: SettingsBusyKey.self, value: draft.creating)
        .sheet(item: $creatingAccount) { request in
            ComponentAccountEditor(workspace: workspace, client: client, revision: request.revision, item: item, entry: entry,
                                   connected: { if creatingAccount?.id == request.id { connected = $0 } })
                .componentSettingsStyle()
        }
    }

    private var hasDependency: Bool {
        guard entry.strings("requires").contains(where: { $0.hasPrefix("connector:") }),
              client.catalog != nil, let area = client.area else { return true }
        let draft = BindingDraft(area: area, installation: item.fieldID, kind: kind, entry: entry)
        return draft.candidates(for: entry, in: client.bindings).contains { client.accountIssue(for: $0) == nil }
    }

    @ViewBuilder private var sourceActions: some View {
        let id = entry.fieldID
        let online = workspace.componentAccountChannel != nil
        let actions = ComponentSourceActions(item: item, entry: id, client: client,
                                            canConnect: online && services.canConnect(entry: id))
        if !actions.connections.isEmpty {
            ForEach(actions.connections.filter { row in
                !bound.contains { $0["connection"] == row["id"] }
            }, id: \.fieldID) { row in
                unlinkedAccount(row, actions: actions)
            }
        }
        if actions.connect {
            if let limit = services.limit(entry: id) {
                Text(verbatim: limit).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(L10n.text("Connect account…")) {
                guard client.revision == revision, workspace.componentAccountChannel != nil,
                      services.canConnect(entry: id) else { return }
                creatingAccount = AccountRequest(revision: revision)
            }
            .accessibilityIdentifier("component-connect-" + item.fieldID + "-" + id)
        } else if actions.needsVerification {
            Text(ccText("Could not verify account access. Reload before choosing a source.",
                        "无法核实账户权限，请重新载入后再选择来源。"))
                .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
        } else if connector == nil {
            Text(L10n.text("Unavailable")).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        } else if !actions.addSource && actions.connections.isEmpty && bound.isEmpty {
            let notice = online ? services.limit(entry: id) ?? L10n.text("Checking account options…") :
                L10n.text("Reconnect in Settings → Server to manage components.")
            Text(verbatim: notice).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
        if actions.addSource {
            advanced
        }
    }

    private func unlinkedAccount(_ row: ComponentJSON, actions: ComponentSourceActions) -> some View {
        let status = client.accountStatus(row.fieldID)
        let selectable = actions.selectable.contains(row.fieldID)
        let label: String
        if status != .active { label = status.label(issue: client.credentialIssue(row.fieldID)) }
        else if !selectable { label = ccText("This account lacks the required access.", "此账户缺少所需权限。") }
        else { label = ccText("Connected, not yet in use in this Area", "账户已连接，此领域尚未使用") }
        return VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: client.sourceAccountTitle(row, in: actions.connections))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: label)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
            if let connection = UUID(uuidString: row.fieldID), connected == connection || !selectable,
               let accounts, let workspaceID = workspace.currentWorkspaceID {
                Button(L10n.text("Manage connection…")) {
                    guard workspace.currentWorkspaceID == workspaceID, workspace.isConnected,
                          !workspace.hasPendingTransition, client.revision == revision,
                          ComponentSettingsEntry.connection(connection, in: client.connections, installation: item.fieldID,
                                                            entry: entry.fieldID) == row else { return }
                    accounts.open(workspaceID, connection)
                }
                .disabled(!workspace.isConnected || workspace.hasPendingTransition)
                .accessibilityIdentifier("component-connected-" + connection.uuidString)
            } else if !selectable {
                Text(ccText("Review this connection in Settings → Accounts.", "请在「设置」的「账户」中检查此连接。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
        }
    }

    private func bindingRow(_ binding: ComponentJSON) -> some View {
        let source = client.bindingSource(binding, workspace: workspace)
        let nickname = binding["widgetLayout"]?.text("name").trimmed ?? ""
        let title = nickname.isEmpty ? client.entryTitle(binding) : nickname
        let status = CenterAreaStatus.bindingStatus(binding, package: item, client: client, pending: pending)
        let sameName = bound.filter { row in
            let name = row["widgetLayout"]?.text("name").trimmed ?? ""
            return (name.isEmpty ? client.entryTitle(row) : name) == title
        }
        let sameSource = sameName.count > 1 ? sameName.filter { client.bindingSource($0, workspace: workspace) == source } : []
        let displayTitle = AreaCollection.distinct(title, id: binding.fieldID, matches: sameSource)
        return VStack(alignment: .leading, spacing: 6) {
            let header = kind == "connector" ? item.sourceTitle(entry) : item.displayName(kind, entry)
            if displayTitle != header || bound.count > 1 {
                Text(verbatim: displayTitle).fixedSize(horizontal: false, vertical: true)
            }
            if status == .account, let issue = client.accountIssue(for: binding) {
                AccountAccessNotice(workspace: workspace, issue: issue)
            } else {
                Label(status.label, systemImage: status == .available ? "checkmark.circle" : "exclamationmark.circle")
                    .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                if !source.isEmpty && source != title {
                    Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if let connector {
                let enabled = Set(binding.strings("operations"))
                let operations = connector.items("operations").filter { enabled.contains($0.fieldID) }
                if !operations.isEmpty {
                    DisclosureGroup(L10n.text("Allowed operations")) {
                        ForEach(operations, id: \.fieldID) { op in
                            ComponentSettingText(op.permissionLabel, .detail)
                        }
                    }
                    .componentSecondaryDisclosure()
                }
            }
            if client.project == nil && client.canUseComponents(for: item) {
                SettingsActions {
                    if !item.isRetiredInstallation {
                        Button(L10n.text("Edit…")) { edit(binding) }
                            .accessibilityIdentifier("edit-binding-" + binding.fieldID)
                    } else if let shutdown = RetiredBindingShutdown(client: client, item: item, binding: binding, revision: revision) {
                        Button(ccText("Turn off…", "关闭…"), role: .destructive) {
                            let area = workspace.state.areas.first { $0.id == client.area }?.name ?? ""
                            let warning = ComponentActivationReceiptImpact.notice(binding: binding, item: item, client: client, pending: pending)
                            let summary = [area, item.trustedPackageLabel, client.entryTitle(binding, localized: false), source,
                                           binding.fieldID, warning ?? "", L10n.text("Your data stays in the workspace."),
                                           ccText("If you turn off this configuration, you can’t turn it back on.",
                                                  "关闭后，无法重新启用此配置。")]
                            confirmation = ComponentConfirmation(title: ccText("Turn off this configuration?", "关闭此配置？"),
                                summary: summary.filter { !$0.isEmpty }.joined(separator: "\n"),
                                button: ccText("Turn off", "关闭"), destructive: true) {
                                try await shutdown.perform()
                            }
                        }
                        .accessibilityIdentifier("turn-off-binding-" + binding.fieldID)
                    }
                    if RSSBinding.matches(connector), RSSBinding.source(binding) != nil {
                        RSSUnsubscribe(client: client, connector: binding, error: $error)
                    } else {
                        Button(ccText("Remove setup…", "移除此配置…"), role: .destructive) {
                            let area = workspace.state.areas.first { $0.id == client.area }?.name ?? ""
                            let warning = ComponentActivationReceiptImpact.notice(binding: binding, item: item, client: client, pending: pending)
                            let summary = [area, item.trustedPackageLabel, client.entryTitle(binding, localized: false), source,
                                           binding.fieldID, ccText("Only this setup will be removed. Features that depend on it may stop working.",
                                                                   "只移除此配置。依赖它的功能可能停止工作。"),
                                           warning ?? "", L10n.text("Your data stays in the workspace."),
                                           item.isRetiredInstallation ? ccText("If you remove this configuration, you can’t link it again.",
                                                                               "移除后，无法重新绑定此配置。") : ""]
                            confirmation = ComponentConfirmation(title: ccText("Remove this setup?", "移除此配置？"),
                                summary: summary.filter { !$0.isEmpty }.joined(separator: "\n"),
                                button: L10n.text("Remove"), destructive: true) {
                                try await client.change("remove", ["binding": .string(binding.fieldID)], at: revision)
                            }
                        }
                    }
                }
            }
        }.padding(.vertical, 3)
    }

    @ViewBuilder private var advanced: some View {
        let label = kind == "connector" ? (bound.isEmpty ? ccText("Choose source…", "选择来源…") :
            L10n.text("Add another source…")) : L10n.text("Add…")
        Button(label) { edit(nil) }
            .accessibilityIdentifier("add-binding-" + item.fieldID + "-" + kind + "-" + entry.fieldID)
        if let schemas = connector?.items("datasets"), !schemas.isEmpty {
            if draft.collection.isEditing {
                newCollection(schemas).disabled(draft.creating)
            } else {
                if let newDatasetID = draft.dataset, let saved = client.datasets.first(where: { $0.fieldID == newDatasetID }) {
                    Text(verbatim: ccText("Created “\(saved.fieldName)” in Area data.", "已在领域数据中新建“\(saved.fieldName)”。"))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                }
                Button(ccText("New collection", "新建集合")) {
                    draft.dataset = nil
                    draft.collection.begin()
                    editingCollection = true
                }
            }
        }
    }

    private func newCollection(_ schemas: [ComponentJSON]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !workspace.isLocalMode {
                SettingsDetail(L10n.text("Workspace host"), value: workspace.deviceLabel(workspace.files.board.host, includeHost: false))
            }
            if schemas.count > 1 {
                DesktopPicker(L10n.text("Data structure"), selection: draftBinding.schemaID,
                    options: [DesktopOption("", L10n.text("None"))] + schemas.map {
                        DesktopOption($0.fieldID, ComponentConfiguration.choiceLabel($0, in: schemas))
                    }, placeholder: L10n.text("Unavailable"))
            }
            TextField(L10n.text("Collection name"), text: draftBinding.collection.name)
                .desktopInput(.name).focused($editingCollection)
                .onSubmit(createDataset)
            if draft.collection.tooLong {
                Text(L10n.text("Use up to 120 characters.")).foregroundStyle(DesktopWarning())
            }
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel")) {
                    draft.collection.cancel()
                    draft.schemaID = ""
                }
                Button(L10n.text("Create"), action: createDataset)
                    .buttonStyle(.desktopFlatProminent)
                    .disabled(draft.collection.title == nil || (schemas.count > 1 && draft.schemaID.isEmpty))
            }
        }
    }

    @ViewBuilder private func copies(_ binding: ComponentJSON) -> some View {
        Button(L10n.text("Import library folder…")) { importCopies(binding) }
            .disabled(!binding.flag("enabled") || !client.areaEnabled)
        ForEach(client.documents.filter { $0.text("binding") == binding.fieldID }, id: \.fieldID) { doc in
            Text(verbatim: doc.fieldName).fixedSize(horizontal: false, vertical: true)
            Button(L10n.text("Remove copy"), role: .destructive) {
                guard let id = UUID(uuidString: doc.fieldID) else { return }
                confirmation = ComponentConfirmation(title: L10n.text("Remove copy?"),
                    summary: [doc.fieldName, ccText("This removes the workspace copy. The original file stays in place.",
                                                  "只移除工作区内的副本，原文件不受影响。")].joined(separator: "\n"), button: L10n.text("Remove"), destructive: true) {
                    try await libraryEdit(.deleteDocument(id))
                }
            }
        }
    }

    private func createDataset() {
        guard let area = client.area, !draft.creating, !client.busy, client.revision == revision,
              client.canUseComponents(for: item), let title = draft.collection.title,
              let schemas = connector?.items("datasets"),
              let schema = schemas.count == 1 ? schemas.first : schemas.first(where: { $0.fieldID == draft.schemaID })
        else { return }
        draft.creating = true
        let session = ChatSession(workspace)
        Task {
            defer { draft.creating = false }
            do {
                let result = try await client.change("createDataset", [
                    "area": .string(area.uuidString), "name": .string(title), "schema": .string(schema.fieldID),
                    "installation": .string(item.fieldID), "entry": .string(entry.fieldID)
                ], at: revision)
                guard session == ChatSession(workspace) else { return }
                draft.dataset = result["dataset"]?.stringValue
                draft.collection.created(title)
                draft.schemaID = ""
            } catch {
                if session == ChatSession(workspace) { self.error = L10n.error(error.localizedDescription) }
            }
        }
    }

    private func libraryEdit(_ change: ComponentChange) async throws {
        try await workspace.editDocuments(change, client: client, revision: revision)
    }

    private func importCopies(_ binding: ComponentJSON) {
        workspace.chooseDocumentCopies(client: client, target: binding, library: true, revision: revision,
            existing: client.documents.filter { $0.text("binding") == binding.fieldID },
            confirmation: $confirmation, error: $error)
    }
}

/// Closing a retired grant does not go through a writable editor. Pin the
/// exact projection shown in the confirmation, including a configured grant
/// which is temporarily unavailable (its effective enabled flag can be false).
@MainActor
struct RetiredBindingShutdown {
    private let client: ComponentClient
    private let item: ComponentJSON
    private let binding: ComponentJSON
    private let revision: Int
    private let epoch: UUID

    init?(client: ComponentClient, item: ComponentJSON, binding: ComponentJSON, revision: Int) {
        self.client = client
        self.item = item
        self.binding = binding
        self.revision = revision
        self.epoch = client.epoch
        guard current else { return nil }
    }

    private var current: Bool {
        guard client.epoch == epoch, client.revision == revision, client.project == nil,
              item.isRetiredInstallation, item.canJoinArea, UUID(uuidString: item.text("generation")) != nil,
              let package = CenterAreaStatus.current(item, in: client),
              package.canJoinArea, client.isMember(package), client.canUseComponents(for: package),
              binding["installation"] == item["id"], UUID(uuidString: binding.fieldID) != nil,
              binding["version"]?.intValue != nil, (binding["configuredEnabled"] ?? binding["enabled"]) == .bool(true),
              let kind = EntryKind(rawValue: binding.text("kind")),
              package["manifest"]?.items(kind.rawValue + "s").contains(where: { $0["id"] == binding["entry"] }) == true
        else { return false }
        return client.bindings.filter { $0.fieldID == binding.fieldID } == [binding]
    }

    func perform() async throws {
        guard current else { throw ServerError.response(status: 409, message: "Reload before saving.") }
        // A pre-retirement host treats bind as replacement. Carry over the
        // existing settings, never a resource ticket or an editor's changes.
        let keys: Set<String> = ["id", "version", "area", "installation", "kind", "entry", "manual", "eligible",
                                 "projects", "name", "operations", "connection", "resources", "dataset",
                                 "configuration", "connector", "size", "order", "expires", "timeZone", "slots"]
        var fields = (binding.objectValue ?? [:]).filter { keys.contains($0.key) }
        fields["enabled"] = .bool(false)
        try await client.change("bind", ["binding": .object(fields)], at: revision)
    }
}

struct BindingDraft: Identifiable {
    let id = UUID()
    var confirmedHomeLights: HomeLightReview?
    var value: ComponentJSON {
        didSet {
            value = ComponentDataPurposeSelection.restrictAfterChange(from: oldValue, to: value)
            if confirmedHomeLights?.matches(value) == false { confirmedHomeLights = nil }
        }
    }
    var sourceDefaults: AdditionalSourceDefaults?
    var vercelTarget: VercelTarget?
    var ecosystemFile: EcosystemPickedFile?
    var appleTarget: UUID?
    var appleTicket: AppleSourceTicket?
    init(existing: ComponentJSON) {
        value = existing.updating("widgetLayout", nil).updating("presentationTitleZH", nil)
            .updating("enabled", existing["configuredEnabled"] ?? existing["enabled"])
            .updating("configuredEnabled", nil)
            .updating("appleCloud", nil).updating("availableOperations",nil).updating("homeLightReview", nil)
        appleTarget = existing["apple"]?["device"]?.stringValue.flatMap(UUID.init(uuidString:))
    }
    init(area: UUID, installation: String, kind: String, entry: ComponentJSON) {
        value = .object(["area": .string(area.uuidString), "kind": .string(kind), "entry": .string(entry.fieldID),
            "installation": .string(installation), "enabled": .bool(true), "name": .string(entry.fieldName),
            "manual": .bool(kind == "skill"), "eligible": .bool(false), "projects": .array([]),
            "operations": .array([]), "resources": .array([]), "configuration": .object([:])])
    }

    /// Turning off an existing binding may leave a stale reference in place.
    /// A new or edited configuration still has to pass validation when disabled.
    @MainActor
    func canSaveConfiguration(_ schema: ComponentJSON, original: Self?, references: [String: [ComponentJSON]]) -> Bool {
        if !value.flag("enabled"), let original, id == original.id, value["id"] != nil,
           value["id"] == original.value["id"], value["configuration"] == original.value["configuration"] {
            return true
        }
        let settings = value["configuration"] ?? .object([:])
        return ComponentConfiguration.validFields(schema: schema, value: settings)
            && ComponentConfiguration.validReferences(schema: schema, value: settings, references: references)
    }

    /// Esc cancels one draft edit, including its dependent resets. Never carry
    /// choices between editor sessions or overwrite other changes arriving mid-edit.
    @discardableResult
    mutating func revertResourceEdit(to original: BindingDraft) -> Bool {
        guard id == original.id else { return false }
        let dependent = ["resources", "operations", "eligible", "dataPurposes", "resourcePurposes"]
        let remaining = dependent.reduce(value) { $0.updating($1, original.value[$1]) }
        guard remaining == original.value else { return false }
        var restored = original
        restored.confirmedHomeLights = nil
        restored.appleTarget = appleTarget
        restored.appleTicket = appleTicket
        restored.ecosystemFile = ecosystemFile
        self = restored
        return true
    }

    /// Some source choices are staged before a host-issued reference exists.
    /// They must protect departure without being treated as saveable grants.
    func hasUnsavedAccess(from initial: BindingDraft?, files: ComponentFileChoices, remote: Bool) -> Bool {
        if confirmedHomeLights != nil { return true }
        if vercelTarget != nil || appleTicket != nil || ecosystemFile != nil || files.changed { return true }
        if remote && (!files.metricSheet.isEmpty || !files.metricCell.isEmpty || files.actions != ["list"]) { return true }
        guard let initial else { return false }
        return value != initial.value || appleTarget != initial.appleTarget
    }

    func candidates(for entry: ComponentJSON, in bindings: [ComponentJSON]) -> [ComponentJSON] {
        let requirements = entry.strings("requires").filter { $0.hasPrefix("connector:") }
        let accepted = requirements.isEmpty ? entry.strings("optionalRequires") : requirements
        let isPage = ["view", "widget"].contains(value.text("kind"))
        return bindings.filter { row in
            row.text("kind") == "connector" && row.flag("enabled") && row.text("area") == value.text("area") &&
            row.text("installation") == value.text("installation") &&
            (!isPage || row.items("projects").isEmpty) && accepted.contains("connector:" + row.text("entry"))
        }
    }
}

/// Source selection keeps the native editor and all of its service checks.
/// A setup review goes back to the host before the user can commit it.
struct ComponentSourceReview {
    let requested: Set<String>
    let preview: @MainActor (ComponentJSON, ComponentFileChoices, URL?) async throws -> ComponentConfirmation
    let cancel: @MainActor () -> Void
}

struct ComponentBindingEditor: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    let item: ComponentJSON
    let entry: ComponentJSON
    @ViewState var draft: BindingDraft
    var activation: ComponentSourceReview? = nil
    var pending: [ComponentJSON]?
    var close: (() -> Void)? = nil
    @ViewState private var saving = false
    @ViewState private var touchedConfiguration = false
    @ViewState private var sourceReview: ComponentConfirmation?
    @ViewState private var impactReview: ImpactReview?

    private struct ImpactReview {
        let summary: String
        let value: ComponentJSON
        let epoch: UUID
        let connection: Int
        let activity: UUID
        let lights: HomeLightReview?
    }
    @ViewState private var reviewingSource = false
    @ViewState private var switchedOff = Set<String>()
    @ViewState private var mastodonChoice: MastodonResourceChoice?
    private var mastodonResource: String? {
        mastodonChoice?.current(client:client,selected:selectedAccount)
    }
    @ViewState private var original: BindingDraft?
    @ViewState private var pickingSource = false
    @ViewState private var confirmDiscard = false

    private var savingOrChecking: Bool { client.busy || saving || verifyingDrive || reviewingSource || choosingFolder != nil }
    private var hostRestricted: Bool {
        guard let current = client.installations.first(where: { $0.fieldID == item.fieldID }) else { return false }
        return !client.canUseComponents(for: current)
    }
    private var scopeChanged: Bool { client.revision != revision || hostRestricted }
    private var schema: ComponentJSON? {
        guard activation == nil else { return nil }
        return ComponentSettingsEntry.configuration(item, kind: kind, entry: entry.fieldID)
    }
    private var invalidConfiguration: Bool {
        guard let schema else { return false }
        return !draft.canSaveConfiguration(schema, original: original, references: references)
    }

    private func leave() {
        if let close { close() } else { dismiss() }
    }

    private var exitBlocked: Bool {
        savingOrChecking || sourceReview != nil || impactReview != nil || choosingDrive || pickingSource || confirmDiscard
    }

    private func cancel() {
        guard !exitBlocked,
              (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
        if hasEdits { confirmDiscard = true } else { leave() }
    }

    private var hasEdits: Bool {
        directorySelected || draft.hasUnsavedAccess(from: original, files: fileChoices, remote: !workspace.isLocalMode)
    }
    @ViewState private var choosingFolder: Task<Void, Never>?
    @ViewState private var panelOwner = WorkspacePresentation()
    @ViewState private var directory: URL?
    @ViewState private var remoteDirectory: ReadyResource?
    private var directorySelected: Bool { directory != nil || remoteDirectory != nil }
    private var fileBinding: ComponentJSON {
        // Never trim or drop a row after reviewing the exact room inventory.
        if kind == "connector", entry.fieldID == "homeassistant" { return draft.value }
        var resources = draft.value.strings("resources").map(\.trimmed).filter { !$0.isEmpty }
        if storage == nil && serviceResources == nil && offersFilePicker && resources.isEmpty {
            resources = [connector?.items("resources").first?.fieldID ?? "files"]
        }
        return draft.value.updating("resources",.array(resources.map(ComponentJSON.string)))
    }
    private var scopedResources: [ReadyResource] {
        Array(fileChoices.remote.values) + [remoteDirectory].compactMap { $0 }
    }
    private var staleScope: Bool {
        if let remoteDirectory, (remoteDirectory.requester != workspace.deviceID ||
            remoteDirectory.scope.target != workspace.files.board.host ||
            remoteDirectory.scope != ResourceScope(target:remoteDirectory.scope.target,binding:draft.value)) { return true }
        return !fileChoices.remote.isEmpty && (try? fileChoices.applyRemote(to:fileBinding,
            host:workspace.files.board.host,device:workspace.deviceID)) == nil
    }
    @ViewState private var fileChoices = ComponentFileChoices()
    @ViewState private var gitHubDirectory: GitHubRepositoryDirectory?
    @ViewState private var driveSelection: GoogleDriveSelection?
    @ViewState private var choosingDrive = false
    @ViewState private var nextcloudReadOnly = false
    @ViewState private var verifyingDrive = false
    private var driveScope: GoogleDriveChoiceScope? {
        guard storage == .googledrive, workspace.componentAccountChannel != nil else { return nil }
        return GoogleDriveChoiceScope(client:client,binding:draft.value,revision:revision)
    }
    private var checkedDriveItem: GoogleDriveSelection? {
        guard let driveSelection, driveSelection.matches(driveScope,binding:draft.value) else { return nil }
        return driveSelection
    }
    private var officeOutput: Bool {
        GoogleOfficeFile(rawValue:entry.fieldID)?.agent == false && kind == "connector"
    }
    private var officeFolderChosen: Bool {
        if fileChoices.roles.contains("output") { return true }
        guard !fileChoices.removed.contains("output"), let prior = draft.value["fileSelections"]?["output"],
              prior.strings("actions") == ["create"], let file = draft.ecosystemFile else { return false }
        return prior.text("resource") == file.id
    }
    private var storageRoles: Set<String>? {
        if serviceResources?.entry == "nextcloud" {
            return NextcloudFileAccess.roles(selectedAccount, root: draft.value.strings("resources").first)
        }
        if officeOutput {
            return draft.ecosystemFile?.operations.contains("export") == true ? ["output"] : []
        }
        if let serviceResources, serviceResources.uploadSource {
            if serviceResources.profile == "immich" {
                return ImmichSelection.fileRoles(draft.value,allowed:serviceResources.permitted(selectedAccount))
            }
            return ServiceUploadSelection.resource(draft.value) != nil &&
                ServiceUploadSelection.transfer.isSubset(of:serviceResources.permitted(selectedAccount)) ? ["source"] : []
        }
        if TranslationSession.recognizes(connector) { return ["source","output"] }
        if serviceResources?.entry == "canva" { return ["output"] }
        if storage == .googledrive { return checkedDriveItem?.roles(selectedAccount) ?? [] }
        return storage.map { $0.acceptsResources(draft.value.strings("resources")) ? $0.fileRoles(selectedAccount) : [] }
    }
    private var metricOnly: Bool { ComponentCellMetric.resource(in: connector) != nil }
    private var logs: Bool { kind == "connector" && ComponentLogAccess.declared(in: connector) }
    private var systemAccess: Bool { kind == "connector" && SystemSelection.operation(in: connector) != nil }
    private var gitAccess: Bool { kind == "connector" && GitPermission.repository(connector) }
    private var gitOnly: Bool {
        if gitAccess { return true }
        let required = entry.strings("requires").filter { $0.hasPrefix("connector:") }
        return kind == "skill" && !required.isEmpty && required.allSatisfy {
            GitPermission.repository(item["connectors"]?[String($0.dropFirst("connector:".count))])
        }
    }
    private var invalidSystemAccess: Bool {
        systemAccess && !draft.canSaveSystem(profiles: workspace.systemMonitorProfiles)
    }
    private var requiresDirectory: Bool {
        connector?.items("operations").contains {
            ["files", "cli", "mcp"].contains($0["execution"]?.text("adapter") ?? "") ||
                ($0["execution"]?["adapter"] == .string("host") && $0["execution"]?["capability"] == .string("command"))
        } == true
    }
    private var offersFilePicker: Bool {
        connector?.items("operations").contains { op in
            op["execution"]?.text("adapter") == "host" &&
                ["file", "format"].contains(op["execution"]?.text("capability") ?? "")
        } == true
    }
    @ViewState private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var kind: String { draft.value.text("kind") }
    private var connector: ComponentJSON? { kind == "connector" ? item["connectors"]?[entry.fieldID] : nil }
    private var standard: StandardOAuthBinding? {
        guard kind == "connector" else { return nil }
        return StandardOAuthBinding(connector:connector,entry:entry.fieldID,installation:item.fieldID)
    }
    private var cloudflare: Bool { kind == "connector" && entry.fieldID == CloudflareConnection.entry }
    private var mail: ComponentMailProfile? {
        guard kind == "connector" else { return nil }
        return ComponentMailProfile.connector(entry:entry.fieldID,choices:ComponentAccountDraft.declarations(connector))
    }
    private var serviceResources: ServiceResourceSelection? {
        guard kind == "connector", storage == nil else { return nil }
        return ServiceResourceSelection(connector:connector,entry:entry.fieldID,installation:item.fieldID)
    }
    private var homeLights: HomeLightReview? {
        guard kind == "connector", entry.fieldID == "homeassistant" else { return nil }
        return HomeLightReview(binding: draft.value, service: serviceResources, account: selectedAccount,
                               version: client.catalog?["homeLightTargetVersion"], activation: activation != nil,
                               epoch: client.epoch, connectionRevision: workspace.connectionRevision)
    }
    private var gmailAgent: Bool { kind == "connector" && entry.fieldID == GmailAgentPermissions.entry }
    private var gmailView: Bool { kind == "connector" && entry.fieldID == MailConsent.gmail.rawValue }
    private var gmail: Bool { gmailView || gmailAgent }
    private var gmailSkill: Bool {
        kind == "skill" && MailConsent.localSkill(entry,connector:dependencies.first { $0["id"] == draft.value["connector"] })
    }
    private var driveAgent: Bool { kind == "connector" && entry.fieldID == GoogleDrivePurpose.agent.rawValue }
    private var allowsCloud: Bool {
        if driveAgent || gmail { return false }
        if let connector, let choice = ComponentDataPurposeSelection(connector:connector, draft:draft.value),
           !choice.selected.contains(.cloudModel) || !choice.available.contains(.cloudModel) { return false }
        return storage?.allowsCloud(selectedAccount) != false
    }
    private var oauthMail: MailOAuthProvider? {
        guard kind == "connector" else { return nil }
        return MailOAuthProvider.connector(entry:entry.fieldID, choices:ComponentAccountDraft.declarations(connector))
    }
    private var storage: ComponentStorageProfile? {
        guard kind == "connector" else { return nil }
        return ComponentStorageProfile.binding(entry:entry.fieldID,choices:ComponentAccountDraft.declarations(connector))
    }
    private var notion: Bool {
        kind == "connector" && NotionConnection.matches(entry: entry.fieldID, choices: ComponentAccountDraft.declarations(connector))
    }
    private var vercel: Bool { kind == "connector" && entry.fieldID == VercelAccess.entry }
    private var vercelRequest: VercelBinding.Request? {
        guard vercel || (kind == "view" && item["manifest"]?.fieldID == VercelAccess.entry) else { return nil }
        return .init(epoch:client.epoch,channel:workspace.componentAccountChannel)
    }
    @ViewState private var vercelGrant: VercelBinding?
    @ViewState private var vercelIssue: String?
    private var gitHub: Bool {
        kind == "connector" && GitHubSignIn.matches(item,entry:entry.fieldID)
    }
    private var gitHubApp: Bool { gitHub && selectedAccount?.text("method") == "oauth" }
    private var accounts: [ComponentJSON] {
        let available: [ComponentJSON]
        if connector?.items("connections").isEmpty == false {
            let scope = ComponentSourceActions(item: item, entry: entry.fieldID, client: client, canConnect: false)
            available = scope.connections.filter { client.accountStatus($0.fieldID) == .active }
        } else {
            available = client.availableAccounts
        }
        if vercel { return available.filter { vercelGrant?.accepts($0) == true } }
        if gitHub {
            return available.filter {
                GitHubRepositoryDirectory.account($0,installation:item.fieldID) && ($0["method"] == nil || item.isOfficial)
            }
        }
        if let standard { return available.filter(standard.accepts) }
        if let serviceResources { return available.filter(serviceResources.accepts) }
        if cloudflare {
            return available.filter {
                CloudflareConnection.account($0,installation:item.fieldID,official:item.isOfficial)
            }
        }
        if notion {
            return available.filter { $0["installation"] == item["id"] && NotionConnection.matches($0) }
        }
        if driveAgent {
            return available.filter { GoogleDrivePurpose.matchesAgent($0,installation:item.fieldID) }
        }
        if gmail {
            let route: MailConsent = gmailAgent ? .gmailagent : .gmail
            guard item.isOfficial, item["manifest"]?.fieldID == "email",
                  route.matches(ComponentAccountDraft.declarations(connector)) else { return [] }
            return available.filter {
                $0.text("installation") == item.fieldID && route.matches($0) && route.valid($0.strings("scopes"))
            }
        }
        if let storage { return storage.accounts(in:available,installation:item.fieldID) }
        if let mail { return mail.accounts(in:available,installation:item.fieldID) }
        return available.filter { $0.text("installation") == item.fieldID && $0.text("entry") == entry.fieldID && (oauthMail?.matches($0) ?? true) }
    }
    private var selectedAccount: ComponentJSON? {
        accounts.first { $0.fieldID == draft.value.text("connection") }
    }
    private var permitted: Set<String>? {
        if vercel { return vercelGrant?.permitted(draft.value,account:selectedAccount) ?? [] }
        if gitHubApp, let selectedAccount {
            return gitHubDirectory?.selection(draft.value,epoch:client.epoch)?.allowed(account:selectedAccount) ?? []
        }
        if let standard { return selectedAccount == nil ? [] : [standard.operation] }
        if let serviceResources {
            let all = serviceResources.permitted(selectedAccount)
            if serviceResources.entry == "nextcloud" {
                return NextcloudFileAccess.permitted(all, binding: draft.value, files: fileChoices, roles: storageRoles ?? [])
            }
            if serviceResources.entry == "carddav",
               nextcloudReadOnly || NextcloudChoice.systemBook(draft.value.strings("resources").first ?? "") {
                return all.subtracting(["create","update"])
            }
            if serviceResources.entry == "caldav", nextcloudReadOnly {
                return all.subtracting(["create","move","cancel","reply"])
            }
            if serviceResources.profile == "immich" {
                return ImmichSelection.available(draft.value,allowed:all,files:fileChoices)
            }
            if serviceResources.uploadSource {
                return ServiceUploadSelection.chosen(draft.value,files:fileChoices) ? all : all.subtracting(ServiceUploadSelection.transfer)
            }
            guard EcosystemFilePicker.handles(entry.fieldID) else { return all }
            if let pick = draft.ecosystemFile {
                let allowed = all.intersection(pick.operations)
                return officeOutput && !officeFolderChosen ? allowed.subtracting(["list","export"]) : allowed
            }
            // A newly selected file expands this set, so the existing activation
            // observer can reapply the requested actions except those switched off.
            return all.intersection(serviceResources.unscopedCreation)
        }
        if cloudflare {
            return CloudflareBinding.permitted(connector,binding:draft.value,account:selectedAccount,official:item.isOfficial)
        }
        if driveAgent { return GoogleDrivePurpose.agentActions(connector,selectedAccount,installation:item.fieldID) }
        if gmailView {
            guard let selectedAccount else { return [] }
            return MailConsent.gmail.humanOperations(connector,account:selectedAccount)
        }
        if gmailAgent {
            return GmailAgentPermissions.permitted(connector, account:selectedAccount, installation:item.fieldID)
        }
        let operations = connector?.items("operations") ?? []
        if notion { return draft.notionOperations(operations, account: selectedAccount) }
        if let oauthMail {
            guard let selectedAccount, oauthMail.matches(selectedAccount) else { return [] }
            return InboxAccount.authorized(Set(operations.map(\.fieldID)),scopes:selectedAccount.strings("scopes"))
        }
        if storage == .dropbox, !ComponentStorageProfile.dropbox.acceptsResources(draft.value.strings("resources")) { return [] }
        if storage == .googledrive {
            guard let choice = checkedDriveItem else { return [] }
            let available = ComponentStorageProfile.googledrive.permitted(operations,account:selectedAccount)
            if choice.item.folder { return available }
            return available.subtracting(choice.roles(selectedAccount).isEmpty ? ["upload","read","list"] : ["upload","read"])
        }
        return storage?.permitted(operations,account:selectedAccount) ?? mail?.permitted(operations,account:selectedAccount)
    }
    private var invalidAccountSelection: Bool {
        if vercel { return vercelGrant?.valid(draft.value,account:selectedAccount) != true }
        if draft.value["connection"] != nil && selectedAccount == nil { return true }
        if gitHub {
            guard selectedAccount != nil else { return true }
            if gitHubApp {
                return !GitHubRepositoryDirectory.valid(Set(draft.value.strings("operations")),allowed:permitted ?? [])
            }
            return draft.value["githubRepository"] != nil
        }
        if let standard { return !standard.valid(draft.value,account:selectedAccount) }
        if let serviceResources {
            if ComponentServiceSource.source(serviceResources.entry)?.requiresNextcloudLogin == true {
                let ids = draft.value.strings("resources")
                guard selectedAccount != nil, ids.count == 1,
                      NextcloudChoice.valid(ids[0], entry: serviceResources.entry),
                      Set(draft.value.strings("operations")).isSubset(of: permitted ?? []),
                      fileChoices.roles.isSubset(of: storageRoles ?? []) else { return true }
            }
            if serviceResources.uploadSource {
                guard ServiceUploadSelection.validFiles(draft.value,files:fileChoices,allowed:serviceResources.permitted(selectedAccount)),
                      let permitted, Set(draft.value.strings("operations")).isSubset(of:permitted) else { return true }
            }
            if officeOutput {
                let selected = Set(draft.value.strings("operations"))
                guard selected.contains("list") == selected.contains("export"),
                      officeFolderChosen == selected.contains("export") else { return true }
            }
            if EcosystemFilePicker.handles(entry.fieldID),
               !EcosystemFilePicker.valid(draft,account:selectedAccount) { return true }
            return !serviceResources.valid(fileBinding,account:selectedAccount,mastodonResource:mastodonResource)
        }
        if cloudflare {
            let selected = Set(draft.value.strings("operations"))
            return selected.isEmpty || !selected.isSubset(of:permitted ?? [])
        }
        if storage == .googledrive {
            guard let choice = checkedDriveItem, choice.problem(draft.value,files:fileChoices) == nil else { return true }
        }
        if let storage, !draft.validStorage(storage,account:selectedAccount,files:fileChoices) { return true }
        guard let permitted else { return false }
        let operations = Set(draft.value.strings("operations"))
        if driveAgent {
            return operations.isEmpty || !operations.contains("find") || !operations.isSubset(of:permitted)
        }
        if notion { return operations.isEmpty || !operations.isSubset(of: permitted) }
        return selectedAccount == nil || !operations.isSubset(of:permitted) || !MailWidgetCounter.validBinding(operations)
    }
    private var appleProfile: String? {
        guard kind == "connector" else { return nil }
        return AppleSourceScope.operations(connector).first?["execution"]?["profile"]?["id"]?.stringValue
    }
    private var additionalScope: AdditionalSourceScope? {
        guard draft.sourceDefaults != nil, let connector else { return nil }
        let files = ComponentSourceFileAccess(
            actions: fileChoices.roles.contains("source") ? fileChoices.actions : [],
            singleFile: fileChoices.pins["source"]?.name != nil || fileChoices.remote["source"]?.scope.folder == false,
            metric: fileChoices.metric?.isValid == true, create: fileChoices.roles.contains("output"))
        return AdditionalSourceScope(connector: connector, value: draft.value, permitted: permitted,
            hasAccount: selectedAccount != nil, hasDirectory: directorySelected, gitHub: gitHub, files: files)
    }
    private var missingSource: Bool {
        guard draft.value.flag("enabled"), let scope = additionalScope else { return false }
        return !scope.canSave(Set(draft.value.strings("operations")))
    }
    private var blockedSelection: Bool {
        if homeLights?.blocksSave == true { return true }
        if missingSource { return true }
        if invalidConfiguration { return true }
        if draft.value.flag("enabled") && (VercelBinding.previewOnly(item,kind:kind) ||
            (vercelRequest != nil && vercelGrant == nil)) { return true }
        if choosingDrive { return true }
        if appleProfile != nil && !draft.canSaveAppleSource(connector) { return true }
        if staleScope { return true }
        if gitAccess { return !draft.canSaveRepository(selected: directory != nil, local: workspace.isLocalMode,
                                                      remote: remoteDirectory) }
        if kind == "connector", RSSBinding.matches(connector), draft.value.flag("enabled"),
           RSSBinding.source(draft.value) == nil { return true }
        if (storage != nil || serviceResources?.uploadSource == true || serviceResources?.entry == "nextcloud") && !fileChoices.roles.isEmpty { return invalidAccountSelection }
        return draft.value.flag("enabled") && (missing || invalidAccountSelection)
    }
    private var requiresConnector: Bool { entry.strings("requires").contains { $0.hasPrefix("connector:") } }
    private var dependencies: [ComponentJSON] {
        draft.candidates(for: entry, in: client.bindings).filter { row in
            guard client.accountIssue(for:row) == nil else { return false }
            if row.text("entry") == VercelAccess.entry {
                let account = client.availableAccounts.first { $0.fieldID == row.text("connection") }
                return kind == "view" && vercelGrant?.valid(row,account:account) == true
            }
            guard kind == "widget", let service = item["connectors"]?[row.text("entry")],
                  NotionConnection.matches(entry: row.text("entry"), choices: ComponentAccountDraft.declarations(service))
            else { return true }
            return NotionTarget(resources: row.strings("resources"))?.kind == .source && row.strings("operations").contains("query")
        }
    }
    private var missing: Bool {
        guard requiresConnector || draft.value["connector"] != nil else { return false }
        guard let current = dependencies.first(where: { $0.fieldID == draft.value.text("connector") }) else { return true }
        if kind == "widget", let mail = MailWidget(entry:entry,package:item) {
            return mail.account(for:current,client:client) == nil
        }
        if let resource = draft.value["configuration"]?["resource"]?.stringValue {
            return !current.strings("resources").contains(resource)
        }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        if item.settingsLabel != item.displayName(kind, entry) {
                            ComponentSettingText(item.settingsLabel, .source)
                        }
                        if let area = workspace.state.areas.first(where: { $0.id == client.area })?.name {
                            LabeledContent(L10n.text("Area")) { Text(verbatim: area) }
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal: false, vertical: true)
                        }
                        if let error { Text(verbatim: error).foregroundStyle(DesktopWarning()).textSelection(.enabled) }
                        if staleScope {
                            Text(L10n.text("The selection expired or changed. Review the resource and choose again."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                        }
                        if hostRestricted {
                            Text(verbatim: ccText("Your draft has not been saved. ", "草稿尚未保存。") + ComponentClient.hostUpdateHint)
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                        } else if scopeChanged {
                            Text(L10n.text("The configuration changed on another device. Your draft is still here. Review the current settings before making a new edit."))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                        }
                        if invalidConfiguration {
                            Text(ccText("Check required fields and values in Configuration.", "请检查「配置」中的必填项和输入值。"))
                                .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    ComponentSectionHeader(item: item, title: item.displayName(kind, entry))
                }
                if activation == nil { bindingDetails }
                if kind == "connector", let connector {
                    if WeatherSetup.usesOpenMeteo(connector) { OpenMeteoTerms() }
                    access(connector)
                    if entry.fieldID != "mastodon" || mastodonResource.map({ draft.value.strings("resources") == [$0] }) == true {
                        ComponentDataPurposeSection(connector: connector, draft: $draft.value, selectingSource: activation != nil)
                    }
                }
                if let profile = appleProfile, let connector {
                    AppleSourcePicker(workspace: workspace, client: client, revision: revision,
                                      installation: item, connector: connector, profile: profile, draft: $draft)
                }
                if let schema {
                    ComponentConfiguration(schema: schema, value: Binding(get: { draft.value["configuration"] ?? .object([:]) },
                        set: { put("configuration", $0) }), references: references, copy: item.componentCopy,
                        applyInitialDefaults: draft.value["id"] == nil && !touchedConfiguration)
                }
                if activation == nil && ((kind == "connector" && !metricOnly) || kind == "skill")
                    && workspace.state.projects.contains(where: { $0.areaID == client.area }) {
                    Section {
                        Text(L10n.text("No selection allows the whole Area.")).desktopUIFont(.caption)
                        ForEach(workspace.state.projects.filter { $0.areaID == client.area }) { project in
                            Toggle(project.name, isOn: includes("projects", project.id.uuidString)).toggleStyle(.switch)
                        }
                    } header: {
                        DesktopSectionHeader(L10n.text("Limit to projects"))
                    }
                }
            }
            .formStyle(.desktopSettings)
            .componentSettingsStyle()
            .disabled(savingOrChecking || scopeChanged)
            // Observe only the inner pickers, never this editor’s own busy
            // preference. Their Cancel buttons must stay usable.
            .onPreferenceChange(SettingsBusyKey.self) { pickingSource = $0 }
            Divider()
            SettingsActions(alignment: .trailing) {
                Button(L10n.text("Cancel"), action: cancel)
                    .accessibilityIdentifier("component-binding-cancel")
                Button(activation == nil ? L10n.text("Save") : ccText("Review access", "复核访问权限")) { reviewOrSave() }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("component-binding-save")
                    .disabled(scopeChanged || draft.value.text("name").trimmed.isEmpty ||
                              fileChoices.metric?.isValid == false || invalidSystemAccess || blockedSelection)
            }
            .padding(12)
            .disabled(savingOrChecking || pickingSource)
        }
        .onExitCommand(perform: cancel)
        .preference(key: SettingsDraftKey.self, value: hasEdits)
        .preference(key: SettingsBusyKey.self, value: exitBlocked)
        .onAppear { if original == nil { original = draft } }
        .onChange(of: homeLights) { _, current in
            if draft.confirmedHomeLights != nil && draft.confirmedHomeLights != current {
                draft.confirmedHomeLights = nil
            }
        }
        .onChange(of: additionalScope) { _, scope in
            guard let scope, let defaults = draft.sourceDefaults else { return }
            let wanted = defaults.selection(current: Set(draft.value.strings("operations")),
                                            allowed: scope.allowed, switchedOff: switchedOff)
            put("operations", .array(scope.withDependencies(wanted).sorted().map(ComponentJSON.string)))
        }
        .onChange(of: draft.value["resources"]) { _, _ in
            if officeOutput { ServiceUploadSelection.clearFiles(draft.value,files:&fileChoices) }
        }
        .onChange(of: permitted) { _, allowed in
            if officeOutput, let allowed, !allowed.contains("export") {
                let current = draft.value.items("operations")
                let retained = current.filter { !["list","export"].contains($0.stringValue ?? "") }
                if current != retained { put("operations",.array(retained)) }
            }
            if let serviceResources, ComponentServiceSource.source(serviceResources.entry)?.requiresNextcloudLogin == true,
               let allowed, activation == nil {
                let original = draft.value.items("operations")
                let retained = original.filter { allowed.contains($0.stringValue ?? "") }
                if original != retained { put("operations", .array(retained)) }
            }
            if let serviceResources, serviceResources.uploadSource, let allowed, activation == nil {
                let selected = draft.value.items("operations")
                let retained = selected.filter {
                    let id = $0.stringValue ?? ""
                    return !(serviceResources.fileOperations.contains(id) || (serviceResources.profile == "immich" && id == "add")) || allowed.contains(id)
                }
                if selected != retained { put("operations",.array(retained)) }
            }
            guard let activation, let allowed else { return }
            let wanted = activation.requested.union(draft.value.strings("operations")).subtracting(switchedOff)
            put("operations", .array(allowed.intersection(wanted).sorted().map(ComponentJSON.string)))
        }
        .onChange(of: directorySelected) { _, selected in
            guard let activation, selected, gitAccess else { return }
            put("operations", .array(activation.requested.subtracting(switchedOff).sorted().map(ComponentJSON.string)))
        }
        .alert(ccText("Check results before saving", "保存前请核对操作结果"), isPresented: Binding(
            get: { impactReview != nil }, set: { if !$0 { impactReview = nil } }), presenting: impactReview) { review in
            Button(L10n.text("Save")) {
                guard review.value == draft.value, review.epoch == client.epoch,
                      review.lights == draft.confirmedHomeLights,
                      review.connection == workspace.connectionRevision, review.activity == client.activityStamp else {
                    error = ComponentActivationError.changed.localizedDescription
                    return
                }
                save()
            }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { Text(verbatim: $0.summary) }
        .alert(sourceReview?.title ?? "", isPresented: Binding(get: { sourceReview != nil },
            set: { if !$0 { sourceReview = nil } }), presenting: sourceReview) { review in
            Button(review.button) {
                guard !savingOrChecking, !scopeChanged else { return }
                reviewingSource = true
                Task {
                    defer { reviewingSource = false; activation?.cancel() }
                    do { try await review.perform(); leave() }
                    catch { self.error = L10n.error(error.localizedDescription) }
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) { activation?.cancel() }.keyboardShortcut(.defaultAction)
        } message: { Text(verbatim: $0.summary) }
        .task(id:vercelRequest) {
            vercelGrant = nil
            vercelIssue = nil
            guard let request = vercelRequest else { return }
            do {
                let grant = try await VercelBinding.load(request,client:client,item:item,revision:revision)
                if request == vercelRequest { vercelGrant = grant }
            } catch {
                guard !Task.isCancelled, request == vercelRequest else { return }
                vercelIssue = (error as? VercelBinding.Unavailable)?.message ??
                    ComponentAccountAccess.Failure.message(error,browser:true)
            }
        }
        .onChange(of: scopedResources) { old, current in
            for value in old where !current.contains(value) { workspace.discardResource(value) }
        }
        .onChange(of: draft.appleTicket) { old, current in
            if let old, old != current { client.cancelAppleSelection(old.id, workspace: old.workspace) }
        }
        .onDisappear {
            choosingFolder?.cancel()
            activation?.cancel()
            for value in scopedResources { workspace.discardResource(value) }
            if let old = draft.appleTicket { client.cancelAppleSelection(old.id, workspace: old.workspace) }
        }
        .accountEditorExit(inline: close != nil, lease: WorkspaceRouteLease(workspace),
                           blocked: exitBlocked, dirty: hasEdits, requestClose: cancel)
        .alert(L10n.text("Discard unsaved changes?"), isPresented: $confirmDiscard) {
            Button(L10n.text("Keep editing"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(L10n.text("Discard changes"), role: .destructive) { if !savingOrChecking { leave() } }
        } message: {
            Text(ccText("Your unsaved setup and access choices will be discarded.",
                        "将放弃尚未保存的配置和授权选择。"))
        }
    }

    @ViewBuilder private var bindingDetails: some View {
        Section {
            DesktopEditableField(L10n.text("Name"), text: string("name"))
            Toggle(L10n.text("Enabled"), isOn: flag("enabled")).toggleStyle(.switch)
            VStack(alignment: .leading, spacing: 6) {
                Toggle(L10n.text("Limit access time"), isOn: Binding(get: { draft.value["expires"] != nil }, set: {
                    put("expires", $0 ? .number(Date.now.addingTimeInterval(3600).timeIntervalSince1970.rounded()) : nil)
                })).toggleStyle(.switch)
                if let timestamp = draft.value["expires"]?.intValue {
                    DatePicker(L10n.text("Expires"), selection: Binding(
                        get: { Date(timeIntervalSince1970: Double(timestamp)) },
                        set: { put("expires", .number($0.timeIntervalSince1970.rounded())) }))
                        .desktopUIFont(.body, monospacedDigit: true)
                        .desktopSelectionControl()
                }
            }
            if kind == "skill" { Toggle(L10n.text("Manual only"), isOn: flag("manual")).toggleStyle(.switch) }
            if vercelRequest != nil || VercelBinding.previewOnly(item,kind:kind) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(VercelAccess.purpose).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal:false,vertical:true)
                    if let vercelIssue {
                        Text(vercelIssue).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    } else if vercelRequest != nil && vercelGrant == nil {
                        ProgressView(L10n.text("Checking account options…")).controlSize(.small)
                    }
                }
            } else if !gitOnly && !logs && !driveAgent && !gmail && !gmailSkill && (kind == "skill" || (kind == "connector" && !metricOnly && !systemAccess && standard == nil)) {
                Toggle(L10n.text("Eligible for cloud approval"), isOn: flag("eligible")).toggleStyle(.switch)
                    .disabled(!allowsCloud && !draft.value.flag("eligible"))
            }
            if kind == "widget" && client.widgetRevision == nil {
                DesktopPicker(L10n.text("Size"), selection: string("size", fallback: "medium"),
                    options: ["small", "medium", "large"].map { DesktopOption($0, L10n.lookup($0.capitalized)) })
                let order = draft.value["order"]?.intValue ?? 0
                Stepper(L10n.text("Position \(order)"), value: Binding(get: { order }, set: {
                    put("order", .number(Double($0)))
                }), in: 0...100).desktopUIFont(.body, monospacedDigit: true)
            }
            if kind != "connector" && (requiresConnector || !dependencies.isEmpty) {
                VStack(alignment: .leading, spacing: 8) {
                    link("connector", L10n.text("Connector"), dependencies)
                    if let values = draft.value["configuration"]?.objectValue, !values.isEmpty {
                        ComponentSettingText(ccText("Changing the connector clears these settings.",
                                                    "更换连接器会清空当前配置。"), .detail)
                    }
                    if missing {
                        if kind == "widget", MailWidget(entry:entry,package:item) != nil {
                            Text(L10n.text("Choose an account with access to this count and an active refresh schedule."))
                                .foregroundStyle(DesktopWarning())
                        } else { Text(L10n.text("Missing dependency")).foregroundStyle(DesktopWarning()) }
                    }
                }
            }
        }
    }

    @ViewBuilder private func access(_ connector: ComponentJSON) -> some View {
        Section {
            if !workspace.isLocalMode && (offersFilePicker || requiresDirectory) {
                ResourceDevices(workspace:workspace, requester:workspace.deviceID)
            }
            if !connector.items("connections").isEmpty {
                link("connection", L10n.text("Account"), accounts)
                if gitHub, let selectedAccount {
                    if gitHubApp {
                        GitHubRepositoryPicker(client:client,revision:revision,account:selectedAccount,
                                               directory:$gitHubDirectory,draft:$draft)
                            .id(selectedAccount.fieldID + client.epoch.uuidString)
                    } else {
                        GitHubTokenNotice()
                    }
                }
                if driveAgent && workspace.componentAccountChannel == nil {
                    Text(ExternalServiceState.offline.message).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                } else if driveAgent, let scope = DriveAgentPickerScope(client:client,installation:item.fieldID,revision:revision) {
                    DriveAgentPicker(workspace:workspace,client:client,scope:scope).id(scope.epoch)
                }
                if let standard {
                    VStack(alignment: .leading, spacing: 6) {
                        LabeledContent(L10n.text("Service origin")) { Text(verbatim: standard.origin).textSelection(.enabled) }
                            .desktopUIFont(.callout).fixedSize(horizontal: false, vertical: true)
                        Text(L10n.text("Only the selected account’s read operation is available in this view."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                }
                if notion, let selectedAccount {
                    ComponentNotionResources(draft: $draft).id(selectedAccount.fieldID)
                }
                if storage == .googledrive {
                    if let scope = driveScope {
                        GoogleDriveResourcePicker(workspace:workspace,client:client,scope:scope,
                            draft:$draft,files:$fileChoices,selection:$driveSelection,choosing:$choosingDrive)
                            .id(scope.connection + scope.epoch.uuidString)
                    } else if workspace.componentAccountChannel == nil {
                        Text(ExternalServiceState.offline.message).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    } else {
                        Text(L10n.text("Choose an active Google Drive connection for this Area."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                } else if let storage {
                    ComponentStorageResources(profile:storage,account:selectedAccount,draft:$draft,files:$fileChoices,
                                              client:client,revision:revision)
                }
                if mail != nil || oauthMail != nil || gmail {
                    if let mail { Text(mail.title).desktopUIFont(.headline) }
                    Text(L10n.text("Changing accounts clears operation, file and cloud approval choices for this binding."))
                        .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                if vercel {
                    if vercelGrant != nil && selectedAccount == nil {
                        Text(L10n.text("Choose an active Vercel account with approved project access."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                } else if notion && selectedAccount != nil && invalidAccountSelection {
                    if NotionTarget(resources: draft.value.strings("resources")) != nil {
                        Text(L10n.text("Choose at least one available operation for this Notion resource."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                } else if let serviceResources {
                    if accounts.isEmpty && serviceResources.origin != nil {
                        Text(L10n.text("No eligible connection. Check this component’s access in Settings → Accounts.")).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    } else if selectedAccount != nil {
                        Text(L10n.text("Changing accounts clears resource and permission choices for this source."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                } else if !gitHub && storage != .googledrive && standard == nil && invalidAccountSelection && (selectedAccount == nil || storage?.acceptsResources(draft.value.strings("resources")) != false) {
                    Text(L10n.text("Select the matching account and turn off operations outside its permissions."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                }
            }
            if activation == nil && (!connector.items("datasets").isEmpty || connector.items("resources").contains(where: { $0.text("type") == "documents" })) {
                let slots = connector.items("datasets") + connector.items("resources").filter { $0.text("type") == "documents" }
                if client.catalog?["copies"] == nil {
                    link("dataset", L10n.text("Dataset"), client.datasets)
                } else {
                    ForEach(slots,id:\.fieldID) { slot in
                        ComponentResourceSlot(spec: slot, datasets: client.datasets, binding: $draft.value, copy: item.componentCopy)
                    }
                    if draft.value["slots"] == nil, let legacy = client.datasets.first(where:{ $0.fieldID == draft.value.text("dataset") }) {
                        VStack(alignment: .leading, spacing: 6) {
                            LabeledContent(L10n.text("Current dataset")) { Text(verbatim: legacy.fieldName) }
                                .desktopUIFont(.caption).fixedSize(horizontal: false, vertical: true)
                            Button(L10n.text("Revoke access")) { put("dataset",nil); put("slots",.object([:])) }
                        }
                    }
                }
                DesktopPicker(L10n.text("Time zone"), selection: string("timeZone", optional: true),
                    options: [DesktopOption("", L10n.text("System"))] + TimeZone.knownTimeZoneIdentifiers.map {
                        DesktopOption($0, $0)
                    }, placeholder: L10n.text("Unavailable"))
            }
            if offersFilePicker {
                VStack(alignment: .leading, spacing: 6) {
                    if officeOutput, storageRoles == ["output"] {
                        Text(ccText("To export a copy, choose an output folder and enable export. After setup, allow storage under Source data use.",
                                    "如需导出副本，请选择输出文件夹并启用导出。设置完成后，在来源数据用途里允许保存副本。"))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    }
                    if serviceResources?.profile == "immich", storageRoles?.isEmpty == false {
                        Text(L10n.text("For uploads, allow reading the source and listing its folder. For downloads, choose an output folder and allow listing. Each download creates a new JPEG."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    } else if storageRoles == ["source"], serviceResources?.uploadSource == true {
                        Text(L10n.text("Allow reading for a selected file. For a folder, also allow listing. Review each upload separately."))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    }
                    ComponentFilePicker(workspace:workspace, binding:fileBinding, metricOnly:metricOnly,
                                        current: storage == .googledrive && checkedDriveItem == nil ? .object([:]) :
                                            draft.value["fileSelections"] ?? .object([:]),
                                        choices: $fileChoices, error: $error, attachmentOperations: mail == nil && oauthMail == nil && !gmail ? nil : permitted,
                                        storageRoles:storageRoles,
                                        logs: logs)
                }
            }
            if vercel {
                if let selectedAccount { VercelResourcePicker(draft:$draft,account:selectedAccount) }
            } else if gitAccess {
                ComponentGitPicker(workspace:workspace, draft:$draft, directory:$directory, remote:$remoteDirectory)
            } else if systemAccess {
                ComponentSystemPicker(workspace: workspace, draft: $draft)
            } else if RSSBinding.matches(connector) {
                RSSBindingPicker(draft:$draft)
            } else if cloudflare {
                if let selectedAccount {
                    CloudflareResource(account:selectedAccount,draft:$draft).id(selectedAccount.fieldID)
                }
            } else if let serviceResources {
                if ComponentServiceSource.source(entry.fieldID)?.requiresNextcloudLogin == true {
                    if let selectedAccount {
                        NextcloudResourcePicker(client: client, revision: revision, service: serviceResources,
                            account: selectedAccount, selected: draft.value.strings("resources").first) { choice in
                            selectNextcloud(choice, account: selectedAccount)
                        }.id(selectedAccount.fieldID + client.epoch.uuidString)
                    }
                } else if entry.fieldID == "mastodon" {
                    if let selectedAccount, !scopeChanged {
                        MastodonResourcePicker(client:client,revision:revision,service:serviceResources,account:selectedAccount,
                                               choice:$mastodonChoice,draft:$draft.value)
                            .id(selectedAccount.fieldID + client.epoch.uuidString)
                    }
                } else if EcosystemFilePicker.handles(entry.fieldID) {
                    if let selectedAccount {
                        EcosystemFilePicker(workspace:workspace, client:client, revision:revision, account:selectedAccount,
                                            draft:$draft, choosing:$choosingDrive)
                            .id(selectedAccount.fieldID + client.epoch.uuidString)
                    }
                } else if !serviceResources.resourceOperations.isEmpty &&
                    (selectedAccount != nil || !serviceResources.resourceOperations.isDisjoint(with:serviceResources.permitted(nil))) {
                    if let list = serviceResources.discoveryOnly(draft.value, account: selectedAccount) {
                        let title = switch list {
                        case "organisations": ccText("Enable only the organisation list", "仅启用组织列表")
                        case "blogs": ccText("Enable only the blog list", "仅启用博客列表")
                        case "sites": ccText("Enable only the site list", "仅启用站点列表")
                        default: ccText("Enable only the property list", "仅启用属性列表")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Button(title) {
                                guard serviceResources.discoveryOnly(draft.value, account: selectedAccount) == list else { return }
                                switchedOff.formUnion(draft.value.strings("operations").filter { $0 != list })
                                put("operations", .array([.string(list)]))
                                put("eligible", .bool(false))
                            }
                            .accessibilityIdentifier("service-list-only-" + entry.fieldID)
                            let guidance = switch list {
                            case "organisations":
                                ccText("Save, open Organisations, then return here to allow invoices or reports for the selected tenant.",
                                       "保存后打开组织列表，再回到这里为选定租户授权发票或报表。")
                            case "blogs":
                                ccText("Save and open the blog list to find the ID. Return here to choose a blog and its permitted actions.",
                                       "保存后打开博客列表查找 ID，再回到这里选择博客和允许的操作。")
                            default:
                                ccText("Save and open the list to find the identifier. Return here to allow reports for that resource.",
                                       "保存后打开列表查找标识，再回到这里授权该资源的报表。")
                            }
                            Text(guidance)
                                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    ServiceResourceEditor(service:serviceResources,
                        hint:item.componentCopy.message("connector." + entry.fieldID + ".resourceHint"),
                        value:Binding(get:{ draft.value }, set:{ next in
                            if serviceResources.uploadSource, next["resources"] != draft.value["resources"] {
                                ServiceUploadSelection.clearFiles(draft.value,files:&fileChoices)
                                draft.value = next.updating("operations",.array(draft.value.items("operations").filter {
                                    !serviceResources.fileOperations.contains($0.stringValue ?? "")
                                }))
                            } else { draft.value = next }
                        }))
                }
            } else if (!gitHub || (selectedAccount != nil && !gitHubApp)) && standard == nil && !notion && storage == nil && !offersFilePicker && connector.items("resources").contains(where: { $0.text("type") != "documents" && (appleProfile == nil || $0.fieldID != "apple") }) {
                let ids = Binding<String>(
                    get: { draft.value.strings("resources").filter { appleProfile == nil || $0 != "apple" }.joined(separator: "\n") },
                    set: { put("resources", .array($0.components(separatedBy: "\n").map(ComponentJSON.string))) })
                DesktopEditableField(L10n.text("Resource identifiers, one per line"), text: ids,
                                     kind: .multiline, lines: 2...6, onRevert: { [old = draft] in
                    draft.revertResourceEdit(to: old)
                })
            }
            if !gitAccess && requiresDirectory {
                if workspace.isLocalMode {
                    Button(directory?.lastPathComponent ?? L10n.text("Choose folder…")) {
                        guard let parent = panelOwner.window else { return }
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.message = SourcePanel.bindingFolder
                        panel.canCreateDirectories = false
                        let session = ChatSession(workspace)
                        let connection = workspace.connectionRevision
                        choosingFolder = Task {
                            defer { choosingFolder = nil }
                            guard let session, panelOwner.window === parent, await SourcePanel.choose(panel, in: parent),
                                  panelOwner.window === parent, session == ChatSession(workspace),
                                  workspace.connectionRevision == connection, !scopeChanged, workspace.isLocalMode,
                                  let url = panel.url else { return }
                            directory = url
                            put("revokeDirectory", nil)
                        }
                    }
                    .background { WorkspaceWindowAnchor(owner: panelOwner).allowsHitTesting(false) }
                    if let directory { Text(directory.path).textSelection(.enabled).desktopUIFont(.caption) }
                } else {
                    ResourceChoiceButton(workspace:workspace,title:L10n.text("Choose folder…")) {
                        ResourceScope(target:$0,binding:draft.value)
                    } selected: {
                        remoteDirectory = $0
                        put("revokeDirectory",nil)
                    }
                    if let remoteDirectory { Text(verbatim: remoteDirectory.name).desktopUIFont(.caption) }
                }
                if let label = draft.value["directoryName"]?.stringValue, !draft.value.flag("revokeDirectory") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: label).fixedSize(horizontal: false, vertical: true)
                        Button(L10n.text("Revoke folder access"), role: .destructive) {
                            directory = nil
                            remoteDirectory = nil
                            put("revokeDirectory", .bool(true))
                        }.accessibilityHint(Text(verbatim: label))
                    }
                }
            }
        } header: {
            DesktopSectionHeader(L10n.text("Resources"))
        }
        Section {
            let allowed = additionalScope?.allowed ?? permitted
            if missingSource {
                Text(ccText("Pending access. Choose a source and check the required permissions and actions.",
                            "待授权。请选择来源，核对所需权限和前置操作。"))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
            }
            if vercel && selectedAccount != nil && VercelTarget.selection(draft.value) != nil && invalidAccountSelection {
                Text(L10n.text("Choose at least one allowed read. Include the domain check if you specified a domain."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
            }
            if gitHub {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("To list pull requests, allow both list and page reads. To inspect details, allow inspection and either checks or comments. Posting requires separate approval."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    if gitHubApp && invalidAccountSelection {
                        Text(L10n.text("Select an accessible repository and review its allowed operations."))
                            .desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    }
                }
            }
            if driveAgent {
                Text(L10n.text("Allow search first. Select this source explicitly for each local task. Cloud models cannot access these files."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
            if gmailView {
                Text(verbatim:MailConsent.gmail.notice)
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
            }
            if gmailAgent {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim:MailConsent.gmailagent.notice)
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                    Text(L10n.text("Enable each Gmail action separately. Sending uses a draft from this task. Replies and forwards also require the original message from this task."))
                        .desktopUIFont(.callout).foregroundStyle(DesktopSecondary()).fixedSize(horizontal:false,vertical:true)
                }
            }
            if allowed != nil && !MailWidgetCounter.offered(by:connector,provider:entry.fieldID).isEmpty {
                Text(L10n.text("Select background refresh and each count separately. Add a schedule in Automations, then bind each widget to this connector."))
                    .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
            }
            let operations = connector.items("operations").filter {
                !vercel || allowed?.contains($0.fieldID) == true || draft.value.strings("operations").contains($0.fieldID)
            }
            ForEach(operations, id: \.fieldID) { operation in
                let label: String? = vercel ? VercelAccess.label(operation.fieldID + ".read") :
                    operation["execution"]?["capability"] == .string("apple") ?
                    AppleSourceCopy.permission(operation) : notion ? NotionTarget.permissionLabel(operation) :
                    gmailAgent ? GmailAgentPermissions.permissionLabel(operation) :
                    gitHub ? GitHubRepositoryDirectory.label(operation) : nil
                ComponentSettingRow(label ?? operation.permissionName, detail: label == nil ? operation.permissionDetail : nil) {
                    Toggle(label ?? operation.permissionLabel, isOn: includes("operations", operation.fieldID))
                        .labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel(Text(verbatim: label ?? operation.permissionLabel))
                        .disabled((gitAccess && (draft.value.flag("revokeDirectory") ||
                                  (!directorySelected && draft.value.text("directoryName").isEmpty))) ||
                                  (allowed?.contains(operation.fieldID) == false && !draft.value.strings("operations").contains(operation.fieldID)))
                }
            }
            if let review = homeLights {
                HomeLightConfirmation(review: review, confirmed: $draft.confirmedHomeLights)
            }
        } header: {
            DesktopSectionHeader(L10n.text("Allowed operations"))
        }
    }

    private var references: [String:[ComponentJSON]] {
        let provider = dependencies.first { $0.fieldID == draft.value.text("connector") }
        let resources = (provider ?? draft.value).strings("resources").map { ComponentJSON.object(["id": .string($0)]) }
        let labels = accounts.map { $0.updating("name",.string(client.accountLabel($0))) }
        return ["account": labels, "credential": labels, "connection": labels,
                "dataset": client.datasets, "resource": resources]
    }

    private func selectNextcloud(_ choice: NextcloudChoice?, account: ComponentJSON) {
        guard !scopeChanged, self.selectedAccount == account, !savingOrChecking else { return }
        nextcloudReadOnly = choice?.writable == false && entry.fieldID != "nextcloud"
        let resources = choice.map { [$0.id] } ?? []
        guard draft.value.strings("resources") != resources else { return }
        ServiceUploadSelection.clearFiles(draft.value, files: &fileChoices)
        put("resources", .array(resources.map(ComponentJSON.string)))
        put("eligible", .bool(false))
        if entry.fieldID == "nextcloud" {
            put("operations", .array(draft.value.items("operations").filter {
                !NextcloudFileAccess.transfers.contains($0.stringValue ?? "")
            }))
        }
    }

    private func link(_ key: String, _ title: String, _ choices: [ComponentJSON]) -> some View {
        func titleForRow(_ row: ComponentJSON) -> String {
            key == "connector" ? client.entryTitle(row) : (key == "connection" ? client.accountLabel(row) : row.fieldName)
        }
        let groups = Dictionary(grouping: choices, by: { titleForRow($0) })
        var options = [DesktopOption("", L10n.text("None"))]
        let current = draft.value.text(key)
        if !current.isEmpty && !choices.contains(where: { $0.fieldID == current }) {
            let label: String
            let detail: String?
            if key == "connection", let row = client.connections.first(where: { $0.fieldID == current }),
               row["installation"] == item["id"], row["entry"] == entry["id"],
               client.accountStatus(current) != .active {
                label = client.accountLabel(row)
                detail = client.accountStatus(current).label(issue: client.credentialIssue(current))
            } else {
                label = L10n.text("Unavailable")
                detail = nil
            }
            options.append(.init(current, label, detail: detail, disabled: true))
        }
        for item in choices {
            let name = titleForRow(item)
            let source = key == "connector" ? client.bindingSource(item, workspace: workspace) :
                (key == "connection" ? (ComponentMailProfile.account(item)?.title ?? item.accountDetail) : "")
            let matches = groups[name] ?? []
            let title = AreaCollection.distinct(name, id: item.fieldID, matches: matches)
            let detail = source.split(separator: "\n").first.map(String.init)
            options.append(.init(item.fieldID, title, detail: detail == title ? nil : detail))
        }
        let selected = choices.first { $0.fieldID == current }
        return VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(title, selection: string(key, optional: true), options: options)
            if key == "connector", let selected {
                let source = client.bindingSource(selected, workspace: workspace)
                if !source.isEmpty {
                    Text(verbatim: source).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if key == "connection", let selected {
                DisclosureGroup(ccText("Account permissions", "账户权限")) {
                    Text(verbatim: selected.accountDetail).desktopUIFont(.callout).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .componentSecondaryDisclosure()
            } else if let unavailable = options.first(where: { $0.value == current && $0.disabled }) {
                Text(verbatim: unavailable.detail ?? unavailable.title).desktopUIFont(.callout).foregroundStyle(DesktopWarning())
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func put(_ key: String, _ value: ComponentJSON?) {
        if key == "configuration" { touchedConfiguration = true }
        draft.value = draft.value.updating(key, value)
    }
    private func flag(_ key: String) -> Binding<Bool> {
        Binding(get: { draft.value.flag(key) }, set: { put(key, .bool($0)) })
    }
    private func string(_ key: String, fallback: String = "", optional: Bool = false) -> Binding<String> {
        Binding(get: { draft.value[key]?.stringValue ?? fallback }, set: { value in
            if key == "connection", vercel {
                draft.selectVercelAccount(value)
                return
            }
            if key == "connection", gitHub {
                if value != draft.value.text("connection") { gitHubDirectory = nil }
                draft.selectGitHubAccount(value)
                return
            }
            if key == "connection", let standard {
                draft.value = standard.selecting(value,in:draft.value)
                return
            }
            if key == "connection", let serviceResources {
                guard value != draft.value.text("connection") else { return }
                fileChoices = ComponentFileChoices()
                fileChoices.removed = Set(draft.value["fileSelections"]?.objectValue?.keys.map { $0 } ?? [])
                draft.ecosystemFile = nil
                nextcloudReadOnly = false
                mastodonChoice = nil
                draft.value = serviceResources.switching(draft.value,to:value)
                return
            }
            if key == "connection", cloudflare {
                draft.selectCloudflareAccount(value)
                return
            }
            if key == "connection", driveAgent {
                if value != draft.value.text(key) {
                    put("operations",.array([]))
                    put("eligible",.bool(false))
                    put(key,value.isEmpty ? nil : .string(value))
                }
                return
            }
            if key == "connection", notion {
                draft.selectNotionAccount(value)
                return
            }
            if key == "connection", let storage {
                if value != draft.value.text("connection") { driveSelection = nil }
                draft.selectStorage(storage,account:value,files:&fileChoices)
                return
            }
            if key == "connection", mail != nil || oauthMail != nil || gmail {
                draft.selectMailAccount(value,files:&fileChoices)
                return
            }
            if key == "connector", value != draft.value.text(key) {
                if kind == "skill", gmailSkill || MailConsent.localSkill(entry,connector:dependencies.first { $0.fieldID == value }) {
                    put("eligible",.bool(false))
                }
                put("configuration", .object([:]))
            }
            put(key, value.isEmpty && optional ? nil : .string(value))
        })
    }
    private func includes(_ key: String, _ id: String) -> Binding<Bool> {
        Binding(get: { draft.value.strings(key).contains(id) }, set: { value in
            var set = Set(draft.value.strings(key))
            if (activation != nil || draft.sourceDefaults != nil) && key == "operations" {
                if value { switchedOff.remove(id) } else { switchedOff.insert(id) }
            }
            if key == "operations", officeOutput, ["list","export"].contains(id) {
                if value {
                    set.formUnion(["list","export"])
                    switchedOff.subtract(["list","export"])
                } else {
                    set.subtract(["list","export"])
                    switchedOff.formUnion(["list","export"])
                    ServiceUploadSelection.clearFiles(draft.value,files:&fileChoices)
                }
            } else if value { set.insert(id) } else { set.remove(id) }
            if key == "operations", !value, let scope = additionalScope { set = scope.withDependencies(set) }
            put(key, .array(set.sorted().map(ComponentJSON.string)))
        })
    }

    private func reviewOrSave() {
        guard !savingOrChecking, !scopeChanged, sourceReview == nil, impactReview == nil else { return }
        // Activation already reviews its complete host preview. A direct editor
        // may also be opened outside Settings, without a loaded activity list.
        guard activation == nil, draft.value["id"] != nil, ["connector", "view", "widget"].contains(kind) else {
            save()
            return
        }
        let epoch = client.epoch
        let connection = workspace.connectionRevision
        let activity = client.activityStamp
        let value = draft.value
        let lights = draft.confirmedHomeLights
        reviewingSource = true
        Task {
            var list = pending
            if list == nil { list = try? await CenterAreaStatus.pending(client) }
            reviewingSource = false
            guard !Task.isCancelled, value == draft.value, epoch == client.epoch, lights == draft.confirmedHomeLights,
                  connection == workspace.connectionRevision, activity == client.activityStamp, !scopeChanged else {
                error = ComponentActivationError.changed.localizedDescription
                return
            }
            guard let notice = ComponentActivationReceiptImpact.notice(binding: value, item: item, client: client, pending: list) else {
                save()
                return
            }
            let area = workspace.state.areas.first { $0.id == client.area }?.name ?? ""
            let lines = [area, workspace.componentHostName, item.componentName, client.entryTitle(value), notice]
            impactReview = ImpactReview(summary: lines.filter { !$0.isEmpty }.joined(separator: "\n"), value: value,
                                        epoch: epoch, connection: connection, activity: activity, lights: lights)
        }
    }

    private func save() {
        guard !savingOrChecking, !scopeChanged, sourceReview == nil else { return }
        saving = true
        let session = ChatSession(workspace)
        let connection = workspace.connectionRevision
        let review = homeLights
        let lights = draft.confirmedHomeLights
        error = nil
        Task {
            defer { saving = false }
            guard !scopeChanged, session == ChatSession(workspace), connection == workspace.connectionRevision else { return }
            do {
                guard !invalidSystemAccess else {
                    throw ServerError.response(status: 403, message: L10n.text("Device unavailable. Check access and reconnect."))
                }
                guard !blockedSelection, review == homeLights, lights == draft.confirmedHomeLights,
                      lights == nil || lights == review else { throw ServerError.invalidResponse }
                guard !verifyingDrive else { return }
                verifyingDrive = storage == .googledrive && draft.value.flag("enabled")
                defer { verifyingDrive = false }
                if verifyingDrive {
                    guard let selection = checkedDriveItem else { return }
                    do {
                        try await selection.verify(client)
                        guard selection == checkedDriveItem, !blockedSelection else { throw CancellationError() }
                    } catch {
                        driveSelection = nil
                        self.error = GoogleDriveChoicePage.Status.unavailable.message
                        return
                    }
                }
                var binding = (gitOnly || logs || driveAgent || gmail || gmailSkill) ? fileBinding.updating("eligible", .bool(false)) : fileBinding
                if driveAgent { binding = binding.updating("manual",.bool(true)) }
                if vercel {
                    binding = binding.updating("eligible",.bool(false)).updating("manual",.bool(true))
                }
                if let standard, binding["connection"] != nil {
                    binding = binding.updating("resources",.array([.string(standard.entry)]))
                }
                if let review { binding = try review.submission(binding, confirmed: lights) }
                if let activation {
                    if let remoteDirectory { binding = binding.updating("directoryToken", .string(remoteDirectory.id.uuidString)) }
                    if appleProfile != nil { binding = draft.appleSubmission(binding, connector: connector) }
                    sourceReview = try await activation.preview(binding, fileChoices, directory)
                    return
                }
                var staged = [URL]()
                defer { for file in staged { try? FileManager.default.removeItem(at: file) } }
                if fileChoices.changed {
                    binding = binding.updating("revokeFiles", .array(fileChoices.removed.sorted().map(ComponentJSON.string)))
                    if !fileChoices.remote.isEmpty {
                        binding = try fileChoices.applyRemote(to:binding,host:workspace.files.board.host,device:workspace.deviceID)
                    } else if !fileChoices.pins.isEmpty {
                        let root = try await workspace.componentHandoff().appending(path: "Context")
                        (binding, staged) = try fileChoices.stage(binding, in: root)
                    }
                }
                if let remoteDirectory {
                    binding = binding.updating("directoryToken",.string(remoteDirectory.id.uuidString))
                } else if let directory {
                    let token = UUID()
                    let root = try await workspace.componentHandoff().appending(path: "Context")
                    try LocalImport.makeDirectory(root)
                    let data = try JSONEncoder().encode(["path": directory.path])
                    let file = root.appending(path: token.uuidString + ".directory")
                    try data.write(to: file, options: .withoutOverwriting)
                    staged.append(file)
                    binding = binding.updating("directoryToken", .string(token.uuidString))
                }
                if appleProfile != nil { binding = draft.appleSubmission(binding, connector: connector) }
                if draft.sourceDefaults != nil, item["additionalSourceOperations"] != nil, binding.flag("enabled") {
                    binding = binding.updating("requireReadySource", .bool(true))
                }
                guard !scopeChanged, session == ChatSession(workspace), connection == workspace.connectionRevision,
                      review == homeLights, lights == draft.confirmedHomeLights else {
                    throw CancellationError()
                }
                try await client.change("bind", ["binding": binding], at: revision)
                if session == ChatSession(workspace), connection == workspace.connectionRevision { leave() }
            } catch { self.error = L10n.error(error.localizedDescription) }
        }
    }
}

extension ComponentClient {
    /// Keep host-provided aliases. Only add a discriminator when two
    /// displayed names in this picker would still be identical.
    func sourceAccountTitle(_ account: ComponentJSON, in choices: [ComponentJSON]) -> String {
        let label = accountLabel(account)
        let matches = choices.filter { accountLabel($0) == label }
        return AreaCollection.distinct(label, id: account.fieldID, matches: matches)
    }

    /// Skills refer to a connector by identity. Views and widgets additionally
    /// pin its version and must not show a newer account or dataset.
    func bindingSource(_ row: ComponentJSON, workspace: Workspace? = nil) -> String {
        if let issue = accountIssue(for:row) { return issue.displayLabel + "\n" + issue.reason }
        if row.text("kind") == "skill" {
            guard let id = row["connector"]?.stringValue else { return "" }
            guard bindings.contains(row),
                  let entry = installations.first(where: { $0["id"] == row["installation"] })?["manifest"]?
                    .items("skills").first(where: { $0["id"] == row["entry"] }) else { return L10n.text("Review required") }
            let candidates = BindingDraft(existing: row).candidates(for: entry, in: bindings).filter { $0.fieldID == id }
            guard candidates.count == 1, let source = candidates.first,
                  source.items("projects").isEmpty || (!row.items("projects").isEmpty &&
                    Set(row.strings("projects")).isSubset(of: source.strings("projects")))
            else { return L10n.text("Review required") }
            return bindingSource(source, workspace: workspace)
        }
        if let source = row["apple"], let target = UUID(uuidString: source.text("device")) {
            let device = workspace.map { model in
                model.state.devices.contains(where: { $0.id == target }) ?
                    model.deviceLabel(target) : L10n.text("Device no longer paired")
            }
            return [AppleSourceCopy.title(source.text("profile")), source.text("label"), device]
                .compactMap { $0 }.joined(separator: "\n")
        }
        if let workspace, let target = systemTarget(for: row) {
            let label = workspace.deviceLabel(target.device)
            return target.available(in: workspace.systemMonitorProfiles) ? label : label + "\n" + L10n.text("Unavailable")
        }
        guard row.text("kind") == "connector" else {
            let page = pagePresentation(row)
            guard !page.needsReview else { return L10n.text("Review required") }
            if let id = row["connector"]?.stringValue, row["configuration"]?["resource"] == nil,
               let source = bindings.first(where: { $0.fieldID == id }), source["connection"] == nil,
               source["dataset"] != nil, source.items("resources").isEmpty {
                return bindingSource(source, workspace: workspace)
            }
            return page.sourceSummary
        }
        if let package = installations.first(where:{ $0["id"] == row["installation"] }),
           RSSBinding.matches(package["connectors"]?[row.text("entry")]), let source = RSSBinding.source(row) {
            return source
        }
        let account = connections.first {
            $0.fieldID == row.text("connection") && $0["installation"] == row["installation"] && $0["entry"] == row["entry"]
        }
        let slots = row["slots"]?.objectValue ?? [:]
        let ids = Set(slots.values.map { $0.text("dataset") } + [row.text("dataset")])
        let names = datasets.filter { ids.contains($0.fieldID) }.map { dataset in
            ComponentConfiguration.choiceLabel(dataset, in: datasets)
        }.sorted().joined(separator: "\n")
        let accountName = account.map { account in
            let peers = connections.filter { $0["installation"] == row["installation"] && $0["entry"] == row["entry"] }
            let identity = sourceAccountTitle(account, in: peers)
            if account.text("entry") == VercelAccess.entry, let resource = VercelTarget(row).resource {
                return identity + "\n" + resource
            }
            if NotionConnection.matches(account), let target = NotionTarget(resources: row.strings("resources")) {
                return [target.label, identity, target.item].joined(separator: "\n")
            }
            if ComponentServiceSource.source(account.text("entry"))?.requiresNextcloudLogin == true {
                return ([identity, NextcloudCopy.title(account.text("entry"))] + row.strings("resources")).joined(separator: "\n")
            }
            let title = ComponentMailProfile.account(account)?.title ?? ComponentStorageProfile.account(account)?.title
            guard let title else { return identity }
            return identity + "\n" + title
        }
        let folder = account.flatMap { account -> String? in
            guard let profile = ComponentStorageProfile.account(account), profile != .webdav else { return nil }
            if profile == .onedrive { return row.strings("resources").joined(separator:", ") }
            if profile == .dropbox { return row.strings("resources").first?.split(separator:"/").last.map(String.init) }
            return row.strings("resources").first
        }
        return [accountName, folder, names.isEmpty ? nil : names, row["directoryName"]?.stringValue]
            .compactMap { $0 }.joined(separator: "\n")
    }
}
