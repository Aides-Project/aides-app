import AidesCore
import AppKit
import SwiftUI

struct ComponentSettings: View {
    let workspace: Workspace
    @ViewState private var client: ComponentClient
    private let selection: ComponentDetailSelection?
    private let setup: ComponentSetupTarget?
    private let requireMember: Bool
    private let accountsFor: ComponentJSON?
    private let open: ((WorkspacePage) -> Void)?
    @ViewState private var error: String?
    @ViewState private var confirmation: ComponentConfirmation?
    @ViewState private var editing: ComponentBindingSession?
    @ViewState private var gallery: ComponentGalleryTarget?
    @Environment(\.insideWidgetGallery) private var insideWidgetGallery
    @ViewState private var performing = false
    @ViewState private var previous: Detail?
    @Environment(\.desktopPalette) private var palette
    @Environment(\.componentSetupFooter) private var parentFooter
    @ViewState private var primary: ActivationFooterAction?
    @ViewState private var dirty = false
    @ViewState private var search = ""
    @ViewState private var entryDrafts = [String: ComponentEntryDraft]()
    @ViewState private var draftSession = UUID()
    @ViewState private var featureListReady = false
    @ViewState private var positioned: UUID?
    @Environment(\.areaFeatureRequest) private var featureRequest
    @ViewState private var access: Access?

    private struct Stamp: Equatable {
        let installation: String?
        let generation: String?
        let epoch: UUID
        let connection: Int
        let activity: UUID
        let workspaceRevision: Int
    }

    private struct Access {
        let stamp: Stamp
        let services: ComponentCapabilityServices
        let pending: [ComponentJSON]?
    }

    private var stamp: Stamp {
        Stamp(installation: selection?.installation, generation: selection?.generation, epoch: client.epoch,
              connection: workspace.connectionRevision, activity: client.activityStamp,
              workspaceRevision: workspace.state.revision)
    }

    private var currentAccess: Access? { access?.stamp == stamp ? access : nil }

    private func refreshAccess(_ request: Stamp) async {
        guard request == stamp, let detail else { return }
        let pending = try? await CenterAreaStatus.pending(client)
        guard !Task.isCancelled, stamp == request else { return }
        access = Access(stamp: request, services: ComponentCapabilityServices(), pending: pending)
        let services = await ComponentCapabilityServices.load(item: detail.item, client: client, workspace: workspace)
        guard !Task.isCancelled, stamp == request, client.installations.contains(detail.item) else { return }
        access = Access(stamp: request, services: services, pending: pending)
    }

    init(workspace: Workspace, areaID: UUID? = nil, projectID: UUID? = nil, installationID: String? = nil,
         setup: ComponentSetupTarget? = nil, accountsFor: ComponentJSON? = nil,
         client: ComponentClient? = nil, requireMember: Bool = false, open: ((WorkspacePage) -> Void)? = nil) {
        self.setup = setup
        self.requireMember = requireMember
        self.accountsFor = accountsFor
        self.open = open
        self.workspace = workspace
        selection = ComponentDetailSelection(installation: installationID, target: setup)
        _client = ViewState(initialValue: client ?? ComponentClient(workspace: workspace, area: areaID, project: projectID))
    }

    private struct Detail: Equatable {
        let revision: Int
        let item: ComponentJSON
        let target: ComponentSetupTarget?
        let activation: Bool
        let enabled: Bool
        let joined: Bool
    }

    private var detail: Detail? {
        guard client.area != nil, client.project == nil, let revision = client.revision,
              let item = selection?.resolve(client.installations), setup?.valid(in: workspace) != false,
              !requireMember || client.isMember(item) else { return nil }
        let target = setup ?? ComponentSetupTarget(item, device: workspace.deviceID, reset: workspace.workspaceResetRevision, alternatives: client.installations)
        return Detail(revision: revision, item: item, target: target, activation: client.supportsActivation && ComponentDetailSelection.canActivate(item),
                      enabled: client.canUseComponents(for: item), joined: client.isMember(item))
    }

    var body: some View {
        let current = detail
        let loading = client.revision == nil && client.message == nil
        // Keep the editing subtree mounted during a revision re-read. Hide the
        // old projection completely until the server confirms its scope.
        let visible = current ?? (loading ? previous : nil)
        let covered = editing != nil || loading
        let hideForm = editing != nil || (loading && !featurePage)
        ZStack {
            ScrollViewReader { reader in
                settingsForm(visible, loading: loading)
                    .onPreferenceChange(ComponentFeaturesReadyKey.self) { featureListReady = $0 }
                    .onPreferenceChange(SettingsDraftKey.self) { dirty = $0 }
                    .onChange(of: featureListReady && !covered ? featureRequest : nil, initial: true) { _, request in
                        guard let request, positioned != request else { return }
                        positioned = request
                        guard !dirty, editing == nil else { return }
                        reader.scrollTo("area-features", anchor: .top)
                    }
            }
            .environment(\.componentSetupFooter, true)
            .transformPreference(ActivationFooterKey.self) { action in
                if covered { action = nil }
            }
            .managementFocusRestore(coveredBy: editing != nil || gallery != nil)
            .opacity(hideForm ? 0 : 1)
            .accessibilityHidden(hideForm)
            .allowsHitTesting(!hideForm)
            .disabled(hideForm)
            if let editing, loading || editing.isVisible(in: client) {
                ComponentBindingEditor(workspace: workspace, client: client, revision: editing.revision, item: editing.item,
                                       entry: editing.entry, draft: editing.draft, pending: currentAccess?.pending, close: {
                    if self.editing?.id == editing.id { self.editing = nil }
                })
                .id(editing.id)
                .disabled(loading)
                .opacity(loading ? 0 : 1)
                .accessibilityHidden(loading)
            }
            if loading && hideForm { ProgressView() }
        }
        .task(id: stamp) { await refreshAccess(stamp) }
        .onPreferenceChange(ActivationFooterKey.self) { primary = $0 }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !parentFooter, !covered, let primary, primary.target == current?.target,
               primary.area == client.area, primary.target.valid(in: workspace) {
                VStack(spacing: 0) {
                    Divider()
                    primary.button.disabled(client.busy || performing || confirmation != nil)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .padding(12)
                }.background(palette.surface.color)
            }
        }
        .componentArtwork(client: client, workspace: workspace)
        .componentRefresh(workspace, client: client)
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: client.busy || performing || confirmation != nil) }
        .onChange(of: current, initial: true) { _, value in
            guard !loading else { return }
            if let previous, previous.target?.generation != value?.target?.generation || value?.joined != previous.joined {
                clearEntryDrafts()
            }
            previous = value
        }
        .onChange(of: gallery.map { galleryArea($0) != nil }) { _, valid in
            if valid == false { gallery = nil }
        }
        .sheet(item: $gallery) { target in
            if let area = galleryArea(target) {
                WidgetGallery(workspace: workspace, area: area, client: client,
                              initialInstallationID: target.installation.id.uuidString)
            }
        }
        .onChange(of: client.revision) { confirmation = nil }
        .onChange(of: editing.map { loading || $0.isVisible(in: client) }) { _, valid in
            guard valid == false else { return }
            self.editing = nil
            error = L10n.text("This source is no longer available. Check the component in Area Settings.")
        }
        .onChange(of: client.message) {
            if client.message != nil && client.revision == nil {
                clearEntryDrafts()
                previous = nil
                editing = nil
            }
        }
        .onChange(of: ChatSession(workspace)) { reset() }
        .onChange(of: workspace.connectionRevision) { reset() }
        .onChange(of: selection) { reset() }
        .onDisappear { client.invalidate() }
        .alert(confirmation?.title ?? "Aides", isPresented: Binding(get: { confirmation != nil },
            set: { if !$0 { confirmation = nil } }), presenting: confirmation) { change in
            Button(change.button, role: change.destructive ? .destructive : nil) {
                guard !performing, !client.busy else { return }
                let connection = workspace.connectionRevision
                performing = true
                error = nil
                Task {
                    defer { performing = false }
                    guard connection == workspace.connectionRevision else { return }
                    do { try await change.perform() }
                    catch {
                        if connection == workspace.connectionRevision { self.error = L10n.error(error.localizedDescription) }
                    }
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { Text(verbatim: $0.summary) }
    }

    private func galleryArea(_ target: ComponentGalleryTarget) -> Area? {
        guard let area = client.area, target.installation.valid(in: workspace),
              target.matches(client: client, area: area, workspace: workspace.currentWorkspaceID) else { return nil }
        return workspace.state.areas.first { $0.id == area }
    }

    private var featurePage: Bool {
        selection != nil && client.area != nil && client.project == nil && accountsFor == nil
    }

    private func settingsForm(_ visible: Detail?, loading: Bool) -> some View {
        Form {
            if featurePage {
                VStack(alignment: .leading, spacing: 20) {
                    ComponentFeatureSearch(text: $search)
                        .preference(key: SettingsDraftKey.self, value: entryDrafts.values.contains(where: \.dirty))
                        .preference(key: SettingsBusyKey.self, value: entryDrafts.values.contains(where: \.creating))
                    if loading {
                        ProgressView(ccText("Checking setup…", "正在检查设置…")).controlSize(.small)
                    }
                    if let visible, !loading {
                        ComponentMigrationNotice(client: client, item: visible.item)
                    }
                    // Searching is local. Keep the editor (and its draft) mounted
                    // across catalog refreshes, but never expose stale permissions.
                    VStack(alignment: .leading, spacing: 20) {
                        formContents(visible)
                    }
                    .disabled(loading || client.busy || performing)
                    .opacity(loading ? 0 : 1)
                    .accessibilityHidden(loading)
                    .allowsHitTesting(!loading)
                }
            } else {
                formContents(visible).disabled(loading || client.busy || performing)
            }
        }
        .formStyle(.desktopSettings)
        .componentSettingsStyle()
    }

    @ViewBuilder private func formContents(_ visible: Detail?) -> some View {
        if let warning = error ?? client.message {
            Text(verbatim: warning).foregroundStyle(DesktopWarning()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let visible {
            areaDetail(visible)
                .preference(key: ActivationMembershipKey.self, value: visible.joined)
        } else if let revision = client.revision {
            otherContents(revision)
        }
        if visible?.target == nil || error != nil || client.message != nil ||
            visible?.activation == false || visible?.enabled == false {
            Button(L10n.text("Reload")) {
                error = nil
                Task { await client.refresh(force: true); client.activityChanged() }
            }
        }
    }

    private func clearEntryDrafts() {
        draftSession = UUID()
        entryDrafts = [:]
    }

    private func reset() {
        gallery = nil
        clearEntryDrafts()
        access = nil
        positioned = nil
        search = ""
        confirmation = nil
        error = nil
        editing = nil
        previous = nil
    }

    @ViewBuilder private func otherContents(_ revision: Int) -> some View {
        if let accountsFor {
            if CenterAreaStatus.current(accountsFor, in: client) != nil {
                ComponentAccountSections(workspace: workspace, client: client, revision: revision,
                                         confirmation: $confirmation, error: $error, installationID: accountsFor.fieldID)
            } else { Text(L10n.text("This installation changed. Reopen the component to continue.")) }
        } else if client.area == nil {
            ComponentSources(workspace: workspace, client: client, revision: revision, confirmation: $confirmation, error: $error)
        } else if client.project != nil {
            Text(L10n.text("Change project access in Area Settings.")).foregroundStyle(DesktopSecondary())
        } else if selection == nil && setup == nil {
            Text(L10n.text("Select a component in Area Settings to see its sources and actions."))
        } else {
            Label(L10n.text("This installation changed. Reopen the component to continue."), systemImage: "exclamationmark.triangle")
        }
    }

    @ViewBuilder private func areaDetail(_ detail: Detail) -> some View {
        let item = detail.item
        let services = currentAccess?.services ?? ComponentCapabilityServices()
        let pending = currentAccess?.pending
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.joined && query.isEmpty && !item.componentSummary.isEmpty {
            ComponentSettingText(item.componentSummary, .detail)
        }
        if !detail.enabled || (detail.activation && detail.target == nil) {
            Text(verbatim: ComponentClient.hostUpdateHint).foregroundStyle(DesktopSecondary())
            ComponentFeatureGroups(item: item, rows: nil, query: query) { row, _ in
                ReadOnlyComponentFeatureRow(item: item, client: client, workspace: workspace, row: row, query: query)
            }
        } else if detail.activation, let target = detail.target {
            ComponentActivationSection(workspace: workspace, client: client, item: item, target: target, open: open,
                                       services: services, pending: pending, filter: query, advanced: { row in
                entrySettings(row, detail: detail, services: services, pending: pending)
            })
            .id(target.generation)
        } else {
            Text(CenterAreaStatus.verified(item, client: client, pending: pending).label)
            if item.isRetiredInstallation {
                Text(verbatim: item.retirementNotice).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
                if let area = workspace.state.areas.first(where: { $0.id == client.area }),
                   let action = AreaComponentActivation(workspace: workspace, area: area, client: client, item: item),
                   action.journal.hasPending, action.current != nil {
                    Button(ccText("Check result", "核实结果")) {
                        guard !performing, !client.busy, confirmation == nil else { return }
                        performing = true
                        error = nil
                        Task {
                            defer { performing = false }
                            // Never enter the writable activation or preview path.
                            do {
                                guard try await action.reconcile() else { throw ComponentActivationError.unknown }
                            } catch {
                                if action.current != nil { self.error = AreaComponentActivation.message(error) }
                            }
                        }
                    }
                    .accessibilityIdentifier("check-retired-activation-receipt")
                }
            } else if client.supportsActivation {
                Text(L10n.text("Set up this existing package manually.")).foregroundStyle(DesktopSecondary())
            } else { LegacyActivationNotice() }
            if !detail.joined && !item.isRetiredInstallation {
                if client.supportsMembership {
                    Button(L10n.text("Add to Area")) {
                        Task {
                            do { try await client.setMembership(item, joined: true, at: detail.revision) }
                            catch { self.error = L10n.error(error.localizedDescription) }
                        }
                    }.buttonStyle(.desktopFlatProminent)
                } else { Text(L10n.text("Update the App Server to manage Area components.")) }
            }
            ComponentFeatureGroups(item: item, rows: nil, query: query) { row, _ in
                VStack(alignment: .leading, spacing: 6) {
                    ReadOnlyComponentFeatureRow(item: item, client: client, workspace: workspace, row: row, query: query)
                    if let settings = entrySettings(row, detail: detail, services: services, pending: pending) {
                        settings
                    }
                }
            }
            if query.isEmpty, detail.joined, let target = detail.target, let open {
                ComponentNextStep(client: client, target: target, open: open)
            }
        }
        if query.isEmpty {
            if !insideWidgetGallery, detail.joined, detail.enabled,
               let target = detail.target, ComponentGalleryTarget.offersWidgets(item) {
                Button {
                    guard !dirty, !client.busy, !performing,
                          let next = ComponentGalleryTarget(client: client, installation: target,
                                                           workspace: workspace.currentWorkspaceID),
                          galleryArea(next) != nil else { return }
                    gallery = next
                } label: {
                    Label(ccText("Edit widgets", "编辑小组件"), systemImage: "slider.horizontal.3")
                }
                .buttonStyle(.desktopFlat)
                .disabled(dirty)
                .accessibilityIdentifier("setup-edit-widgets")
            }
            DisclosureGroup(L10n.text("Package details")) {
                item.packageDetails
            }
        }
    }

    /// Keep advanced edits with their own feature. Draft identity does not
    /// depend on visibility, localized names or the order of filtered rows.
    private func entrySettings(_ row: ComponentJSON, detail: Detail, services: ComponentCapabilityServices,
                               pending: [ComponentJSON]?) -> ComponentEntrySettings? {
        let item = detail.item
        let kind = row.text("kind")
        guard detail.joined, detail.enabled,
              let entry = item["manifest"]?.items(kind + "s").first(where: { $0.fieldID == row.text("entry") }) else {
            return nil
        }
        let key = row.activationKey
        let session = draftSession
        let draft = Binding<ComponentEntryDraft>(get: {
            session == draftSession ? entryDrafts[key] ?? ComponentEntryDraft() : ComponentEntryDraft()
        }, set: { value in
            if session == draftSession { entryDrafts[key] = value }
        })
        return ComponentEntrySettings(workspace: workspace, client: client, revision: detail.revision, item: item,
            entry: entry, kind: kind, confirmation: $confirmation, error: $error,
            edit: { existing in
                editing = ComponentBindingSession(client: client, revision: detail.revision, item: item,
                    entry: entry, kind: kind, existing: existing)
                if editing == nil { error = L10n.text("Reload before saving.") }
            }, services: services, pending: pending, storedDraft: draft, inline: true)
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
    var packageOrigin: String {
        isOfficial ? L10n.text("Official") : (text("source") == "local" ? ComponentSetupTarget.importedPackage : L10n.text("Community"))
    }

    var trustedPackageLabel: String {
        [self["manifest"]?.fieldName, self["manifest"]?["version"]?.stringValue,
         packageOrigin, text("source") == "github" ? text("repository") : nil, fieldID]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var settingsLabel: String { componentName }

    var packageLabel: String {
        [componentName, self["manifest"]?["version"]?.stringValue, packageOrigin,
         text("source") == "github" ? text("repository") : nil, String(fieldID.prefix(8))]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var packageMarketplaceURL: URL? {
        guard !isRetiredInstallation, let target = OfficialInstallRequest.installed(self) else { return nil }
        return AidesSite.marketplace(target.id)
    }

    var packageRepositoryURL: URL? {
        guard !isRetiredInstallation, text("source") == "github" else { return nil }
        return AidesSite.source(text("repository"))
    }

    @MainActor @ViewBuilder var packageDetails: some View {
        SettingsDetail(ccText("Source", "来源"), value: packageOrigin)
        if let version = self["manifest"]?["version"]?.stringValue {
            SettingsDetail(ccText("Version", "版本"), value: version)
        }
        SettingsDetail(ccText("Installation ID", "安装标识"), value: fieldID)
        if !text("digest").isEmpty {
            SettingsDetail("SHA-256", value: text("digest"))
        }
        if let url = packageMarketplaceURL {
            Link(L10n.text("View in Marketplace"), destination: url).desktopLink()
        }
        if text("source") == "github" {
            if let url = packageRepositoryURL {
                Link(text("repository"), destination: url).desktopLink()
            } else {
                SettingsDetail(ccText("Repository", "仓库"), value: text("repository"))
            }
        }
    }
}

extension Workspace {
    func componentHandoff() async throws -> URL {
        guard isLocalMode, try authenticated().endpoint.isLoopback else { throw ServerError.invalidAddress }
        if let previewHost { return previewHost }
        return URL(fileURLWithPath: try await LocalService.run("workspace-location"))
    }
}

/// Both entry points present the same choices. Keep the existing order and
/// leave revision checks and writes with the owner of each installation.
struct ComponentUpdatePolicyField: View {
    enum Location { case center, sources }
    let item: ComponentJSON
    let location: Location
    let change: (String) -> Void

    var options: [DesktopOption<String>] {
        let automatic = DesktopOption("auto", L10n.text("Automatic"))
        let notify = DesktopOption("notify", L10n.text("Notify"))
        let manual = DesktopOption("manual", L10n.text("Manual"))
        return location == .center ? [automatic, notify, manual] : [manual, notify, automatic]
    }

    var body: some View {
        let label = location == .center ? ccText("Update policy", "更新策略") : L10n.text("Updates")
        VStack(alignment: .leading, spacing: 6) {
            DesktopPicker(label, selection: Binding(get: { item.componentUpdatePolicy }, set: { change($0) }),
                          options: options)
                .accessibilityIdentifier("component-update-policy-" + item.fieldID)
            Text(verbatim: item.componentUpdatePolicyDescription)
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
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
            Text(L10n.text("Choose an Area, then add the component or edit its permissions."))
                .desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
        }
        .sheet(item: $setup) { target in
            ComponentSetupFlow(workspace: workspace, target: target, close: { setup = nil }) { area, page in
                setup = nil
                setupNavigation?.open(area, page)
            }.managementSheetSize()
        }
        .task(id: NoticeKey(revision: revision, reload: client.activityStamp, manual: updates?.noticeStamp)) {
            await readUpdateNotices()
        }
        if client.installations.isEmpty { Text(L10n.text("No components added")) }
        ForEach(client.installations, id: \.fieldID) { item in
            Section {
                if item.isRetiredInstallation {
                    Text(verbatim: item.retirementNotice).foregroundStyle(DesktopSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                } else if let target = ComponentSetupTarget(item, device: workspace.deviceID, reset: workspace.workspaceResetRevision, alternatives: client.installations) {
                    Button(L10n.text("Set up in an Area")) { setup = target }
                        .accessibilityIdentifier("setup-installation-" + item.fieldID)
                }
                if item.flag("incompatible") {
                    Text(item.componentSummary).foregroundStyle(DesktopWarning())
                } else if item.flag("invalid") {
                    Text(item.isOfficial && !item.isRetiredInstallation ? L10n.text("Invalid package. Reinstall it.") :
                         L10n.text("This package is unavailable. Your data stays in the workspace.")).foregroundStyle(DesktopWarning())
                }
                if item.acceptsOfficialUpdates {
                    if let notice = notices.first(where: { $0.text("installation") == item.fieldID }) {
                        ComponentUpdateLabel(notice: notice)
                    }
                    ComponentUpdatePolicyField(item: item, location: .sources) { policy in
                        Task {
                            do { try await client.change("policy", ["installation": .string(item.fieldID), "updatePolicy": .string(policy)], at: revision) }
                            catch { self.error = L10n.error(error.localizedDescription) }
                        }
                    }
                }
                DisclosureGroup(L10n.text("Package details")) {
                    item.packageDetails
                    ForEach(ComponentSettingsEntry.list(in: item)) { entry in
                        SettingsDetail(L10n.lookup(entry.kind == "view" ? "Page" : entry.kind.capitalized),
                                       value: item.displayName(entry.kind, entry.definition))
                        if entry.kind == "connector" {
                            ForEach(item["connectors"]?[entry.definition.fieldID]?.items("operations") ?? [], id: \.fieldID) { op in
                                Text(op.permissionLabel).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                            }
                        }
                    }
                }
                SettingsActions {
                    if item.acceptsOfficialUpdates {
                        Button(item.flag("invalid") ? L10n.text("Repair…") : L10n.text("Update…")) {
                            guard let target = OfficialInstallRequest.installed(item) else {
                                error = L10n.text("Update the App Server before installing this version.")
                                return
                            }
                            reviewOfficialComponent.wrappedValue = target
                        }
                    } else {
                        Text(ccText("Updates unavailable for this package", "此组件包不支持更新"))
                            .desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                    }
                    Button(L10n.text("Uninstall…"), role: .destructive) {
                        let areas = Set(item.strings("areas") + item.strings("memberAreas")).map { id in
                            let name = workspace.state.areas.first { $0.id.uuidString == id }?.name ?? id
                            return name
                        }.sorted()
                        var summary = [item.trustedPackageLabel, workspace.componentHostName] + areas + [
                            ccText("This removes the component, connections, bindings and automations from all Areas. Datasets and imported copies remain in the workspace. Revoke third-party access separately with the provider.",
                                   "将从所有领域移除该组件、连接、绑定和自动化。数据集与导入的副本保留在工作区。如需撤销第三方授权，请前往服务商处操作。")
                        ]
                        if item.isRetiredInstallation { summary.append(item.retirementUninstallNotice) }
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
        ComponentAccountSections(workspace: workspace, client: client, revision: revision,
                                 confirmation: $confirmation, error: $error)
    }
}

struct ComponentAccountSections: View {
    let workspace: Workspace
    let client: ComponentClient
    let revision: Int
    @Binding var confirmation: ComponentConfirmation?
    @Binding var error: String?
    var installationID: String?
    @ViewState private var disconnectedMail: MailDisconnectReceipt?

    var body: some View {
        if let receipt = disconnectedMail {
            Section {
                Text(verbatim:receipt.label)
                VStack(alignment: .leading, spacing: 5) {
                    Label(L10n.text("Disconnected on the workspace host."),systemImage:"checkmark.circle")
                    Text(receipt.message).desktopUIFont(.callout).fixedSize(horizontal:false,vertical:true)
                }
                ForEach(receipt.links.indices,id:\.self) { index in
                    let link = receipt.links[index]
                    Link(link.name,destination:link.url).desktopLink()
                }
                Button(L10n.text("Done")) { disconnectedMail = nil }
            }
        }
        if installationID != nil || !client.connections.isEmpty {
            ComponentManagedAccounts(workspace: workspace, client: client, revision: revision,
                                     confirmation: $confirmation, receipt: $disconnectedMail, error: $error, installationID: installationID)
                .id(client.epoch)
        }
    }

}

extension LocalImport {
    var summary: String {
        let size = Int64(bytes).formatted(.byteCount(style: .file).locale(L10n.locale))
        let files = L10n.text("files")
        let excluded = L10n.text("Excluded links, unsupported or oversized items")
        return "\(self.files.count) \(files) (\(size))\n\(excluded) (\(skipped))"
    }
}

extension ComponentJSON {
    var permissionName: String {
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
        return title
    }

    var permissionDetail: String {
        [ComponentImpact.labels(strings("effects")).joined(separator: ", "), self["execution"]?.text("url") ?? ""]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    var permissionLabel: String {
        [permissionName, permissionDetail].filter { !$0.isEmpty }.joined(separator: "\n")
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
        definition.fieldName + " (" + L10n.lookup(kind == "view" ? "Page" : kind.capitalized) + ")"
    }

    static func list(in item: ComponentJSON) -> [Self] {
        ["connector","skill","view","widget"].flatMap { kind in
            (item["manifest"]?.items(kind + "s") ?? []).map {
                Self(installation: item.fieldID, kind: kind, definition: $0)
            }
        }
    }
}
