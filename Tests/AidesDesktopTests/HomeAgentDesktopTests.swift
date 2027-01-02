import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct HomeAgentDesktopTests {
    #if DEBUG
    @Test(arguments: [false, true])
    @MainActor func homeEditKeepsBothDraftsSeparateAndRequiresTheSameLiveCitation(_ cloud: Bool) throws {
        let peer = try FollowWindowPeer(cloud: cloud)
        defer { peer.close() }
        let workspace = peer.workspace
        let reference = HomeAgentTaskReference(chatID: peer.chat.id, taskID: peer.task.id,
                                               messageID: peer.origin.id, version: "current")
        let conversation = UUID()
        var snapshot = HomeAgentSnapshot(workspaceID: peer.cursor.workspaceID, revision: 1)
        let source = HomeTaskContinuation(conversationID: conversation, task: reference, viewer: peer.device,
                                          origin: peer.device, attemptID: try #require(peer.task.followUpAttemptID))
        let reading = HomeAgentReading()
        reading.draft = "Private Home question"
        workspace.home.preview(snapshot)
        func resolve() -> ChatFollowUpTarget? {
            ChatFollowUpTarget.fromHome(reference, conversation: conversation, in: workspace)
        }
        #expect(resolve() == nil)
        snapshot.continuations = [source]
        workspace.home.preview(snapshot)
        let target = try #require(resolve())
        let edit = HomeTaskDraft(target)
        #expect(edit.text.isEmpty && peer.attempts.isEmpty && peer.initialSubmissions.isEmpty)
        edit.binding.wrappedValue = "Only check the dates."
        let request = target.request(UUID(), mode: .steer, text: edit.text)
        #expect(request.homeTask == source && request.text == edit.text && !request.approveCloud)
        if cloud {
            let session = try #require(ChatSession(workspace))
            let reviewed = try #require(ChatFollowUpReview(target: target, mode: .steer, text: edit.text, session: session))
            #expect(!target.request(UUID(), mode: .queue, text: edit.text, review: reviewed).approveCloud)
            #expect(!target.request(UUID(), mode: .steer, text: reading.draft, review: reviewed).approveCloud)
            let consent = target.request(UUID(), mode: .steer, text: edit.text, review: reviewed)
            #expect(consent.approveCloud && consent.homeTask == source)
        }
        #expect(reading.draft == "Private Home question")
        #expect(ChatFollowUpTarget.fromHome(reference, conversation: UUID(), in: workspace) == nil)
        snapshot.continuations = nil
        workspace.home.preview(snapshot)
        #expect(!target.current(in: workspace))
        snapshot.continuations = [source]
        workspace.home.preview(snapshot)
        peer.state.tasks[0].followUpModes = [.queue]
        peer.publish()
        #expect(resolve() == nil)
        peer.state.tasks[0].followUpModes = nil
        peer.state.tasks[0].followUpAttemptID = UUID()
        peer.publish()
        #expect(resolve() == nil && !target.current(in: workspace))
        #expect(edit.text == "Only check the dates." && peer.initialSubmissions.isEmpty)
    }
    #endif

    @Test @MainActor func queueHeadingUsesOnlyALiveShortChatTitleAndKeepsOtherQueueCountsDistinct() {
        var chat = Chat(title: "Plan the week", role: .task)
        var state = AppState()
        state.chats = [chat]
        var item = HomeAgentItem(id: "pending", version: "active", kind: .waiting)
        item.chatID = chat.id
        #expect(item.waitingHeading(in: state)?.contains(chat.title) == true)
        item.blockedCount = 1
        item.queuedMessageID = UUID()
        let followUp = L10n.text("Your follow-up is queued and hasn’t changed the task.")
        #expect(item.impact == followUp)
        item.interrupted = true
        #expect(item.waitingHeading(in: state) == nil)
        #expect(item.impact.contains(L10n.text("Opening the task won’t run it again.")))
        item.interrupted = false
        item.blockedCount = 2
        item.queuedMessageID = nil
        #expect(!item.impact.contains(followUp) && item.impact.contains("2"))
        chat.archivedAt = .now
        state.chats = [chat]
        #expect(item.waitingHeading(in: state) == nil)
        chat = Chat(title: String(repeating: "Word ", count: 12), role: .task)
        item.chatID = chat.id
        state.chats = [chat]
        #expect(item.waitingHeading(in: state) == nil)
        #expect(item.source(in: state).contains(chat.title.trimmed))
    }

    @Test @MainActor func queuedMessageNavigationRequiresALiveWaitingParentAndTheExactQueuedInput() {
        var state = AppState()
        var chat = Chat(title: "Notice", role: .task)
        let parent = Message("Start", role: .user)
        let follow = Message("Additional information", role: .user)
        chat.messages = [parent, follow]
        state.chats = [chat]
        var run = RunSummary(title: "Parent", chatID: chat.id, inputMessageID: parent.id)
        run.status = .waiting
        let queued = RunSummary(title: "Follow-up", chatID: chat.id, inputMessageID: follow.id)
        state.tasks = [run, queued]
        state.supportsChatFollowUps = true
        state.chatFollowUps = [.init(id: follow.id, chatID: chat.id, taskID: run.id, originMessageID: parent.id,
            attemptID: UUID(), mode: .queue, text: follow.text, sequence: 1, status: .queued, queuedTaskID: queued.id)]
        var item = HomeAgentItem(id: "local", version: "one", kind: .waiting)
        item.taskID = run.id
        item.chatID = chat.id
        item.queuedMessageID = follow.id
        #expect(item.queuedSource(in: state) == follow.id)
        #if DEBUG
        let workspace = Workspace(preview: true)
        workspace.state = state
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
        snapshot.items = [item]
        workspace.home.preview(snapshot)
        let request = HomeAgentReview()
        request.requestQueue(item)
        #expect(request.target(in: workspace) == nil)
        #expect(request.queueTarget(in: workspace, chat: UUID()) == nil)
        #expect(request.queueTarget(in: workspace, chat: chat.id) == follow.id)
        request.clear()
        #expect(request.queueTarget(in: workspace, chat: chat.id) == nil)
        request.requestQueue(item)
        snapshot.items = []
        workspace.home.preview(snapshot)
        #expect(request.queueTarget(in: workspace, chat: chat.id) == nil)
        #endif
        state.chatFollowUps[0].status = .withdrawn
        #expect(item.queuedSource(in: state) == nil)
        state.chatFollowUps[0].status = .queued
        state.tasks[1].status = .completed
        #expect(item.queuedSource(in: state) == nil)
        state.tasks[1] = queued
        state.tasks[0].status = .completed
        #expect(item.queuedSource(in: state) == nil)
        state.tasks[0] = run
        state.chats[0].messages = [parent]
        #expect(item.queuedSource(in: state) == nil)
    }

    @Test @MainActor func localInterruptionKeepsTheQuestionAndDoesNotBlameTheNetwork() {
        let busy = HomeAgentCopy.failure(ServerError.response(status: 429, message: "private"), asking: true)
        let timeout = HomeAgentCopy.failure(ServerError.response(status: 504, message: "private"), asking: true)
        #expect(busy != HomeAgentCopy.failure(ServerError.response(status: 429, message: "private")))
        #expect(busy == L10n.text("The host model is busy. Your question is still here. Try again shortly."))
        #expect(timeout == L10n.text("The host model took too long. Your question is still here. Try again."))
    }

    #if DEBUG
    @Test @MainActor func homeNamesThePairedHostWithoutUsingAnAddressOrFormerDevice() {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        let desktop = PairedDevice(name: "Studio")
        let laptop = PairedDevice(name: "MacBook")
        workspace.previewConnection(.init(mode: .remote("https://fixture.example.invalid")))
        workspace.deviceID = laptop.id
        workspace.state.devices = [desktop, laptop]
        #expect(HomeAgentCopy.hostName(in: workspace) == L10n.text("Unknown"))
        workspace.files.board.host = desktop.id
        #expect(HomeAgentCopy.hostName(in: workspace) == L10n.text("\(desktop.name) (another Mac)"))
        workspace.files.board.host = laptop.id
        #expect(HomeAgentCopy.hostName(in: workspace) == L10n.text("This Mac"))
        workspace.files.board.host = desktop.id
        workspace.state.devices = [laptop]
        #expect(HomeAgentCopy.hostName(in: workspace) == L10n.text("Unknown"))
    }
    #endif

    @Test func savedReviewPreferenceDoesNotImplyModelAvailabilityOrAnActiveReview() {
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
        snapshot.settings.suggestions = true
        snapshot.settings.pausedUntil = .distantFuture
        #expect(HomeAgentCopy.reviewStatus(snapshot) == L10n.text("Preference saved. Model review needs a model on the host."))
        snapshot.modelAvailable = true
        #expect(HomeAgentCopy.reviewStatus(snapshot) == L10n.text("Preference saved. Model review is paused."))
        snapshot.settings.pausedUntil = nil
        #expect(HomeAgentCopy.reviewStatus(snapshot) == nil)
        snapshot.settings.enabled = false
        #expect(HomeAgentCopy.reviewStatus(snapshot) == L10n.text("Preference saved. Home Agent is off."))
        snapshot.settings.suggestions = false
        #expect(HomeAgentCopy.reviewStatus(snapshot) == nil)
    }

    @Test func homeSidebarCountsOnlyUnreadItemsInTheInbox() {
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
        var read = HomeAgentItem(id: "read", version: "v1", kind: .waiting)
        read.isRead = true
        snapshot.items = [read, .init(id: "new", version: "v1", kind: .approval)]
        snapshot.snoozed = [.init(id: "later", version: "v1", kind: .connection)]
        #expect(snapshot.inboxUnreadCount == 1)
        snapshot.items[1].isRead = true
        #expect(snapshot.inboxUnreadCount == 0)
    }

    @Test func askingHomeAndStartingOrdinaryChatsUseDistinctLabels() {
        for language in [AppLanguage.english, .simplifiedChinese] {
            let home = L10n.lookup("New Home conversation", language: language)
            #expect(home == (language == .english ? "New Home conversation" : "新建主页对话"))
            #expect(home != L10n.lookup("New Chat", language: language))
            #expect(L10n.lookup("Ask Home Agent", language: language) ==
                (language == .english ? "Ask Home Agent" : "询问主页助手"))
            #expect(L10n.lookup("[[1]] unread", language: language) ==
                (language == .english ? "[[1]] unread" : "[[1]] 项未读"))
        }
    }

    @Test func homeButtonAlwaysReturnsToOverviewWithoutMakingAChat() {
        let homeChat = Chat(title: "Choose a draft", role: .task)
        let area = Area(name: "Design", icon: .paintbrush, sortOrder: 0)
        var navigation = WorkspaceNavigation()
        navigation.openHome()
        navigation.reconcile(areas: [], projects: [], chats: [])
        #expect(navigation.location == .home)
        #expect(navigation.page == .homeAgent)
        #expect(navigation.page?.chatID == nil)

        navigation.show(.chat(homeChat.id))
        navigation.openHome()
        navigation.reconcile(areas: [area], projects: [], chats: [homeChat])
        #expect(navigation.page == .homeAgent)
        navigation.show(.compose(.home))
        navigation.navigate(to: .area(area.id))
        navigation.show(.homeAgent)
        #expect(navigation.page == .dashboard)
        navigation.openHome()
        #expect(navigation.page == .homeAgent)
        navigation.show(.compose(.home))
        navigation.reconcile(areas: [area], projects: [], chats: [homeChat])
        #expect(navigation.page == .compose(.home))
        navigation.show(.chat(homeChat.id))
        #expect(navigation.page?.chatID == homeChat.id)
    }

    @Test func overviewStaysSeparateFromAreaPagesAndArchivedChats() {
        var navigation = WorkspaceNavigation()
        var archived = Chat(title: "Old notes", role: .task)
        archived.archivedAt = .now
        navigation.openHome()
        navigation.show(.areaSettings)
        navigation.show(.dashboard)
        navigation.show(.component("calendar"))
        navigation.reconcile(areas: [], projects: [], chats: [archived])
        #expect(navigation.page == .homeAgent)
        #expect(!WorkspaceLocation.home.contains(archived, projectIDs: []))
    }

    @Test func componentReviewNeedsALivePageApprovalInItsOwnAreaOrProject() {
        let now = Date.now
        let area = Area(name: "Design", icon: .paintbrush, sortOrder: 0)
        let project = Project(name: "Log", areaID: area.id)
        var state = AppState()
        state.areas = [area]
        state.projects = [project]
        var item = HomeAgentItem(id: "target", version: "a", kind: .approval)
        item.areaID = area.id
        item.pageID = UUID()
        item.receiptID = UUID()
        item.expiresAt = now.addingTimeInterval(30)
        #expect(item.isComponentReview(in: state, now: now))
        item.projectID = project.id
        #expect(item.isComponentReview(in: state, now: now))
        #expect(!item.isComponentReview(in: state, now: now.addingTimeInterval(30)))
        for key in [\HomeAgentItem.receiptID, \.areaID, \.pageID] {
            var incomplete = item
            incomplete[keyPath: key] = nil
            #expect(!incomplete.isComponentReview(in: state, now: now))
        }
        for key in [\HomeAgentItem.taskID, \.chatID] {
            var chat = item
            chat[keyPath: key] = UUID()
            #expect(!chat.isComponentReview(in: state, now: now))
        }
        var automation = HomeAgentItem(id: "target", version: "b", kind: .automation)
        automation.areaID = area.id
        automation.receiptID = item.receiptID
        automation.pageID = item.pageID
        automation.expiresAt = item.expiresAt
        #expect(!automation.isComponentReview(in: state, now: now))
        state.projects[0].areaID = UUID()
        #expect(!item.isComponentReview(in: state, now: now))
        state.projects = []
        #expect(!item.isComponentReview(in: state, now: now))
        state.areas = []
        item.projectID = nil
        #expect(!item.isComponentReview(in: state, now: now))
    }

    @Test func settingsAreWorkspaceBoundAndSearchableInBothLanguages() {
        #expect(SettingsPane.homeAgent.requiresConnection)
        #expect(!SettingsPane.homeAgent.isAvailable(connected: false, preview: false, previewHost: false))
        #expect(SettingsPane.homeAgent.entry(connected: false, preview: false, previewHost: false) == .server)
        for term in ["Home Agent", "主页助手", "主动建议", "Home notifications", "Home sources", "主页来源",
                     "Clear Home data", "清除主页数据", "Show items in Home", "在主页显示事项"] {
            #expect(SettingsPane.allCases.filter { $0.matches(term) } == [.homeAgent])
        }
    }

    @Test func homeSourceAndModelLinksUseExistingSettingsHistory() throws {
        func connected(_ pane: SettingsPane) -> Bool {
            pane.isAvailable(connected: true, preview: false, previewHost: false)
        }
        var history = SettingsHistory(entry: .homeAgent)
        for pane in [SettingsPane.memory, .models] {
            #expect(history.leave(.pane(pane), available: connected) == true)
            #expect(history.pane == pane)
            let back = try #require(history.target(.back, available: connected))
            #expect(history.leave(back, available: connected) == true)
            #expect(history.pane == .homeAgent)
        }
        #expect(!SettingsPane.memory.isAvailable(connected: true, preview: true, previewHost: false))
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func draftsAndConversationTargetsNeverFallThroughToAnotherVersion() {
        var first = HomeAgentItem(id: "a", version: "a1", kind: .meeting)
        first.chatID = UUID()
        let other = HomeAgentItem(id: "b", version: "b1", kind: .approval)
        let newer = HomeAgentItem(id: "a", version: "a2", kind: .meeting)
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 2)
        snapshot.items = [first, other]
        let reading = HomeAgentReading()
        reading.draft = "Unrelated"
        reading.reply(to: first, in: snapshot)
        reading.draft = "Why now?"
        reading.reply(to: other, in: snapshot)
        #expect(reading.draft.isEmpty)
        reading.draft = "OK"
        reading.reply(to: first, in: snapshot)
        #expect(reading.draft == "Why now?")
        let request = reading.question(in: snapshot)
        #expect(request?.itemID == first.id && request?.version == first.version)
        #expect(request?.conversationID != nil)
        snapshot.items = [newer, other]
        #expect(reading.question(in: snapshot) == nil)
        #expect(reading.draft == "Why now?")
        reading.overview()
        #expect(reading.draft == "Unrelated")
        #expect(reading.question(in: snapshot)?.itemID == nil)
        reading.reply(to: newer, in: snapshot)
        #expect(reading.draft.isEmpty)
        reading.reply(to: other, in: snapshot)
        #expect(reading.draft == "OK")
    }

    @Test @MainActor func repliesOnlyResumeExactLiveConversations() throws {
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
        let item = HomeAgentItem(id: "a", version: "2", kind: .waiting)
        var current = HomeAgentConversation()
        current.itemID = item.id
        current.itemVersion = item.version
        current.turns.append(.init(question: "Q", answer: "A"))
        var archived = HomeAgentConversation()
        archived.archived = true
        archived.itemID = item.id
        archived.itemVersion = item.version
        snapshot.items = [item]
        snapshot.conversations = [current, archived]
        let reader = HomeAgentReading()
        reader.reply(to: item, in: snapshot)
        reader.draft = "Please explain"
        let request = try #require(reader.question(in: snapshot))
        #expect(request.conversationID == current.id)
        #expect(request.version == item.version)
        snapshot.conversations[0].archived = true
        #expect(reader.question(in: snapshot) == nil)
        snapshot.items = []
        #expect(reader.question(in: snapshot) == nil)
        #expect(reader.item(in: snapshot) == nil)
    }

    @Test @MainActor func homeModelOptionsOnlyOfferRunnableLocalModels() {
        let local = ModelProfile(name: "Local test", kind: .mlx, endpoint: "", model: "model", downloadAvailable: true)
        let removed = ModelProfile(name: "Missing", kind: .mlx, endpoint: "", model: "missing", downloadAvailable: false)
        let remote = ModelProfile(name: "Remote", kind: .mlx, endpoint: "", model: "remote", connectionID: UUID(), downloadAvailable: true)
        let unavailable = UUID()
        let choices = HomeAgentSettingsView.options(current: unavailable, models: [local, removed, remote])
        #expect(choices.filter { !$0.disabled }.map(\.value) == [nil, local.id])
        #expect(choices.first { $0.value == unavailable }?.disabled == true)
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func compactDeadlineNamesTheReminder() {
        let end = Date(timeIntervalSince1970: 1_800_000_000)
        let date = HomeAgentCopy.date(end)
        for kind in [HomeAgentItem.Kind.meeting, .approval] {
            var item = HomeAgentItem(id: "pending", version: "active", kind: kind)
            item.expiresAt = end
            #expect(HomeAgentRow.compactDeadline(for: item) == L10n.text("Reminder ends \(date)"))
        }
    }

    @Test @MainActor func snoozeOnlyOffersTimesBeforeTheFirstDeadline() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var item = HomeAgentItem(id: "timed", version: "active", kind: .meeting)
        item.expiresAt = now.addingTimeInterval(300)
        #expect(HomeAgentRow.snoozeDates(for: item, now: now) == [60,120].map { now.addingTimeInterval($0) })
        item.eventDate = now.addingTimeInterval(120)
        #expect(HomeAgentRow.snoozeDates(for: item, now: now) == [now.addingTimeInterval(60)])
        #expect(HomeAgentRow.snoozeDates(for: item, now: now.addingTimeInterval(60)).isEmpty)
    }

    #if DEBUG
    @Test @MainActor func originalReviewOnlyOpensTheLiveVersion() {
        let workspace = Workspace(preview: true)
        let review = HomeAgentReview()
        var item = HomeAgentItem(id: "approval", version: "first", kind: .approval)
        item.receiptID = UUID()
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 2)
        snapshot.items = [item]
        workspace.home.preview(snapshot)
        review.request(item)
        #expect(review.target(in: workspace) == item)
        var later = HomeAgentItem(id: item.id, version: "revised", kind: .approval)
        later.receiptID = item.receiptID
        snapshot.items = [later]
        workspace.home.preview(snapshot)
        #expect(review.target(in: workspace) == nil)
        item.expiresAt = .distantPast
        snapshot.items = [item]
        workspace.home.preview(snapshot)
        #expect(review.target(in: workspace) == nil)
        review.clear()
        snapshot.items = [later]
        workspace.home.preview(snapshot)
        #expect(review.target(in: workspace) == nil)
    }
    #endif
}

extension HomeAgentDesktopTests {
    @Test @MainActor func taskCitationsRequireTheLiveTurnAndItsOriginalMessage() throws {
        var state = AppState()
        var chat = Chat(title: "Presentation", role: .task)
        let input = Message("Prepare the presentation", role: .user)
        chat.messages = [input]
        let run = RunSummary(title: "Slides", chatID: chat.id, inputMessageID: input.id)
        state.chats = [chat]
        state.tasks = [run]
        let task = HomeAgentTaskReference(chatID: chat.id, taskID: run.id, messageID: input.id, version: "v1")
        var thread = HomeAgentConversation()
        var turn = HomeAgentConversation.Turn(question: "What changed?", answer: "A task is waiting.")
        turn.tasks = [task]
        thread.turns = [turn]
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 2)
        snapshot.conversations = [thread]
        let reading = HomeAgentReading()
        reading.select(thread)
        let action = try #require(reading.openTask(task, conversation: thread.id, turn: 0, in: snapshot))
        #expect(action.action == .openTask)
        #expect(action.task == task)
        #expect(action.conversationID == thread.id)
        #expect(task.link(in: state)?.message == input.id)
        state.tasks = [RunSummary(title: "Slides", chatID: chat.id, id: run.id, inputMessageID: UUID())]
        #expect(task.link(in: state) == nil)
        state.tasks = [run]
        state.chats[0].archivedAt = .now
        #expect(task.link(in: state) == nil)
        snapshot.conversations[0].turns[0].tasks = [
            .init(chatID: chat.id, taskID: run.id, messageID: input.id, version: "v2")
        ]
        #expect(reading.openTask(task, conversation: thread.id, turn: 0, in: snapshot) == nil)
        snapshot.conversations = [thread]
        reading.overview()
        #expect(reading.openTask(task, conversation: thread.id, turn: 0, in: snapshot) == nil)
    }

    @Test @MainActor func aVerifiedDependencyGoesBackToTheCompletedSourceOnly() {
        var state = AppState()
        let chat = Chat(title: "Presentation", role: .task)
        var run = RunSummary(title: "Hand off", chatID: chat.id)
        state.chats = [chat]
        run.status = .waiting
        state.tasks = [run]
        var item = HomeAgentItem(id: "handoff", version: "checked", kind: .dependency)
        item.chatID = chat.id
        item.taskID = run.id
        #expect(item.sourceTask(in: state) == nil)
        state.tasks[0].status = .completed
        #expect(item.sourceTask(in: state)?.id == run.id)
        state.chats[0].archivedAt = .now
        #expect(item.sourceTask(in: state) == nil)
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func aWithdrawnReplyCanBeRecoveredWithoutRestoringItsSourceOrMigratingIt() throws {
        let original = HomeAgentItem(id: "link", version: "1", kind: .meeting)
        let updated = HomeAgentItem(id: "link", version: "2", kind: .meeting)
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 1)
        snapshot.items = [original]
        let reader = HomeAgentReading()
        reader.reply(to: original, in: snapshot)
        reader.draft = "My unsent question"
        reader.overview()
        snapshot.items = [updated]
        let target = try #require(reader.savedDrafts.first)
        reader.restoreDraft(target)
        #expect(reader.draft == "My unsent question")
        #expect(reader.item(in: snapshot) == nil)
        #expect(reader.question(in: snapshot) == nil)
        reader.reply(to: updated, in: snapshot)
        #expect(reader.draft.isEmpty)
        reader.draft = "New question"
        reader.overview()
        snapshot.items = []
        reader.restoreDraft(target)
        #expect(reader.draft == "My unsent question")
        #expect(reader.question(in: snapshot) == nil)
        reader.draft = ""
        #expect(!reader.savedDrafts.contains(target))
        #expect(reader.savedDrafts.count == 1)
    }

    @Test @MainActor func aWaitingItemCountsOnlyTheConfirmedQueuedTasks() {
        var item = HomeAgentItem(id: "wait", version: "1", kind: .waiting)
        let before = item.impact
        item.blockedCount = 2
        #expect(item.impact != before)
        #expect(item.impact.contains("2"))
        item.blockedCount = 0
        #expect(item.impact == before)
    }
}

extension HomeAgentDesktopTests {
    @Test(arguments: [false, true])
    @MainActor func notificationReachesOneUncoveredWindowAndNeverReplays(cold: Bool) async throws {
        let home = HomeAgentClient(events: NotificationCenter())
        let device = UUID()
        let workspace = UUID()
        var item = HomeAgentItem(id: "notice", version: "now", kind: .meeting)
        item.notificationClaimedHere = true
        var initial = HomeAgentSnapshot(workspaceID: workspace, revision: 1)
        initial.settings.notifications = true
        initial.items = [item]
        let identifier = HomeAgentNotices.identifier(workspaceID: workspace, deviceID: device, item: item)
        var taps = HomeAgentTapQueue()
        if cold {
            let accepted = taps.receive(identifier, home: nil, restoring: true)
            #expect(!accepted)
        }
        let api = HomeAgentAPI(fetch: { initial }, action: { request in
            #expect(request.action == .open)
            #expect(request.version == item.version)
            initial.items[0].isRead = true
            return initial
        }, claim: { _ in throw CancellationError() })
        home.connect(workspaceID: workspace, deviceID: device, revision: 1, api: api, notices: .disabled)
        defer { home.disconnect() }
        let attached = cold ? taps.attach(home) : taps.receive(identifier, home: home, restoring: false)
        #expect(attached)
        await home.resumeSelection()
        let opened = try #require(home.snapshot?.items.first)
        let reader = HomeAgentReading()
        reader.draft = "Keep my question"
        var navigation = WorkspaceNavigation()
        navigation.show(.compose(.home))
        let covered = navigation.openHomeNotice(opened, home: home, workspace: workspace, reader: reader, ready: false)
        #expect(!covered)
        let differentWorkspace = navigation.openHomeNotice(opened, home: home, workspace: UUID(), reader: reader, ready: true)
        #expect(!differentWorkspace)
        #expect(navigation.page == .compose(.home))
        await home.resumeSelection()
        let routed = navigation.openHomeNotice(opened, home: home, workspace: workspace, reader: reader, ready: true)
        #expect(routed)
        #expect(navigation.page == .homeAgent)
        #expect(reader.expanded?.matches(opened) == true)
        #expect(reader.target.source?.matches(opened) == true)
        reader.overview()
        #expect(reader.draft == "Keep my question")
        navigation.show(.compose(.home))
        let replay = taps.receive(identifier, home: home, restoring: false)
        #expect(replay)
        await home.resumeSelection()
        let reopened = navigation.openHomeNotice(opened, home: home, workspace: workspace, reader: reader, ready: true)
        #expect(!reopened)
        #expect(navigation.page == .compose(.home))
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func ordinaryHomeChatBookmarksOnlySurviveInTheirOwnWindowAndChat() {
        let first = HomeAgentReading()
        let second = HomeAgentReading()
        let id = UUID()
        let place = first.ordinaryPosition(for: id)
        place.observe(offset: 208, nearEnd: false)
        place.leave()
        #expect(second.ordinaryPosition(for: id).takeOffset() == nil)
        #expect(first.ordinaryPosition(for: UUID()).takeOffset() == nil)
        #expect(first.ordinaryPosition(for: id).takeOffset() == 208)
        #expect(place.takeOffset() == nil)
        place.observe(offset: 0, nearEnd: false)
        place.leave()
        #expect(place.takeOffset() == 0)
        place.observe(offset: 490, nearEnd: true)
        place.leave()
        #expect(place.takeOffset() == nil)
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func answerItemLinksMatchOnlyOneCurrentVersion() {
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 4)
        let first = HomeAgentItem(id: "a", version: "v1", kind: .approval)
        let next = HomeAgentItem(id: "a", version: "v2", kind: .approval)
        let other = HomeAgentItem(id: "b", version: "v1", kind: .waiting)
        var turn = HomeAgentConversation.Turn(question: "What is pending?", answer: "An approval.")
        turn.itemVersions = [first.version, ""]
        snapshot.items = [first]
        #expect(turn.citedItems(in: snapshot) == [first])
        snapshot.items = [next]
        #expect(turn.citedItems(in: snapshot).isEmpty)
        snapshot.items = [first, other]
        #expect(turn.citedItems(in: snapshot).isEmpty)
        snapshot.items = []
        snapshot.snoozed = [first]
        #expect(turn.citedItems(in: snapshot).isEmpty)
    }

    @Test @MainActor func reminderCutoffDoesNotImplyApprovalExpiry() throws {
        let chat = Chat(title: "Pitch slides", role: .task)
        var item = HomeAgentItem(id: "meeting", version: "earlier", kind: .meeting)
        item.chatID = chat.id
        let start = Date.now.addingTimeInterval(180)
        item.eventDate = start
        item.previousEventDate = start.addingTimeInterval(3600)
        // The reminder can end at the meeting or at an earlier calendar grant cutoff.
        for cutoff in [start, start.addingTimeInterval(-60)] {
            item.expiresAt = cutoff
            let deadline = HomeAgentCopy.when(cutoff)
            var state = AppState()
            // An older host provides only expiresAt, with no evidence about its cause.
            let wire = try JSONEncoder().encode(item)
            let legacy = try JSONDecoder().decode(HomeAgentItem.self, from: wire)
            #expect(legacy.expiresWithApproval == nil)
            let unnamed = legacy.impact(in: state)
            #expect(unnamed.contains(deadline))
            #expect(unnamed == L10n.text("Approval is pending. This reminder ends at \(deadline)."))
            #expect(!unnamed.contains(L10n.text("Approval is pending and expires at \(deadline).")))
            state.chats = [chat]
            let named = item.impact(in: state)
            let title = chat.title
            #expect(named.contains(title) && named.contains(deadline))
            #expect(!named.contains(L10n.text("An action in “\(title)” needs approval by \(deadline).")))
        }
    }

    @Test @MainActor func movingAnEventShowsBothTimesAndExplainsTheActualApprovalDeadline() {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: .now)
        var item = HomeAgentItem(id: "meeting", version: "earlier", kind: .meeting)
        item.previousEventDate = start.addingTimeInterval(17 * 3600)
        item.eventDate = start.addingTimeInterval(15 * 3600)
        item.expiresAt = start.addingTimeInterval(14 * 3600)
        item.expiresWithApproval = true
        let chat = Chat(title: "Pitch slides", role: .task)
        item.chatID = chat.id
        var state = AppState()
        state.chats = [chat]
        #expect(item.title.contains(HomeAgentCopy.time(start.addingTimeInterval(17 * 3600))))
        #expect(item.title.contains(HomeAgentCopy.time(start.addingTimeInterval(15 * 3600))))
        #expect(item.impact(in: state).contains(chat.title))
        #expect(item.impact(in: state).contains(HomeAgentCopy.time(start.addingTimeInterval(14 * 3600))))
        let deadline = HomeAgentCopy.when(start.addingTimeInterval(14 * 3600))
        let title = chat.title
        #expect(item.impact(in: state) == L10n.text("An action in “\(title)” needs approval by \(deadline)."))
        state.chats.removeAll()
        #expect(!item.impact(in: state).contains(chat.title))
        #expect(item.impact(in: state) == L10n.text("Approval is pending and expires at \(deadline)."))
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func onlyAConfirmedServiceStopExplainsTheInterruptedReply() {
        var item = HomeAgentItem(id: "reply", version: "paused", kind: .waiting)
        let genericTitle = item.title
        let genericImpact = item.impact
        let genericExplanation = item.explanation
        item.interrupted = false
        #expect(item.title == genericTitle)
        item.interrupted = true
        #expect(item.title != genericTitle)
        #expect(item.impact != genericImpact)
        #expect(item.explanation != genericExplanation)
        #expect(item.nextStep == L10n.text("Open task"))
    }
}

extension HomeAgentDesktopTests {
    @Test func temporaryDisconnectRetainsAnExistingHomeRouteButDoesNotInventOneForLegacyHosts() {
        var navigation = WorkspaceNavigation()
        #expect(!navigation.offersHome(supported: false, reconnecting: true))
        #expect(navigation.offersHome(supported: true, reconnecting: false))
        navigation.openHome()
        navigation.show(.compose(.home))
        #expect(navigation.offersHome(supported: false, reconnecting: true))
        #expect(!navigation.offersHome(supported: false, reconnecting: false))
        navigation = WorkspaceNavigation()
        #expect(!navigation.offersHome(supported: false, reconnecting: true))
    }
}

extension HomeAgentDesktopTests {
    @Test @MainActor func progressUsesOnlyTheFreshlyProjectedReferenceAndKeepsTheDraft() {
        let changed = HomeAgentTaskReference(chatID: UUID(), taskID: UUID(), messageID: UUID(), version: "old")
        let stable = HomeAgentTaskReference(chatID: UUID(), taskID: UUID(), messageID: UUID(), version: "other")
        let latest = HomeAgentTaskReference(chatID: changed.chatID, taskID: changed.taskID,
                                            messageID: changed.messageID, version: "new")
        let reader = HomeAgentReading()
        var turn = HomeAgentConversation.Turn(question: "Any progress?", answer: "Two pending.")
        turn.tasks = [changed, stable]
        var thread = HomeAgentConversation()
        thread.turns = [turn]
        var snapshot = HomeAgentSnapshot(workspaceID: UUID(), revision: 2)
        snapshot.conversations = [thread]
        reader.select(thread)
        reader.draft = "My question"
        #expect(reader.openTask(changed, conversation: thread.id, turn: 0, in: snapshot) != nil)
        snapshot.conversations[0].turns[0].updatedTaskIDs = [changed.taskID]
        snapshot.conversations[0].turns[0].tasks = [latest, stable]
        #expect(reader.openTask(latest, conversation: thread.id, turn: 0, in: snapshot)?.task == latest)
        #expect(reader.openTask(changed, conversation: thread.id, turn: 0, in: snapshot) == nil)
        #expect(reader.openTask(stable, conversation: thread.id, turn: 0, in: snapshot) != nil)
        #expect(reader.draft == "My question")
        #expect(reader.question(in: snapshot)?.conversationID == thread.id)
        var followup = HomeAgentConversation.Turn(question: "What about now?", answer: "One pending.")
        followup.tasks = [latest]
        snapshot.conversations[0].turns.append(followup)
        #expect(reader.openTask(latest, conversation: thread.id, turn: 1, in: snapshot) != nil)
        #expect(reader.openTask(stable, conversation: thread.id, turn: 1, in: snapshot) == nil)
        #expect(reader.openTask(changed, conversation: thread.id, turn: 0, in: snapshot) == nil)
        snapshot.conversations = []
        #expect(reader.question(in: snapshot) == nil)
        #expect(reader.draft == "My question")
    }
}
