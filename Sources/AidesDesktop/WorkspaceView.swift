import AidesCore
import SwiftUI

struct WorkspaceView: View {
    private let windowControlsInset: CGFloat = 39
    private let railWidth: CGFloat = 52
    @Bindable var workspace: Workspace
    let updates: DesktopUpdates
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var typography
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @ViewState private var presentation = WorkspacePresentation()
    @ViewState private var presentedError: WorkspaceNotice?
    @ViewState private var areaEditor: AreaEditor?
    @ViewState private var archiveRequest: ChatSettingRequest?
    @ViewState private var routeQueue = WorkspaceRouteQueue()
    @ViewState private var noticeSession = UUID()
    @ViewState private var noticeRequest = UUID()
    @ViewState private var pendingNotice: (UUID,UUID,NoticeSelection)?
    @ViewState private var showsSettings: Bool
    @ViewState private var settingsPane = SettingsPane.general
    @ViewState private var setupDeparture: SettingsHistory.Departure?
    @ViewState private var navigation = WorkspaceNavigation()
    @ViewState private var homeReading = HomeAgentReading()
    @ViewState private var homeReview = HomeAgentReview()
    // Each window keeps the explicit continuation separate from both
    // the private Home question and any unsent ordinary chat text.
    @ViewState private var homeEdits: [UUID: HomeTaskDraft] = [:]
    @ViewState private var homeApproval: HomeAgentItem?
    @ViewState private var scrollPositions = [WorkspaceLocation: ScrollPosition]()
    @ViewState private var areaSession: AreaSession?
    @ViewState private var documentRequest: ChatDocumentRequest?
    @ViewState private var drafts: [UUID: String] = [:]
    // Window-local only. Never restore withheld text as a queued follow-up.
    @ViewState private var comparisonOriginals: [UUID: [ComparisonOriginal]] = [:]
    @ViewState private var comparisonGuards: [UUID: ComparisonDraftGuard] = [:]
    @ViewState private var draftDestinations: [UUID: ChatView.DraftDestination] = [:]
    @ViewState private var draftAttachments: [UUID: [ChatFileAttachment]] = [:]
    @ViewState private var unsentChats: [DraftChatLocation: Chat] = [.home: DraftChatLocation.home.makeChat()]
    @ViewState private var createdChatIDs: [UUID: UUID] = [:]
    @ViewState private var creationSheet: CreationSheet?
    @ViewState private var showsComponents = false
    @ViewState private var componentPage = CenterPage.discover
    @ViewState private var installs = OfficialInstallQueue()
    @ViewState private var showsChatSidebar = true
    @ViewState private var chatSidebarWidthScale: CGFloat = ChatSidebarSize.defaultScale
    @ViewState private var showsChatSearch = false
    @ViewState private var chatJump: ChatMessageJump?
    @ViewState private var localModels = LocalModelLibrary()

    private var canCreate: Bool { ChatSession(workspace) != nil && !workspace.isWorking }
    private var allowsWorkspaceCommands: Bool {
        canCreate && !homeReading.presented && !homeReading.research.presented &&
        !showsComponents && !showsSettings && !showsChatSearch &&
        creationSheet == nil && areaEditor == nil && archiveRequest == nil && installs.review == nil &&
        presentedError == nil && homeApproval == nil
    }

    private var currentArea: Area? { workspace.state.areas.first { $0.id == navigation.location.areaID } }
    private var locationTitle: String {
        currentArea.map { SidebarName.area($0, in: workspace.state.areas) } ?? L10n.text("Home")
    }

    private var scope: AreaScope? {
        guard let area = currentArea, let session = ChatSession(workspace) else { return nil }
        return AreaScope(id: area.id, session: session)
    }

    private var active: AreaSession? { areaSession?.scope == scope ? areaSession : nil }
    private var pages: [AreaDestination] { active?.client.destinations() ?? [] }

    private var scopedChats: [Chat] {
        let projectIDs = Set(workspace.state.projects.map(\.id))
        return workspace.state.chats.filter { navigation.location.contains($0, projectIDs: projectIDs) }
    }

    init(workspace: Workspace, updates: DesktopUpdates) {
        self.workspace = workspace
        self.updates = updates
        let startsInWorkspace = Bundle.main.object(forInfoDictionaryKey: "AidesPreviewStartsInWorkspace") as? Bool ?? false
        _showsSettings = ViewState(initialValue: workspace.isPreview && !startsInWorkspace)
        if workspace.isPreview { _settingsPane = ViewState(initialValue: .models) }
        if workspace.previewHost != nil && !startsInWorkspace { _showsComponents = ViewState(initialValue: true) }
    }

    private var readyForInstall: Bool {
        workspace.isConnected && !workspace.isConnectionBusy && workspace.connectionError == nil &&
            !workspace.hasPendingTransition && workspace.deviceID != nil
    }

    private var routeLease: WorkspaceRouteLease { WorkspaceRouteLease(workspace) }

    private func showPage(_ page: WorkspacePage, in area: UUID) {
        if page == .areaSettings {
            guard areaEditor == nil && archiveRequest == nil, workspace.state.areas.contains(where: { $0.id == area }) else { return }
            areaEditor = AreaEditor(id: area, reset: workspace.workspaceResetRevision)
        } else if navigation.location == .area(area) {
            navigation.show(page)
        }
    }

    private func selectPage(_ page: AreaDestination, in area: UUID, lease: WorkspaceRouteLease, manage: Bool) {
        guard lease == routeLease, currentArea?.id == area, !showsSettings, !showsChatSearch,
              !errorBlocked, let client = active?.client, page.matches(client, in: area) else { return }
        if manage {
            guard navigation.page == .component(page.id), let installation = page.installation else { return }
            areaEditor = AreaEditor(id: area, reset: lease.reset, installation: installation)
        } else if navigation.page != .component(page.id) {
            navigation.show(.component(page.id))
        }
    }

    private func requestSetupPage(_ area: UUID, _ page: WorkspacePage) {
        guard readyForInstall, workspace.state.areas.contains(where: { $0.id == area }) else { return }
        route(.openArea(area, page))
    }

    private func openAccounts(_ id: UUID, destination: AccountDestination?) {
        guard workspace.currentWorkspaceID == id, workspace.componentAccountChannel != nil,
              readyForInstall else { return }
        if let destination {
            route(.account(.init(workspace: id, destination: destination)))
        } else {
            route(.pane(.accounts))
        }
    }

    /// A child asks to navigate only after its own draft/approval check.
    /// Finish dismissing the native sheet before presenting its destination.
    private func route(_ target: SettingsHistory.Departure) {
        guard creationSheet == nil, presentedError == nil, archiveRequest == nil,
              setupDeparture == nil, readyForInstall else { return }
        if showsComponents || areaEditor != nil {
            routeQueue.enqueue(target, lease: routeLease)
            if showsComponents { showsComponents = false }
            return
        }
        showsChatSearch = false
        if showsSettings {
            setupDeparture = target
        } else if case .components(nil) = target {
            showsComponents = true
        } else if case .openArea(let area, let page) = target {
            openSetupPage(area, page)
        } else {
            settingsPane = .accounts
            showsSettings = true
            setupDeparture = target
        }
    }

    private func resumeRoute() {
        if let target = routeQueue.take(lease: routeLease) { route(target) }
    }

    private func openSetupPage(_ area: UUID, _ page: WorkspacePage) {
        guard readyForInstall, workspace.state.areas.contains(where: { $0.id == area }) else { return }
        // An editor should leave the caller's chat, list scroll and selection intact.
        if page != .areaSettings { navigate(to: .area(area)) }
        showPage(page, in: area)
    }

    private func openRecord(_ identifier: String, lease: WorkspaceRouteLease) async {
        guard lease == routeLease, presentation.receivesCommands, readyForInstall else { return }
        guard let id = workspace.currentWorkspaceID, let device = workspace.deviceID,
              identifier.hasPrefix("record.\(id).\(device)."), let event = identifier.split(separator:".").last else { return }
        let request = UUID()
        noticeRequest = request
        do {
            let client = ComponentClient(workspace:workspace,area:nil)
            let value = try await client.request("openNotice",["workspace":.string(id.uuidString),"event":.string(String(event))])
            guard !Task.isCancelled, request == noticeRequest, lease == routeLease,
                  presentation.receivesCommands, readyForInstall,
                  let area = UUID(uuidString: value.text("area")),
                  workspace.state.areas.contains(where: { $0.id == area }) else { return }
            guard let notice = NoticeSelection(value) else { throw ComponentPage.Invalid.upgrade }
            pendingNotice = (id,area,notice)
            requestSetupPage(area,.component(value.text("view")))
            highlightNotice()
        } catch {
            guard request == noticeRequest, lease == routeLease, presentation.receivesCommands else { return }
            workspace.error = L10n.text("This reminder is no longer available.")
        }
    }

    private func highlightNotice() {
        guard !showsSettings, let (id,area,notice) = pendingNotice, workspace.currentWorkspaceID == id,
              currentArea?.id == area, navigation.page == .component(notice.view), let active,
              active.client.pages("view").contains(where: { $0.fieldID == notice.view }) else { return }
        active.client.noticeSelection = notice
        pendingNotice = nil
    }

    private func openInstall(_ target: OfficialInstallRequest) {
        guard creationSheet == nil, areaEditor == nil && archiveRequest == nil, presentedError == nil,
              !workspace.isPreview else { return }
        if workspace.finishedInitialRestore && !readyForInstall {
            workspace.error = L10n.text("Server not ready. Connect and open the link again.")
            return
        }
        if showsSettings {
            if setupDeparture == nil { setupDeparture = .components(target.id) }
            return
        }
        installs.open(target, restored: workspace.finishedInitialRestore, connected: readyForInstall)
        if installs.review != nil { showsComponents = true }
    }

    // This handoff is a plain text edit. Never select a model, send a message
    // or replace the user's existing text, attachment selection or settings.
    private func appendExample(_ example: String) {
        guard readyForInstall, !showsSettings, !showsChatSearch else { return }
        let id: UUID
        if let current = navigation.page?.chatID, scopedChats.contains(where: { $0.id == current }) {
            id = current
        } else {
            let location: DraftChatLocation
            if case .compose(let current) = navigation.page { location = current }
            else { location = DraftChatLocation(location: navigation.location, projectID: nil) }
            showComposer(at: location)
            guard let current = unsentChats[location] else { return }
            id = current.id
        }
        guard homeEdits[id] == nil else { return }
        let before = drafts[id] ?? ""
        if before.trimmed.isEmpty {
            draftDestinations[id] = .init(ChatFollowUpTarget.firstUnfinished(in: id, state: workspace.state))
        }
        drafts[id] = before + (before.isEmpty || before.hasSuffix("\n") ? "" : "\n") + example
        showsComponents = false
    }

    private var componentSheet: some View {
        let handoff: ((String) -> Void)? = showsSettings || showsChatSearch ? nil : { appendExample($0) }
        return WorkspaceComponents(workspace: workspace, review: $installs.review,
                                   initialPage: componentPage, area: currentArea?.id,
                                   remember: { componentPage = $0 }, draft: handoff)
            .id(workspace.workspaceResetRevision)
    }

    private var homeSelectionReady: Bool {
        readyForInstall && !workspace.home.isRechecking && !showsSettings && !showsChatSearch &&
            !errorBlocked
    }

    private func resumeHomeSelection() {
        guard workspace.home.pendingSelection != nil, homeSelectionReady, presentation.receivesCommands else { return }
        Task { await workspace.home.resumeSelection() }
    }

    private var workspaceWithHome: some View {
        layeredWorkspace
            .sheet(isPresented: $homeReading.presented, onDismiss: resumeHomeSelection) {
                AideRecords(workspace: workspace, reading: homeReading, open: openHomeSource, editTask: editHomeTask)
                    .managementSheetSize()
            }
            .sheet(isPresented: Binding(get: { homeReading.research.presented }, set: { visible in
                if !visible { homeReading.research.close() }
            }), onDismiss: { homeReading.research.close() }) {
                HomeResearchSheet(workspace: workspace, draft: homeReading.research)
                    .presentationSizing(.fitted)
            }
            .onChange(of: ChatSession(workspace)) {
                homeReading.research.close()
                homeReading.presented = false
            }
            .sheet(item: $homeApproval) { item in
                HomeComponentReview(workspace: workspace, item: item)
            }
            .environment(\.homeReview, homeReview)
            .onReceive(NotificationCenter.default.publisher(for: HomeAgentClient.selected)) { note in
                guard let item = note.object as? HomeAgentItem,
                      navigation.openHomeNotice(item, home: workspace.home, workspace: workspace.currentWorkspaceID,
                                                reader: homeReading, ready: homeSelectionReady && presentation.receivesCommands)
                else { return }
                homeReview.clear()
                documentRequest = nil
            }
            .onChange(of: workspace.home.pendingSelection, initial: true) { resumeHomeSelection() }
            .onChange(of: homeSelectionReady) { resumeHomeSelection() }
    }

    private var workspaceWithComponents: some View {
        workspaceWithHome
            .task(id:noticeSession) { await RecordNotifications.shared.run(workspace) }
            .onChange(of: workspace.deviceID) { noticeSession = UUID() }
            .onChange(of: routeLease) { old, _ in
                // Initial restore owns any queued URL. Once attached, a new
                // lease must never reuse the preceding host's review.
                if old.device != nil { installs.invalidate() }
                homeApproval = nil
                homeReview.clear()
                if old.device != nil && (old.device != routeLease.device || old.workspace != routeLease.workspace) {
                    homeReading = HomeAgentReading()
                    homeEdits.removeAll()
                }
                noticeRequest = UUID()
                pendingNotice = nil
                routeQueue = WorkspaceRouteQueue()
                setupDeparture = nil
            }
            .onChange(of:workspace.isConnected) { noticeSession = UUID() }
            .onReceive(NotificationCenter.default.publisher(for:RecordNotifications.enabled)) { _ in noticeSession = UUID() }
            .onReceive(NotificationCenter.default.publisher(for:RecordNotifications.selected)) { value in
                guard presentation.receivesCommands, let identifier = value.object as? String else { return }
                let lease = routeLease
                Task { await openRecord(identifier, lease: lease) }
            }
            .onChange(of:areaSession?.client.revision) { highlightNotice() }
            .onChange(of:navigation.page) { highlightNotice() }
            .focusedSceneValue(\.manageComponents, WorkspaceChatCommand {
                guard presentation.receivesCommands, !showsChatSearch,
                      areaEditor == nil && archiveRequest == nil, creationSheet == nil, presentedError == nil else { return }
                if showsSettings {
                    if setupDeparture == nil { setupDeparture = .components(nil) }
                } else {
                    showsComponents = true
                }
            })
            .sheet(isPresented: $showsComponents, onDismiss: {
                installs.invalidate()
                resumeRoute()
            }) {
                componentSheet
            }
            .onOpenURL { url in
                guard let target = OfficialInstallRequest.link(url) else { return }
                NSApp.activate()
                openInstall(target)
            }
            .onChange(of: workspace.finishedInitialRestore) {
                installs.restored(connected: readyForInstall)
                if let review = installs.review {
                    if showsSettings {
                        installs.invalidate()
                        if setupDeparture == nil { setupDeparture = .components(review.id) }
                    } else { showsComponents = true }
                }
            }
            .onChange(of: readyForInstall) {
                if !readyForInstall && workspace.finishedInitialRestore { installs.invalidate() }
            }
            .onChange(of: workspace.workspaceResetRevision) {
                installs.invalidate()
                componentPage = .discover
            }
            .onChange(of: workspace.deviceID) { old, new in
                if old != nil && old != new { installs.invalidate() }
            }
    }

    private var errorBlocked: Bool {
        homeReading.presented || homeReading.research.presented ||
            presentedError != nil || showsComponents || creationSheet != nil || areaEditor != nil ||
            archiveRequest != nil || homeApproval != nil
    }

    private func presentError() {
        guard workspace.error != nil else { return }
        var message = workspace.error
        if let claimed = WorkspacePresentation.claimError(&message, active: presentation.receivesCommands, blocked: errorBlocked) {
            workspace.error = message
            presentedError = WorkspaceNotice(message: claimed)
        }
    }

    private var workspaceWithAlerts: some View {
        workspaceWithComponents
            .background { WorkspaceWindowAnchor(owner: presentation).allowsHitTesting(false).accessibilityHidden(true) }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
                presentError()
                resumeHomeSelection()
            }
            .onChange(of: workspace.error, initial: true) { presentError() }
            .onChange(of: errorBlocked) { presentError() }
            .sheet(item: $presentedError, onDismiss: presentError) { notice in
                WorkspaceInformationSheet(message: L10n.error(notice.message))
            }
    }

    var body: some View {
        let lease = routeLease
        workspaceWithAlerts
            .sheet(item: $archiveRequest) { request in
                ChatSettingsSheet(workspace: workspace, request: request)
            }
            .sheet(item: $areaEditor, onDismiss: resumeRoute) { editor in
                if editor.reset == workspace.workspaceResetRevision {
                    ContextSettingsSheet(workspace: workspace, area: editor.id,
                                         installationID: editor.installation?.id,
                                         generation: editor.installation?.generation)
                    .id(editor)
                }
            }
            .onChange(of: workspace.state.areas.map(\.id)) { _, areas in
                if workspace.isConnected, let areaEditor, !areas.contains(areaEditor.id) {
                    self.areaEditor = nil
                }
            }
            .onChange(of: ComponentUpdateHost.current(workspace)) { _, host in
                componentPage = .discover
                updates.hostChanged(to: host)
            }
            .sheet(item: $creationSheet, onDismiss: {
                if workspace.error != Workspace.areaAppearanceWarning { workspace.error = nil }
            }, content: creationForm)
            .environment(\.accountNavigation, AccountNavigation { id, connection in
                guard lease == routeLease else { return }
                openAccounts(id, destination: connection.map(AccountDestination.connection))
            })
            .onReceive(NotificationCenter.default.publisher(for: Notification.Name("Aides.OpenAccount"))) { note in
                guard let id = note.userInfo?["workspaceID"] as? UUID,
                      let account = note.userInfo?["accountID"] as? UUID,
                      presentation.receivesCommands else { return }
                openAccounts(id, destination: .account(account))
            }
            .environment(\.chatMessageNavigation, ChatMessageNavigation { link in
                guard lease == routeLease, ChatSession(workspace) != nil,
                      !showsSettings, !showsComponents, creationSheet == nil, areaEditor == nil && archiveRequest == nil,
                      let destination = ChatMessageNavigation.resolve(link, in: workspace.state) else { return }
                showsChatSearch = false
                navigate(to: destination)
                selectChat(link.chat)
                chatJump = ChatMessageJump(link: link)
            })
            .environment(\.componentSetupNavigation, ComponentSetupNavigation { area, page in
                guard lease == routeLease else { return }
                requestSetupPage(area, page)
            })
            .focusedSceneValue(\.createWorkspaceChat, allowsWorkspaceCommands ? WorkspaceChatCommand {
                guard allowsWorkspaceCommands, presentation.receivesCommands else { return }
                showComposer(at: .init(location: navigation.location, projectID: nil))
            } : nil)
            .modifier(AreaSubscription(workspace: workspace, scope: scope, lease: $areaSession, navigation: $navigation))
    }

    private var searchChat: Chat? {
        switch navigation.page {
        case .chat(let id): scopedChats.first(where: { $0.id == id })
        case .compose(let draft): unsentChats[draft]
        case nil where navigation.location == .home && !offersHome: unsentChats[.home]
        default: nil
        }
    }

    private var layeredWorkspace: some View {
        workspaceShell
        .overlay {
            WindowSidebarToggle(isExpanded: $showsChatSidebar)
        }
        .background { keyboardCommands }
        .managementFocusRestore(coveredBy: showsSettings || showsChatSearch || areaEditor != nil)
        .disabled(showsSettings || showsChatSearch)
        .allowsHitTesting(!showsSettings && !showsChatSearch)
        .accessibilityHidden(showsSettings || showsChatSearch)
        .overlay {
            if showsChatSearch {
                let lease = routeLease
                ChatSearchOverlay(workspace: workspace, chat: searchChat, area: currentArea?.id,
                                  chats: scopedChats, scope: locationTitle,
                                  close: { showsChatSearch = false }) { id in
                    guard showsChatSearch, lease == routeLease, workspace.isConnected,
                          let destination = WorkspaceLocation.searchDestination(chat: id, in: workspace.state)
                    else { return }
                    showsChatSearch = false
                    navigate(to: destination)
                    selectChat(id)
                }
                .accessibilityAddTraits(.isModal)
            }
        }
        .overlay {
            if showsSettings {
                let screen = (presentation.window?.screen ?? NSScreen.main)?.visibleFrame.size
                    ?? CGSize(width: 1200, height: 840)
                SettingsOverlay(workspace: workspace, updates: updates, pane: $settingsPane,
                                lease: routeLease, screen: screen,
                                localModels: localModels, setupDeparture: $setupDeparture) { target in
                    showsSettings = false
                    if case .components(let id) = target {
                        pendingNotice = nil
                        if let id { openInstall(OfficialInstallRequest(id: id)) }
                        else { showsComponents = true }
                    } else if case .openArea(let area, let page) = target {
                        openSetupPage(area, page)
                        highlightNotice()
                    } else {
                        pendingNotice = nil
                    }
                }
                .accessibilityAddTraits(.isModal)
                .ignoresSafeArea(.container, edges: .top)
            }
        }
        .onChange(of: workspace.workspaceResetRevision) {
            setupDeparture = nil
            presentedError = nil
            areaEditor = nil
            archiveRequest = nil
            showsChatSearch = false
            chatJump = nil
            localModels.reset()
        }
    }

    private func cycleArea(_ delta: Int) {
        let destinations: [WorkspaceLocation] = [.home] + Area.ordered(workspace.state.areas).map { .area($0.id) }
        guard let index = destinations.firstIndex(of: navigation.location) else { return }
        navigate(to: destinations[(index + delta + destinations.count) % destinations.count])
    }

    private var keyboardCommands: some View {
        Group {
            Button(L10n.text("New Chat")) {
                showComposer(at: .init(location: navigation.location, projectID: nil))
            }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button(L10n.text("Search chats")) { showsChatSearch = true }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Button(L10n.text("New Area")) { creationSheet = .area }
                .keyboardShortcut("a", modifiers: [.command, .option])
            Button(L10n.text("Previous Area")) { cycleArea(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .option])
            Button(L10n.text("Next Area")) { cycleArea(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .option])
            if let area = currentArea {
                Button(L10n.text("Previous page")) { navigation.cyclePage(-1, pages: pages.map(\.id)) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button(L10n.text("Next page")) { navigation.cyclePage(1, pages: pages.map(\.id)) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Button(L10n.text("New Project")) { creationSheet = .project(area.id) }
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Button(L10n.text("Dashboard")) { navigation.show(.dashboard) }
                    .keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }
        .disabled(!allowsWorkspaceCommands)
        .frame(width: 0, height: 0).clipped().accessibilityHidden(true)
    }

    @ViewBuilder
    private var compactNavigation: some View {
        if !showsChatSidebar {
            let lease = routeLease
            let menuLocation = navigation.location
            HStack {
                Spacer()
                DesktopActionMenu {
                    if let area = currentArea {
                        Button(L10n.text("Dashboard")) {
                            guard lease == routeLease else { return }
                            showPage(.dashboard, in: area.id)
                        }
                        ForEach(pages) { page in
                            Button(page.name) {
                                selectPage(page, in: area.id, lease: lease, manage: false)
                            }
                        }
                        Button(L10n.text("Area Settings")) {
                            guard lease == routeLease, menuLocation == navigation.location else { return }
                            showPage(.areaSettings, in: area.id)
                        }
                        Divider()
                        Button(L10n.text("New Project")) {
                            guard lease == routeLease, canCreate, currentArea?.id == area.id else { return }
                            creationSheet = .project(area.id)
                        }.disabled(!canCreate)
                    }
                    if menuLocation == .home && offersHome {
                        let name = aideName
                        Button {
                            guard lease == routeLease, menuLocation == navigation.location else { return }
                            showHome()
                        } label: {
                            Label {
                                Text(verbatim: name).lineLimit(1).truncationMode(.middle)
                            } icon: {
                                AidesMark().frame(width: 17, height: 17).accessibilityHidden(true)
                            }
                        }
                        .accessibilityIdentifier("compact-home-aide")
                        .accessibilityLabel(Text(verbatim: name))
                        .help(Text(verbatim: AideSetup.defaultName))
                    }
                    Button(L10n.text("New Chat")) {
                        guard lease == routeLease, canCreate, menuLocation == navigation.location else { return }
                        showComposer(at: .init(location: menuLocation, projectID: nil))
                    }.disabled(!canCreate)
                    Button(L10n.text("Search chats")) {
                        guard lease == routeLease, menuLocation == navigation.location else { return }
                        showsChatSearch = true
                    }
                } label: {
                    Label(locationTitle, systemImage: "rectangle.stack")
                        .lineLimit(1).truncationMode(.middle).desktopUIFont(.callout)
                        .foregroundStyle(palette.glyph.color)
                }
                .controlSize(.small)
                .frame(maxWidth: 220, alignment: .trailing)
                .help(locationTitle)
                .accessibilityIdentifier("compact-pages")
            }
            .frame(height: windowControlsInset).padding(.trailing, 20)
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
                    compactNavigation
                    detailPage
                        .environment(\.workspacePageNotice, connectionNotice(width: geometry.size.width - navigationWidth))
                        .environment(\.chatTimelineWindowHeight, geometry.size.height)
                        .id(workspace.workspaceResetRevision)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .scrollContentBackground(.hidden)
                .frame(width: max(0, geometry.size.width - navigationWidth))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .background(palette.surface.color)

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
        .onChange(of: workspace.offersAide) {
            reconcileNavigation()
        }
        .onChange(of: workspace.isConnected) {
            reconcileNavigation()
        }
        .onChange(of: readyForInstall) {
            if readyForInstall { reconcileNavigation() }
        }
        .onChange(of: workspace.workspaceResetRevision) {
            drafts.removeAll()
            comparisonOriginals.removeAll()
            comparisonGuards.removeAll()
            homeEdits.removeAll()
            homeReading = HomeAgentReading()
            homeApproval = nil
            homeReview.clear()
            draftDestinations.removeAll()
            draftAttachments.removeAll()
            unsentChats = [.home: DraftChatLocation.home.makeChat()]
            createdChatIDs.removeAll()
            creationSheet = nil
            navigation = WorkspaceNavigation()
            scrollPositions = [:]
            documentRequest = nil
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
                        palette.edge.color.frame(width: 1)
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
            // Slide a single, full-width material with the panel. Don't resize
            // the blur on every frame of the disclosure animation.
            DesktopNavigationBackground(expanded: showsChatSidebar, reduceTransparency: reduceTransparency,
                                        palette: palette)
                .frame(width: railWidth + sidebarWidth + 1)
                .frame(width: navigationWidth, alignment: .leading)
                .clipped()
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
                if let hint, showsChatSidebar, !showsSettings, !showsChatSearch, !showsComponents {
                    hint.overlay(in: geometry)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var listSidebar: some View {
        let location = navigation.location
        let lease = routeLease
        let area = currentArea.map { area in
            ChatSidebarArea(
                id: area.id, name: locationTitle,
                projects: workspace.state.projects.filter { $0.areaID == area.id },
                legacyProjects: workspace.state.projects.filter { $0.areaID == nil },
                workspace: workspace, pages: pages, current: navigation.page, show: { showPage($0, in: area.id) },
                openPage: { selectPage($0, in: area.id, lease: lease, manage: false) },
                collapsedPages: $navigation.collapsedPages, collapsedProjects: $navigation.collapsedProjects,
                openSettings: { showPage(.areaSettings, in: area.id) },
                newProject: { creationSheet = .project(area.id) },
                adoptProject: { request in
                    Task {
                        guard lease == routeLease, canCreate, location == navigation.location,
                              request.area == area.id, request.current(in: workspace) else { return }
                        await workspace.adoptProject(request.project, into: area.id)
                        guard lease == routeLease, location == navigation.location,
                              workspace.state.projects.contains(where: { $0.id == request.project && $0.areaID == area.id })
                        else { return }
                        navigation.collapsedProjects.remove(request.project)
                        scrollPositions[location, default: ScrollPosition(edge: .top)].scrollTo(id: request.project, anchor: .top)
                    }
                }
            )
        }
        return ChatSidebar(
            chats: workspace.isConnected ? scopedChats : [],
            selection: navigation.page?.chatID,
            canEdit: canCreate,
            search: { showsChatSearch = true },
            area: area, home: homeSidebar, lease: routeLease,
            newChat: { projectID in showComposer(at: .init(location: location, projectID: projectID)) },
            archiveChat: { id in
                guard lease == routeLease, location == navigation.location, allowsWorkspaceCommands,
                      let chat = scopedChats.first(where: { $0.id == id }) else { return }
                archiveRequest = ChatSettingRequest(.archive(chat: id, area: chat.areaID, project: chat.projectID),
                                                    in: workspace)
            },
            openChat: selectChat,
            scroll: Binding(get: { scrollPositions[location] ?? ScrollPosition(edge: .top) },
                            set: { scrollPositions[location] = $0 })
        )
    }

    private var offersHome: Bool {
        navigation.offersHome(supported: workspace.offersAide, reconnecting:
            workspace.isConnected && workspace.connectionError != nil && !workspace.hasPendingTransition)
    }

    private var hasHomeDraft: Bool {
        guard let chat = unsentChats[.home] else { return false }
        return chat.modelID != nil || !drafts[chat.id, default: ""].isEmpty ||
            !draftAttachments[chat.id, default: []].isEmpty || workspace.turnSelections[chat.id] != nil
    }

    private var aideActions: AideActions {
        AideActions(workspace: workspace, reading: homeReading, settings: { openSettings(.homeAgent) })
    }

    private var aideName: String { workspace.state.aideChat?.title ?? AideSetup.defaultName }

    private var homeSidebar: AideSidebar? {
        guard navigation.location == .home, offersHome else { return nil }
        let selected = navigation.page == .homeAgent ||
            workspace.state.aideChat.map { navigation.page == .chat($0.id) } == true
        return AideSidebar(name: aideName, selected: selected, open: showHome,
                           resume: hasHomeDraft ? { showComposer(at: .home) } : nil,
                           draftSelected: navigation.page == .compose(.home))
    }

    private func showHome() {
        guard offersHome else { navigate(to: .home); return }
        documentRequest = nil
        homeReview.clear()
        if let chat = workspace.state.aideChat {
            navigation.navigate(to: .home)
            selectChat(chat.id)
        } else {
            navigation.openHome()
        }
    }

    private func editHomeTask(_ target: ChatFollowUpTarget) {
        let id = target.chatID
        guard homeSelectionReady, target.homeTask != nil,
              target.current(in: workspace),
              let destination = WorkspaceLocation.searchDestination(chat: id, in: workspace.state) else { return }
        guard workspace.pendingFollowUps[id] == nil, workspace.pendingSubmission(in: id) == nil,
              workspace.turnSelections[id] == nil, workspace.projectSelections[id] == nil,
              workspace.files.targets[id] == nil, !workspace.nameDrafts.contains(id),
              documentRequest?.chatID != id, homeEdits[id].map({ $0.target == target || $0.text.isEmpty }) ?? true else {
            homeReading.presented = true
            homeReading.failure = L10n.text("Review the unsent draft or selections in the original chat first.")
            return
        }
        if homeEdits[id]?.target != target || homeEdits[id]?.recovered == true { homeEdits[id] = HomeTaskDraft(target) }
        navigate(to: destination)
        selectChat(id)
        chatJump = ChatMessageJump(link: .init(chat: id, message: target.originMessageID))
    }

    private func openHomeSource(_ item: HomeAgentItem, queued: Bool) {
        guard !homeReading.presented, !showsSettings, !showsChatSearch, !errorBlocked,
              let snapshot = workspace.home.snapshot, snapshot.items.contains(item),
              snapshot.workspaceID == workspace.currentWorkspaceID, ChatSession(workspace) != nil else { return }
        let state = workspace.state
        let pending = queued ? item.queuedSource(in: state) : nil
        guard !queued || pending != nil else { return }
        if let id = item.chatID, let run = item.sourceTask(in: state),
           let destination = WorkspaceLocation.searchDestination(chat: id, in: state) {
            navigate(to: destination)
            selectChat(id)
            // Pending messages live in the queue below the timeline. Jump
            // to the parent and reveal the existing receipt, never its editor.
            if queued { homeReview.requestQueue(item) }
            else if item.receiptID != nil { homeReview.request(item) }
            if let origin = run.inputMessageID {
                chatJump = ChatMessageJump(link: .init(chat: id, message: origin))
            }
        } else if item.kind == .connection, let id = item.connectionID {
            openAccounts(snapshot.workspaceID, destination: .connection(id))
        } else if !workspace.isPreview, !workspace.home.isRechecking, item.isComponentReview(in: state, now: .now) {
            homeApproval = item
        } else {
            homeReading.presented = true
            homeReading.failure = L10n.text("Home has changed. Check the latest items and try again.")
        }
    }

    private func navigate(to location: WorkspaceLocation) {
        homeReview.clear()
        documentRequest = nil
        navigation.navigate(to: location)
        reconcileNavigation()
    }

    private func reconcileNavigation() {
        guard workspace.isConnected else { return }
        navigation.reconcile(areas: workspace.state.areas, projects: workspace.state.projects, chats: workspace.state.chats)
        if navigation.location == .home, navigation.page == nil || navigation.page == .homeAgent {
            guard workspace.connectionError == nil, !workspace.hasPendingTransition else { return }
            if let aide = workspace.state.aideChat {
                selectChat(aide.id)
            } else if workspace.offersAide && navigation.page == .homeAgent {
                return
            } else if workspace.isConnectionBusy {
                return
            } else if !hasHomeDraft, let id = scopedChats.last(where: { $0.archivedAt == nil })?.id {
                selectChat(id)
            } else {
                showComposer(at: .home)
            }
        }
    }

    private func selectChat(_ id: UUID) {
        guard scopedChats.contains(where: { $0.id == id }) else { return }
        if let project = scopedChats.first(where: { $0.id == id })?.projectID {
            navigation.collapsedProjects.remove(project)
        }
        // Both the server response and the paired state stream can finish
        // setup. Transition at this single route change, never on a revision
        // or an ordinary chat selection.
        if navigation.page == .homeAgent, workspace.state.aideChat?.id == id, !reduceMotion {
            withAnimation(.easeInOut(duration: 0.20)) { navigation.show(.chat(id)) }
        } else {
            navigation.show(.chat(id))
        }
    }

    private func showComposer(at destination: DraftChatLocation) {
        if unsentChats[destination] == nil {
            unsentChats[destination] = destination.makeChat()
        }
        navigation.show(.compose(destination))
    }

    private func sendFirstMessage(
        _ message: String, model: ModelProfile, attachments: [ChatFileAttachment],
        approval: ChatSubmissionApproval, from pendingChat: Chat, at destination: DraftChatLocation
    ) async {
        let revision = workspace.workspaceResetRevision
        guard let expected = approval.route, expected.modelID == model.id,
              expected.available(in: workspace.state), workspace.chatRoutesSeen[pendingChat.id] == expected else {
            workspace.error = L10n.lookup(ChatModelProblem.changed.localizedDescription)
            return
        }
        let selection = workspace.turnSelections[pendingChat.id]
        guard !workspace.hasRetiredSources(in: pendingChat.id) else {
            workspace.error = Workspace.expiredSourcesNotice
            return
        }
        guard selection?.stagesHostTools != true else {
            workspace.error = TurnSelection.retiredToolsNotice
            return
        }
        guard workspace.acceptsInput(approval.reviewedSelection ?? selection) else {
            workspace.error = Workspace.inputPolicyNotice
            return
        }
        guard !workspace.hasChange(in: pendingChat.id), approval.changeChoice == nil else {
            workspace.error = WorkspaceLookup.unavailableRequest
            return
        }
        let baseline = ChatReviewBaseline(selection)
        let protection = comparisonGuards[pendingChat.id] ?? ComparisonDraftGuard()
        let reviewed = protection.active || approval.shared != nil
        let original = reviewed ? drafts[pendingChat.id] : nil
        guard protection.accepts(approval, original: original ?? "") else {
            workspace.error = ChatComparisonReview.changed
            return
        }
        guard !workspace.hasRetiredName(in: pendingChat.id) else { return }
        if let comparison = approval.comparison {
            guard let original, comparison.matchesOriginal(original), message.utf8.elementsEqual(comparison.text.utf8)
            else { workspace.error = ChatComparisonReview.changed; return }
        }
        let request = ChatRequest.opening(message, in: pendingChat,
            id: createdChatIDs[pendingChat.id] ?? pendingChat.id,
            selection: approval.reviewedSelection ?? selection, attached: !attachments.isEmpty)
        let creating = !workspace.state.chats.contains { $0.id == request.id }
        guard let id = await workspace.createChat(request),
              workspace.workspaceResetRevision == revision else { return }
        // Creation has its own receipt. A rejected first message leaves
        // this empty chat without a model until the user submits again.
        if creating { createdChatIDs[pendingChat.id] = id }
        guard workspace.chatRoutesSeen[pendingChat.id] == expected, expected.available(in: workspace.state) else {
            workspace.error = L10n.lookup(ChatModelProblem.changed.localizedDescription)
            return
        }
        if reviewed {
            guard (comparisonGuards[pendingChat.id] ?? ComparisonDraftGuard()) == protection,
                  let current = drafts[pendingChat.id], protection.accepts(approval, original: current),
                  (draftAttachments[pendingChat.id] ?? []).isEmpty else {
                workspace.error = ChatComparisonReview.changed
                return
            }
        }
        guard baseline.matches(workspace.turnSelections[pendingChat.id]) else {
            workspace.error = L10n.text("This chat’s sources changed in another window. Close and review them again.")
            return
        }
        guard await workspace.send(message, in: id, modelID: model.id,
                                   approveCloud: !model.kind.isLocal, attachments: attachments,
                                   draftID: pendingChat.id, approval: approval),
              workspace.workspaceResetRevision == revision else { return }
        if let original, approval.comparison?.hasWithheld == true {
            comparisonOriginals[id, default: []].append(protection.copy(original))
        }
        let latest = drafts.removeValue(forKey: pendingChat.id) ?? original ?? message
        let remainingGuard = comparisonGuards.removeValue(forKey: pendingChat.id)
        let intended = draftDestinations.removeValue(forKey: pendingChat.id)
        let files = draftAttachments.removeValue(forKey: pendingChat.id) ?? attachments
        if let original {
            if !latest.utf8.elementsEqual(original.utf8) {
                comparisonGuards[id] = remainingGuard
                drafts[id] = latest
                draftDestinations[id] = intended
            }
        } else if latest.trimmed != message {
            comparisonGuards[id] = remainingGuard
            drafts[id] = latest
            draftDestinations[id] = intended
        }
        if files.map(\.id) != attachments.map(\.id) { draftAttachments[id] = files }
        createdChatIDs.removeValue(forKey: pendingChat.id)
        unsentChats[destination] = destination.makeChat()
        if navigation.location == destination.location, navigation.page == .compose(destination) {
            selectChat(id)
        }
    }

    private func connectionNotice(width: CGFloat) -> AnyView? {
        guard !workspace.isConnected || workspace.connectionError != nil || workspace.hasPendingTransition else { return nil }
        return AnyView(VStack(spacing: 0) {
            let stacked = width < max(520, typography.uiSize * 38)
            let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                                 : AnyLayout(HStackLayout(spacing: 10))
            layout {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    if workspace.isConnectionBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "wifi.slash").accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(connectionTitle).fontWeight(.medium)
                        if let message = workspace.connectionError, L10n.error(message) != connectionTitle {
                            Text(L10n.error(message)).foregroundStyle(palette.warning)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if !workspace.isConnectionBusy {
                    SettingsActions(alignment: stacked ? .leading : .trailing) {
                        LocalPairingRecoveryButton(workspace: workspace)
                        Button(workspace.hasPendingTransition ? L10n.text("Resume switch") : L10n.text("Retry")) {
                            Task { await workspace.retryConnection() }
                        }
                        if !workspace.isLocalMode && !workspace.hasPendingTransition {
                            Button(L10n.text("Server")) {
                                openSettings(.server)
                            }
                        }
                    }
                    .fixedSize(horizontal: !stacked, vertical: false)
                    .disabled(workspace.isWorking)
                }
            }
            .desktopUIFont(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(palette.shade.color)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("workspace-connection-status")
            palette.edge.color.frame(height: 1)
        })
    }

    private var connectionTitle: String {
        if workspace.localRecovery != nil && !workspace.hasPendingTransition { return L10n.text("Pairing required") }
        if workspace.isConnectionBusy {
            return workspace.isLocalMode && !workspace.hasPendingTransition
                ? L10n.text("Starting the local server…") : L10n.text("Connecting to the workspace…")
        }
        if workspace.hasPendingTransition {
            return L10n.text("Workspace switch incomplete")
        }
        if workspace.isConnected {
            return L10n.text("Check your workspace connection")
        }
        return workspace.isLocalMode ? L10n.text("Local server unavailable") : L10n.text("Remote server disconnected")
    }

    private func openSettings(_ requested: SettingsPane) {
        guard !showsChatSearch, !showsComponents, creationSheet == nil, areaEditor == nil && archiveRequest == nil else { return }
        let target = requested.entry(connected: ChatSession(workspace) != nil, preview: workspace.isPreview,
                                     previewHost: workspace.previewHost != nil)
        if showsSettings {
            setupDeparture = .pane(target)
        } else {
            settingsPane = target
            showsSettings = true
        }
    }

    private var navigationRail: some View {
        VStack(spacing: 8) {
            NavigationRailButton(L10n.text("Home"), icon: "house.fill", highlighted: navigation.location == .home,
                                 action: showHome)
            .accessibilityAddTraits(navigation.location == .home ? .isSelected : [])
            .accessibilityIdentifier("workspace-home")

            Capsule()
                .fill(palette.edge.color)
                .frame(width: 18, height: 1)
                .accessibilityHidden(true)

            Group {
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

            NavigationRailButton(L10n.text("New Area"), icon: "plus") { creationSheet = .area }
                .disabled(!canCreate)
                .accessibilityIdentifier("workspace-new-area")

            SidebarContextMenu(items: [
                .init(title: L10n.text("New Area"), symbol: "plus", action: canCreate ? { creationSheet = .area } : nil)
            ], scope: .init(lease: routeLease, area: nil))
                .frame(maxWidth: .infinity, minHeight: 28, maxHeight: .infinity)
                .accessibilityHidden(true)

            if updates.hasUpdate {
                NavigationRailButton(L10n.text("Update available"), icon: "arrow.down.circle", highlighted: true, action: updates.openUpdate)
            }

            NavigationRailButton(L10n.text("Components"), icon: "square.stack.3d.up", highlighted: showsComponents) {
                showsComponents = true
            }
            .accessibilityIdentifier("workspace-components")
            NavigationRailButton(L10n.text("Settings"), icon: "gearshape", highlighted: showsSettings) {
                openSettings(ChatSession(workspace) == nil ? .server : settingsPane)
            }
            .keyboardShortcut(",", modifiers: .command)
            .accessibilityIdentifier("workspace-settings")

        }
        .padding(.vertical, 12)
        .frame(width: railWidth)
    }

    private func moveFromMenu(_ id: UUID, up: Bool, order: [Area], lease: WorkspaceRouteLease) {
        Task {
            guard lease == routeLease, canCreate,
                  Area.ordered(workspace.state.areas).map(\.id) == order.map(\.id) else { return }
            await workspace.moveArea(id, up: up)
        }
    }

    private var areaButtons: some View {
        VStack(spacing: 8) {
            let ordered = Area.ordered(workspace.state.areas)
            let lease = routeLease
            ForEach(ordered) { area in
                let selected = navigation.location == .area(area.id)
                NavigationRailButton(SidebarName.area(area, in: ordered), icon: area.icon.displaySymbol, highlighted: selected,
                                     tint: area.tint == .monochrome ? nil : palette.areaIcon(area.tint).color) {
                    navigate(to: .area(area.id))
                }
                .contextMenu {
                    Button {
                        guard lease == routeLease else { return }
                        showPage(.areaSettings, in: area.id)
                    } label: { Label(L10n.text("Area Settings"), systemImage: "gearshape") }
                    Button { moveFromMenu(area.id, up: true, order: ordered, lease: lease) } label: {
                        Label(L10n.text("Move up"), systemImage: "arrow.up")
                    }.disabled(!canCreate || area.id == ordered.first?.id)
                    Button { moveFromMenu(area.id, up: false, order: ordered, lease: lease) } label: {
                        Label(L10n.text("Move down"), systemImage: "arrow.down")
                    }.disabled(!canCreate || area.id == ordered.last?.id)
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("workspace-area-\(area.id.uuidString)")
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private var detailPage: some View {
        // Keep this exhaustive. Every destination owns a WorkspacePageLayout
        // or the equivalent chat overlay, including while a session reconnects.
        switch navigation.page {
        case .homeAgent:
            AideSetupPage(workspace: workspace, manageModels: manageModels, records: aideActions) { [lease = routeLease] chat in
                guard lease == routeLease, navigation.page == .homeAgent,
                      workspace.state.aideChat?.id == chat.id else { return }
                selectChat(chat.id)
            }
            // Finish fading the form before showing the greeting. The two
            // titles and the two sets of controls occupy the same coordinates.
            .transition(reduceMotion ? .identity : .asymmetric(
                insertion: .identity, removal: .opacity.animation(.easeIn(duration: 0.09))))
        case .chat(let id):
            if workspace.isConnected, let current = scopedChats.first(where: { $0.id == id }) {
                chatView(current)
                    .transition(current.isAide && !reduceMotion ? .asymmetric(
                        insertion: .opacity.animation(.easeOut(duration: 0.11).delay(0.09)),
                        removal: .identity) : .identity)
            } else {
                defaultPage
            }
        case .compose(let destination):
            if let draft = unsentChats[destination] {
                chatView(draft, destination: destination)
            } else {
                defaultPage
            }
        case .component, .dashboard, .areaSettings:
            areaPage
        case nil:
            if navigation.location == .home, let chat = workspace.state.aideChat {
                pendingPage(chat.title)
            } else {
                defaultPage
            }
        }
    }

    @ViewBuilder
    private var defaultPage: some View {
        switch navigation.location {
        case .area:
            areaPage
        case .home:
            if let draft = unsentChats[.home] {
                chatView(draft, destination: .home)
            } else {
                pendingPage(L10n.text("New Chat"))
            }
        }
    }

    private func pendingPage(_ title: String) -> some View {
        WorkspacePageLayout(title) {} content: {
            if workspace.isConnected {
                ProgressView().controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private var areaPage: some View {
        if let area = currentArea, let active {
            AreaDashboard(workspace: workspace, area: area, session: active,
                selection: navigation.page, show: { showPage($0, in: area.id) },
                openSettings: { showsComponents = true },
                managePage: { [lease = routeLease] page in
                    guard self.active === active else { return }
                    selectPage(page, in: area.id, lease: lease, manage: true)
                })
                .id(active.scope.id)
                // Only a child with an explicit active binding may hand off Area content.
                .environment(\.selectionSource,ComponentJSON.null)
                .environment(\.selectionContext, areaSelection(active))
                .environment(\.recordOffer, { offer in
                    guard self.active === active, navigation.location.areaID == area.id,
                          let id = UUID(uuidString:offer.text("token")) else { return }
                    let location = DraftChatLocation(location:.area(area.id),projectID:nil)
                    showComposer(at:location)
                    if let chat = unsentChats[location] {
                        documentRequest = ChatDocumentRequest(document:id,version:0,chatID:chat.id,offer:offer,
                            offerSession:active.scope.session, offerRevision:active.client.revision)
                    }
                })
                .environment(\.componentReference, { id, version in
                    guard self.active === active, navigation.location.areaID == area.id else { return }
                    let location = DraftChatLocation(location: .area(area.id), projectID: nil)
                    showComposer(at: location)
                    if let chat = unsentChats[location] {
                        documentRequest = ChatDocumentRequest(document: id, version: version, chatID: chat.id)
                    }
                })
        } else {
            if case .component = navigation.page {
                pendingPage(L10n.text("Components"))
            } else {
                pendingPage(L10n.text("Dashboard"))
            }
        }
    }

    private func areaSelection(_ session: AreaSession) -> SelectionContext {
        let page = navigation.page
        let location = DraftChatLocation(location:.area(session.scope.id),projectID:nil)
        let valid = { @MainActor in
            self.active === session && navigation.page == page && navigation.location == location.location
        }
        return SelectionContext(workspace:workspace,workspaceID:workspace.currentWorkspaceID,client:session.client,ask:{ attachment in
            guard valid(), !workspace.isWorking else { throw CancellationError() }
            let chat = unsentChats[location] ?? location.makeChat()
            guard workspace.turnSelections[chat.id]?.stagesHostTools != true else {
                throw ServerError.response(status: 409, message: TurnSelection.retiredToolsNotice)
            }
            guard !workspace.nameDrafts.contains(chat.id), workspace.turnSelections[chat.id]?.messageOnly != true else {
                throw ServerError.response(status: 409, message: L10n.text("Only this message cannot be combined with other sources or actions."))
            }
            let files = (draftAttachments[chat.id] ?? []) + [attachment]
            try ChatFileAttachment.validate(files)
            unsentChats[location] = chat
            draftAttachments[chat.id] = files
            showComposer(at:location)
        },active:valid)
    }

    private func chatSelection(_ chat: Chat, destination: DraftChatLocation?) -> SelectionContext {
        let valid = { @MainActor in
            guard homeEdits[chat.id] == nil else { return false }
            if let destination {
                return navigation.page == .compose(destination) && unsentChats[destination]?.id == chat.id
            }
            return navigation.page == .chat(chat.id) && scopedChats.contains {
                $0.id == chat.id && $0.areaID == chat.areaID && $0.projectID == chat.projectID &&
                    $0.archivedAt == chat.archivedAt
            }
        }
        let client = chat.projectID == nil && active?.client.area == chat.areaID ? active?.client : nil
        let attach: @MainActor (ChatFileAttachment) throws -> Void = { attachment in
            guard valid(), chat.archivedAt == nil, !workspace.isWorking else { throw CancellationError() }
            guard workspace.turnSelections[chat.id]?.stagesHostTools != true else {
                throw ServerError.response(status: 409, message: TurnSelection.retiredToolsNotice)
            }
            guard !workspace.nameDrafts.contains(chat.id), workspace.turnSelections[chat.id]?.messageOnly != true else {
                throw ServerError.response(status: 409, message: L10n.text("Only this message cannot be combined with other sources or actions."))
            }
            let files = (draftAttachments[chat.id] ?? []) + [attachment]
            try ChatFileAttachment.validate(files)
            draftAttachments[chat.id] = files
        }
        return SelectionContext(workspace:workspace,workspaceID:workspace.currentWorkspaceID,client:client,ask:chat.archivedAt == nil ? attach : nil,active:valid)
    }

    private func manageModels(_ setup: ChatModelSetup) {
        guard !showsSettings, ChatSession(workspace) != nil else { return }
        openSettings(.models)
        guard showsSettings, settingsPane == .models else { return }
        switch setup {
        case .manage: break
        case .cloud: setupDeparture = .model(.add)
        case .local: setupDeparture = .model(.catalog)
        }
    }

    private func chatView(_ chat: Chat, destination: DraftChatLocation? = nil) -> some View {
        let composition = destination.map { destination in
            ChatView.Composition(
                selectModel: { model in unsentChats[destination]?.modelID = model },
                send: { message, model, attachments, approval in
                    await sendFirstMessage(message, model: model, attachments: attachments, approval: approval,
                                           from: chat, at: destination)
                },
                createdID: createdChatIDs[chat.id]
            )
        }
        let edit = homeEdits[chat.id]
        let text = Binding<String>(get: { drafts[chat.id, default: ""] }, set: {
            drafts[chat.id] = $0
            if $0.isEmpty { draftDestinations[chat.id] = nil }
        })
        return ChatView(
            workspace: workspace, chat: chat,
            draft: edit?.binding ?? text,
            draftAttachments: edit == nil ? Binding(
                get: { draftAttachments[chat.id, default: []] }, set: { draftAttachments[chat.id] = $0 }
            ) : .constant([]),
            composition: composition,
            draftDestination: edit == nil ? Binding(get: { draftDestinations[chat.id] }, set: { draftDestinations[chat.id] = $0 }) : nil,
            comparisonOriginals: Binding(get: { comparisonOriginals[chat.id, default: []] },
                                         set: { comparisonOriginals[chat.id] = $0 }),
            comparisonGuard: edit == nil ? Binding(get: { comparisonGuards[chat.id] ?? ComparisonDraftGuard() },
                                                   set: { comparisonGuards[chat.id] = $0 }) : nil,
            homeDraft: edit,
            finishHomeEdit: { sent in
                guard let edit, homeEdits[chat.id] === edit else { return }
                homeEdits[chat.id] = nil
                if !sent, navigation.page == .chat(chat.id) { showHome() }
            },
            manageModels: manageModels,
            aideActions: chat.isAide ? aideActions : nil,
            documentRequest: $documentRequest, chatJump: $chatJump
        )
        .environment(\.homeChatPosition, edit == nil && navigation.location == .home && offersHome
                     ? homeReading.ordinaryPosition(for: chat.id) : nil)
        .environment(\.selectionContext, chatSelection(chat,destination:destination))
        // The departing view saves geometry and editor selection on disappear.
        // Its environment must still belong to the departing conversation.
        .id(edit?.id ?? chat.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { ChatPaper(palette: palette).equatable() }
    }

    private struct AreaEditor: Hashable, Identifiable {
        let id: UUID
        let reset: Int
        var installation: ContextInstallation?
    }

    private enum CreationSheet: Hashable, Identifiable {
        case area
        case project(UUID)

        var id: Self { self }
    }
}

struct PageHeading: View {
    @Environment(\.desktopPalette) private var palette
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
                Text(description).desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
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
        search: Bool,
        home: HomeAgentReading? = nil,
        chatDrafts: [UUID: String] = [:],
        previewSession: AreaSession? = nil
    ) {
        self.init(workspace: canvasWorkspace, updates: updates)
        var initialNavigation = WorkspaceNavigation()
        initialNavigation.navigate(to: location)
        if page == .areaSettings, let area = location.areaID {
            _areaEditor = ViewState(initialValue: AreaEditor(id: area, reset: canvasWorkspace.workspaceResetRevision))
        } else if let page { initialNavigation.show(page) }
        if case .compose(let target) = page, target != .home {
            _unsentChats = ViewState(initialValue: [.home: DraftChatLocation.home.makeChat(), target: target.makeChat()])
        }
        _navigation = ViewState(initialValue: initialNavigation)
        _showsSettings = ViewState(initialValue: settings != nil)
        _settingsPane = ViewState(initialValue: settings ?? .models)
        _showsChatSearch = ViewState(initialValue: search)
        if canvasWorkspace.isPreview, let previewSession {
            _areaSession = ViewState(initialValue: previewSession)
        }
        if let home { _homeReading = ViewState(initialValue: home) }
        if !chatDrafts.isEmpty { _drafts = ViewState(initialValue: chatDrafts) }
    }
}

#Preview("Home") {
    WorkspaceCanvas()
}

#Preview("Compact window") {
    WorkspaceCanvas(page: .chat(CanvasExamples.homeChat.id), width: 820, height: 550)
}
#endif
