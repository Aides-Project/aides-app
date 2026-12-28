import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct HomeAncestorPauseTests {
    private func edit(_ service: AidesService, _ change: MemoryChange, by device: UUID) async throws {
        let revision = await service.store.snapshot().memorySettings.revision
        let request = MemoryEdit(revision, change)
        try await service.store.update { try $0.editMemory(request, device: device) }
    }

    private func ask(_ service: AidesService, _ text: String, by device: UUID,
                     about task: UUID) async throws -> HomeAgentConversation {
        let id = UUID()
        let workspace = try await service.homeSnapshot(device).workspaceID
        var question = HomeAgentAction(workspaceID: workspace, action: .ask)
        question.conversationID = id
        question.question = text
        let result = try await service.homeAction(question, device: device)
        let thread = try #require(result.conversations.first { $0.id == id })
        try #require(thread.turns.first?.tasks?.map(\.taskID) == [task])
        return thread
    }

    @Test func pairedDevicesRestoreAllFourScopesWithoutOverridingTheChatChoice() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let completed = try await ContinuityConversation(fixture: f).reply("Prepare a short outline", peer: true)
        let task = completed.claim.run.id
        let question = "Which tasks are completed?"
        let owner = try await ask(f.service, question, by: f.owner, about: task)
        let peer = try await ask(f.service, question, by: f.peer, about: task)
        let threads = [(f.owner, owner), (f.peer, peer)]
        let area = try #require(f.chat.areaID)
        let scopes: [ContextScope] = [.global, .area(area), .project(f.project.id), .chat(f.chat.id)]
        let initial = await f.service.store.snapshot()
        try #require(initial.context.requests[task]?.scope.path == scopes)
        let workspace = try #require(initial.workspaceID)

        func checkPaused(_ service: AidesService, _ disabled: Set<ContextScope>) async throws {
            let state = await service.store.snapshot()
            #expect(state.memorySettings.disabled == disabled)
            #expect(state.homeAgent?.conversations.count == threads.count)
            for (device, thread) in threads {
                #expect(try await service.homeSnapshot(device).conversations.isEmpty)
                #expect(state.homeAgent?.conversations.contains { $0.owner == device && $0.value == thread } == true)
                var open = HomeAgentAction(workspaceID: workspace, action: .openTask)
                open.conversationID = thread.id
                open.task = try #require(thread.turns.first?.tasks?.first)
                await #expect(throws: (any Error).self) { try await service.homeAction(open, device: device) }
                var fresh = HomeAgentAction(workspaceID: workspace, action: .ask)
                fresh.conversationID = UUID()
                fresh.question = question
                let probe = try HomeReplyPlan(fresh, in: state, device: device, now: .now)
                #expect(probe.tasks.isEmpty && probe.page.rows.isEmpty)
            }
        }

        for (index, scope) in scopes.enumerated() {
            try await edit(f.service, .automatic(scope, false), by: index.isMultiple(of: 2) ? f.owner : f.peer)
            try await checkPaused(f.service, Set(scopes.prefix(index + 1)))
        }
        let reopened = try await AidesService(host: f.service.host)
        try await checkPaused(reopened, Set(scopes))
        for (index, scope) in scopes.dropLast().enumerated() {
            try await edit(reopened, .automatic(scope, true), by: index.isMultiple(of: 2) ? f.peer : f.owner)
            try await checkPaused(reopened, Set(scopes.dropFirst(index + 1)))
        }
        try await edit(reopened, .automatic(.chat(f.chat.id), true), by: f.owner)
        #expect(await reopened.store.snapshot().memorySettings.disabled.isEmpty)
        for (device, thread) in threads {
            #expect(try await reopened.homeSnapshot(device).conversations == [thread])
            var open = HomeAgentAction(workspaceID: workspace, action: .openTask)
            open.conversationID = thread.id
            open.task = try #require(thread.turns.first?.tasks?.first)
            _ = try await reopened.homeAction(open, device: device)
            let other = device == f.owner ? f.peer : f.owner
            await #expect(throws: (any Error).self) { try await reopened.homeAction(open, device: other) }
        }
    }
}
