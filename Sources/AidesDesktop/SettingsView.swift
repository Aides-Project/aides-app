import AidesCore
import SwiftUI

struct SettingsOverlay: View {
    let workspace: Workspace
    let updates: DesktopUpdates
    @Binding var pane: SettingsPane
    let lease: WorkspaceRouteLease
    let screen: CGSize
    let localModels: LocalModelLibrary
    @Binding var setupDeparture: SettingsHistory.Departure?
    let onBack: (SettingsHistory.Departure) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.desktopPalette) private var palette
    @ViewState private var history: SettingsHistory
    @ViewState private var drawer = false
    @ViewState private var query = ""
    @ViewState private var focusSearch = false
    @FocusState private var searching: Bool
    @ViewState private var archiveAnchor: UUID?
    @ViewState private var visitToken = UUID()
    @ViewState private var catalogSelection: LocalModelCatalogEntry?

    init(workspace: Workspace, updates: DesktopUpdates, pane: Binding<SettingsPane>,
         lease: WorkspaceRouteLease, screen: CGSize, localModels: LocalModelLibrary,
         setupDeparture: Binding<SettingsHistory.Departure?>,
         onBack: @escaping (SettingsHistory.Departure) -> Void) {
        self.workspace = workspace
        self.updates = updates
        _pane = pane
        self.lease = lease
        self.screen = screen
        self.localModels = localModels
        _setupDeparture = setupDeparture
        self.onBack = onBack
        _history = ViewState(initialValue: SettingsHistory(entry: pane.wrappedValue))
    }

    private var currentLease: Bool {
        lease == WorkspaceRouteLease(workspace)
    }

    private func valid(_ visit: SettingsHistory.Visit) -> Bool {
        visit.isCurrent(in: workspace.state, workspace: workspace.currentWorkspaceID)
    }

    private func leave(_ target: SettingsHistory.Departure, discarding: Bool = false) {
        guard currentLease else { return }
        if case .openArea(let area, _) = target {
            guard connectionIsReady, workspace.deviceID != nil,
                  workspace.state.areas.contains(where: { $0.id == area }) else {
                history.pending = nil
                return
            }
        }
        if case .components(let id?) = target,
           !connectionIsReady || workspace.isPreview || !OfficialInstallRequest.validID(id) {
            history.pending = nil
            return
        }
        guard history.leave(target, discarding: discarding, valid: valid, available: isAvailable) else { return }
        visitToken = UUID()
        catalogSelection = nil
        drawer = false
        searching = false
        switch target {
        case .close, .openArea, .components: onBack(target)
        case .pane, .account, .archived, .model, .revisit: pane = history.pane
        }
    }

    private func target(_ direction: SettingsHistory.Direction) -> SettingsHistory.Departure? {
        history.target(direction, valid: valid, available: isAvailable)
    }

    private var inVariantDetail: Bool {
        history.visit.model == .catalog && catalogSelection != nil
    }

    private func move(_ direction: SettingsHistory.Direction) {
        if direction == .back && inVariantDetail {
            if !history.blocked && history.pending == nil { catalogSelection = nil }
            return
        }
        if let destination = target(direction) { leave(destination) }
    }

    private var title: String { history.visit.title(in: workspace.state) }

    private func escape() {
        if searching {
            if query.isEmpty { searching = false } else { query = "" }
        } else if inVariantDetail {
            move(.back)
        } else if history.visit != .init(pane: pane) {
            leave(history.parentTarget(pane))
        } else {
            leave(.close)
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let size = ManagementLayout.preferred(screen: screen, parent: geometry.size)
            ZStack {
                DesktopSurface.modalBackdrop(in: colorScheme)
                    .accessibilityHidden(true)
                ManagementShell(drawer: $drawer, onEscape: escape, onFind: findAction) { _ in
                    navigation
                } toolbar: { layout in
                    ManagementToolbar(compact: layout.compact, title: title, showSidebar: { drawer = true },
                                      done: { leave(.close) }, back: { move(.back) }, forward: { move(.forward) },
                                      canBack: target(.back) != nil || (inVariantDetail && !history.blocked),
                                      canForward: target(.forward) != nil,
                                      identifier: "settings")
                    Divider().overlay(palette.edge.color)
                } content: { layout in
                    content
                        .id(pane)
                        .id(workspace.workspaceResetRevision)
                        .frame(maxWidth: pane.contentWidth(layout))
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .scrollContentBackground(.hidden)
                }
                .frame(width: size.width, height: size.height)
                .desktopModalCard(in: colorScheme)
                .workspaceBackdrop(lease: lease, disabled: history.blocked || history.pending != nil ||
                                   drawer || setupDeparture != nil) {
                    guard !drawer, setupDeparture == nil else { return }
                    leave(.close)
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings-overlay")
                .onChange(of: lease) { old, next in
                    visitToken = UUID()
                    catalogSelection = nil
                    history.invalidateLease(from: old, to: next)
                    drawer = false
                    if old.reset != next.reset {
                        archiveAnchor = nil
                        query = ""
                    }
                }
                .onChange(of: setupDeparture, initial: true) {
                    guard let destination = setupDeparture else { return }
                    setupDeparture = nil
                    leave(destination)
                }
                .managementDraftGuard(dirty: $history.dirty, blocked: $history.blocked, pending: $history.pending,
                                      message: history.dirty ? history.discardMessage(in: workspace.state) : nil) {
                    leave($0, discarding: true)
                }
            }
        }
    }

    private var findAction: (() -> Void)? {
        if history.visit.model == .catalog { return nil }
        return { focusSearch = true }
    }

    private var navigation: some View {
        let results = SettingsPane.allCases.filter { $0.matches(query) }
        return VStack(alignment: .leading, spacing: 0) {
            ManagementSidebarHeader(title: L10n.text("Settings"), identifier: "settings", back: { leave(.close) }) {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass").foregroundStyle(palette.secondary.color).accessibilityHidden(true)
                    TextField(L10n.text("Find settings"), text: $query)
                        .focused($searching)
                        .accessibilityIdentifier("settings-search")
                        .onSubmit {
                            guard !query.trimmed.isEmpty,
                                  let page = SettingsPane.allCases.first(where: { $0.matches(query) && isAvailable($0) })
                            else { return }
                            select(page)
                        }
                    DesktopClearSearch(text: $query) { searching = true }
                }
                .desktopUIFont(.sidebar)
                .desktopInput(.search)
                .onChange(of: focusSearch, initial: true) {
                    if focusSearch { searching = true; focusSearch = false }
                }
            }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if results.isEmpty {
                            Text(L10n.text("No results")).desktopUIFont(.sidebar).foregroundStyle(palette.secondary.color)
                                .padding(.horizontal, 10)
                        } else if !results.contains(where: { isAvailable($0) }) {
                            unavailableResults
                        }
                        ForEach(SettingsGroup.allCases, id: \.self) { group in
                            let matches = group.panes.filter { results.contains($0) }
                            if !matches.isEmpty {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let title = group.title {
                                        Text(title)
                                            .desktopUIFont(.sidebarGroup, weight: .semibold)
                                            .foregroundStyle(palette.secondary.color)
                                            .accessibilityAddTraits(.isHeader)
                                            .padding(.horizontal, 10)
                                            .padding(.bottom, 2)
                                    } else if query.trimmed.isEmpty {
                                        Divider().overlay(palette.edge.color).padding(.horizontal, 10).padding(.bottom, 6)
                                    }
                                    ForEach(matches, id: \.self) { category in
                                        sidebarButton(category)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: pane, initial: true) { reader.scrollTo(pane) }
                .onChange(of: query) { if query.isEmpty { reader.scrollTo(pane) } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var unavailableResults: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !isAvailable(.server) {
                Text(ccText("Unavailable in preview", "预览中不可用"))
            } else if workspace.isConnectionBusy {
                Text(L10n.text("Connecting to the workspace…"))
            } else {
                Text(L10n.text("Not connected"))
                Button(L10n.text("Server")) { select(.server) }
                    .desktopLink()
                    .accessibilityIdentifier("settings-search-open-server")
            }
        }
        .desktopUIFont(.sidebar)
        .foregroundStyle(palette.secondary.color)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 10)
    }

    private func select(_ category: SettingsPane) {
        if category != pane { leave(.pane(category)) }
        else if history.visit != .init(pane: pane) { leave(history.parentTarget(pane)) }
        else { drawer = false; searching = false }
    }

    private func sidebarButton(_ category: SettingsPane) -> some View {
        let selected = pane == category
        return Button {
            select(category)
        } label: {
            HStack(spacing: 7) {
                Image(systemName: category.navigationIcon(in: workspace))
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text(category.title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .desktopUIFont(.sidebar, weight: selected ? .medium : .regular)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, minHeight: 31, alignment: .leading)
            .foregroundStyle(selected ? palette.selection.foreground : palette.text.color)
            .background(selected ? palette.selection.background : .clear, in: .rect(cornerRadius: DesktopSurface.rowRadius))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .focusable(true, interactions: .activate)
        .onKeyPress(.return) { select(category); return .handled }
        .accessibilityLabel(category.title)
        .accessibilityIdentifier("settings-pane-" + category.rawValue)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(!isAvailable(category))
    }

    private var connectionIsReady: Bool { ChatSession(workspace) != nil }

    private func isAvailable(_ category: SettingsPane) -> Bool {
        category.isAvailable(connected: connectionIsReady, preview: workspace.isPreview,
                             previewHost: workspace.previewHost != nil)
    }

    @ViewBuilder
    private var content: some View {
        let needsConnection = !isAvailable(pane) || (pane == .devices && !connectionIsReady)
        let refreshing = workspace.isConnected && workspace.isConnectionBusy &&
            workspace.connectionError == nil && !workspace.hasPendingTransition &&
            !workspace.isPreview && workspace.previewHost == nil
        if needsConnection && !refreshing {
            if !isAvailable(.server) {
                ContentUnavailableView(ccText("Unavailable in preview", "预览中不可用"), systemImage: "eye.slash")
            } else if workspace.isConnectionBusy {
                ProgressView(L10n.text("Connecting to the workspace…"))
            } else {
                ContentUnavailableView {
                    Label(L10n.text("Not connected"), systemImage: "wifi.slash")
                } description: {
                    Text(ccText("Reconnect to review the current workspace before trying again.",
                                "请重新连接，核对工作区的当前状态后再重试。"))
                } actions: {
                    Button(L10n.text("Server")) { leave(.pane(.server)) }
                        .buttonStyle(.desktopFlatProminent)
                        .accessibilityIdentifier("settings-open-server")
                }
            }
        } else if !valid(history.visit) {
            ContentUnavailableView {
                Label(L10n.text("This item is no longer available."), systemImage: "exclamationmark.circle")
            } actions: {
                Button(pane.title) { leave(history.parentTarget(pane)) }
                    .buttonStyle(.desktopFlatProminent)
                    .accessibilityIdentifier("settings-return-to-list")
            }
        } else {
            selectedContent.disabled(pane.requiresConnection && !connectionIsReady)
        }
    }

    @ViewBuilder
    private var selectedContent: some View {
        switch pane {
        case .general: GeneralSettingsView()
        case .homeAgent:
            HomeAgentSettingsView(
                workspace: workspace,
                manageMemory: isAvailable(.memory) ? { leave(.pane(.memory)) } : nil,
                manageModels: { leave(.pane(.models)) }
            )
        case .usage:
            UsageSettingsView(
                workspace: workspace,
                openServer: isAvailable(.server) ? { leave(.pane(.server)) } : nil,
                manageModels: isAvailable(.models) ? { leave(.pane(.models)) } : nil
            )
        case .models, .permissions:
            modelPage.id(history.visit.model)
        case .memory: MemorySettingsView(workspace: workspace)
        case .aboutMe: AboutMeSettings(workspace: workspace)
        case .server: ServerDeviceSettingsView(workspace: workspace)
        case .devices: ServerDeviceSettingsView(workspace: workspace, devicesOnly: true)
        case .accounts:
            SettingsAccounts(workspace: workspace, location: history.accountLocation) { destination in
                if let destination { leave(.account(destination)) }
                else { leave(history.accountsListTarget) }
            }
        case .appearance: AppearanceSettingsView()
        case .archivedChats:
            ArchivedChatSettings(workspace: workspace, selectedID: history.visit.archived, anchor: $archiveAnchor) { id in
                if let id { leave(.archived(id)) }
                else { leave(history.parentTarget(.archivedChats)) }
            }
        case .application: ApplicationSettingsView(workspace: workspace, updates: updates)
        }
    }

    @ViewBuilder
    private var modelPage: some View {
        if let step = history.visit.model {
            let token = visitToken
            let dismiss = { finishModelStep(step, token: token) }
            switch step {
            case .add:
                CloudProviderModal(workspace: workspace, dialog: .add, dismiss: dismiss)
            case .replace(let id, _):
                if let connection = workspace.state.cloudConnections?.first(where: { $0.id == id }) {
                    CloudProviderModal(workspace: workspace, dialog: .replace(connection), dismiss: dismiss)
                }
            case .catalog:
                LocalModelCatalogModal(workspace: workspace, library: localModels,
                                       selection: $catalogSelection, dismiss: dismiss)
            }
        } else {
            ModelSettingsView(workspace: workspace, permissions: pane == .permissions, cloudDialog: Binding(
                get: { nil }, set: { dialog in
                    if case let .replace(connection) = dialog {
                        leave(.model(.replace(connection.id, revision: connection.credentialRevision)))
                    } else if dialog == .add { leave(.model(.add)) }
                }
            ), showsLocalCatalog: Binding(
                get: { false }, set: { if $0 { leave(.model(.catalog)) } }
            ), localModels: localModels)
        }
    }

    /// Only the editor itself can signal a successful save or its own
    /// confirmed cancellation. Toolbar navigation always uses the guard.
    private func finishModelStep(_ step: SettingsHistory.ModelStep, token: UUID) {
        guard token == visitToken, currentLease, history.visit.model == step, history.pending == nil else { return }
        history.blocked = false
        leave(history.parentTarget(.models), discarding: true)
    }
}

enum SettingsGroup: CaseIterable {
    case app, ai, workspace, about

    var title: String? {
        switch self {
        case .app: L10n.text("App")
        case .ai: L10n.text("AI")
        case .workspace: L10n.text("Workspace")
        case .about: nil
        }
    }

    var panes: [SettingsPane] {
        switch self {
        case .app: [.general, .appearance]
        case .ai: [.models, .homeAgent, .usage, .memory, .permissions]
        case .workspace: [.aboutMe, .server, .devices, .accounts, .archivedChats]
        case .about: [.application]
        }
    }
}

enum SettingsPane: String, CaseIterable {
    case general, appearance, models, homeAgent, usage, memory, permissions, aboutMe, server, devices, accounts, archivedChats, application

    var title: String { self == .aboutMe ? ccText("Time zone & preferences", "时区与偏好") : L10n.lookup(titleKey) }

    func matches(_ search: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        func matchesKey(_ key: String) -> Bool {
            key.localizedCaseInsensitiveContains(query) ||
                L10n.lookup(key, language: .simplifiedChinese).localizedCaseInsensitiveContains(query)
        }
        if query.isEmpty || matchesKey(titleKey) { return true }
        switch self {
        case .general:
            return ["Language", "Follow-up behavior", "Queue", "Steer"].contains(where: matchesKey) ||
                AppLanguage.allCases.contains { matchesKey($0.label(in: .english)) }
        case .appearance:
            return ["Color mode", "Theme", "Font sizes", "Interface", "Code", "Content", "Reset font sizes"]
                .contains(where: matchesKey) ||
                DesktopAppearance.allCases.contains { matchesKey($0.label(in: .english)) } ||
                DesktopTheme.allCases.contains {
                    $0.title(in: .english).localizedCaseInsensitiveContains(query) ||
                        $0.title(in: .simplifiedChinese).localizedCaseInsensitiveContains(query)
                }
        case .models:
            return ["Download model", "Connect provider", "API Key", "Default local chat model", "Global reply preference"]
                .contains(where: matchesKey)
        case .homeAgent:
            return ["Home notifications", "Proactive suggestions", "Home model", "Home sources",
                    "Show items in Home", "Clear Home data…"].contains(where: matchesKey)
        case .usage:
            return ["Requests", "Input tokens", "Output tokens", "Current connections and billing methods"]
                .contains(where: matchesKey)
        case .memory:
            return ["Add memory", "Allow automatic chat lookup", "Automatic chat memory", "Standing instructions"]
                .contains(where: matchesKey)
        case .permissions:
            return ["Operation reviewer", "Cloud request review", "Local review model"].contains(where: matchesKey)
        case .aboutMe:
            return ["About me", "关于我", "Preferred name", "我的称呼", "姓名", "昵称", "Time zone for new schedules",
                    "新建定时任务的默认时区", "时区与偏好", "Schedule time zone", "Saved name", "已存称呼",
                    "工作区默认时区", "Workspace default", "Default time zone"].contains { $0.localizedCaseInsensitiveContains(query) }
        case .server:
            return ["Server address", "Pair with a Server", "Saved on this Mac", "Create local workspace"]
                .contains(where: matchesKey)
        case .devices:
            return ["Create pairing code", "Paired devices", "Revoke this device?", "Unpair device", "Device alias",
                    "Stop sharing folder", "Cancel folder request", "Choose a folder on this Mac…"]
                .contains(where: matchesKey)
        case .accounts:
            return ["Add account…", "Pause access?", "Resume access?", "Disconnects and removals"]
                .contains(where: matchesKey)
        case .archivedChats:
            return matchesKey("Read only")
        case .application:
            return ["Version", "Check for Updates…", "Changelog", "Website", "Aides Help", "GitHub"]
                .contains(where: matchesKey)
        }
    }

    func entry(connected: Bool, preview: Bool, previewHost: Bool) -> SettingsPane {
        if isAvailable(connected: connected, preview: preview, previewHost: previewHost) { return self }
        if !connected && !preview && !previewHost { return .server }
        return .general
    }

    func contentWidth(_ layout: ManagementLayout) -> CGFloat {
        switch self {
        case .archivedChats, .accounts, .models: layout.paneWidth
        default: min(DesktopSurface.formWidth, layout.paneWidth)
        }
    }

    private var titleKey: String {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .models: "Models"
        case .homeAgent: "Home Agent"
        case .usage: "Usage & Billing"
        case .memory: "Memory & Instructions"
        case .permissions: "Permissions"
        case .aboutMe: "Time zone & preferences"
        case .server: "Server"
        case .devices: "Devices"
        case .accounts: "Accounts"
        case .archivedChats: "Archived Chats"
        case .application: "About Aides"
        }
    }

    @MainActor func navigationIcon(in workspace: Workspace) -> String {
        // Without a registered host this entry still opens server setup.
        if self == .server, workspace.files.board.host != nil { return workspace.serverDeviceSymbol }
        return icon
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .usage: "chart.bar"
        case .models: "cpu"
        case .homeAgent: "house"
        case .permissions: "hand.raised"
        case .memory: "brain"
        case .aboutMe: "clock"
        case .server: "server.rack"
        case .devices: "desktopcomputer.and.macbook"
        case .accounts: "person.crop.circle"
        case .appearance: "paintbrush"
        case .archivedChats: "archivebox"
        case .application: "info.circle"
        }
    }

    var supportsPreview: Bool { self != .aboutMe && self != .server && self != .devices && self != .accounts && self != .permissions && self != .memory }
    var requiresConnection: Bool { self == .homeAgent || self == .models || self == .permissions || self == .archivedChats || self == .memory || self == .accounts }

    func isAvailable(connected: Bool, preview: Bool, previewHost: Bool) -> Bool {
        if previewHost && (self == .homeAgent || self == .server || self == .devices || self == .models || self == .permissions) { return false }
        if preview && !supportsPreview { return false }
        return !requiresConnection || connected
    }
}

private struct ArchivedChatSettings: View {
    @Environment(\.desktopPalette) private var palette
    let workspace: Workspace

    let selectedID: UUID?
    @Binding var anchor: UUID?
    let navigate: (UUID?) -> Void

    private var readOnly: some View {
        Label(L10n.text("Read only"), systemImage: "lock")
            .desktopUIFont(.callout)
            .foregroundStyle(palette.secondary.color)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("archived-chats-read-only")
    }

    var body: some View {
        let archived = workspace.state.chats.compactMap { chat in
            chat.archivedAt.map { (chat: chat, date: $0) }
        }.sorted { $0.date > $1.date }
        if let record = archived.first(where: { $0.chat.id == selectedID }) {
            VStack(alignment: .leading, spacing: 0) {
                SettingsPairLayout {
                    Button {
                        navigate(nil)
                    } label: {
                        Label(L10n.text("Back to Archived Chats"), systemImage: "chevron.left")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .buttonStyle(.desktopFlat)
                    .accessibilityIdentifier("archived-chats-back")
                    readOnly
                }
                .padding(.horizontal, DesktopSurface.pageInset)
                .padding(.vertical, 12)
                Divider().overlay(palette.edge.color)
                ChatView(workspace: workspace, chat: record.chat, draft: .constant(""),
                         draftAttachments: .constant([]), composition: nil)
                    .id(record.chat.id)
            }
        } else if archived.isEmpty {
            ContentUnavailableView(L10n.text("No archived chats"), systemImage: "archivebox")
        } else {
            ScrollViewReader { reader in
                List(archived, id: \.chat.id) { record in
                    Button {
                        anchor = record.chat.id
                        navigate(record.chat.id)
                    } label: {
                        HStack {
                            SettingsPairLayout {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: chatTitle(record.chat)).desktopUIFont(.body)
                                    if let report = record.chat.report, !report.trimmed.isEmpty {
                                        Label(ccText("Includes a report", "含归档报告"), systemImage: "doc.text")
                                            .desktopUIFont(.callout)
                                            .foregroundStyle(palette.secondary.color)
                                    }
                                }
                                Text(record.date.formatted(.dateTime.year().month(.abbreviated).day().locale(L10n.locale)))
                                    .desktopUIFont(.callout)
                                    .foregroundStyle(palette.secondary.color)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            Image(systemName: "chevron.right").foregroundStyle(palette.secondary.color).accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
                .listStyle(.plain)
                .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
                    readOnly
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                        .background(palette.surface.color)
                }
                .padding(.horizontal, 10)
                .accessibilityIdentifier("archived-chats-list")
                .onAppear {
                    if let anchor { reader.scrollTo(anchor, anchor: .center) }
                }
            }
        }
    }
}

struct GeneralSettingsView: View {
    var body: some View {
        Form {
            Section {
                LanguagePicker()
            } footer: {
                Text(L10n.text("Applies to Aides and its components on this Mac."))
                    .desktopUIFont(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                ChatFollowUpSettings()
            }
        }
        .formStyle(.desktopSettings)
    }
}

struct AppearanceSettingsView: View {
    @Environment(\.desktopPalette) private var palette
    @AppStorage("aides.appearance") private var appearance = DesktopAppearance.system
    @AppStorage(DesktopTheme.preferenceKey) private var theme = DesktopTheme.sunlitIsle
    @AppStorage(DesktopTypography.uiKey) private var uiSize = DesktopTypography.defaultUISize
    @AppStorage(DesktopTypography.codeKey) private var codeSize = DesktopTypography.defaultCodeSize
    @AppStorage(DesktopTypography.contentKey) private var contentSize = DesktopTypography.defaultContentSize

    var body: some View {
        Form {
            Section {
                DesktopColorMode(selection: $appearance)
                DesktopPicker(L10n.text("Theme"), selection: $theme, options: DesktopTheme.allCases.map {
                    DesktopOption($0, $0.title, swatch: $0.palette(dark: palette.dark).accent.color)
                })
                .accessibilityIdentifier("settings-theme")
            }

            Section {
                fontSize(L10n.text("Interface"), value: $uiSize, in: DesktopTypography.uiRange)
                    .accessibilityIdentifier("settings-font-interface")
                fontSize(L10n.text("Code"), value: $codeSize, in: DesktopTypography.codeRange)
                    .accessibilityIdentifier("settings-font-code")
                fontSize(L10n.text("Content"), value: $contentSize, in: DesktopTypography.contentRange)
                    .accessibilityIdentifier("settings-font-content")
                VStack(alignment: .leading, spacing: 7) {
                    Text(L10n.text("Sample chat text")).desktopContentFont()
                    Text(verbatim: "let day = 5").desktopCodeFont()
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("settings-font-preview")

                Button(L10n.text("Reset font sizes")) {
                    uiSize = DesktopTypography.defaultUISize
                    codeSize = DesktopTypography.defaultCodeSize
                    contentSize = DesktopTypography.defaultContentSize
                }
                .buttonStyle(.desktopFlat)
                .accessibilityIdentifier("settings-font-reset")
                .disabled(
                    uiSize == DesktopTypography.defaultUISize &&
                    codeSize == DesktopTypography.defaultCodeSize &&
                    contentSize == DesktopTypography.defaultContentSize
                )
            } header: {
                DesktopSectionHeader(L10n.text("Font sizes"))
            }
        }
        .formStyle(.desktopSettings)
    }

    private func fontSize(_ title: String, value: Binding<Int>, in range: ClosedRange<Int>) -> some View {
        Stepper(value: value, in: range) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(title).fixedSize()
                    Spacer(minLength: 6)
                    Text(L10n.text("\(value.wrappedValue) pt")).monospacedDigit().fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(L10n.text("\(value.wrappedValue) pt")).monospacedDigit()
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityLabel(title)
        .accessibilityValue(L10n.text("\(value.wrappedValue) points"))
    }
}

private struct ApplicationSettingsView: View {
    let workspace: Workspace
    let updates: DesktopUpdates

    @ViewBuilder
    private var updateScope: some View {
        let host = ComponentUpdateHost.current(workspace)
        if let host, host.workspace != nil, updates.componentResult(for: host) != .unsupported {
            ComponentUpdateNotice(hostName: workspace.componentHostName)
        } else {
            Text(host == nil
                 ? L10n.text("Connect to a workspace to check component updates.")
                 : L10n.text("Update the App Server to check all installed components."))
                .desktopUIFont(.callout)
                .foregroundStyle(DesktopSecondary())
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    var body: some View {
        Form {
            Section {
                SettingsDetail(L10n.text("Version"),
                               value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                                   ?? L10n.text("Development"))
                    .accessibilityIdentifier("settings-app-version")
                if !workspace.isPreview && workspace.previewHost == nil {
                    VStack(alignment: .leading, spacing: 8) {
                        updateScope
                        CheckForUpdatesButton(workspace: workspace, updates: updates)
                            .buttonStyle(.desktopFlatProminent)
                            .accessibilityIdentifier("settings-check-for-updates")
                    }
                }
            }
            Section {
                Link(L10n.text("Website"), destination: AidesSite.page()).desktopLink()
                Link("GitHub", destination: AidesSite.repository).desktopLink()
                Link(L10n.text("Changelog"), destination: AidesSite.page("changelog")).desktopLink()
                Link(L10n.text("Aides Help"), destination: AidesSite.page("docs/getting-started")).desktopLink()
            } header: {
                DesktopSectionHeader(L10n.text("Links"))
            }
        }
        .formStyle(.desktopSettings)
    }
}

#if DEBUG
#Preview("General") {
    WorkspaceCanvas(settings: .general)
}

#Preview("Usage & Billing") {
    WorkspaceCanvas(settings: .usage)
}

#Preview("Models") {
    WorkspaceCanvas(settings: .models)
}

#Preview("Appearance") {
    WorkspaceCanvas(settings: .appearance)
        .allowsHitTesting(false)
}

#Preview("Application") {
    WorkspaceCanvas(settings: .application)
        .allowsHitTesting(false)
}
#endif
