import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeOverviewHistoryTests {
    private func ask(_ text: String, in f: OperationFixture, id: UUID) async throws -> HomeAgentAction {
        let snapshot = try await f.service.homeSnapshot(f.owner)
        var action = HomeAgentAction(workspaceID: snapshot.workspaceID, action: .ask)
        action.conversationID = id
        action.question = text
        action.language = "zh"
        return action
    }

    @Test func orderedHistoryRefreshesOnlyTheChangedRunAndRejectsAnInFlightAnswer() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let active = try await chat.submit("Prepare a short outline")
        let other = UUID()
        _ = try await f.service.createChat(.init(title: "Shipping", role: .task, projectID: nil, areaID: nil, id: other),
                                           deviceID: f.peer)
        let input = NewMessage(text: "Check the shipping date", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await f.service.message(in: other, input: input, deviceID: f.peer)
        let id = UUID()
        let list = try await ask("Which tasks are queued or running?", in: f, id: id)
        let first = try await f.service.fixtureHomeHistory(list, device: f.owner)
        let original = try #require(first.conversations.first?.turns.first)
        let prior = try #require(original.tasks)
        try #require(prior.count == 2 && prior[1].taskID == active.run.id)
        let question = try await ask("第二个现在呢？", in: f, id: id)
        let before = await f.service.store.snapshot()
        let inFlight = try HomeReplyPlan(question, in: before, device: f.owner, now: .now)
        try inFlight.check(before, now: .now)
        let plan = try await chat.plan(active)
        try await chat.complete(active, plan, answer: "Body that must never enter Home")

        var after = await f.service.store.snapshot()
        #expect(throws: (any Error).self) { try inFlight.save("obsolete", in: &after, now: .now) }
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let historical = try #require(snapshot.conversations.first?.turns.first)
        let current = try #require(historical.tasks)
        #expect(historical.updatedTaskIDs == [active.run.id])
        #expect(historical.answer == original.answer)
        #expect(current.map(\.taskID) == prior.map(\.taskID))
        #expect(current[0] == prior[0] && current[1] != prior[1])
        #expect(after.homeAgent?.conversations.first?.value.turns.first == original)
        var open = HomeAgentAction(workspaceID: first.workspaceID, action: .openTask)
        open.conversationID = id
        open.task = prior[1]
        await #expect(throws: (any Error).self) { try await f.service.homeAction(open, device: f.owner) }
        open.task = current[1]
        _ = try await f.service.homeAction(open, device: f.owner)
        await #expect(throws: (any Error).self) { try await f.service.homeAction(open, device: f.peer) }

        let response = try await f.service.homeAction(question, device: f.owner)
        let conversation = try #require(response.conversations.first { $0.id == id })
        #expect(conversation.turns.count == 2 && conversation.turns.first == historical)
        let last = try #require(conversation.turns.last)
        #expect(last.tasks == nil && last.updatedTaskIDs == nil)
        #expect(!last.answer.contains("Body that"))
    }

    @Test func reopeningRetainsUpdateMarkersButForgettingTheSourceRemovesAllDerivedTurns() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let active = try await chat.submit("Prepare a summary", peer: true)
        let id = UUID()
        let action = try await ask("哪些任务在运行？", in: f, id: id)
        let initial = try await f.service.fixtureHomeHistory(action, device: f.owner)
        let plan = try await chat.plan(active)
        try await chat.complete(active, plan, answer: "Private final answer")
        let reopened = try await AidesService(host: f.service.host)
        let projection = try await reopened.homeSnapshot(f.owner)
        let first = try #require(projection.conversations.first?.turns.first)
        #expect(first.updatedTaskIDs == [active.run.id])
        #expect(first.answer == initial.conversations.first?.turns.first?.answer)
        #expect(try await reopened.homeSnapshot(f.peer).conversations.isEmpty)
        let state = await reopened.store.snapshot()
        func hidden(_ change: (inout ServerState) -> Void) throws -> Bool {
            var modified = state
            change(&modified)
            return try modified.homeSnapshot(for: f.owner, now: .now).conversations.isEmpty
        }
        #expect(try hidden { $0.app.devices.removeAll { $0.id == f.peer } })
        #expect(try hidden { $0.disabledMemory = [.chat(f.chat.id)] })
        #expect(try hidden { value in
            for index in value.app.chats.indices where value.app.chats[index].id == active.chatID {
                value.app.chats[index].messages.removeAll { $0.id == active.origin }
            }
        })
        #expect(try hidden { $0.context.traces[active.run.id]?.restricted = true })
        #expect(try hidden { $0.app.chats.removeAll { $0.id == f.chat.id } })
        #expect(try hidden { $0.app.projects.removeAll { $0.id == f.project.id } })
        try await reopened.store.update {
            $0.context.forgotten[active.origin] = true
            $0.revise()
        }
        #expect(try await reopened.homeSnapshot(f.owner).conversations.isEmpty)
        try await reopened.store.update {
            $0.context.forgotten[active.origin] = nil
            $0.revise()
        }
        #expect(try await reopened.homeSnapshot(f.owner).conversations.isEmpty)
    }

    enum StoredGrant: CaseIterable, Sendable { case original, tampered, deleted }

    @Test(arguments: StoredGrant.allCases)
    func historicalAccessFingerprintSurvivesReopeningOnlyWhileValid(_ variant: StoredGrant) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let active = try await ContinuityConversation(fixture: f).submit("Prepare a summary", peer: true)
        let action = try await ask("Which tasks are running?", in: f, id: UUID())
        let initial = try await f.service.fixtureHomeHistory(action, device: f.owner)
        let turn = try #require(initial.conversations.first?.turns.first)
        let pin = try #require(turn.tasks?.first)
        try #require(pin.taskID == active.run.id)
        // Reconstruct the published wire layout independently of the live
        // projection. A running task with no device action or cloud account
        // has empty device and connection slots.
        try await f.service.store.update { state in
            let request = try #require(state.context.requests[pin.taskID])
            let run = active.run
            let scope = try state.resolve(f.chat)
            let original = [
                request.scope.workspaceID.uuidString, f.owner.uuidString, run.id.uuidString, f.chat.id.uuidString,
                run.inputMessageID.uuidString, run.inputDigest, f.peer.uuidString,
                scope.projectID?.uuidString ?? "", scope.areaID?.uuidString ?? "", "", "",
                request.modelID.uuidString, "", "-1", String(request.cutoff), String(request.scope.revision), "-1",
                request.basis?.originDigest ?? "", request.basis?.selectionDigest ?? "",
                request.basis?.deviceDigest ?? "", run.operationSeal ?? "", run.editSeal ?? "", ""
            ]
            let receipt = try TaskBasis.fingerprint(original)
            let stored = try #require(state.homeAgent?.conversations.first?.taskAccess?[pin.version])
            #expect(stored == receipt)
            if variant == .deleted {
                state.homeAgent?.conversations.removeAll()
            } else {
                var fields = original
                if variant == .tampered { fields[6] = f.owner.uuidString }
                state.homeAgent?.conversations[0].taskAccess = [pin.version: try TaskBasis.fingerprint(fields)]
            }
            state.revise()
        }
        let reopened = try await AidesService(host: f.service.host)
        let snapshot = try await reopened.homeSnapshot(f.owner)
        #expect(try await reopened.homeSnapshot(f.peer).conversations.isEmpty)
        let persisted = await reopened.store.snapshot()
        if variant == .original {
            // Reopening a running task changes its status. Retain the signed
            // record exactly, and project the fresh version with an update flag.
            #expect(persisted.homeAgent?.conversations.map(\.value) == initial.conversations)
            let offset = try #require(persisted.homeRunOffset(pin.taskID))
            let current = try #require(persisted.homeOverviewTask(at: offset, device: f.owner, now: .now))
            #expect(current.reference.version != pin.version)
            var expected = initial.conversations
            expected[0].turns[0].tasks = [current.reference]
            expected[0].turns[0].updatedTaskIDs = [pin.taskID]
            #expect(snapshot.conversations == expected)
        } else {
            #expect(snapshot.conversations.isEmpty)
            #expect(persisted.homeAgent?.conversations.isEmpty == true)
        }
    }

    @Test func legacyAnswersRequireExactPinsBeforeMigrationAndOffsetsAreRestored() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let input = NewMessage(text: "Summarize the schedule", modelID: f.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                               toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let action = try await ask("Which tasks are queued?", in: f, id: UUID())
        let reply = try await f.service.fixtureHomeHistory(action, device: f.owner)
        let pin = try #require(reply.conversations.first?.turns.first?.tasks?.first)
        var legacy = await f.service.store.snapshot()
        legacy.homeAgent?.conversations[0].taskAccess = nil
        legacy.context.homeRunOffsets = [:]
        legacy.reconcileHome(now: .now, force: true)
        #expect(legacy.context.homeRunOffsets[pin.taskID] != nil)
        #expect(legacy.homeAgent?.conversations.first?.taskAccess?[pin.version] != nil)
        _ = try #require(try legacy.claimReply())
        let projection = try legacy.homeSnapshot(for: f.owner, now: .now)
        #expect(projection.conversations.first?.turns.first?.updatedTaskIDs == [pin.taskID])
        var differentGrant = legacy
        differentGrant.homeAgent?.conversations[0].taskAccess = [pin.version: "obsolete"]
        #expect(try differentGrant.homeSnapshot(for: f.owner, now: .now).conversations.isEmpty)
        legacy.homeAgent?.conversations[0].taskAccess = nil
        legacy.reconcileHome(now: .now, force: true)
        #expect(legacy.homeAgent?.conversations.isEmpty == true)
    }

    @Test func aTemporaryStopDoesNotReviveARevokedTask() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let claim = try await ContinuityConversation(fixture: f).submit("Check the schedule", peer: true)
        let action = try await ask("Which tasks are running?", in: f, id: UUID())
        _ = try await f.service.fixtureHomeHistory(action, device: f.owner)
        var state = await f.service.store.snapshot()
        state.homeAgent?.settings.enabled = false
        state.reconcileHome(now: .now, force: true)
        #expect(state.homeAgent?.conversations.count == 1)
        state.context.forgotten[claim.origin] = true
        state.reconcileHome(now: .now, force: true)
        state.context.forgotten[claim.origin] = nil
        state.homeAgent?.settings.enabled = true
        state.reconcileHome(now: .now, force: true)
        #expect(try state.homeSnapshot(for: f.owner, now: .now).conversations.isEmpty)
    }
}
