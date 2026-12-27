import AidesCore
import AppKit
import SwiftUI

/// Identity is scoped to this presentation's workspace, Area and (optional)
/// project. Never resolve a deep link using a component's title or short ID.
struct ContextInstallation: Hashable {
    let id: String
    let generation: String

    init(id: String, generation: String) {
        self.id = id
        self.generation = generation
    }

    init(_ row: ComponentJSON) {
        self.init(id: row.fieldID, generation: row.text("generation"))
    }

    @MainActor func resolve(in client: ComponentClient) -> ComponentJSON? {
        let candidates = client.installations.filter { $0.fieldID == id }
        guard candidates.count == 1, let row = candidates.first, row.text("generation") == generation,
              client.isMember(row) else { return nil }
        return row
    }
}

enum ContextPage: Hashable {
    case general, components, data, rules, memory
    case projectComponents, projectMemory, checks
    case installation(ContextInstallation)
    case accounts(AccountLocation?)
    case dashboard, activity, open(String)

    static func entry(project: UUID?, initialComponents: Bool, installation: ContextInstallation?) -> Self {
        if project != nil { return .projectComponents }
        if let installation { return .installation(installation) }
        return initialComponents ? .components : .general
    }

    var isProject: Bool {
        switch self {
        case .projectComponents, .projectMemory, .checks: true
        default: false
        }
    }

    /// Refresh and artwork must read the same directory, even when a project
    /// opens its parent Area and the user returns through history.
    @MainActor func directory(area: UUID?, project: UUID?, client: ComponentClient,
                              projectClient: ComponentClient?) -> ComponentClient? {
        guard let area else { return nil }
        if isProject {
            guard self == .projectComponents, let project, let projectClient,
                  projectClient.area == area, projectClient.project == project else { return nil }
            return projectClient
        }
        return client.area == area && client.project == nil ? client : nil
    }

    var sidebar: [Self] {
        isProject ? [.projectComponents, .projectMemory, .checks] : [.general, .components, .data, .rules, .memory]
    }

    var title: String {
        switch self {
        case .general: L10n.text("General")
        case .components, .projectComponents, .installation: L10n.text("Components")
        case .data: L10n.text("Area data")
        case .rules: L10n.text("Automations")
        case .memory, .projectMemory: L10n.text("Memory & Instructions")
        case .checks: ccText("Files & checks", "文件与检查")
        case .accounts: L10n.text("Accounts")
        case .dashboard: L10n.text("Dashboard")
        case .activity: L10n.text("Activity")
        case .open: L10n.text("Components")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .data: "externaldrive"
        case .rules: "clock.arrow.circlepath"
        case .memory, .projectMemory: "brain"
        case .checks: "checklist"
        default: "square.stack.3d.up"
        }
    }

    var destination: WorkspacePage? {
        switch self {
        case .dashboard: .dashboard
        case .activity: .activity
        case .open(let id): .component(id)
        default: nil
        }
    }
}

/// A card opens one presentation in the originating Area. A later click on
/// another copy or on the same copy after a reconnect cannot inherit its callback.
struct ContextMemberPresentation: Identifiable {
    let id = UUID()
    let key: ContextInstallation
    let area: UUID
    private let session: ChatSession
    private let host: ComponentUpdateHost
    private let directoryID: ComponentJSON?

    @MainActor init?(workspace: Workspace, area: UUID, client: ComponentClient, item: ComponentJSON) {
        let key = ContextInstallation(item)
        guard let session = ChatSession(workspace), let host = ComponentUpdateHost.current(workspace), !client.busy,
              client.project == nil, client.area == area, workspace.state.areas.contains(where: { $0.id == area }),
              key.resolve(in: client) == item else { return nil }
        self.key = key
        self.area = area
        self.session = session
        self.host = host
        directoryID = client.catalog?["workspaceID"]
        if let id = host.workspace, UUID(uuidString: directoryID?.stringValue ?? "") != id { return nil }
    }

    @MainActor func sameScope(_ workspace: Workspace, _ client: ComponentClient) -> Bool {
        session == ChatSession(workspace) && host == ComponentUpdateHost.current(workspace) &&
        client.area == area && client.project == nil &&
        workspace.state.areas.contains(where: { $0.id == area }) &&
        (client.revision == nil || client.catalog?["workspaceID"] == directoryID)
    }

    @MainActor func isCurrent(_ workspace: Workspace, _ client: ComponentClient) -> Bool {
        sameScope(workspace, client) && key.resolve(in: client) != nil
    }
}

struct ContextSettingsSheet: View {
    let workspace: Workspace
    let area: UUID?
    var project: UUID?
    var installationID: String?
    var generation: String?
    var initialComponents = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let owner = project.flatMap { id in workspace.state.projects.first { $0.id == id }?.areaID } ?? area
        ContextManagement(workspace: workspace, areaID: owner, projectID: project,
                          installation: installationID.map { ContextInstallation(id: $0, generation: generation ?? "") },
                          initialComponents: initialComponents)
            .id(owner)
            .id(project)
            .id(workspace.workspaceResetRevision)
            .managementSheetSize()
            .onChange(of: workspace.workspaceResetRevision) { dismiss() }
    }
}

struct ContextManagement: View {
    typealias History = ManagementHistory<ContextPage>
    let workspace: Workspace
    let areaID: UUID?
    let projectID: UUID?
    private let member: ContextMemberPresentation?
    private let handoff: ((WorkspacePage) -> Void)?
    @ViewState private var history: History
    @ViewState private var client: ComponentClient
    @ViewState private var projectClient: ComponentClient?
    @ViewState private var drawer = false
    @ViewState private var filter = ""
    @ViewState private var requestedFocus = false
    @ViewState private var featureRequest: UUID?
    @ViewState private var pendingFeature: ContextPage?
    @ViewState private var memberSheet: ContextMemberPresentation?
    @ViewState private var memberDestination: (ContextMemberPresentation, WorkspacePage)?
    @ViewState private var componentPosition = ScrollPosition(edge: .top)
    @ViewState private var projectPosition = ScrollPosition(edge: .top)
    @FocusState private var searching: Bool
    @Environment(\.desktopPalette) private var palette
    @Environment(\.componentSetupNavigation) private var navigation
    @Environment(\.dismiss) private var dismiss

    init(workspace: Workspace, areaID: UUID?, projectID: UUID?, installation: ContextInstallation?,
         initialComponents: Bool, directory: ComponentClient? = nil, member: ContextMemberPresentation? = nil,
         handoff: ((WorkspacePage) -> Void)? = nil) {
        self.workspace = workspace
        self.areaID = areaID
        self.projectID = projectID
        self.member = member
        self.handoff = handoff
        let reader = directory.flatMap { $0.area == areaID && $0.project == nil ? $0 : nil }
            ?? ComponentClient(workspace: workspace, area: areaID)
        reader.includeLegacyIcons = true
        _client = ViewState(initialValue: reader)
        _projectClient = ViewState(initialValue: projectID.map { project in
            let reader = directory.flatMap { $0.area == areaID && $0.project == project ? $0 : nil }
                ?? ComponentClient(workspace: workspace, area: areaID, project: project)
            reader.includeLegacyIcons = true
            return reader
        })
        _history = ViewState(initialValue: History(entry: .entry(project: projectID, initialComponents: initialComponents,
                                                                installation: installation)))
    }

    private var area: Area? { workspace.state.areas.first { $0.id == areaID } }
    private var project: Project? { workspace.state.projects.first { $0.id == projectID && $0.areaID == areaID } }
    private var page: ContextPage { history.page }
    private var scopeName: String { (page.isProject ? project?.name : area?.name) ?? "" }
    private var pageTitle: String {
        if case .installation(let key) = page, let row = key.resolve(in: client) { return row.componentName }
        return page.title
    }
    private var back: History.Departure? {
        history.target(.back, available: available) ?? (member != nil && !history.blocked && history.pending == nil ? .close : nil)
    }
    private var forward: History.Departure? { history.target(.forward, available: available) }

    private func available(_ next: ContextPage) -> Bool {
        if next.isProject { return project != nil }
        guard area != nil, member?.isCurrent(workspace, client) != false else { return false }
        switch next {
        case .installation(let key): return key.resolve(in: client) != nil
        case .accounts(let location):
            guard let id = workspace.currentWorkspaceID, workspace.componentAccountChannel != nil else { return false }
            return location == nil || location?.workspace == id
        case .open, .activity, .dashboard: return navigation != nil && ChatSession(workspace) != nil
        default: return true
        }
    }

    private func leave(_ target: History.Departure, discarding: Bool = false, features: Bool = false) {
        guard memberSheet == nil else { return }
        if case .page(let next) = target, page == next, !discarding {
            guard !history.blocked, history.pending == nil, available(next) else { return }
            drawer = false
            if features && !history.dirty { featureRequest = UUID() }
            return
        }
        let requested = features || (discarding && pendingFeature.map { target == .page($0) } == true)
        if !discarding && history.pending == nil { pendingFeature = nil }
        guard history.leave(target, discarding: discarding, available: available) else {
            if features, case .page(let next) = target, history.pending == target { pendingFeature = next }
            return
        }
        pendingFeature = nil
        featureRequest = requested ? UUID() : nil
        drawer = false
        searching = false
        if target == .close { dismiss(); return }
        if let destination = page.destination, let areaID {
            if let handoff { handoff(destination) }
            else { navigation?.open(areaID, destination) }
            dismiss()
        }
    }

    private func memberClosed() {
        guard memberSheet == nil else { return }
        defer { memberDestination = nil }
        if let (target, destination) = memberDestination, target.isCurrent(workspace, client) {
            open(destination)
        } else if !client.busy, ChatSession(workspace) != nil {
            Task { await client.refresh() }
        }
    }

    private func open(_ destination: WorkspacePage) {
        switch destination {
        case .component(let id): leave(.page(.open(id)))
        case .dashboard: leave(.page(.dashboard))
        case .activity: leave(.page(.activity))
        default: break
        }
    }

    private func escape() {
        if searching {
            if filter.isEmpty { searching = false } else { filter = "" }
        } else if let back, case .installation = page {
            leave(back)
        } else if let back, isAccount {
            leave(back)
        } else {
            leave(.close)
        }
    }

    private var isAccount: Bool {
        if case .accounts = page { return true }
        return false
    }

    private var identifier: String { member == nil ? "context-settings" : "context-member-settings" }

    private func toolbar(compact: Bool) -> some View {
        ManagementToolbar(compact: compact, title: pageTitle,
                          showSidebar: { drawer = true }, done: { leave(.close) },
                          back: { if let back { leave(back) } }, forward: { if let forward { leave(forward) } },
                          canBack: back != nil, canForward: forward != nil, identifier: identifier, contextTitle: scopeName)
            .disabled(history.blocked)
    }

    private var pane: some View {
        content.id(page).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder private var shell: some View {
        if let member {
            // Reuse the same history, account routes and draft guard. The
            // member grid stays mounted underneath and owns the directory.
            VStack(alignment: .leading, spacing: 0) {
                toolbar(compact: false)
                if member.sameScope(workspace, client) { pane }
            }
            .background(palette.surface.color)
            .onExitCommand {
                guard (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return }
                escape()
            }
        } else {
            ManagementShell(drawer: $drawer, onEscape: escape, onFind: { requestedFocus = true }) { _ in
                sidebar
            } toolbar: { layout in
                toolbar(compact: layout.compact)
            } content: { _ in pane }
        }
    }

    var body: some View {
        let directory = page.directory(area: area?.id, project: project?.id, client: client, projectClient: projectClient)
        ZStack {
            if let directory {
                // A host can serve both directories. Retire the previous media
                // binding before the next directory's index has arrived.
                shell.componentArtwork(client: directory, workspace: workspace)
                    .id(ObjectIdentifier(directory))
            } else {
                shell
            }
        }
        .environment(\.areaFeatureRequest, featureRequest)
        .environment(CenterMedia?.none)
        .environment(\.componentArtworkPending, false)
        .componentRefresh(workspace, client: member == nil ? directory : nil,
                          blocked: (page == .data || page == .rules) && (history.dirty || history.blocked),
                          generation: page == .rules ? 1 : 0) {
            await directory?.refresh(refreshRuns: page == .rules)
        }
        .environment(\.accountNavigation, AccountNavigation { workspaceID, connection in
            guard workspaceID == workspace.currentWorkspaceID else { return }
            leave(.page(.accounts(connection.map { AccountLocation(workspace: workspaceID, destination: .connection($0)) })))
        })
        .managementDraftGuard(dirty: $history.dirty, blocked: $history.blocked, pending: $history.pending) {
            leave($0, discarding: true)
        }
        .modalBackdropDismiss(lease: WorkspaceRouteLease(workspace),
                              disabled: history.blocked || history.pending != nil || memberSheet != nil) {
            leave(.close)
        }
        .onChange(of: member?.sameScope(workspace, client), initial: true) { _, valid in
            if valid == false { dismiss() }
        }
        .onChange(of: workspace.connectionRevision) {
            guard member == nil else { return }
            history.pending = nil
            pendingFeature = nil
            featureRequest = nil
            memberSheet = nil
            memberDestination = nil
            if directory !== client { client.invalidate() }
            if directory !== projectClient { projectClient?.invalidate() }
            drawer = false
            requestedFocus = false
        }
        .onDisappear {
            if member == nil { client.invalidate(); projectClient?.invalidate() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(scopeName, systemImage: page.isProject ? "folder" : area?.icon.displaySymbol ?? "square.stack")
                .desktopUIFont(.body, weight: .semibold).lineLimit(2).help(scopeName)
                .padding(.horizontal, 8).padding(.top, 12)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(DesktopSecondary()).accessibilityHidden(true)
                TextField(L10n.text("Find settings"), text: $filter)
                    .focused($searching).accessibilityIdentifier("context-settings-search")
                DesktopClearSearch(text: $filter) { searching = true }
            }.desktopInput(.search)
            .onChange(of: requestedFocus, initial: true) {
                if requestedFocus { searching = true; requestedFocus = false }
            }
            .onSubmit {
                guard !filter.trimmed.isEmpty else { return }
                if let result = page.sidebar.first(where: { matches($0.title) }) {
                    leave(.page(result))
                } else if !page.isProject, matchingMembers.count == 1, let item = matchingMembers.first {
                    leave(.page(.installation(.init(item))))
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    let options = page.sidebar.filter { matches($0.title) }
                    let members = matchingMembers
                    ForEach(options, id: \.self) { item in
                        row(item, title: item.title)
                            .accessibilityIdentifier("context-settings-" + item.symbol)
                    }
                    if !members.isEmpty {
                        Text(L10n.text("Added to this Area")).desktopUIFont(.sidebarGroup, weight: .semibold)
                            .foregroundStyle(DesktopSecondary()).padding(.top, 12).padding(.horizontal, 8)
                        ForEach(members, id: \.fieldID) { item in
                            let destination = ContextPage.installation(.init(item))
                            row(destination, title: item.componentName, item: item)
                                .modifier(AreaFeatureShortcut { leave(.page(destination), features: true) })
                                .disabled(history.blocked || !available(destination))
                                .accessibilityIdentifier("context-installation-" + item.fieldID)
                        }
                    }
                    if options.isEmpty && members.isEmpty {
                        Text(L10n.text("No results")).foregroundStyle(DesktopSecondary()).padding(8)
                    }
                }
            }.scrollBounceBehavior(.basedOnSize)
        }
        .padding(10)
    }

    private var matchingMembers: [ComponentJSON] {
        guard !page.isProject else { return [] }
        return client.members.filter {
            matches($0.componentName) || matches($0["manifest"]?.fieldName ?? "")
        }
    }

    private func matches(_ title: String) -> Bool {
        filter.trimmed.isEmpty || title.localizedStandardContains(filter.trimmed)
    }

    private func row(_ next: ContextPage, title: String, item: ComponentJSON? = nil) -> some View {
        let selected = page == next
        let duplicate = item != nil && client.members.filter { $0.componentName == title }.count > 1
        return Button { leave(.page(next)) } label: {
            HStack(spacing: 7) {
                if let item { InstalledComponentIcon(item: item, size: 18) }
                else { Image(systemName: next.symbol).frame(width: 18).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: title).fixedSize(horizontal: false, vertical: true)
                    if duplicate, let item {
                        Text(verbatim: item.sourceLabel).desktopUIFont(.caption).lineLimit(3)
                    }
                }
            }
            .desktopUIFont(.sidebar, weight: selected ? .medium : .regular)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 31, alignment: .leading)
            .foregroundStyle(selected ? palette.selection.foreground : palette.text.color)
            .background(selected ? palette.selection.background : .clear, in: .rect(cornerRadius: DesktopSurface.rowRadius))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(true, interactions: .activate)
        .onKeyPress(.return) { leave(.page(next), features: item != nil); return .handled }
        .disabled(history.blocked || !available(next))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var content: some View {
        if ChatSession(workspace) == nil && page != .general {
            ContentUnavailableView(L10n.text("Not connected"), systemImage: "wifi.slash",
                                   description: Text(L10n.text("Reconnect in Settings → Server to manage components.")))
        } else if page.isProject, let project {
            switch page {
            case .checks: ProjectFolderSettings(workspace: workspace, projectID: project.id)
            case .projectMemory: MemorySettingsView(workspace: workspace, initial: .project(project.id))
            default:
                if let area, let projectClient {
                    ProjectComponents(area: area, client: projectClient) { leave(.page(.components)) }
                        .scrollPosition($projectPosition)
                } else { ProjectNeedsArea(workspace: workspace, projectID: project.id) }
            }
        } else if !page.isProject, let area {
            areaContent(area)
        } else {
            ContentUnavailableView(L10n.text("Unavailable"), systemImage: "folder.badge.questionmark")
        }
    }

    @ViewBuilder private func areaContent(_ area: Area) -> some View {
        switch page {
        case .general: AreaSettingsView(workspace: workspace, area: area)
        case .memory: MemorySettingsView(workspace: workspace, initial: .area(area.id))
        case .accounts(let location):
            SettingsAccounts(workspace: workspace, location: location) { next in
                if next == nil, let prior = history.previous(ifMatching: .accounts(nil)) { leave(.revisit(prior)) }
                else { leave(.page(.accounts(next))) }
            }
        case .installation(let key):
            ContextDetail(workspace: workspace, client: client, key: key, open: open)
        case .components:
            AreaComponentsSection(workspace: workspace, area: area, client: client, position: $componentPosition) { item in
                guard memberSheet == nil, !history.blocked, !history.dirty, history.pending == nil else { return }
                memberSheet = ContextMemberPresentation(workspace: workspace, area: area.id, client: client, item: item)
            }
            .managementFocusRestore(coveredBy: memberSheet != nil)
            .sheet(item: $memberSheet, onDismiss: memberClosed) { target in
                ContextManagement(workspace: workspace, areaID: target.area, projectID: nil,
                                  installation: target.key, initialComponents: true, directory: client,
                                  member: target) { destination in
                    guard memberSheet?.id == target.id, target.isCurrent(workspace, client) else { return }
                    memberDestination = (target, destination)
                }
                .managementSheetSize()
            }
        case .data, .rules:
            ContextCollections(workspace: workspace, client: client, rules: page == .rules)
        default: EmptyView()
        }
    }
}

private struct ContextLoading: View {
    let client: ComponentClient

    var body: some View {
        if let error = client.message {
            VStack(spacing: 10) {
                Text(verbatim: error).foregroundStyle(DesktopWarning()).fixedSize(horizontal: false, vertical: true)
                Button(L10n.text("Reload")) { Task { await client.refresh(force: true) } }
            }.padding(16)
        } else { ProgressView().controlSize(.small).padding() }
    }
}

/// The shell reads a lightweight directory independently of the editor. Keep
/// the editor mounted (but hidden) while refreshing that directory; discard it
/// when the host confirms removal, replacement or revocation.
private struct ContextDetail: View {
    let workspace: Workspace
    let client: ComponentClient
    let key: ContextInstallation
    let open: (WorkspacePage) -> Void
    @ViewState private var previous: ComponentSetupTarget?

    var body: some View {
        let item = key.resolve(in: client)
        let current = item.flatMap { row in
            ComponentSetupTarget(row, device: workspace.deviceID, reset: workspace.workspaceResetRevision)
        }
        let loading = client.revision == nil && client.message == nil
        Group {
            if let target = current ?? (loading ? previous : nil), target.valid(in: workspace) {
                ComponentSettings(workspace: workspace, areaID: client.area, installationID: key.id, setup: target,
                                  requireMember: true, open: open)
                    .disabled(loading).opacity(loading ? 0 : 1).accessibilityHidden(loading)
                    .overlay { if loading { ProgressView() } }
            } else if client.revision == nil {
                ContextLoading(client: client)
            } else if let item, item.canJoinArea, key.generation.isEmpty, !client.supportsActivation {
                ComponentSettings(workspace: workspace, areaID: client.area, installationID: item.fieldID,
                                  requireMember: true, open: open)
            } else if let item, client.isMember(item) {
                ContentUnavailableView {
                    Label(item.componentName, systemImage: "exclamationmark.triangle")
                } description: {
                    Text(item.canJoinArea ? L10n.text("This installation changed. Reopen the component to continue.") : item.componentSummary)
                }
            } else {
                ContentUnavailableView(L10n.text("This installation changed. Reopen the component to continue."),
                                       systemImage: "exclamationmark.triangle")
            }
        }
        .onChange(of: current, initial: true) { _, next in if !loading { previous = next } }
        .onChange(of: client.message) { if client.message != nil { previous = nil } }
    }
}

struct ComponentStatusRow: View {
    @Environment(\.desktopPalette) private var palette
    let item: ComponentJSON
    let client: ComponentClient

    /// Project scope has no mutation affordances. The server's effective grants
    /// are further narrowed by ComponentClient.bindings to this exact project.
    static func projectGrants(for item: ComponentJSON, in client: ComponentClient) -> [ComponentJSON] {
        guard client.project != nil, client.isMember(item), client.canUseComponents(for: item), item.canJoinArea else { return [] }
        return client.bindings.filter { row in
            guard row.text("installation") == item.fieldID, row.flag("enabled"),
                  client.accountIssue(for: row) == nil else { return false }
            if ["widget", "view"].contains(row.text("kind")) && client.pagePresentation(row).needsReview { return false }
            if row.text("kind") == "connector", !row.strings("operations").isEmpty && effectiveOperations(row).isEmpty {
                return false
            }
            return true
        }
    }

    static func effectiveOperations(_ row: ComponentJSON) -> [String] {
        let selected = row.strings("operations")
        guard row["availableOperations"]?.arrayValue != nil else { return selected }
        let allowed = Set(row.strings("availableOperations"))
        return selected.filter(allowed.contains)
    }

    var summary: String {
        if !item.canJoinArea { return item.componentSummary }
        if client.project != nil {
            guard client.canUseComponents(for: item) else { return ComponentClient.hostUpdateHint }
            let grants = Self.projectGrants(for: item, in: client)
            return grants.isEmpty ? L10n.text("Unavailable in this project") : grants.map { row in
                let name = client.entryTitle(row)
                let definitions = item["connectors"]?[row.text("entry")]?.items("operations") ?? []
                let operations = Self.effectiveOperations(row).map { id in
                    definitions.first { $0.fieldID == id }.map { item.componentCopy.resolve($0.fieldName) } ?? id
                }
                return operations.isEmpty ? name : name + "\n" + operations.formatted(.list(type: .and).locale(L10n.locale))
            }.joined(separator: "\n")
        }
        return CenterAreaStatus.resolve(item, client: client).label
    }

    var body: some View {
        HStack(spacing: 10) {
            InstalledComponentIcon(item: item, size: 26, kind: "color")
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.componentName)
                if client.members.filter({ $0.componentName == item.componentName }).count > 1 {
                    Text(verbatim: item.sourceLabel).desktopUIFont(.caption).foregroundStyle(DesktopSecondary())
                }
                Text(verbatim: summary).desktopUIFont(.callout).foregroundStyle(DesktopSecondary())
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if client.project == nil {
                Text(AreaFeatureShortcut.title).desktopUIFont(.callout).foregroundStyle(palette.link)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
    }
}

private struct ProjectComponents: View {
    let area: Area
    let client: ComponentClient
    let showArea: () -> Void

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    SettingsDetail(L10n.text("Uses this Area’s access"), value: area.name)
                    Button(ccText("Go to Area", "前往所属领域"), action: showArea)
                        .accessibilityIdentifier("project-area-settings")
                }
            }
            if client.revision == nil {
                ContextLoading(client: client)
            } else if client.members.isEmpty {
                Text(L10n.text("No components added")).foregroundStyle(DesktopSecondary())
            } else {
                ForEach(client.members, id: \.fieldID) { item in
                    ComponentStatusRow(item: item, client: client)
                }
            }
        }.formStyle(.desktopSettings)
    }
}

private struct ContextCollections: View {
    let workspace: Workspace
    let client: ComponentClient
    let rules: Bool
    @ViewState private var confirmation: ComponentConfirmation?
    @ViewState private var error: String?
    @ViewState private var performing = false
    // Keep only the navigation key while a changed catalog is in flight.
    // Rule content is always resolved from the replacement catalog.
    @ViewState private var selectedRule: String?

    var body: some View {
        Group {
            if let revision = client.revision {
                if rules {
                    ComponentRules(workspace: workspace, client: client, revision: revision,
                                   confirmation: $confirmation, error: $error, selection: $selectedRule)
                } else {
                    ComponentDataSettings(workspace: workspace, client: client, revision: revision,
                                          confirmation: $confirmation, error: $error)
                }
            } else { ContextLoading(client: client) }
        }
        .disabled(client.busy || performing)
        .background { Color.clear.preference(key: SettingsBusyKey.self, value: client.busy || performing || confirmation != nil) }
        .onChange(of: client.revision) { confirmation = nil }
        .onChange(of: ChatSession(workspace)) { confirmation = nil; error = nil; selectedRule = nil }
        .alert(confirmation?.title ?? "Aides", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation) { change in
            Button(change.button, role: change.destructive ? .destructive : nil) {
                guard !performing, !client.busy, let session = ChatSession(workspace) else { return }
                performing = true
                error = nil
                Task {
                    defer { performing = false }
                    guard session == ChatSession(workspace) else { return }
                    do { try await change.perform() }
                    catch {
                        if session == ChatSession(workspace) { self.error = L10n.error(error.localizedDescription) }
                    }
                }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { Text(verbatim: $0.summary) }
    }
}
