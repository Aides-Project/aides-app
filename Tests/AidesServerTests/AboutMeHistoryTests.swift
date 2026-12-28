import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct AboutMeHistoryTests {
    @Test func repeatedExplicitSelectionsCanUseOneRevisionButOldRepliesStayOutOfHistory() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let base = await store.snapshot()
        let id = try #require(base.workspaceID)
        let route = try #require(ChatModelRoute(f.model, in: base.app))
        try await store.update { state in
            try state.editAboutMe(.init(workspace: id, field: .preferredName, revision: 0, action: .set("Fern")), device: f.owner)
        }
        _ = try await chat.reply("Here is an old draft.", answer: "Older alternative QNX")
        for index in [1, 2] {
            let selection = try await store.update { state in
                let preview = try state.previewPreferredName(.init(workspace: id, draft: .init(f.chat), model: route), device: f.peer)
                var value = TurnSelection(revision: state.contextRevision ?? 0)
                value.modelID = f.model.id
                value.preferenceRevision = state.app.settings.preferenceRevision
                value.preferredName = preview.use
                return value
            }
            let input = NewMessage(text: "Draft my introduction \(index) Zephyr.", modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer, preferredNameRoute: true)
            let claim = try #require(try await store.claimQueuedReply())
            let current = await store.snapshot()
            #expect(current.context.traces[claim.run.id]?.restricted == true)
            #expect(current.context.traces[claim.run.id]?.calls == 0)
            let plan = try current.preferredNamePlan(claim, model: f.model)
            #expect(plan.input.history.isEmpty && plan.input.blocks.first?.text == "Fern")
            try await chat.complete(claim, plan, answer: "Fern private draft LILAC")
            let done = await store.snapshot()
            #expect(done.context.traces[claim.run.id]?.preferredNameRevision == 1)
            #expect(done.context.summaries[claim.run.id] == nil && done.context.notes[claim.run.id] == nil)
            #expect(!MemoryWorkspaceAdapter.canReference(claim.origin, in: done))
            #expect(!MemoryWorkspaceAdapter.canReference(claim.run.id, in: done))
            #expect(done.context.nameChoices.isEmpty)
        }
        let next = try await chat.reply("Make it shorter.")
        let body = next.plan.input
        let context = body.applicationInstructions + (body.preference?.text ?? "") +
            body.history.map(\.text).joined() + body.blocks.map(\.text).joined()
        for marker in ["Fern", "Zephyr", "LILAC", "QNX"] { #expect(!context.contains(marker)) }
        #expect(body.applicationInstructions.contains("preceding exchange is unavailable"))
    }

    @Test func firstRestrictedTurnDisablesTitleAtAdmissionEvenIfGenerationNeverRuns() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let base = await store.snapshot()
        let id = try #require(base.workspaceID)
        let route = try #require(ChatModelRoute(f.model, in: base.app))
        let draft = Chat(title: "New Chat", role: .task)
        let selection = try await store.update { state in
            try state.editAboutMe(.init(workspace: id, field: .preferredName, revision: 0, action: .set("Fern")), device: f.peer)
            let preview = try state.previewPreferredName(.init(workspace: id, draft: .init(draft), model: route), device: f.peer)
            var value = TurnSelection(revision: state.contextRevision ?? 0)
            value.modelID = f.model.id
            value.preferenceRevision = state.app.settings.preferenceRevision
            value.preferredName = preview.use
            return value
        }
        _ = try await f.service.createChat(.init(title: draft.title, role: .task, projectID: nil, areaID: nil,
                                                  id: draft.id, automaticallyTitle: true), deviceID: f.peer)
        let input = NewMessage(text: "My private opening line", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
        _ = try await f.service.message(in: draft.id, input: input, deviceID: f.peer, preferredNameRoute: true)
        let live = await store.snapshot()
        let chat = try #require(live.app.chats.first { $0.id == draft.id })
        #expect(chat.title == "New Chat" && chat.awaitsAutomaticTitle != true)
    }
}
