import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewScopeTests {
    private func queue(_ count: Int, in f: OperationFixture, titles: [String] = []) async throws -> [UUID] {
        var ids = [UUID]()
        for index in 0..<count {
            let id = UUID()
            _ = try await f.service.createChat(.init(title: titles.indices.contains(index) ? titles[index] : "Parcel \(index)", role: .task, projectID: nil,
                                                      areaID: nil, id: id), deviceID: f.owner)
            let input = NewMessage(text: "Private body CHECK_PRIVATE_HOME_TASK_507", modelID: f.model.id, approveCloud: false,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await f.service.message(in: id, input: input, deviceID: f.owner)
            ids.append(id)
        }
        return ids
    }

    private let queued = HomeSearchRestrictions(states: [.queued], recent: false, role: nil,
                                                device: nil, assignedTarget: nil)

    @Test func legacyAggregateWithoutMembershipKeepsOnlyVerifiableLinks() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(10, in: f)
        var state = await f.service.store.snapshot()
        let id = UUID()
        let first = try state.homeReviewedPage(queued, device: f.owner, now: .now)
        try #require(first.rows.count == 8 && first.totalMatches == 10)
        try state.fixtureHomeReceipt(first, id: id, owner: f.owner)
        let second = HomeAgentConversation.Turn(question: "What about the first one?", answer: "First displayed task")
        state.homeAgent?.conversations[0].value.turns.append(second)
        // Simulate a pre-membership ledger at the Codable boundary.
        state.homeAgent?.conversations[0].totals = nil
        let data = try AppJSON.encoder().encode(state.homeAgent)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var records = try #require(object["conversations"] as? [[String: Any]])
        records[0].removeValue(forKey: "totals")
        object["conversations"] = records
        let legacy = try AppJSON.decoder().decode(HomeAgentLedger.self, from: JSONSerialization.data(withJSONObject: object))
        try #require(legacy.conversations.first?.totals == nil)
        state.homeAgent = legacy
        state.reconcileHome(now: .now, force: true)
        let result = try #require(state.homeSnapshot(for: f.owner, now: .now).conversations.first)
        #expect(!result.turns[0].answer.contains("10") && result.turns[0].tasks == first.rows.compactMap { $0.task?.reference })
        #expect(result.turns[1].answer == "First displayed task")
        let updated = try AppJSON.encoder().encode(state.homeAgent)
        let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: updated)
        #expect(restored.conversations.first?.totals?.isEmpty == true)
        #expect(restored.conversations.first?.value == result)
    }
}

extension HomeOverviewScopeTests {
    @Test func repeatedCountsShareOnlySerializedMembersAndRespectLastClearAndThirdDeviceRevocation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let third = try await f.service.pair(code: f.service.host.createInvite(), name: "Observer").deviceID
        _ = try await queue(12, in: f)
        var state = await f.service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        func members(_ snapshot: ServerState) throws -> Int {
            let data = try AppJSON.encoder().encode(snapshot.homeAgent)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let history = try #require(json["conversations"])
            let restored = try AppJSON.decoder().decode(HomeAgentLedger.self, from: data)
            #expect(restored == snapshot.homeAgent)
            guard let dictionary = history as? [String: Any] else { return 0 }
            let groups = try #require(dictionary["members"] as? [String: Any])
            // The earlier [Conversation] layout must fail closed, not
            // silently decode a member list as a set of empty records.
            let encoded = try JSONSerialization.data(withJSONObject: history)
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode([HomeAgentLedger.Conversation].self, from: encoded)
            }
            var damaged = dictionary
            damaged["members"] = [:]
            let broken = try JSONSerialization.data(withJSONObject: damaged)
            #expect(throws: (any Error).self) {
                try AppJSON.decoder().decode(HomeConversationStorage.self, from: broken)
            }
            return groups.count
        }
        for device in [f.owner, f.owner, f.peer, third] {
            let page = try state.homeReviewedPage(queued, device: device, now: .now)
            try state.fixtureHomeReceipt(page, id: UUID(), owner: device)
        }
        state.prepareWorkspaceCommit()
        #expect(try members(state) == 3)
        #expect(try state.homeSnapshot(for: third, now: .now).conversations.count == 1)
        #expect(try state.homeSnapshot(for: f.owner, now: .now).conversations.count == 2)
        let committed = state
        try await f.service.store.update { db in db = committed }
        _ = try await f.service.revoke(third, deviceID: f.owner)
        state = await f.service.store.snapshot()
        #expect(try members(state) == 2)
        #expect(throws: (any Error).self) { try state.homeSnapshot(for: third, now: .now) }
        try state.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.owner, now: .now)
        #expect(try members(state) == 1)
        #expect(try state.homeSnapshot(for: f.peer, now: .now).conversations.count == 1)
        try state.applyHomeAction(.init(workspaceID: workspace, action: .clear), device: f.peer, now: .now)
        #expect(try members(state) == 0)
    }
}

extension HomeOverviewScopeTests {
    @Test func explicitPagesReopenWithTheSameOrderedPinsAndStopAtTheLastMember() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ids = try await queue(17, in: f)
        let id = UUID()
        let before = try await f.service.homeSnapshot(f.owner)
        try #require(before.scopeQueryVersion == 1)
        var action = HomeAgentAction(workspaceID: before.workspaceID, action: .ask)
        action.conversationID = id
        action.language = "zh-Hans"
        action.scopeQuery = .start(status: .queued, revision: before.revision)
        var state = await f.service.store.snapshot()
        let plan = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
        #expect(!plan.supportsGeneration && plan.tasks.count == 8)
        #expect(plan.page.lines(chinese: true, forModel: true).isEmpty)
        #expect(throws: (any Error).self) { try plan.save("Invented list", in: &state, now: .now) }
        let first = try await f.service.homeAction(action, device: f.owner)
        #expect(first.nextScopeTurns?[id] == 0)
        #expect(first.conversations.first?.turns.first?.scopeQuery == action.scopeQuery)
        #expect(first.conversations.first?.turns.first?.question.contains("排队") == true)
        #expect(!String(describing: first.conversations).contains("CHECK_PRIVATE_HOME_TASK_507"))
        let reopened = try await AidesService(host: f.service.host)
        let other = try await reopened.homeSnapshot(f.peer)
        #expect(other.conversations.isEmpty && other.nextScopeTurns == nil)
        var snapshot = try await reopened.homeSnapshot(f.owner)
        #expect(snapshot.conversations == first.conversations)
        action.language = "en"
        for offset in 0...1 {
            let turn = try #require(snapshot.nextScopeTurns?[id])
            try #require(turn == offset)
            action.scopeQuery = .more(turn: turn, revision: snapshot.revision)
            await #expect(throws: (any Error).self) { try await reopened.homeAction(action, device: f.peer) }
            snapshot = try await reopened.homeAction(action, device: f.owner)
            #expect(snapshot.conversations.first?.turns.last?.scopeQuery == action.scopeQuery)
            // Neither the same request nor an old turn with a fresh revision can advance it.
            await #expect(throws: (any Error).self) { try await reopened.homeAction(action, device: f.owner) }
            action.scopeQuery = .more(turn: turn, revision: snapshot.revision)
            await #expect(throws: (any Error).self) { try await reopened.homeAction(action, device: f.owner) }
        }
        let pages = try #require(snapshot.conversations.first?.turns)
        #expect(pages.map { $0.tasks?.count ?? 0 } == [8, 8, 1])
        let shown = pages.flatMap { $0.tasks ?? [] }
        #expect(shown.map(\.chatID) == Array(ids.reversed()))
        #expect(snapshot.nextScopeTurns == nil)
        action.scopeQuery = .more(turn: 2, revision: snapshot.revision)
        await #expect(throws: (any Error).self) { try await reopened.homeAction(action, device: f.owner) }
        #expect(await reopened.store.snapshot().context.calls.count == state.context.calls.count)
    }

    @Test func anUnseenWithdrawalInvalidatesAPageEvenWithFreshRevision() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ids = try await queue(9, in: f)
        let id = UUID()
        let before = try await f.service.homeSnapshot(f.owner)
        var action = HomeAgentAction(workspaceID: before.workspaceID, action: .ask)
        action.conversationID = id
        action.scopeQuery = .start(status: .queued, revision: before.revision)
        let snapshot = try await f.service.homeAction(action, device: f.owner)
        try #require(snapshot.nextScopeTurns?[id] == 0)
        let pins = try #require(snapshot.conversations.first?.turns.first?.tasks)
        let prior = await f.service.store.snapshot()
        let hidden = try #require(prior.runs.first { ids.contains($0.chatID) && !pins.map(\.taskID).contains($0.id) })
        action.scopeQuery = .more(turn: 0, revision: snapshot.revision)
        var legacy = prior
        legacy.homeAgent?.conversations[0].overviewCursor?.explicitList = nil
        #expect(throws: (any Error).self) { try HomeReplyPlan(action, in: legacy, device: f.owner, now: .now) }
        // A different ordered membership must fail even before cleanup of old aggregate proofs.
        var changed = prior
        changed.context.forgotten[hidden.inputMessageID] = true
        #expect(throws: (any Error).self) { try HomeReplyPlan(action, in: changed, device: f.owner, now: .now) }
        try await f.service.store.update {
            $0.context.forgotten[hidden.inputMessageID] = true
            $0.revise()
        }
        let updated = try await f.service.homeSnapshot(f.owner)
        #expect(updated.nextScopeTurns?[id] == nil && updated.scopeCorrections?[id] == nil)
        #expect(updated.conversations.first?.turns.first?.scopeQuery == snapshot.conversations.first?.turns.first?.scopeQuery)
        action.scopeQuery = .more(turn: 0, revision: updated.revision)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(action, device: f.owner) }
        #expect(try await f.service.homeSnapshot(f.owner).conversations == updated.conversations)
    }

    @Test func anExplicitEmptyListCannotBeReplacedByTextOrAnotherCommand() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(1, in: f)
        let before = try await f.service.homeSnapshot(f.owner)
        var action = HomeAgentAction(workspaceID: before.workspaceID, action: .ask)
        action.conversationID = UUID()
        action.question = "List queued tasks. Next page."
        let state = await f.service.store.snapshot()
        let ordinary = try HomeReplyPlan(action, in: state, device: f.owner, now: .now)
        #expect(ordinary.supportsGeneration && ordinary.tasks.isEmpty)
        action.scopeQuery = .start(status: .failed, revision: before.revision)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(action, device: f.owner) }
        action.question = nil
        action.scopeEdit = .init(revision: before.revision, turn: 0, origin: .unrestricted, target: .unrestricted)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(action, device: f.owner) }
        action.scopeEdit = nil
        for status in [WorkStatus.running, .waiting, .waitingApproval, .cancelled, .scheduled] {
            action.scopeQuery = .start(status: status, revision: before.revision)
            await #expect(throws: (any Error).self) { try await f.service.homeAction(action, device: f.owner) }
        }
        action.scopeQuery = .start(status: .failed, revision: before.revision)
        let result = try await f.service.homeAction(action, device: f.owner)
        let turn = try #require(result.conversations.first?.turns.last)
        #expect(turn.scopeQuery == action.scopeQuery && turn.tasks == nil && result.nextScopeTurns == nil)
        action.scopeQuery = .start(status: .queued, revision: result.revision)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(action, device: f.owner) }
    }
}

extension HomeOverviewScopeTests {
    @Test func missingInputPolicyCannotReplayAnAskOrAdvanceAnOfferedPage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await queue(9, in: f)
        let before = try await f.service.homeSnapshot(f.owner)
        let id = UUID()
        var start = HomeAgentAction(workspaceID: before.workspaceID, action: .ask)
        start.conversationID = id
        start.scopeQuery = .start(status: .queued, revision: before.revision)
        let first = try await f.service.homeAction(start, device: f.owner)
        let turn = try #require(first.nextScopeTurns?[id])
        var more = start
        more.scopeQuery = .more(turn: turn, revision: first.revision)
        var text = HomeAgentAction(workspaceID: before.workspaceID, action: .ask)
        text.conversationID = UUID()
        text.question = "Show queued tasks."
        for action in [text, more] {
            let data = try AppJSON.encoder().encode(action)
            var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            try #require(fields.removeValue(forKey: "inputPolicyVersion") != nil)
            let old = try AppJSON.decoder().decode(HomeAgentAction.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(old.inputPolicyVersion == nil)
            await #expect(throws: (any Error).self) { try await f.service.homeAction(old, device: f.owner) }
            var unsupported = action
            unsupported.inputPolicyVersion = AppState.currentInputPolicy + 1
            await #expect(throws: (any Error).self) { try await f.service.homeAction(unsupported, device: f.owner) }
        }
        let unchanged = try await f.service.homeSnapshot(f.owner)
        #expect(unchanged.revision == first.revision && unchanged.conversations == first.conversations)
        let last = try await f.service.homeAction(more, device: f.owner)
        #expect(last.conversations.first?.turns.last?.scopeQuery == more.scopeQuery && last.nextScopeTurns == nil)
    }
}
