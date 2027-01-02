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
            try state.seedLegacyDetail(.init(workspace: id, field: .preferredName, revision: 0, action: .set("Fern")), device: f.owner)
        }
        let ordinary = try await chat.reply("Here is an old draft.", answer: "Older alternative QNX")
        var restricted = Set<UUID>()
        for index in [1, 2] {
            let selection = try await store.update { state in
                let preview = try state.seedLegacyChoice(.init(workspace: id, draft: .init(f.chat), model: route), device: f.peer)
                var value = TurnSelection(revision: state.contextRevision ?? 0)
                value.modelID = f.model.id
                value.preferenceRevision = state.app.settings.preferenceRevision
                value.preferredName = preview.use
                return value
            }
            let input = NewMessage(text: "Draft my introduction \(index) Zephyr.", modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: selection, expectedRoute: route, requestID: UUID())
            try await f.service.seedAcceptedName(in: f.chat.id, input: input, deviceID: f.peer)
            let claim = try #require(try await store.claimQueuedReply())
            restricted.formUnion([claim.origin, claim.run.id])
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
        let claim = try await chat.submit("Make it shorter.")
        let window = try await chat.verifyWindow(claim, forbidden: restricted)
        // A one-reply grant cannot supply a follow-up. The earlier ordinary
        // pair remains available even though the latest draft was private.
        let expected = [ordinary.claim.origin, ordinary.claim.run.id]
        #expect(window.recent.map(\.id) == expected)
        #expect(window.previousUnavailable && window.automaticRecent.map(\.id) == expected)
        let plan = try await chat.plan(claim)
        let body = plan.input
        #expect(body.history.compactMap(\.sourceMessageID) == expected)
        #expect(Set(plan.dependencies.history.keys) == Set(expected))
        let context = body.applicationInstructions + (body.preference?.text ?? "") +
            body.history.map(\.text).joined() + body.blocks.map(\.text).joined()
        #expect(context.contains("Older alternative QNX"))
        for marker in ["Fern", "Zephyr", "LILAC"] { #expect(!context.contains(marker)) }
        let snapshot = await store.snapshot()
        for device in [f.owner, f.peer] {
            for traceOnly in [false, true] {
                var legacy = snapshot
                for id in restricted {
                    if traceOnly { legacy.context.requests[id] = nil }
                    else { legacy.context.traces[id] = nil }
                    #expect(!MemoryWorkspaceAdapter.canReference(id, currentChat: f.chat.id,
                                                                device: device, in: legacy))
                }
                let document = try legacy.currentChatDocument(chatID: f.chat.id, device: device)
                #expect(document.entries.map(\.text) == ["Here is an old draft.", "Older alternative QNX"])
            }
        }
        try await chat.complete(claim, plan)
        let final = await store.snapshot()
        let trace = try #require(final.context.traces[claim.run.id])
        #expect(trace.omissions.contains { $0.contains("previous exchange was withheld") })
        #expect(trace.preferredNameRevision == nil && trace.calls == 1)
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
            try state.seedLegacyDetail(.init(workspace: id, field: .preferredName, revision: 0, action: .set("Fern")), device: f.peer)
            let preview = try state.seedLegacyChoice(.init(workspace: id, draft: .init(draft), model: route), device: f.peer)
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
        try await f.service.seedAcceptedName(in: draft.id, input: input, deviceID: f.peer)
        let live = await store.snapshot()
        let chat = try #require(live.app.chats.first { $0.id == draft.id })
        #expect(chat.title == "New Chat" && chat.awaitsAutomaticTitle != true)
    }
}
