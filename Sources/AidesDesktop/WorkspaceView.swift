import AidesCore
import SwiftUI

struct WorkspaceView: View {
    private let windowControlsInset: CGFloat = 39
    private let railWidth: CGFloat = 52
    @Bindable var workspace: Workspace
    let updates: DesktopUpdates
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewState private var showsSettings: Bool
    @ViewState private var settingsPane = SettingsPane.models
    @ViewState private var navigation = WorkspaceNavigation()
    @ViewState private var drafts: [UUID: String] = [:]
    @ViewState private var draftAttachments: [UUID: [ChatFileAttachment]] = [:]
    @ViewState private var unsentChats: [DraftChatLocation: Chat] = [.home: DraftChatLocation.home.makeChat()]
    @ViewState private var createdChatIDs: [UUID: UUID] = [:]
    @ViewState private var creationSheet: CreationSheet?
    @ViewState private var installs = OfficialInstallQueue()
    @ViewState private var showsChatSidebar = true
    @ViewState private var chatSidebarWidthScale: CGFloat = 1
    @ViewState private var showsChatSearch = false
    @ViewState private var cloudDialog: CloudProviderDialog?
    @ViewState private var showsLocalCatalog = false
    @ViewState private var localModels = LocalModelLibrary()

    private var showsModelDialog: Bool { cloudDialog != nil || showsLocalCatalog }
    private var canCreate: Bool { workspace.isConnected && !workspace.isConnectionBusy && !workspace.isWorking }
    private var currentArea: Area? { workspace.state.areas.first { $0.id == navigation.location.areaID } }
    private var scopedChats: [Chat] {
        let projectIDs = Set(workspace.state.projects.map(\.id))
        return workspace.state.chats.filter { navigation.location.contains($0, projectIDs: projectIDs) }
    }

    init(workspace: Workspace, updates: DesktopUpdates) {
        self.workspace = workspace
        self.updates = updates
        let startsInWorkspace = Bundle.main.object(forInfoDictionaryKey: "AidesPreviewStartsInWorkspace") as? Bool ?? false
        _showsSettings = ViewState(initialValue: workspace.isPreview && !startsInWorkspace)
        if workspace.previewHost != nil { _settingsPane = ViewState(initialValue: .components) }
    }

    private var readyForInstall: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil &&
            !workspace.hasPendingTransition && workspace.deviceID != nil
    }

    private func openInstall(_ target: OfficialInstallRequest) {
        guard creationSheet == nil, !showsModelDialog, !workspace.isPreview else { return }
        if workspace.finishedInitialRestore && !readyForInstall {
            workspace.error = L10n.text("Server not ready. Connect and open the link again.")
            return
        }
        installs.open(target, restored: workspace.finishedInitialRestore, connected: readyForInstall)
    }

    var body: some View {
        layeredWorkspace
            .environment(\.reviewOfficialComponent, $installs.review)
            .onOpenURL { url in
                guard let target = OfficialInstallRequest.link(url) else { return }
                NSApp.activate()
                openInstall(target)
            }
            .onChange(of: workspace.finishedInitialRestore) {
                installs.restored(connected: readyForInstall)
            }
            .onChange(of: readyForInstall) {
                if !readyForInstall && workspace.finishedInitialRestore { installs.invalidate() }
            }
            .onChange(of: workspace.workspaceResetRevision) { installs.invalidate() }
            .onChange(of: workspace.deviceID) { old, new in
                if old != nil && old != new { installs.invalidate() }
            }
            .sheet(item: $installs.review) { target in
                OfficialInstallSheet(workspace: workspace, target: target) { area in
                    guard readyForInstall, workspace.state.areas.contains(where: { $0.id == area }) else { return }
                    showsSettings = false
                    showsChatSearch = false
                    navigate(to: .area(area))
                    navigation.show(.areaSettings)
                }
            }
            .alert("Aides", isPresented: Binding(
                get: { !showsModelDialog && creationSheet == nil && workspace.error != nil },
                set: { if !$0 { workspace.error = nil } }
            )) {
                Button(L10n.text("OK")) { workspace.error = nil }
            } message: {
                Text(L10n.error(workspace.error ?? ""))
            }
            .alert(L10n.text("Software Update"), isPresented: Binding(
                get: { updates.manualMessage != nil },
                set: { if !$0 { updates.dismissManualMessage() } }
            )) {
                if updates.hasUpdate {
                    Button(L10n.text("Open Download Page")) { updates.openUpdate() }
                }
                Button(L10n.text("OK"), role: .cancel) { updates.dismissManualMessage() }
            } message: {
                Text(updates.manualMessage ?? "")
            }
            .sheet(item: $creationSheet, onDismiss: { workspace.error = nil }, content: creationForm)
    }

    private var layeredWorkspace: some View {
        workspaceShell
        .overlay {
            WindowSidebarToggle(isExpanded: $showsChatSidebar)
        }
        .disabled(showsSettings || showsChatSearch)
        .allowsHitTesting(!showsSettings && !showsChatSearch)
        .accessibilityHidden(showsSettings || showsChatSearch)
        .overlay {
            if showsChatSearch {
                ChatSearchOverlay(chats: scopedChats, close: { showsChatSearch = false }) { id in
                    showsChatSearch = false
                    selectChat(id)
                }
            }
        }
        .overlay {
            if showsSettings {
                SettingsOverlay(workspace: workspace, updates: updates, pane: $settingsPane,
                                cloudDialog: $cloudDialog,
                                showsLocalCatalog: $showsLocalCatalog, localModels: localModels) {
                    showsSettings = false
                }
                .disabled(showsModelDialog)
                .allowsHitTesting(!showsModelDialog)
                .accessibilityHidden(showsModelDialog)
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .overlay {
            if let cloudDialog {
                CloudProviderModal(workspace: workspace, dialog: cloudDialog) {
                    self.cloudDialog = nil
                }
                .ignoresSafeArea(.container, edges: .top)
            } else if showsLocalCatalog {
                LocalModelCatalogModal(workspace: workspace, library: localModels) {
                    showsLocalCatalog = false
                }
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .onChange(of: workspace.workspaceResetRevision) {
            showsChatSearch = false
            showsLocalCatalog = false
            localModels.reset()
        }
    }

    @ViewBuilder
    private func creationForm(_ sheet: CreationSheet) -> some View {
        switch sheet {
        case .area:
            NewAreaSheet(workspace: workspace) { id in
                navigate(to: .area(id))
            }
        case .project(let areaID):
            NewProjectSheet(workspace: workspace, areaID: areaID)

        }
    }

    private var workspaceShell: some View {
        GeometryReader { geometry in
            let size = ChatSidebarSize(windowWidth: geometry.size.width)
            let sidebarWidth = size.clampedWidth(size.minimum * chatSidebarWidthScale)
            let navigationWidth = railWidth + (showsChatSidebar ? sidebarWidth + 1 : 0)

            ZStack(alignment: .leading) {
                // Lay out the chat once at its destination width. Only the navigation panel slides.
                VStack(spacing: 0) {
                    connectionBanner
                    detailPage
                        .environment(\.chatTimelineWindowHeight, geometry.size.height)
                        .id(workspace.workspaceResetRevision)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.top, showsChatSidebar ? 0 : windowControlsInset)
                .scrollContentBackground(.hidden)
                .frame(width: max(0, geometry.size.width - navigationWidth))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(DesktopSurface.content(in: colorScheme))

                navigationPanel(sidebarWidth: sidebarWidth, navigationWidth: navigationWidth, size: size)
                    .animation(
                        reduceMotion ? nil : .easeOut(duration: 0.18),
                        value: showsChatSidebar
                    )
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: workspace.state.revision, initial: true) {
            reconcileNavigation()
        }
        .onChange(of: workspace.isConnected) {
            reconcileNavigation()
        }
        .onChange(of: workspace.workspaceResetRevision) {
            drafts.removeAll()
            draftAttachments.removeAll()
            unsentChats = [.home: DraftChatLocation.home.makeChat()]
            createdChatIDs.removeAll()
            creationSheet = nil
            navigation = WorkspaceNavigation()
            reconcileNavigation()
        }
    }

    private func navigationPanel(sidebarWidth: CGFloat, navigationWidth: CGFloat, size: ChatSidebarSize) -> some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: windowControlsInset)
            HStack(spacing: 0) {
                navigationRail.zIndex(1)
                HStack(spacing: 0) {
                    if showsChatSidebar {
                        Divider()
                        listSidebar
                            .id(navigation.location)
                            .id(workspace.workspaceResetRevision)
                            .frame(width: sidebarWidth)
                            .transition(.opacity)
                    }
                }
                .frame(width: navigationWidth - railWidth, alignment: .leading)
                .clipped()
                .allowsHitTesting(showsChatSidebar)
            }
        }
        .frame(width: navigationWidth)
        .background(alignment: .leading) {
            DesktopNavigationMaterial()
                .overlay {
                    if colorScheme == .light {
                        Color.white.opacity(0.63)
                    }
                }
                .frame(width: railWidth + sidebarWidth + 1)
                .opacity(showsChatSidebar ? 1 : 0)
                .frame(width: navigationWidth, alignment: .leading)
                .clipped()
                .background(DesktopSurface.content(in: colorScheme))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay(alignment: .trailing) {
            if showsChatSidebar {
                ChatSidebarDivider(width: sidebarWidth, size: size) { width in
                    chatSidebarWidthScale = width / size.minimum
                } collapse: {
                    showsChatSidebar = false
                }
                .offset(x: 6)
                .transition(.opacity)
            }
        }
        .overlayPreferenceValue(SidebarActionHint.self) { hint in
            GeometryReader { geometry in
                if let hint { hint.overlay(in: geometry) }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var listSidebar: some View {
        let location = navigation.location
        let area = currentArea.map { area in
            ChatSidebarArea(
                name: area.name,
                projects: workspace.state.projects.filter { $0.areaID == area.id },
                legacyProjects: workspace.state.projects.filter { $0.areaID == nil },
                workspace: workspace, openSettings: { navigation.show(.areaSettings) },
                newProject: { creationSheet = .project(area.id) },
                adoptProject: { projectID in Task { await workspace.adoptProject(projectID, into: area.id) } }
            )
        }
        return ChatSidebar(
            chats: workspace.isConnected ? scopedChats : [],
            selection: navigation.page?.chatID,
            canEdit: canCreate,
            search: { showsChatSearch = true },
            area: area,
            newChat: { projectID in showComposer(at: .init(location: location, projectID: projectID)) },
            archiveChat: { id in Task { await workspace.archive(id) } },
            openChat: selectChat
        )
    }

    private func navigate(to location: WorkspaceLocation) {
        navigation.navigate(to: location)
        reconcileNavigation()
    }

    private func reconcileNavigation() {
        guard workspace.isConnected else { return }
        navigation.reconcile(areas: workspace.state.areas, projects: workspace.state.projects, chats: workspace.state.chats)
        if navigation.location == .home, navigation.page == nil {
            let isComposing = unsentChats[.home].map {
                $0.modelID != nil || !drafts[$0.id, default: ""].isEmpty || !draftAttachments[$0.id, default: []].isEmpty
            } ?? false
            if !isComposing, let id = scopedChats.last(where: { $0.archivedAt == nil })?.id {
                selectChat(id)
            } else {
                showComposer(at: .home)
            }
        }
    }

    private func selectChat(_ id: UUID) {
        guard scopedChats.contains(where: { $0.id == id }) else { return }
        navigation.show(.chat(id))
    }

    private func showComposer(at destination: DraftChatLocation) {
        if unsentChats[destination] == nil {
            unsentChats[destination] = destination.makeChat()
        }
        navigation.show(.compose(destination))
    }

    private func sendFirstMessage(
        _ message: String, model: ModelProfile, attachments: [ChatFileAttachment],
        from pendingChat: Chat, at destination: DraftChatLocation
    ) async {
        let revision = workspace.workspaceResetRevision
        let title = String(message.prefix(while: { !$0.isNewline }).prefix(72)).trimmed
        guard let id = await workspace.createChat(title.isEmpty ? L10n.text("New Chat") : title,
                                                  areaID: pendingChat.areaID, projectID: pendingChat.projectID,
                                                  id: createdChatIDs[pendingChat.id] ?? pendingChat.id),
              workspace.workspaceResetRevision == revision else { return }
        if id != pendingChat.id { createdChatIDs[pendingChat.id] = id }
        guard await workspace.send(message, in: id, modelID: model.id,
                                   approveCloud: !model.kind.isLocal, attachments: attachments, draftID: pendingChat.id),
              workspace.workspaceResetRevision == revision else { return }
        let latest = drafts.removeValue(forKey: pendingChat.id) ?? message
        let files = draftAttachments.removeValue(forKey: pendingChat.id) ?? attachments
        if latest.trimmed != message { drafts[id] = latest }
        if files.map(\.id) != attachments.map(\.id) { draftAttachments[id] = files }
        createdChatIDs.removeValue(forKey: pendingChat.id)
        unsentChats[destination] = destination.makeChat()
        if navigation.location == destination.location, navigation.page == .compose(destination) {
            selectChat(id)
        }
    }

    @ViewBuilder
    private var connectionBanner: some View {
        if !workspace.isConnected || workspace.connectionError != nil || workspace.hasPendingTransition {
            HStack(alignment: .center, spacing: 10) {
                if workspace.isConnectionBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "wifi.slash").accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(connectionTitle).fontWeight(.medium)
                    if let message = workspace.connectionError {
                        Text(L10n.error(message)).foregroundStyle(.secondary)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                if !workspace.isConnectionBusy {
                    SettingsActions(alignment: .trailing) {
                        Button(L10n.text("Retry")) { Task { await workspace.retryConnection() } }
                        if !workspace.isLocalMode && !workspace.hasPendingTransition {
                            Button(L10n.text("Server & Devices")) {
                                settingsPane = .devices
                                showsSettings = true
                            }
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .disabled(workspace.isWorking)
                }
            }
            .desktopUIFont(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(workspace.connectionError == nil ? Color.primary.opacity(0.045) : .orange.opacity(0.13))
            .accessibilityIdentifier("workspace-connection-status")
            Divider()
        }
    }

    private var connectionTitle: String {
        if workspace.isConnectionBusy {
            return workspace.isLocalMode && !workspace.hasPendingTransition
                ? L10n.text("Starting the local server…") : L10n.text("Connecting to the workspace…")
        }
        return workspace.isLocalMode ? L10n.text("Local server unavailable") : L10n.text("Remote server disconnected")
    }

    private var navigationRail: some View {
        VStack(spacing: 8) {
            NavigationRailButton(L10n.text("Home"), icon: "house.fill", highlighted: navigation.location == .home) {
                navigate(to: .home)
            }
            .accessibilityAddTraits(navigation.location == .home ? .isSelected : [])
            .accessibilityIdentifier("workspace-home")

            Capsule()
                .fill(.secondary.opacity(0.24))
                .frame(width: 18, height: 1)
                .accessibilityHidden(true)

            if !workspace.state.areas.isEmpty {
                ViewThatFits(in: .vertical) {
                    areaButtons.fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        areaButtons
                    }
                    .scrollIndicators(.hidden)
                    .scrollClipDisabled()
                    .mask(alignment: .leading) {
                        Rectangle().padding(.trailing, -280)
                    }
                }
            }

            SidebarContextMenu(items: [
                .init(title: L10n.text("New Area"), symbol: "plus", action: canCreate ? { creationSheet = .area } : nil)
            ])
                .frame(maxWidth: .infinity, minHeight: 28, maxHeight: .infinity)
                .accessibilityHidden(true)

            if updates.hasUpdate {
                NavigationRailButton(L10n.text("Update available"), icon: "arrow.down.circle", highlighted: true, action: updates.openUpdate)
            }

            NavigationRailButton(L10n.text("Settings"), icon: "gearshape", highlighted: showsSettings) {
                if !workspace.isConnected || workspace.connectionError != nil { settingsPane = .devices }
                showsSettings = true
            }
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityIdentifier("workspace-settings")

        }
        .padding(.vertical, 12)
        .frame(width: railWidth)
    }

    private var areaButtons: some View {
        VStack(spacing: 8) {
            ForEach(workspace.state.areas.sorted { $0.sortOrder < $1.sortOrder }) { area in
                let selected = navigation.location == .area(area.id)
                NavigationRailButton(area.name, icon: area.icon.rawValue, highlighted: selected) {
                    navigate(to: .area(area.id))
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("workspace-area-\(area.id.uuidString)")
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var detailPage: some View {
        if workspace.isConnected, let id = navigation.page?.chatID,
           let current = scopedChats.first(where: { $0.id == id }) {
            chatView(current)
        } else if case let .compose(destination) = navigation.page, let draft = unsentChats[destination] {
            chatView(draft, destination: destination)
        } else if let area = currentArea {
            if navigation.page == .areaSettings {
                AreaSettingsView(workspace: workspace, area: area)
                    .id(area.id)
            } else {
                AreaDashboard(workspace: workspace, area: area)
                    .id(area.id)
            }
        } else if let draft = unsentChats[.home] {
            chatView(draft, destination: .home)
        }
    }

    private func chatView(_ chat: Chat, destination: DraftChatLocation? = nil) -> some View {
        let composition = destination.map { destination in
            ChatView.Composition(
                selectModel: { model in unsentChats[destination]?.modelID = model },
                send: { message, model, attachments in
                    await sendFirstMessage(message, model: model, attachments: attachments, from: chat, at: destination)
                }
            )
        }
        return ChatView(
            workspace: workspace, chat: chat,
            draft: Binding(get: { drafts[chat.id, default: ""] }, set: { drafts[chat.id] = $0 }),
            draftAttachments: Binding(
                get: { draftAttachments[chat.id, default: []] }, set: { draftAttachments[chat.id] = $0 }
            ),
            composition: composition
        )
        .id(chat.id)
    }

    private enum CreationSheet: Hashable, Identifiable {
        case area
        case project(UUID)

        var id: Self { self }
    }
}

struct PageHeading: View {
    let title: String
    let description: String?

    init(_ title: String, description: String? = nil) {
        self.title = title
        self.description = description
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).desktopUIFont(.title2, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
            if let description {
                Text(description).desktopUIFont(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

#if DEBUG
extension WorkspaceView {
    init(
        canvasWorkspace: Workspace,
        updates: DesktopUpdates,
        location: WorkspaceLocation,
        page: WorkspacePage?,
        settings: SettingsPane?,
        search: Bool
    ) {
        self.init(workspace: canvasWorkspace, updates: updates)
        var initialNavigation = WorkspaceNavigation()
        initialNavigation.navigate(to: location)
        if let page { initialNavigation.show(page) }
        _navigation = ViewState(initialValue: initialNavigation)
        _showsSettings = ViewState(initialValue: settings != nil)
        _settingsPane = ViewState(initialValue: settings ?? .models)
        _showsChatSearch = ViewState(initialValue: search)
    }
}

#Preview("Home") {
    WorkspaceCanvas()
}

#Preview("Compact window") {
    WorkspaceCanvas(page: .chat(CanvasExamples.homeChat.id), width: 820, height: 550)
}
#endif
