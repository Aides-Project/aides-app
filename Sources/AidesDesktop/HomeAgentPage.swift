import AidesCore
import SwiftUI

struct HomeAgentPage: View {
    let workspace: Workspace
    @Bindable var reading: HomeAgentReading
    let covered: Bool
    let settings: () -> Void
    let open: (HomeAgentItem, Bool) -> Void
    var editTask: ((ChatFollowUpTarget) -> Void)? = nil
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.chatMessageNavigation) private var chatNavigation
    @ViewState private var focus = ChatComposerFocus()
    @FocusState private var scopeToggleFocused: Bool
    @ViewState private var mounted = false
    @ViewState private var removing: UUID?
    @ViewState private var order: [String]?
    @ViewState private var readingBelowTop = false
    @ViewState private var contentHeight: CGFloat = 0
    @ViewState private var shortWindow = false
    @ViewState private var compactActions = true
    @ViewState private var settled = LayoutState()
    private var checking: Bool { workspace.home.isRechecking }

    /// Only shape, never cached text, during an authorization refresh.
    private struct LayoutState: Equatable {
        var quiet = false
        var pending = 0
        var hasConversations = false
        var archived = false
        var offersResearch = false
    }

    private var metrics: ChatReadingMetrics { ChatReadingMetrics(type) }
    private var visible: Bool { mounted && active && !covered && !reading.history && !reading.managing }
    private var session: WorkspaceRouteLease { WorkspaceRouteLease(workspace) }
    private var sending: Bool { reading.sending }
    private var selected: Bool { reading.target != .init() }

    var body: some View {
        let live = activeSnapshot
        let layout = live.map(pageLayout)
        WorkspacePageLayout(pageTitle(live), id: "home-agent-header") {
            if let layout { headerActions(layout) }
        } content: {
            Group {
                if let live, let layout {
                    page(live, shape: layout)
                } else if restoring {
                    ProgressView(L10n.text("Checking the workspace…")).controlSize(.small)
                } else if workspace.connectionError != nil || !workspace.isConnected || workspace.home.loadFailed {
                    unverified
                } else if workspace.home.snapshot?.settings.enabled == false {
                    VStack(spacing: 12) {
                        Text(L10n.text("Home Agent is off."))
                        Button(L10n.text("Home Agent settings"), action: settings)
                            .buttonStyle(.desktopFlatProminent)
                    }
                } else {
                    ProgressView(L10n.text("Checking the workspace…")).controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { paper }
        .onGeometryChange(for: Bool.self) { [em = type.uiSize] in $0.size.width < em * 50 } action: { compactActions = $0 }
        .onGeometryChange(for: Bool.self) { $0.size.height < 620 } action: { shortWindow = $0 }
        .privacySensitive()
        .sheet(isPresented: Binding(get: { reading.research.presented }, set: { visible in
            if !visible { reading.research.close() }
        }), onDismiss: { reading.research.close() }) {
            HomeResearchSheet(workspace: workspace, draft: reading.research)
                .presentationSizing(.fitted)
        }
        .onChange(of: session) { reading.research.close() }
        .onAppear { mounted = true }
        .onChange(of: visible, initial: true) { workspace.home.setVisible(visible, window: reading.window) }
        .onDisappear {
            mounted = false
            workspace.home.setVisible(false, window: reading.window)
        }
        .onExitCommand {
            if reading.scopeEdit != nil {
                reading.scopeEdit = nil
                if !focus.isFocused { scopeToggleFocused = true }
            } else if reading.expanded != nil { reading.expanded = nil }
            else { reading.overview() }
        }
        .onChange(of: scopeStillCurrent, initial: true) { _, current in
            if !current { reading.scopeEdit = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("home-agent-page")
    }

    private var scopeStillCurrent: Bool {
        guard let edit = reading.scopeEdit, !checking else { return true }
        guard let snapshot = workspace.home.snapshot, let scope = reading.scopeCorrection(in: snapshot) else { return false }
        return scope.acceptsSelection(edit)
    }

    /// Keep only the user's own unsent text. A cached source, an old answer
    /// and the ordinary chat composer are all inappropriate until rechecked.
    private var unverified: some View {
        VStack(spacing: 14) {
            if workspace.home.loadFailed {
                HomeAgentUnavailable(workspace: workspace)
            } else {
                Text(L10n.text("Home will check again when the host reconnects."))
                    .desktopUIFont(.body).multilineTextAlignment(.center)
            }
            ChatComposerCard(focused: focus.isFocused) {
                ChatComposerInput(text: reading.text(for: reading.target),
                                  placeholder: L10n.text("Keep writing your draft…"),
                                  fontSize: type.contentSize, send: {}, focus: focus)
                    .id(reading.target)
                    .accessibilityIdentifier("home-agent-offline-draft")
                Text(L10n.text("Sending is unavailable until Home checks the workspace."))
                    .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var paper: some View {
        Canvas { context, size in
            guard !palette.increased else { return }
            var marks = Path()
            for x in stride(from: CGFloat(9), to: size.width, by: 18) {
                for y in stride(from: CGFloat(9), to: size.height, by: 18) {
                    marks.addEllipse(in: CGRect(x: x, y: y, width: 1.3, height: 1.3))
                }
            }
            context.fill(marks, with: .color(palette.edge.color))
        }
        .background(palette.surface.color)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var restoring: Bool {
        workspace.hasPendingTransition || !workspace.finishedInitialRestore && !workspace.isPreview && !workspace.isConnected
    }

    private var activeSnapshot: HomeAgentSnapshot? {
        guard !restoring, workspace.connectionError == nil, workspace.isConnected, !workspace.home.loadFailed,
              let snapshot = workspace.home.snapshot, snapshot.settings.enabled else { return nil }
        return snapshot
    }

    private func pageTitle(_ snapshot: HomeAgentSnapshot?) -> String {
        if snapshot != nil {
            if reading.history { return L10n.text("Home conversations") }
            if reading.managing { return L10n.text("Manage") }
        }
        return L10n.text("Inbox")
    }

    private func pageLayout(_ snapshot: HomeAgentSnapshot) -> LayoutState {
        if checking { return settled }
        let conversation = reading.conversation(in: snapshot)
        let admitted = Set(order ?? snapshot.items.map(\.id))
        let pending = snapshot.items.filter { !admitted.contains($0.id) }.count
        return LayoutState(
            quiet: (snapshot.items.isEmpty || admitted.isEmpty) && snapshot.snoozed.isEmpty && !selected &&
                !reading.history && !reading.managing && snapshot.settings.pausedUntil == nil,
            pending: pending, hasConversations: !snapshot.conversations.isEmpty,
            archived: conversation?.archived == true, offersResearch: snapshot.research != nil)
    }

    private func page(_ snapshot: HomeAgentSnapshot, shape: LayoutState) -> some View {
        let conversation = reading.conversation(in: snapshot)
        let nextPage = reading.history || reading.managing ? nil : conversation.flatMap { snapshot.nextTaskPage($0.id) }
        return VStack(spacing: 0) {
            if shape.quiet {
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: shortWindow ? 12 : 18) {
                        if checking {
                            Color.clear.frame(height: contentHeight).accessibilityHidden(true)
                        } else if reading.history {
                            history(snapshot)
                        } else if reading.managing {
                            management(snapshot)
                        } else if !reading.valid(in: snapshot) {
                            unavailable(snapshot)
                        } else if selected {
                            if let item = reading.item(in: snapshot) { row(item, in: snapshot, primary: true) }
                            if let conversation { transcript(conversation, in: snapshot) }
                        } else {
                            overview(snapshot)
                        }
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                        if !checking { contentHeight = height }
                    }
                    .scrollTargetLayout()
                    .frame(maxWidth: metrics.columnWidth, alignment: .leading)
                    .padding(.horizontal, 28)
                    .padding(.top, shortWindow ? 12 : 24)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity)
                }
                .scrollPosition(checking ? .constant(reading.scroll.wrappedValue) : reading.scroll)
                .onScrollGeometryChange(for: Bool.self) { $0.contentOffset.y > 2 } action: { _, below in
                    readingBelowTop = below
                }
                .mask {
                    // The fixed next-page button already separates a task list
                    // from the editor. Keep the row just above it fully opaque.
                    VStack(spacing: 0) {
                        Color.black
                        if nextPage == nil && shortWindow && !reduceTransparency && !palette.increased {
                            LinearGradient(colors: [.black, .black.opacity(0.08), .clear],
                                           startPoint: .top, endPoint: .bottom)
                                .frame(height: 24)
                        }
                    }
                }
            }
            if let failure = reading.failure {
                Text(verbatim: failure).desktopUIFont(.callout)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 28)
            }
            if !reading.history && !reading.managing && !shape.archived {
                if !selected, !snapshot.taskListChoices.isEmpty {
                    let lease = session
                    let id = snapshot.workspaceID
                    let revision = snapshot.revision
                    HomeAgentTaskListMenu(choices: snapshot.taskListChoices) { status in
                        listTasks(.start(status: status, revision: revision), in: nil, workspaceID: id, lease: lease)
                    }
                    .frame(maxWidth: 736)
                    .padding(.horizontal, 28)
                    .disabled(checking || covered || sending)
                } else if let thread = conversation?.id, let query = nextPage {
                    let lease = session
                    let id = snapshot.workspaceID
                    Button(L10n.text("View next page")) {
                        listTasks(query, in: thread, workspaceID: id, lease: lease)
                    }
                    .desktopLink()
                    .disabled(checking || covered || sending)
                    .accessibilityIdentifier("home-agent-tasks-more")
                    .frame(maxWidth: 736, alignment: .leading)
                    .padding(.horizontal, 28)
                }
                composer(snapshot, hasItems: snapshot.items.count > shape.pending).padding(.top, 6)
            }
            if shape.quiet { Spacer() }
        }
        .onChange(of: shape, initial: true) { _, layout in settled = layout }
        .onChange(of: checking ? nil : snapshot.items.map(\.id), initial: true) { _, current in
            guard let ids = current else { return }
            if order == nil || (!focus.isFocused && reading.draft.isEmpty && reading.expanded == nil && !selected && !readingBelowTop) {
                order = ids
            }
        }
        .confirmationDialog(L10n.text("Delete Home conversation?"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { id in
            Button(L10n.text("Delete"), role: .destructive) { manage(.delete, id: id, snapshot: snapshot) }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { _ in Text(L10n.text("The original task and ordinary chats will stay in place.")) }
    }

    private func headerActions(_ shape: LayoutState) -> some View {
        HStack(spacing: compactActions ? 4 : 10) {
            if reading.history || reading.managing || selected {
                headerLink(L10n.text("Back to Home"), icon: "chevron.backward") { reading.overview() }
                    .accessibilityIdentifier("home-agent-back")
            } else if shape.pending > 0 {
                headerLink(L10n.plural("home.showUpdates", count: shape.pending),
                           icon: "arrow.up.circle", count: shape.pending) {
                    guard !checking, let live = activeSnapshot else { return }
                    order = live.items.map(\.id)
                    reading.scroll.wrappedValue.scrollTo(edge: .top)
                }
                .disabled(checking)
                .accessibilityIdentifier("home-agent-reveal-updates")
            }
            if shape.offersResearch {
                HomeResearchButton(workspace: workspace, draft: reading.research)
                    .frame(maxWidth: compactActions ? type.controlHeight(32) : nil)
                    .disabled(checking || covered)
            }
            if !reading.history && !reading.savedDrafts.isEmpty {
                headerLink(L10n.text("Drafts (\(reading.savedDrafts.count))"),
                           icon: "doc.text", count: reading.savedDrafts.count) {
                    reading.managing = false
                    reading.history = true
                }
                .accessibilityIdentifier("home-agent-drafts")
            } else if !reading.history && shape.hasConversations {
                Button {
                    reading.managing = false
                    reading.history = true
                } label: {
                    Label(L10n.text("Home conversations"), systemImage: "clock.arrow.circlepath")
                }
                .buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly)
                .help(L10n.text("Home conversations"))
                .accessibilityIdentifier("home-agent-history")
            }
            if !reading.managing {
                headerLink(L10n.text("Manage"), icon: "slider.horizontal.3") {
                    reading.history = false
                    reading.managing = true
                }
                .accessibilityIdentifier("home-agent-manage")
            }
            Button(action: settings) {
                Label(L10n.text("Home Agent settings"), systemImage: "gearshape")
            }
            .buttonStyle(DesktopIconButtonStyle()).labelStyle(.iconOnly)
            .help(L10n.text("Home Agent settings"))
            .accessibilityIdentifier("home-agent-settings")
        }
    }

    private func headerLink(_ title: String, icon: String, count: Int? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if compactActions {
                HStack(spacing: 3) {
                    Image(systemName: icon)
                    if let count {
                        Text(count, format: .number).desktopUIFont(.callout).monospacedDigit()
                    }
                }
                .frame(minWidth: type.controlHeight(32), minHeight: type.controlHeight(32))
            } else {
                Text(verbatim: title).lineLimit(1)
            }
        }
        .desktopLink()
        .help(title)
        .accessibilityLabel(title)
    }

    @ViewBuilder private func overview(_ snapshot: HomeAgentSnapshot) -> some View {
        if let end = snapshot.settings.pausedUntil {
            SettingsActions {
                Text(L10n.text("Suggestions paused until \(HomeAgentCopy.date(end))"))
                Button(L10n.text("Resume now")) { pause(snapshot, until: nil) }
            }
        }
        if let last = reading.lastSnoozed,
           let item = snapshot.snoozed.first(where: last.matches), let end = item.snoozedUntil {
            SettingsActions {
                Button(L10n.text("Moved to Later")) { reading.managing = true }.desktopLink()
                Text(L10n.text("Checking again at \(HomeAgentCopy.when(end))"))
                Button(L10n.text("Undo")) { handle(.change(.resume), item: item, snapshot: snapshot) }
            }
        }
        let list = snapshot.items
        let ids = order ?? list.map(\.id)
        let current = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        let visibleItems = ids.compactMap { current[$0] }
        ForEach(Array(visibleItems.prefix(reading.showAll ? visibleItems.count : 3))) { item in
            if item.id != visibleItems.first?.id { separator }
            row(item, in: snapshot, primary: item.id == visibleItems.first?.id)
                .id(item.id)
        }
        if visibleItems.count > 3 {
            Button(reading.showAll ? L10n.text("Show less") : L10n.text("Show \(visibleItems.count - 3) more")) {
                reading.showAll.toggle()
            }
            .desktopLink()
            .accessibilityIdentifier("home-agent-expand-all")
        }
        if !snapshot.snoozed.isEmpty, !snapshot.snoozed.contains(where: { reading.lastSnoozed?.matches($0) == true }) {
            SettingsActions {
                Button(L10n.text("Later (\(snapshot.snoozed.count))")) { reading.managing = true }
                    .desktopLink()
                if let next = snapshot.snoozed.compactMap(\.snoozedUntil).min() {
                    Text(L10n.text("Checking again at \(HomeAgentCopy.when(next))"))
                }
            }
        }
    }

    private var separator: some View { palette.edge.color.frame(height: 1) }

    private func row(_ item: HomeAgentItem, in snapshot: HomeAgentSnapshot, primary: Bool) -> some View {
        let expanded = reading.expanded?.matches(item) == true
        let heading = item.waitingHeading(in: workspace.state)
        let mentioned = heading != nil || ((primary || expanded) && (item.kind == .meeting || item.kind == .approval)
            && item.expiresAt != nil)
        let source = item.source(in: workspace.state, includeChat: !mentioned || item.areaID == nil)
        return HomeAgentRow(item: item, heading: heading ?? item.title, source: source,
                     showSource: heading == nil || item.areaID != nil,
                     showQueueLink: item.snoozedUntil == nil && item.queuedSource(in: workspace.state) != nil,
                     impact: item.impact(in: workspace.state), primary: primary,
                     replying: reading.target.source?.matches(item) == true, expanded: expanded) { event in
            handle(event, item: item, snapshot: snapshot)
        }
    }

    @ViewBuilder private func unavailable(_ snapshot: HomeAgentSnapshot) -> some View {
        if let id = reading.target.source?.id, let newer = snapshot.items.first(where: { $0.id == id }) {
            Text(L10n.text("This item changed. Your draft stays with the old version and can’t be sent."))
            Button(L10n.text("View the updated item")) { reading.reply(to: newer, in: snapshot) }
                .buttonStyle(.desktopFlat)
        } else {
            Text(L10n.text("This item is no longer available."))
        }
    }

    @ViewBuilder private func management(_ snapshot: HomeAgentSnapshot) -> some View {
        if !snapshot.snoozed.isEmpty {
            DesktopSectionHeader(L10n.text("Later"))
            ForEach(snapshot.snoozed) { item in row(item, in: snapshot, primary: false) }
        }
        let following = (snapshot.items + snapshot.snoozed).filter { $0.followUntil != nil }
        if !following.isEmpty {
            DesktopSectionHeader(L10n.text("Following"))
            Text(L10n.text("Home checks these items when they change. Following doesn’t turn on notifications."))
                .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(following) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: item.title).desktopContentFont()
                    Text(verbatim: item.source(in: workspace.state)).foregroundStyle(palette.secondary.color)
                    if let until = item.followUntil {
                        Text(L10n.text("Following changes until \(HomeAgentCopy.date(until))"))
                    }
                    Button(L10n.text("Stop following")) { handle(.change(.unfollow), item: item, snapshot: snapshot) }
                        .desktopLink()
                }
            }
        }
        if !snapshot.settings.muted.isEmpty {
            DesktopSectionHeader(L10n.text("Muted"))
            ForEach(HomeAgentItem.Kind.allCases.filter { snapshot.settings.muted.contains($0) }, id: \.self) { kind in
                SettingsActions {
                    Text(verbatim: kind.preferenceTitle)
                    Button(L10n.text("Show again")) {
                        var settings = snapshot.settings
                        settings.muted.remove(kind)
                        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
                        action.settings = settings
                        perform(action)
                    }
                    .accessibilityValue(kind.preferenceTitle)
                }
            }
        }
        SettingsActions {
            if snapshot.settings.pausedUntil == nil {
                Button(L10n.text("Pause for one hour")) { pause(snapshot, until: .now.addingTimeInterval(3600)) }
            } else {
                Button(L10n.text("Resume now")) { pause(snapshot, until: nil) }
            }
            Button(L10n.text("Home Agent settings"), action: settings)
        }
    }

    private func history(_ snapshot: HomeAgentSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if !reading.savedDrafts.isEmpty {
                DesktopSectionHeader(L10n.text("Unsent drafts in this window"))
                ForEach(reading.savedDrafts, id: \.self) { destination in
                    Button { reading.restoreDraft(destination) } label: {
                        Text(verbatim: reading.text(for: destination).wrappedValue)
                            .desktopContentFont().multilineTextAlignment(.leading).lineLimit(3)
                    }
                    .desktopLink()
                    .accessibilityIdentifier("home-agent-restore-draft")
                }
            }
            Button(L10n.text("New Home conversation")) { reading.overview() }
                .desktopLink()
                .accessibilityIdentifier("home-agent-new-conversation")
            ForEach(snapshot.conversations) { conversation in
                HStack {
                    Button {
                        reading.select(conversation)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: conversation.turns.first?.question ?? L10n.text("Home conversation"))
                                .desktopContentFont().lineLimit(3).multilineTextAlignment(.leading)
                            if conversation.archived { Text(L10n.text("Archived")).foregroundStyle(palette.secondary.color) }
                        }
                    }.buttonStyle(.plain)
                    Spacer(minLength: 8)
                    conversationMenu(conversation, in: snapshot)
                }
            }
        }
    }

    private func conversationMenu(_ conversation: HomeAgentConversation, in snapshot: HomeAgentSnapshot) -> some View {
        DesktopActionMenu(iconOnly: true) {
            if !conversation.archived {
                Button(L10n.text("Archive")) { manage(.archive, id: conversation.id, snapshot: snapshot) }
            }
            Button(L10n.text("Delete…")) { removing = conversation.id }
        } label: {
            Label(L10n.text("Conversation actions"), systemImage: "ellipsis")
        }
        .help(L10n.text("Conversation actions"))
        .accessibilityValue(conversation.turns.first?.question ?? "")
    }

    @ViewBuilder private func transcript(_ conversation: HomeAgentConversation, in snapshot: HomeAgentSnapshot) -> some View {
        HStack {
            DesktopSectionHeader(conversation.archived ? L10n.text("Archived") : L10n.text("Home conversation"))
            Spacer()
            conversationMenu(conversation, in: snapshot)
        }
        ForEach(Array(conversation.turns.enumerated()), id: \.offset) { index, turn in
            Text(verbatim: turn.question)
                .desktopContentFont()
                .padding(.horizontal, 14).padding(.vertical, metrics.bubbleVerticalInset)
                .foregroundStyle(palette.bubble.foreground)
                .background(palette.bubble.background, in: .rect(cornerRadius: metrics.bubbleRadius))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .textSelection(.enabled)
            if let changed = turn.updatedTaskIDs, !changed.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L10n.text("Task status has changed."))
                        .desktopUIFont(.callout, weight: .medium)
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("home-agent-task-updates")
                    ForEach((turn.tasks ?? []).filter { changed.contains($0.taskID) }) { task in
                        taskLink(task, updated: true, conversation: conversation.id, turn: index)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                if turn.updatedTaskIDs?.isEmpty == false {
                    Text(L10n.text("Earlier reply"))
                        .desktopUIFont(.callout, weight: .semibold)
                        .foregroundStyle(palette.secondary.color)
                        .accessibilityIdentifier("home-agent-earlier-reply")
                }
                if turn.omittedHistory == true {
                    Text(L10n.text("Some earlier messages didn’t fit. Include any needed details in your next question."))
                        .desktopUIFont(.callout)
                        .foregroundStyle(palette.secondary.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("home-agent-history-limit")
                }
                Text(verbatim: turn.answer)
                    .desktopContentFont()
                    .lineSpacing(ChatReadingMetrics.extraLineSpacing(font: .systemFont(ofSize: metrics.bodySize),
                                                                    target: metrics.bodyLineHeight))
                    .textSelection(.enabled)
            }
            citations(turn, index: index, in: conversation, snapshot: snapshot)
        }
        if let scope = reading.scopeCorrection(in: snapshot) {
            HomeScopeAdjustment(workspace: workspace, reading: reading, workspaceID: snapshot.workspaceID,
                                conversationID: conversation.id, scope: scope, toggleFocused: $scopeToggleFocused) { edit in
                requery(edit, conversationID: conversation.id, workspaceID: snapshot.workspaceID)
            }
        }
    }

    @ViewBuilder private func citations(_ turn: HomeAgentConversation.Turn, index: Int,
                                        in conversation: HomeAgentConversation, snapshot: HomeAgentSnapshot) -> some View {
        let items = turn.citedItems(in: snapshot)
        ForEach(items.filter { $0.version != conversation.itemVersion }) { item in
            if let label = item.nextStep {
                Button {
                    handle(.source, item: item, snapshot: snapshot)
                } label: {
                    Label { Text(verbatim: "\(label) · \(item.source(in: workspace.state))") }
                        icon: { Image(systemName: "arrow.up.right") }
                        .multilineTextAlignment(.leading)
                }
                .desktopLink()
                .accessibilityIdentifier("home-agent-item-source")
            } else {
                Text(verbatim: item.source(in: workspace.state))
                    .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
            }
        }
        if let tasks = turn.tasks {
            ForEach(tasks.filter { task in
                turn.updatedTaskIDs?.contains(task.taskID) != true && !items.contains { $0.taskID == task.taskID }
            }) { task in
                taskLink(task, updated: false, conversation: conversation.id, turn: index)
            }
        }
    }

    @ViewBuilder private func taskLink(_ task: HomeAgentTaskReference, updated: Bool, conversation: UUID, turn: Int) -> some View {
        if let chat = workspace.state.chats.first(where: { $0.id == task.chatID }),
           task.link(in: workspace.state) != nil {
            Button {
                openCitation(task, in: conversation, turn: turn)
            } label: {
                let title = updated ? L10n.text("View the current status of “\(chatTitle(chat))”")
                    : L10n.text("Open task in \(chatTitle(chat))")
                Label(title, systemImage: "arrow.up.right")
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .desktopLink()
            .accessibilityIdentifier("home-agent-task-source")
            if !updated, editTask != nil,
               let target = ChatFollowUpTarget.fromHome(task, conversation: conversation, in: workspace) {
                Button {
                    openCitation(task, in: conversation, turn: turn, edit: target)
                } label: {
                    Label(L10n.text("Edit in the original chat"), systemImage: "arrow.up.right")
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .desktopLink()
                .accessibilityValue(chatTitle(chat))
                .accessibilityIdentifier("home-agent-edit-task")
            }
        } else {
            Text(L10n.text("This item is no longer available."))
                .foregroundStyle(palette.secondary.color)
        }
    }

    private func openCitation(_ task: HomeAgentTaskReference, in id: UUID, turn index: Int,
                              edit: ChatFollowUpTarget? = nil) {
        guard let current = workspace.home.snapshot,
              let request = reading.openTask(task, conversation: id, turn: index, in: current) else { return }
        perform(request) { updated in
            guard mounted, !covered, reading.openTask(task, conversation: id, turn: index, in: updated) != nil else { return }
            if let edit {
                guard let editTask, edit == ChatFollowUpTarget.fromHome(task, conversation: id, in: workspace) else {
                    reading.failure = L10n.text("Home has changed. Check the latest items and try again.")
                    return
                }
                editTask(edit)
                return
            }
            guard let link = task.link(in: workspace.state), let chatNavigation else {
                reading.failure = L10n.text("This item is no longer available.")
                return
            }
            chatNavigation.open(link)
        }
    }

    /// A previous task list is a conversation, not an item binding. The
    /// status menu and scope controls issue separate structured requests.
    private func canAsk(_ snapshot: HomeAgentSnapshot) -> Bool {
        !checking && workspace.acceptsCurrentInput && snapshot.settings.enabled &&
            reading.valid(in: snapshot) && reading.conversation(in: snapshot)?.archived != true &&
            (snapshot.modelAvailable || reading.item(in: snapshot) != nil)
    }

    private func composer(_ snapshot: HomeAgentSnapshot, hasItems: Bool) -> some View {
        let destination = reading.target
        let current = reading.valid(in: snapshot)
        let allowed = canAsk(snapshot) && !sending && !reading.draft.trimmed.isEmpty
        return ChatComposerCard(focused: focus.isFocused) {
            if selected {
                HStack {
                    let object = reading.item(in: snapshot)?.source(in: workspace.state) ?? L10n.text("Home conversation")
                    Text(current ? L10n.text("Replying to \(object)") :
                            checking ? L10n.text("Unsent draft") :
                            L10n.text("Source unavailable. You can’t send this reply. Your text stays in Drafts in this window."))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Button(L10n.text("Exit reply")) { reading.overview() }.desktopLink().fixedSize()
                }
                .desktopUIFont(.callout)
            }
            if !checking, current, !workspace.acceptsCurrentInput {
                Text(verbatim: Workspace.inputPolicyNotice)
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("home-agent-input-policy")
            }
            let local = L10n.text("Processed locally on the workspace host")
            let singleRow = shortWindow && snapshot.modelAvailable
            HStack(spacing: 10) {
                if singleRow {
                    Image(systemName: workspace.serverDeviceSymbol)
                        .desktopUIFont(.callout).foregroundStyle(palette.secondary.color)
                        .accessibilityLabel(local).help(local)
                }
                ChatComposerInput(text: reading.text(for: destination),
                                  placeholder: prompt(snapshot, current: current),
                                  fontSize: type.contentSize, send: { submit(destination) }, focus: focus)
                    .id(destination)
                    .frame(maxHeight: reading.draft.isEmpty ? type.contentSize * 1.4 : nil, alignment: .top)
                    .padding(.vertical, shortWindow ? 0 : 4).padding(.horizontal, 3)
                    .accessibilityIdentifier("home-agent-input")
                if singleRow { sendControl(destination, allowed: allowed) }
            }
            if !singleRow {
                HStack(spacing: 10) {
                    Label {
                        Text(snapshot.modelAvailable ? local : modelHint(snapshot, hasItems: hasItems, current: current))
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: { Image(systemName: workspace.serverDeviceSymbol) }
                    .desktopUIFont(.callout)
                    .foregroundStyle(palette.secondary.color)
                    if !checking && !snapshot.modelAvailable {
                        Button(L10n.text("Choose model"), action: settings).desktopLink()
                            .accessibilityIdentifier("home-agent-choose-model")
                    }
                    Spacer(minLength: 2)
                    sendControl(destination, allowed: allowed)
                }
            }
        }
    }

    private func modelHint(_ snapshot: HomeAgentSnapshot, hasItems: Bool, current: Bool) -> String {
        if checking { return L10n.text("Checking the workspace…") }
        guard current, workspace.acceptsCurrentInput else { return L10n.text("Model unavailable") }
        if reading.item(in: snapshot) != nil {
            return L10n.text("Without a model, Home can only show this item’s status.")
        }
        if !selected && hasItems {
            return L10n.text("Choose a local model for questions. Use “Ask about this” to check an item’s status.")
        }
        return L10n.text("Choose a local model for answers.")
    }

    private func prompt(_ snapshot: HomeAgentSnapshot, current: Bool) -> String {
        guard !checking, current, workspace.acceptsCurrentInput else { return L10n.text("Keep writing your draft…") }
        if reading.item(in: snapshot) != nil {
            return snapshot.modelAvailable ? L10n.text("Ask a follow-up…") : L10n.text("Check this item’s status…")
        }
        return snapshot.modelAvailable ? L10n.text("Ask the local model…") : L10n.text("Choose a model to ask a question…")
    }

    @ViewBuilder private func sendControl(_ destination: HomeAgentReading.Target, allowed: Bool) -> some View {
        if sending { ProgressView().controlSize(.small) }
        Button { submit(destination) } label: {
            ChatSendIcon()
        }
        .buttonStyle(ChatSendButtonStyle())
        .accessibilityLabel(L10n.text("Ask Home Agent"))
        .help(L10n.text("Ask Home Agent"))
        .accessibilityIdentifier("home-agent-send")
        .keyboardShortcut(reading.scopeEdit == nil || focus.isFocused ? KeyboardShortcut(.return, modifiers: .command) : nil)
        .disabled(!allowed)
    }
}

private extension HomeAgentPage {
    func handle(_ event: HomeAgentRow.Event, item: HomeAgentItem, snapshot: HomeAgentSnapshot) {
        let ref = HomeAgentReading.Reference(item)
        guard !checking, let live = workspace.home.snapshot, live.workspaceID == snapshot.workspaceID,
              (live.items + live.snoozed).contains(where: ref.matches) else { return }
        switch event {
        case .expand:
            let expanding = reading.expanded != ref
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                reading.expanded = expanding ? ref : nil
            }
            if expanding && !item.isRead { perform(.init(workspaceID: snapshot.workspaceID, action: .read, item: item)) }
        case .reply:
            reading.reply(to: item, in: live)
            let target = reading.target
            Task {
                await Task.yield()
                if mounted && !covered && reading.target == target { focus.restore() }
            }
            if !item.isRead { perform(.init(workspaceID: snapshot.workspaceID, action: .read, item: item)) }
        case .source, .queuedMessage:
            let queued: Bool
            if case .queuedMessage = event { queued = true } else { queued = false }
            let destination = reading.target
            perform(.init(workspaceID: snapshot.workspaceID, action: .open, item: item)) { result in
                guard mounted, !covered, reading.target == destination, !reading.history, !reading.managing,
                      reading.valid(in: result), let current = result.items.first(where: ref.matches),
                      workspace.home.snapshot?.items.contains(current) == true else { return }
                open(current, queued)
            }
        case let .change(action, end):
            var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: action, item: item)
            request.until = end
            perform(request) { result in
                if action == .snooze { reading.lastSnoozed = ref }
                if action == .resume { reading.lastSnoozed = nil }
                if action == .snooze || action == .dismiss {
                    if reading.target.source == ref { reading.overview() }
                    if reading.expanded == ref { reading.expanded = nil }
                }
                order = result.items.map(\.id)
            }
        }
    }

    func pause(_ snapshot: HomeAgentSnapshot, until: Date?) {
        var settings = snapshot.settings
        settings.pausedUntil = until
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        action.settings = settings
        perform(action) { _ in reading.overview() }
    }

    func manage(_ action: HomeAgentAction.Action, id: UUID, snapshot: HomeAgentSnapshot) {
        var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: action)
        request.conversationID = id
        perform(request) { remaining in
            if reading.target.conversation == id || remaining.conversations.isEmpty { reading.overview() }
        }
    }

    func perform(_ action: HomeAgentAction, accepted: @escaping @MainActor (HomeAgentSnapshot) -> Void = { _ in }) {
        let lease = session
        guard mounted, !covered, !checking, workspace.home.snapshot?.workspaceID == action.workspaceID else { return }
        reading.failure = nil
        Task {
            guard session == lease else { return }
            do {
                let fresh = try await workspace.home.perform(action)
                guard session == lease else { return }
                accepted(fresh)
            } catch {
                if session == lease { reading.failure = HomeAgentCopy.failure(error) }
            }
        }
    }

    /// Keep drafts on their original page. A late reply can update Home,
    /// but must not reopen a list the reader has already left.
    func listTasks(_ query: HomeScopeQuery, in conversation: UUID?, workspaceID: UUID, lease: WorkspaceRouteLease) {
        let source = HomeAgentReading.Target(conversation: conversation)
        @MainActor func current() -> Bool {
            mounted && !covered && session == lease && !reading.history && !reading.managing &&
                !reading.research.presented && reading.target == source &&
                workspace.home.snapshot?.workspaceID == workspaceID
        }
        guard current(), !checking, !sending, focus.field?.hasMarkedText() != true else { return }
        let id = conversation ?? UUID()
        let language = DesktopLocalization.shared.language.legacyCatalogTag
        reading.sending = true
        reading.failure = nil
        Task {
            defer { reading.sending = false }
            guard current() else { return }
            do {
                let updated = try await workspace.home.listTasks(query, conversationID: id,
                                                                 workspaceID: workspaceID, language: language)
                guard current(), let thread = updated.conversations.first(where: { $0.id == id }) else { return }
                if conversation == nil { reading.select(thread) }
                reading.scroll.wrappedValue.scrollTo(edge: .bottom)
            } catch {
                guard current(), !Task.isCancelled else { return }
                reading.failure = L10n.text("Couldn’t confirm this task list. Check Home conversations before trying again.")
            }
        }
    }

    /// Retrying a device filter is a new turn, never a send from the editor.
    /// Leave its text, selection and first responder untouched even on success.
    func requery(_ edit: HomeScopeCorrection.Edit, conversationID: UUID, workspaceID: UUID) {
        guard mounted, !covered, !checking, !sending, focus.field?.hasMarkedText() != true,
              reading.scopeEdit == edit, reading.target.conversation == conversationID,
              workspace.home.canRequery(edit, conversationID: conversationID, workspaceID: workspaceID) else { return }
        let lease = session
        let language = DesktopLocalization.shared.language.legacyCatalogTag
        reading.sending = true
        reading.failure = nil
        Task {
            defer { reading.sending = false }
            @MainActor func stillReading() -> Bool {
                mounted && !covered && session == lease && reading.target.conversation == conversationID &&
                    !reading.history && !reading.managing && workspace.home.snapshot?.workspaceID == workspaceID
            }
            guard stillReading(), reading.scopeEdit == edit else { return }
            do {
                _ = try await workspace.home.requery(edit, conversationID: conversationID,
                                                     workspaceID: workspaceID, language: language)
                guard stillReading() else { return }
                reading.scopeEdit = nil
                reading.scroll.wrappedValue.scrollTo(edge: .bottom)
            } catch is CancellationError {
                return
            } catch {
                if stillReading(), reading.scopeEdit == edit {
                    reading.failure = HomeAgentCopy.failure(error)
                }
            }
        }
    }

    func submit(_ destination: HomeAgentReading.Target) {
        guard mounted, !covered, !sending, !reading.research.presented, reading.target == destination,
              focus.field?.hasMarkedText() != true, let snapshot = workspace.home.snapshot, canAsk(snapshot),
              let action = reading.question(in: snapshot), action.itemID == destination.source?.id,
              action.version == destination.source?.version else { return }
        guard (action.question?.count ?? 0) <= 4096 else {
            reading.failure = L10n.text("Use 4,096 characters or fewer.")
            return
        }
        let lease = session
        let draft = reading.draft
        reading.sending = true
        reading.failure = nil
        Task {
            defer { reading.sending = false }
            guard session == lease, reading.target == destination, let live = workspace.home.snapshot,
                  live.workspaceID == action.workspaceID, canAsk(live) else { return }
            do {
                let result = try await workspace.home.perform(action)
                guard session == lease, let conversation = result.conversations.first(where: {
                    $0.id == action.conversationID && $0.itemID == action.itemID && $0.itemVersion == action.version
                }) else { return }
                let original = reading.text(for: destination)
                guard original.wrappedValue == draft else { return }
                original.wrappedValue = ""
                if mounted && reading.target == destination && !reading.history && !reading.managing {
                    reading.select(conversation)
                    reading.scroll.wrappedValue.scrollTo(edge: .bottom)
                }
            } catch {
                if session == lease { reading.failure = HomeAgentCopy.failure(error, asking: true) }
            }
        }
    }
}
