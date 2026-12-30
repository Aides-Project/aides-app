import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
struct DesktopWorkspaceLookupTests {
    private let workspace = UUID()
    private let work = Area(name: "Work", icon: .briefcase, sortOrder: 0)
    private let travel = Area(name: "Travel", icon: .folder, sortOrder: 1)
    private let options = ContextOptions(revision: 5, items: [], supportsWorkspaceSearch: true)

    /// Syntactically valid test locator. Only the host can establish authenticity.
    private func locator(kind: WorkspaceSourceKind = .record, project: UUID? = nil,
                         chat: UUID? = nil, localOnly: Bool = false) -> WorkspaceSource {
        var result = WorkspaceSource(workspace: workspace, area: work.id, project: project,
            chat: chat, kind: kind, id: UUID(), version: 3, fingerprint: "synthetic", localOnly: localOnly)
        result.signature = Data(repeating: 0x19, count: 32).base64EncodedString()
        return result
    }

    @Test func onlyBareLookupCanBeReplacedByAnExplicitInterval() {
        var menu = TurnSelection(revision: 6)
        #expect(ChatHistoryReview.mayReviewInterval(menu))
        menu.lookup = true
        let original = ChatReviewBaseline(menu)
        #expect(ChatHistoryReview.mayReviewInterval(menu))
        #expect(original.matches(menu))
        var edited = menu
        edited.subagents = true
        #expect(!ChatHistoryReview.mayReviewInterval(edited))
        edited = menu
        edited.messageOnly = true
        #expect(!ChatHistoryReview.mayReviewInterval(edited))
        edited = menu
        edited.workspaceSources = [locator()]
        #expect(!ChatHistoryReview.mayReviewInterval(edited))
        #expect(!original.matches(edited))
    }

    @Test func localRangeSearchKeepsTheQuestionAndTheChoicesForManualReview() throws {
        var state = AppState()
        let account = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        let enabled = state.enableCloudConnection(account)
        try #require(enabled)
        let model = try #require(state.models.first { $0.connectionID == account })
        let route = try #require(ChatModelRoute(model, in: state))
        var thread = Chat(title: "Same name", role: .task, areaID: work.id)
        thread.messages = [
            Message("A side discussion", role: .user), Message("Not relevant", role: .assistant),
            Message("Give two options", role: .user), Message("Orchard or Harbor", role: .assistant),
            Message("就定第二个", role: .user), Message("I'll note it.", role: .assistant),
            Message("Wait", role: .user), Message("Pending", role: .assistant),
        ]
        let answer = LocalTurnPreview.starts(in: thread, matching: "harbor")
        #expect(answer.map(\.id) == [thread.messages[2].id])
        #expect(answer.first?.role == .assistant && answer.first?.excerpt.contains("Harbor") == true)
        let user = LocalTurnPreview.starts(in: thread, matching: "第二")
        #expect(user.first?.role == .user)
        #expect(user.map(\.number) == [3])
        let chosen = try #require(ReviewedInterval(chat: thread, messages: thread.messages[4...7], route: route))
        let middle = try #require(ReviewedInterval(chat: thread, messages: thread.messages[4...5], route: route))
        #expect(LocalTurnPreview.extending(middle, in: thread, before: false) == chosen)
        #expect(LocalTurnPreview.extending(chosen, in: thread, before: false) == nil)
        let earlier = try #require(LocalTurnPreview.extending(chosen, in: thread, before: true))
        #expect(earlier.ids == thread.messages[2...7].map(\.id))
        #expect(chosen.ids == thread.messages[4...7].map(\.id))
        let available = LocalTurnPreview.starts(in: thread, matching: "第二", keeping: earlier.ids.first)
        #expect(available.map(\.number) == [2, 3])
        var removed = thread
        removed.messages[3] = removed.messages[3].displaying("Harbor", until: .now.addingTimeInterval(120))
        #expect(LocalTurnPreview.starts(in: removed, matching: "harbor").isEmpty)
        #expect(LocalTurnPreview.extending(chosen, in: removed, before: true) == nil)
        #expect(earlier.start(in: removed) == nil)
        var changed = thread
        changed.messages[4] = Message("Wait", role: .user, id: thread.messages[4].id)
        #expect(LocalTurnPreview.extending(chosen, in: changed, before: true) == nil)
        let other = Chat(title: thread.title, role: .task, areaID: work.id)
        #expect(LocalTurnPreview.extending(chosen, in: other, before: true) == nil)
    }

    @Test func continuousPicksNeedAnUnchangedChatAndCapableHost() throws {
        var state = AppState()
        let account = CloudPreviewData.save(.chatGPTSubscription, to: &state)
        let enabled = state.enableCloudConnection(account)
        try #require(enabled)
        let model = try #require(state.models.first { $0.connectionID == account })
        let route = try #require(ChatModelRoute(model, in: state))
        var chat = Chat(title: "Sample", role: .task, areaID: work.id)
        chat.messages = (0..<20).flatMap { n in
            [Message("Prompt \(n)", role: .user), Message("Reply \(n)", role: .assistant)]
        }
        state.areas = [work]
        state.chats = [chat]
        let portion = chat.messages[2..<38]
        let interval = try #require(ReviewedInterval(chat: chat, messages: portion, route: route))
        #expect(interval.start(in: chat) == 2)
        #expect(ReviewedInterval(chat: chat, messages: chat.messages[0..<38], route: route) == nil)
        #expect(ReviewedInterval(chat: chat, messages: chat.messages[1..<21], route: route) == nil)
        #expect(ReviewedInterval(chat: chat, messages: chat.messages[0..<19], route: route) == nil)
        #expect(ReviewedInterval(chat: chat, messages: chat.messages[0..<0], route: route) == nil)
        #expect(ReviewedInterval(chat: chat, messages: chat.messages[0..<8], route: route)?.shortSelection == true)
        var long = chat
        long.messages[5] = Message(String(repeating: "字", count: 1366), role: .assistant)
        #expect(ReviewedInterval(chat: long, messages: long.messages[0..<20], route: route) == nil)
        var next = TurnSelection(revision: 5)
        next.modelID = model.id
        next.connectionID = route.connectionID
        next.credentialRevision = route.credentialRevision
        next.reviewedInterval = interval
        let picks = portion.map { message in
            var source = WorkspaceSource(workspace: workspace, area: work.id, chat: chat.id, kind: .message,
                id: message.id, version: 4, position: message.role.rawValue, fingerprint: "sample", localOnly: false)
            source.signature = Data(repeating: 0x19, count: 32).base64EncodedString()
            return source
        }
        next.workspaceSources = picks
        var newHost = options
        newHost.supportsReviewedInterval = true
        #expect(!WorkspaceLookup.accepts(next, in: options, workspace: workspace, local: false))
        #expect(WorkspaceLookup.accepts(next, in: newHost, workspace: workspace, local: false))
        #expect(!WorkspaceLookup.accepts(next, in: newHost, workspace: workspace, local: true))
        #expect(WorkspaceLookup.available(next, from: work.id, in: state))
        var disconnected = state
        disconnected.models.removeAll(where: { $0.id == route.modelID })
        #expect(!WorkspaceLookup.available(next, from: work.id, in: disconnected))
        var replaced = state
        replaced.chats[0] = Chat(title: chat.title, role: .task, areaID: work.id)
        replaced.chats[0].messages = chat.messages
        #expect(!WorkspaceLookup.available(next, from: work.id, in: replaced))
        var corrected = state
        corrected.chats[0].messages[10] = Message("Changed", role: .user, id: chat.messages[10].id)
        #expect(!WorkspaceLookup.available(next, from: work.id, in: corrected))
        // The user can review a prefix without sharing that it is one.
        let prefix = chat.messages.prefix(12)
        let plain = try #require(ReviewedInterval(chat:chat, messages:prefix, route:route))
        #expect(plain.confirmedStart == nil)
        #expect(ReviewedInterval(chat:chat, messages:portion, route:route, confirmStart:true) == nil)
        let confirmed = try #require(ReviewedInterval(chat:chat, messages:prefix, route:route, confirmStart:true))
        #expect(confirmed.start(in:chat) == 0)
        var shifted = chat
        shifted.messages.insert(contentsOf:[Message("Earlier",role:.user), Message("Older",role:.assistant)],at:0)
        #expect(plain.start(in:shifted) == 2)
        #expect(confirmed.start(in:shifted) == nil)
        var anchored = next
        anchored.reviewedInterval = confirmed
        anchored.workspaceSources = prefix.enumerated().map { n, item in
            var source = WorkspaceSource(workspace:workspace,area:work.id,chat:chat.id,kind:.message,
                id:item.id,version:4,position:item.role.rawValue,fingerprint:"sample",localOnly:false)
            source.signature = Data(repeating:0x19,count:32).base64EncodedString()
            source.intervalOnly = true
            source.confirmedChatStart = n == 0 ? true : nil
            return source
        }
        #expect(anchored.validIntervalPicks)
        #expect(!WorkspaceLookup.accepts(anchored,in:newHost,workspace:workspace,local:false))
        var capable = newHost
        capable.supportsConfirmedStart = true
        #expect(WorkspaceLookup.accepts(anchored,in:capable,workspace:workspace,local:false))
        anchored.reviewedInterval = plain
        #expect(!anchored.validIntervalPicks)
        var short = next
        short.reviewedInterval = ReviewedInterval(chat:chat, messages: chat.messages[2..<4], route:route)
        short.workspaceSources = Array(picks.prefix(2))
        #expect(!short.validIntervalPicks)
        short.workspaceSources?[0].intervalOnly = true
        short.workspaceSources?[1].intervalOnly = true
        #expect(short.validIntervalPicks)
        #expect(!WorkspaceLookup.accepts(short, in:newHost, workspace:workspace, local:false))
        newHost.supportsShortInterval = true
        #expect(WorkspaceLookup.accepts(short, in:newHost, workspace:workspace, local:false))
        #expect(WorkspaceLookup.available(short, from:work.id, in:state))
        short.reviewedInterval = nil
        #expect(!WorkspaceLookup.accepts(short, in:newHost, workspace:workspace, local:false))
        #expect(!WorkspaceLookup.available(short, from:work.id, in:state))
        var changed = next
        changed.workspaceSources?.swapAt(0, 2)
        #expect(!changed.validIntervalPicks)
        changed = next
        changed.lookup = true
        #expect(!changed.validIntervalPicks)
        changed = next
        changed.reviewedInterval = nil
        #expect(!WorkspaceLookup.accepts(changed, in: newHost, workspace: workspace, local: false))
        state.chats[0].messages.insert(Message("Inserted", role: .user), at: 6)
        #expect(!WorkspaceLookup.available(next, from: work.id, in: state))
        next.removeWorkspaceSource(picks[4])
        #expect(next.reviewedInterval == nil && next.workspaceSources == nil)
    }

    @Test func absentCapabilityLeavesChatSearchAndExistingSelectionsIntact() throws {
        var selection = TurnSelection(revision: 5)
        selection.skill = UUID()
        let source = locator()
        let chat = Chat(title: "Travel expense", role: .task, areaID: travel.id)
        var archived = chat
        archived.archivedAt = Date()
        #expect(matchingChats([chat, archived], query: "EXPENSE").map(\.id) == [chat.id])
        for flag in [Bool?.none, false] {
            let legacy = ContextOptions(revision: 5, items: [], supportsWorkspaceSearch: flag)
            #expect(WorkspaceLookup.accepts(selection, in: legacy, workspace: nil, local: true))
            var next = selection
            next.workspaceSources = [source]
            #expect(!WorkspaceLookup.accepts(next, in: legacy, workspace: workspace, local: true))
        }
        #expect(selection.workspaceSources == nil && selection.skill != nil)
    }

    @Test func workspaceAndModelChangesCannotReuseSelections() {
        var selection = TurnSelection(revision: 5)
        selection.workspaceSources = [locator(localOnly: true)]
        #expect(WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: true))
        #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: false))
        #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: UUID(), local: true))
        #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: nil, local: true))
        selection.workspaceSources = [locator()]
        #expect(WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: false))
        selection.record = UUID()
        #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: true))
        selection.record = nil
        selection.analysisDocuments = [UUID(), UUID()]
        #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: true))
    }

    @Test func malformedAndDuplicateAddressesFailClosed() {
        var selection = TurnSelection(revision: 5)
        var unsigned = locator()
        unsigned.signature = ""
        let valid = locator()
        for sources in [[], [unsigned], [valid, valid], (1...9).map { _ in locator() }] {
            selection.workspaceSources = sources
            #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: true))
        }
        selection.workspaceSources = nil
        selection.handoffChatID = UUID()
        #expect(!WorkspaceLookup.accepts(selection, in: options, workspace: workspace, local: true))
    }

    @Test func explicitPicksRetainOnlyChosenMessagesInSelectionOrder() throws {
        let chat = Chat(title: "One", role: .task, areaID: work.id)
        var state = AppState()
        state.areas = [work]
        state.chats = [chat]
        let picks = (1...9).map { _ in locator(kind: .message, chat: chat.id) }
        var turn = TurnSelection(revision: 5)
        turn.skill = UUID()
        let skill = turn.skill
        for index in 0..<8 {
            turn = try #require(WorkspaceLookup.reference(picks[index], to: turn,
                                                         from: nil, in: state))
            #expect(turn.workspaceSources == Array(picks[0...index]))
            #expect(WorkspaceLookup.accepts(turn, in: options, workspace: workspace, local: false))
        }
        #expect(WorkspaceLookup.reference(picks[8], to: turn, from: nil, in: state) == nil)
        let again = try #require(WorkspaceLookup.reference(picks[1], to: turn,
                                                          from: nil, in: state))
        #expect(again.workspaceSources == turn.workspaceSources)
        turn.removeWorkspaceSource(picks[1])
        turn = try #require(WorkspaceLookup.reference(picks[8], to: turn, from: nil, in: state))
        #expect(turn.workspaceSources == picks.filter { $0 != picks[1] })
        #expect(!turn.lookup && turn.approved.isEmpty && turn.skill == skill && turn.handoffChatID == nil)
        for pick in picks { turn.removeWorkspaceSource(pick) }
        #expect(turn.workspaceSources == nil && turn.skill == skill)
    }

    @Test func messageSelectionCannotChangeScopeOrDropARestrictedMember() throws {
        let chat = Chat(title: "Similar", role: .task, areaID: work.id)
        let other = Chat(title: "Similar", role: .task, areaID: work.id)
        var state = AppState()
        state.areas = [work]
        state.chats = [chat, other]
        let first = locator(kind: .message, chat: chat.id)
        let restricted = locator(kind: .message, chat: chat.id, localOnly: true)
        var changed = first
        changed.signature = Data(repeating: 0x22, count: 32).base64EncodedString()
        var invalid = locator(kind: .message, chat: chat.id)
        invalid.signature = ""
        let turn = try #require(WorkspaceLookup.reference(first, to: TurnSelection(revision: 5),
                                                         from: nil, in: state))
        for wrong in [changed, invalid, locator(), locator(kind: .message), locator(kind: .message, chat: other.id)] {
            #expect(WorkspaceLookup.reference(wrong, to: turn, from: nil, in: state) == nil)
        }
        var legacy = turn
        legacy.handoffChatID = other.id
        #expect(WorkspaceLookup.reference(restricted, to: legacy, from: nil, in: state) == nil)
        let both = try #require(WorkspaceLookup.reference(restricted, to: turn, from: nil, in: state))
        #expect(WorkspaceLookup.accepts(both, in: options, workspace: workspace, local: true))
        #expect(!WorkspaceLookup.accepts(both, in: options, workspace: workspace, local: false))
        state.chats[0].archivedAt = .now
        #expect(!WorkspaceLookup.available(both, from: nil, in: state))
        #expect(both.workspaceSources == [first, restricted])
    }

    @Test func reviewOrderUsesOnlyResolvedRolesAndMessagesInOneChat() throws {
        let first = Message("A", role: .user)
        let reply = Message("A", role: .assistant)
        let last = Message("B", role: .user)
        var chat = Chat(title: "Private heading", role: .task, areaID: work.id)
        let other = Chat(title: chat.title, role: .task, areaID: work.id)
        chat.messages = [first, reply, Message("hidden", role: .user), Message("hidden", role: .assistant), last]
        var state = AppState()
        state.areas = [work]
        state.chats = [chat, other]
        func pick(_ message: Message, owner: UUID? = nil, role: String? = nil, local: Bool = false) -> WorkspaceSource {
            WorkspaceSource(workspace: workspace, area: work.id, chat: owner ?? chat.id, kind: .message,
                            id: message.id, version: 1, position: role ?? message.role.rawValue,
                            fingerprint: "synthetic", localOnly: local)
        }
        let original = [pick(first), pick(reply), pick(last)]
        let display = try #require(WorkspaceMessageOrder.resolve([original[2], original[1], original[0]], in: state))
        #expect(display == original)
        #expect(original[1].lookupLabel(in: state, chronological: display).hasPrefix("2/3"))
        #expect(original[2].lookupLabel(in: state, chronological: display).hasPrefix("3/3"))
        #expect(!original[1].lookupLabel(in: state, chronological: display).contains(chat.title))
        let restricted = pick(reply, local: true)
        let local = try #require(WorkspaceMessageOrder.resolve([restricted, pick(first)], in: state))
        let caption = restricted.lookupLabel(in: state, chronological: local)
        #expect(caption.hasPrefix(L10n.text("Local only")) && caption.contains("2/2"))
        for bad in [pick(reply, role: "unknown"), pick(reply, role: "user"), pick(reply, owner: other.id),
                    pick(first), pick(Message("absent", role: .assistant))] {
            #expect(WorkspaceMessageOrder.resolve([pick(first), bad], in: state) == nil)
        }
        let cite = ContextCitation(id: "R8", kind: .reference, location: original[1].location,
                                   label: "Assistant reply · original order 2/3 · excerpt · read-only")
        #expect(ChatCitation.caption(cite, chinese: true) == "助手回复（节选），原对话顺序 2/3")
        #expect(ChatCitation.caption(cite, chinese: false) == "Assistant reply (Excerpt), original order 2/3")
        let group = ContextCitation(id: "R3", kind: .reference, location: original[1].location,
            label: "Assistant reply · chat group 2 · original order 2/2 · full text · read-only")
        #expect(ChatCitation.caption(group, chinese: true) == "对话组 2，助手回复（全文），原对话顺序 2/2")
        #expect(ChatCitation.caption(group, chinese: false) == "Chat group 2, Assistant reply (Full text), original order 2/2")
        let singleton = ContextCitation(id: "R1", kind: .reference, location: original[0].location,
            label: "User message · chat group 1 · excerpt · read-only")
        #expect(ChatCitation.caption(singleton, chinese: false) == "Chat group 1, User message (Excerpt)")
    }

    @Test func legacyDestinationLabelsNeverAuthorizeAnOrdinaryReference() throws {
        let project = Project(name: "Project", areaID: work.id)
        let other = Project(name: "Project", areaID: travel.id)
        var state = AppState()
        state.areas = [travel, work]
        state.projects = [project, other]
        let source = locator(project: project.id)
        let chat = Chat(title: "Budget", role: .task, projectID: project.id, areaID: work.id)
        let sameName = Chat(title: "Budget", role: .task, projectID: project.id)
        state.chats = [chat, sameName, Chat(title: "Budget", role: .task, areaID: work.id),
                       Chat(title: "Budget", role: .project, projectID: project.id),
                       Chat(title: "Budget", role: .task, projectID: other.id, areaID: travel.id)]
        #expect(WorkspaceLookup.destinations(for: source, from: travel.id, in: state).map(\.id) == [chat.id, sameName.id])
        #expect(WorkspaceLookup.destinations(for: source, from: work.id, in: state).isEmpty)
        #expect(!WorkspaceLookup.isCrossAreaResource(locator(kind: .message), from: nil))

        var base = TurnSelection(revision: 5)
        base.skill = UUID()
        let reference = try #require(WorkspaceLookup.reference(source, to: base, from: travel.id, in: state))
        #expect(reference.handoffChatID == nil && reference.workspaceSources == [source])
        #expect(reference.skill == base.skill && base.workspaceSources == nil)
        var old = reference
        for destination in [chat.id, sameName.id, UUID()] {
            old.handoffChatID = destination
            #expect(!WorkspaceLookup.available(old, from: travel.id, in: state))
            #expect(!WorkspaceLookup.accepts(old, in: options, workspace: workspace, local: true))
            #expect(!WorkspaceLookup.accepts(old, in: options, workspace: workspace, local: false))
            #expect(WorkspaceLookup.reference(source, to: old, from: travel.id, in: state) == nil)
        }
        state.chats[0].archivedAt = .now
        #expect(WorkspaceLookup.available(reference, from: travel.id, in: state))
        state.projects[0].areaID = travel.id
        #expect(!WorkspaceLookup.available(reference, from: travel.id, in: state))
    }

    @Test func switchingToSelectedMaterialCannotReclassifyAnOldFileChange() {
        var turn = TurnSelection(revision: 5)
        let file = locator(kind: .file)
        turn.workspaceSources = [file]
        turn.handoffChatID = UUID()
        turn.documents = [UUID()]
        turn.skill = UUID()
        let before = ChatReviewBaseline(turn)
        turn.useOnlyMaterial(true)
        #expect(before.matches(turn))
        let remaining = (turn.documents, turn.skill)
        turn.removeLegacyHandoff()
        #expect(turn.workspaceSources == nil && turn.handoffChatID == nil)
        #expect(turn.documents == remaining.0 && turn.skill == remaining.1 && !turn.lookup)
        turn.workspaceSources = [file]
        turn.removeLegacyHandoff()
        turn.useOnlyMaterial(true)
        #expect(turn.workspaceSources == [file] && turn.selectedOnly == true)
    }

    @Test func clearRemovesTheAddressAndDestinationTogetherWithoutGrantingLookup() throws {
        var state = AppState()
        state.areas = [travel, work]
        let chat = Chat(title: "Meetings", role: .task, areaID: work.id)
        state.chats = [chat]
        let source = locator()
        var selected = TurnSelection(revision: 5)
        selected.workspaceSources = [source]
        selected.handoffChatID = chat.id
        #expect(!WorkspaceLookup.available(selected, from: travel.id, in: state))
        #expect(selected.hasChoices && !selected.lookup && selected.approved.isEmpty)
        let encoded = try JSONEncoder().encode(selected)
        let decoded = try JSONDecoder().decode(TurnSelection.self, from: encoded)
        #expect(decoded.workspaceSources == [source] && decoded.handoffChatID == chat.id)
        #expect(!String(decoding: encoded, as: UTF8.self).contains(chat.title))
        selected.removeWorkspaceSource(source)
        #expect(!selected.hasChoices && selected.handoffChatID == nil && selected.workspaceSources == nil)
    }

    #if DEBUG
    @Test func composerRechecksHostOptionsBeforeEnablingSend() throws {
        let client = Workspace(preview: true)
        let peer = ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53209"),
                                credential: .init(token: "synthetic", deviceID: UUID()),
                                requests: ConnectionRequests(revoked: {}))
        client.previewPeer(peer, cursor: .init(workspaceID: workspace, generation: UUID(), position: 0))
        let model = try #require(client.state.chatModels.first { $0.kind.isLocal })
        let chat = Chat(title: "", role: .task, areaID: travel.id)
        let target = try #require(ChatTurnTarget(client, chat: chat, model: model))
        var state = client.state
        state.areas = [travel, work]
        var turn = target.initialSelection(options.revision)
        turn.workspaceSources = [locator()]
        let sources = ChatTurnSources()
        sources.loaded = target
        sources.options = options
        #expect(sources.checked(turn, for: target, in: state))
        sources.options = ContextOptions(revision: 5, items: [])
        #expect(!sources.checked(turn, for: target, in: state))
        sources.options = ContextOptions(revision: 6, items: [], supportsWorkspaceSearch: true)
        #expect(!sources.checked(turn, for: target, in: state))
        sources.options = options
        state.areas = [travel]
        #expect(!sources.checked(turn, for: target, in: state))
    }
    #endif
}
