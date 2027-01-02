import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ConfirmedReplacementTests {
    // Keep each question separate. Neither recent turns nor a manually
    // supplied excerpt should stand in for the independently saved memory.
    private func fresh(_ question: String, in f: OperationFixture, device: UUID) async throws -> DispatchPolicy {
        let thread = Chat(title: "Supplies", role: .task, projectID: f.project.id, areaID: f.project.areaID)
        try await f.service.store.update { state in
            state.app.chats.append(thread)
            state.revise()
        }
        let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: nil)
        _ = try await f.service.message(in: thread.id, input: input, deviceID: device)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let chat = ContinuityConversation(fixture: f)
        let plan = try await chat.plan(claim)
        try #require(plan.input.history.isEmpty)
        try await chat.complete(claim, plan, answer: "Noted.")
        return DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
    }

    @Test func onlyExplicitConfirmationReplacesTheOtherOriginal() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let first = try await fresh("Remember the archive wax is GK42.", in: f, device: f.owner)
        let later = try await fresh("请记住，archive wax 改为 ST75。", in: f, device: f.peer)
        let old = UUID(), new = UUID()
        func confirm(_ source: UUID, as id: UUID, by device: UUID) async throws {
            try await f.service.store.update { state in
                let original = try #require(state.app.chats.flatMap(\.messages).first { $0.id == source })
                #expect(!state.context.notes.values.contains { $0.source == source })
                var item = ContextNote(scope: .project(f.project.id), type: .decision,
                                       value: original.text, source: source)
                item.id = id
                try state.loadLegacyLinkedNote(item)
                item = try #require(state.context.notes[id])
                item.topic = "Archive wax"
                try state.editMemory(.init(state.memorySettings.revision, .save(item)), device:device)
            }
        }
        func matches(_ task: UUID) async throws -> [UUID] {
            let state = await f.service.store.snapshot()
            let pin = try #require(state.context.requests[task])
            let search = NoteSource(notes:Array(state.context.notes.values),query:"Archive wax",cutoff:pin.cutoff,excluded:[])
            return try search.items(in: pin.scope,purpose:.reply,budget:1024).map(\.source.id)
        }
        try await confirm(first.claim.origin, as: old, by:f.peer)
        let ask = "Which archive wax do we use?"
        let before = try await fresh(ask, in: f, device: f.owner)
        #expect(!before.plan.trace.sources.contains { $0.kind == .memory })
        #expect(try await matches(before.claim.run.id) == [old])
        #expect(try !before.plan.input.reviewableText().contains("ST75"))
        try await confirm(later.claim.origin, as:new, by:f.owner)
        let exception = try await fresh("For this sample only use archive wax LU93.", in: f, device: f.peer)
        #expect(exception.plan.input.currentMessage.text.contains("LU93"))
        let after = try await fresh(ask, in: f, device: f.peer)
        #expect(!after.plan.trace.sources.contains { $0.kind == .memory })
        #expect(try await matches(after.claim.run.id) == [new])
        let text = try after.plan.input.reviewableText()
        #expect(!text.contains("ST75") && !text.contains("GK42") && !text.contains("LU93"))
        try await f.service.store.update { state in
            #expect(state.context.notes[new]?.source == later.claim.origin)
            #expect(state.context.notes[old]?.source == first.claim.origin)
            #expect(state.context.notes[new]?.replaces == old)
            #expect(state.context.notes[old]?.status == .superseded)
            #expect(!state.memorySettings.notes.contains { $0.value.contains("LU93") })
            try state.editMemory(.init(state.memorySettings.revision, .forget(new)), device: f.peer)
        }
        let revoked = try await fresh(ask, in: f, device: f.owner)
        #expect(!revoked.plan.trace.sources.contains { $0.kind == .memory })
        #expect(try await matches(revoked.claim.run.id).isEmpty)
        let empty = try revoked.plan.input.reviewableText()
        #expect(!empty.contains("GK42") && !empty.contains("ST75") && !empty.contains("LU93"))
        let saved = await f.service.store.snapshot()
        var reopened = try AppJSON.decoder().decode(ServerState.self, from: saved.workspaceSnapshot())
        try reopened.restoreRows(saved.workspaceRows())
        #expect(reopened.context.notes[old]?.status == .superseded)
        #expect(reopened.context.notes[new] == nil && reopened.memorySettings.notes.isEmpty)
    }
}
