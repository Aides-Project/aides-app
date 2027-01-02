import AidesCore
import SwiftUI

/// A specific authorized record, or the result of a command the user chose.
/// This reader has no chat editor and cannot insert material into Aide.
struct AideRecords: View {
    let workspace: Workspace
    @Bindable var reading: HomeAgentReading
    let open: (HomeAgentItem, Bool) -> Void
    var editTask: ((ChatFollowUpTarget) -> Void)? = nil
    @Environment(\.desktopPalette) private var palette
    @Environment(\.desktopTypography) private var type
    @Environment(\.appearsActive) private var active
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.chatMessageNavigation) private var chatNavigation
    @FocusState private var scopeToggleFocused: Bool
    @ViewState private var mounted = false
    @ViewState private var removing: UUID?
    @ViewState private var returnToHistory = false
    private var checking: Bool { workspace.home.isRechecking }
    private var metrics: ChatReadingMetrics { ChatReadingMetrics(type) }
    private var session: WorkspaceRouteLease { WorkspaceRouteLease(workspace) }
    private var sending: Bool { reading.sending }

    private var current: HomeAgentSnapshot? {
        guard !checking, !workspace.hasPendingTransition, workspace.connectionError == nil,
              workspace.isConnected, !workspace.home.loadFailed, let snapshot = workspace.home.snapshot,
              workspace.currentWorkspaceID == snapshot.workspaceID, snapshot.settings.enabled else { return nil }
        return snapshot
    }

    private var title: String {
        if reading.target != .init() {
            return reading.target.conversation != nil ? L10n.text("Home conversation") : L10n.text("Details")
        }
        switch reading.section {
        case .history: return L10n.text("Home conversations")
        case .tasks: return L10n.text("View tasks by status")
        case .approvals: return L10n.text("Pending approvals")
        case .management: return L10n.text("Manage reminders")
        }
    }

    private var visibleItem: HomeAgentReading.Reference? {
        guard active, let snapshot = current, let item = reading.item(in: snapshot) else { return nil }
        return HomeAgentReading.Reference(item)
    }

    private var historyAction: (() -> Void)? {
        guard returnToHistory, reading.target != HomeAgentReading.Target() else { return nil }
        return { showHistory() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            ReadingHeader(title: title, identifier: "aide-records", back: historyAction, close: close)
            if let live = current {
                records(live)
            } else if checking {
                ProgressView(L10n.text("Checking the workspace…")).controlSize(.small)
            } else if workspace.home.loadFailed {
                HomeAgentUnavailable(workspace: workspace)
            } else {
                Text(L10n.text("This item is no longer available."))
            }
        }
        .padding(20)
        .frame(minWidth: 360, idealWidth: 600, minHeight: 300, idealHeight: 540,
               alignment: .topLeading)
        .privacySensitive()
    }

    var body: some View {
        content
        .onAppear { mounted = true }
        .onChange(of: session) { close() }
        .onChange(of: visibleItem, initial: true) { _, item in
            workspace.home.setVisible(item, window: reading.window)
        }
        .onDisappear {
            mounted = false
            workspace.home.setVisible(nil, window: reading.window)
        }
        .onExitCommand {
            if reading.scopeEdit != nil {
                reading.scopeEdit = nil
                scopeToggleFocused = true
            } else {
                close()
            }
        }
        .onChange(of: scopeStillCurrent, initial: true) { _, valid in
            if !valid { reading.scopeEdit = nil }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aide-records")
    }

    private func close() { reading.presented = false }

    private func showHistory() {
        reading.overview()
        reading.section = .history
        returnToHistory = false
    }

    private func records(_ snapshot: HomeAgentSnapshot) -> some View {
        let conversation = reading.conversation(in: snapshot)
        let nextPage = conversation.flatMap { snapshot.nextTaskPage($0.id) }
        return VStack(alignment: .leading, spacing: 14) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !reading.valid(in: snapshot) {
                        Text(L10n.text("This item is no longer available."))
                    } else if reading.target != .init() {
                        if let item = reading.item(in: snapshot) { row(item, in: snapshot, primary: true) }
                        if let conversation { transcript(conversation, in: snapshot) }
                    } else {
                        switch reading.section {
                        case .tasks:
                            if snapshot.taskListChoices.isEmpty {
                                Text(L10n.text("This item is no longer available."))
                            } else {
                                let lease = session
                                HomeAgentTaskListMenu(choices: snapshot.taskListChoices) { status in
                                    listTasks(.start(status: status, revision: snapshot.revision), in: nil,
                                              workspaceID: snapshot.workspaceID, lease: lease)
                                }
                                .disabled(sending)
                            }
                        case .history: history(snapshot)
                        case .management: management(snapshot)
                        case .approvals:
                            let waiting = snapshot.items.filter(\.isPendingApproval)
                            if waiting.isEmpty { Text(L10n.text("This item is no longer available.")) }
                            ForEach(waiting) { row($0, in: snapshot, primary: true) }
                        }
                    }
                }
                .scrollTargetLayout()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition(reading.scroll)
            if let failure = reading.failure {
                Text(verbatim: failure).desktopUIFont(.callout)
                    .foregroundStyle(palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let thread = conversation?.id, let query = nextPage {
                let lease = session
                Button(L10n.text("View next page")) {
                    listTasks(query, in: thread, workspaceID: snapshot.workspaceID, lease: lease)
                }
                .desktopLink()
                .disabled(sending)
                .accessibilityIdentifier("home-agent-tasks-more")
            }
            if sending { ProgressView().controlSize(.small) }
        }
        .confirmationDialog(L10n.text("Delete Home conversation?"), isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { id in
            Button(L10n.text("Delete"), role: .destructive) { manage(.delete, id: id, snapshot: snapshot) }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: { _ in Text(L10n.text("The original task and ordinary chats will stay in place.")) }
    }

    private var scopeStillCurrent: Bool {
        guard let edit = reading.scopeEdit, !checking else { return true }
        guard let snapshot = workspace.home.snapshot, let scope = reading.scopeCorrection(in: snapshot) else { return false }
        return scope.acceptsSelection(edit)
    }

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
                     expanded: expanded) { event in
            handle(event, item: item, snapshot: snapshot)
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
        }
    }

    private func history(_ snapshot: HomeAgentSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if snapshot.conversations.isEmpty {
                Text(L10n.text("This item is no longer available."))
            }
            ForEach(snapshot.conversations) { conversation in
                HStack {
                    Button {
                        returnToHistory = true
                        reading.select(conversation)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: conversation.turns.first?.question ?? L10n.text("Home conversation"))
                                .desktopContentFont().lineLimit(3).multilineTextAlignment(.leading)
                            if conversation.archived { Text(L10n.text("Archived")).foregroundStyle(palette.secondary.color) }
                        }
                    }.buttonStyle(.plain)
                    .accessibilityIdentifier("aide-history-" + conversation.id.uuidString)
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
            if conversation.archived { DesktopSectionHeader(L10n.text("Archived")) }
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
                    Text(L10n.text("Some earlier messages didn’t fit."))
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
            guard mounted, reading.presented, reading.openTask(task, conversation: id, turn: index, in: updated) != nil else { return }
            if let edit {
                guard let editTask, edit == ChatFollowUpTarget.fromHome(task, conversation: id, in: workspace) else {
                    reading.failure = L10n.text("Home has changed. Check the latest items and try again.")
                    return
                }
                close()
                editTask(edit)
                return
            }
            guard let link = task.link(in: workspace.state), let chatNavigation else {
                reading.failure = L10n.text("This item is no longer available.")
                return
            }
            close()
            chatNavigation.open(link)
        }
    }

}

private extension AideRecords {
    func handle(_ event: HomeAgentRow.Event, item: HomeAgentItem, snapshot: HomeAgentSnapshot) {
        let ref = HomeAgentReading.Reference(item)
        guard mounted, reading.presented, let live = current, live.workspaceID == snapshot.workspaceID,
              (live.items + live.snoozed).contains(where: ref.matches) else { return }
        switch event {
        case .expand:
            let expanding = reading.expanded != ref
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
                reading.expanded = expanding ? ref : nil
            }
            if expanding && !item.isRead { perform(.init(workspaceID: snapshot.workspaceID, action: .read, item: item)) }
        case .source, .queuedMessage:
            let queued: Bool
            if case .queuedMessage = event { queued = true } else { queued = false }
            let destination = reading.target
            perform(.init(workspaceID: snapshot.workspaceID, action: .open, item: item)) { result in
                guard mounted, reading.presented, reading.target == destination,
                      reading.valid(in: result), let current = result.items.first(where: ref.matches),
                      workspace.home.snapshot?.items.contains(current) == true else { return }
                close()
                open(current, queued)
            }
        case let .change(action, end):
            var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: action, item: item)
            request.until = end
            perform(request) { _ in
                if action == .snooze || action == .dismiss {
                    if reading.target.source == ref { close() }
                    if reading.expanded == ref { reading.expanded = nil }
                }
            }
        }
    }

    func pause(_ snapshot: HomeAgentSnapshot, until: Date?) {
        var settings = snapshot.settings
        settings.pausedUntil = until
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .settings)
        action.settings = settings
        perform(action)
    }

    func manage(_ action: HomeAgentAction.Action, id: UUID, snapshot: HomeAgentSnapshot) {
        var request = HomeAgentAction(workspaceID: snapshot.workspaceID, action: action)
        request.conversationID = id
        perform(request) { remaining in
            if remaining.conversations.isEmpty { close() }
            else if reading.target.conversation == id { showHistory() }
        }
    }

    func perform(_ action: HomeAgentAction, accepted: @escaping @MainActor (HomeAgentSnapshot) -> Void = { _ in }) {
        let lease = session
        guard mounted, reading.presented, !checking, workspace.home.snapshot?.workspaceID == action.workspaceID else { return }
        reading.failure = nil
        Task {
            guard mounted, reading.presented, session == lease else { return }
            do {
                let fresh = try await workspace.home.perform(action)
                guard mounted, reading.presented, session == lease else { return }
                accepted(fresh)
            } catch {
                if mounted, reading.presented, session == lease { reading.failure = HomeAgentCopy.failure(error) }
            }
        }
    }

    /// A late receipt must not reopen a record the reader already left.
    func listTasks(_ query: HomeScopeQuery, in conversation: UUID?, workspaceID: UUID, lease: WorkspaceRouteLease) {
        let source = HomeAgentReading.Target(conversation: conversation)
        @MainActor func current() -> Bool {
            mounted && reading.presented && session == lease && reading.section == .tasks &&
                !reading.research.presented && reading.target == source &&
                workspace.home.snapshot?.workspaceID == workspaceID
        }
        guard current(), !checking, !sending else { return }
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

    /// Only a new, explicitly selected device filter can issue a requery.
    func requery(_ edit: HomeScopeCorrection.Edit, conversationID: UUID, workspaceID: UUID) {
        guard mounted, reading.presented, !checking, !sending,
              reading.scopeEdit == edit, reading.target.conversation == conversationID,
              workspace.home.canRequery(edit, conversationID: conversationID, workspaceID: workspaceID) else { return }
        let lease = session
        let language = DesktopLocalization.shared.language.legacyCatalogTag
        reading.sending = true
        reading.failure = nil
        Task {
            defer { reading.sending = false }
            @MainActor func stillReading() -> Bool {
                mounted && reading.presented && session == lease && reading.target.conversation == conversationID &&
                    workspace.home.snapshot?.workspaceID == workspaceID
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
}
