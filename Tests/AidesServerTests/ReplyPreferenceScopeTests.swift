import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ReplyPreferenceScopeTests {
    private func setPreference(_ value: String, in fixture: OperationFixture) async throws {
        let change = SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: false, preference: value)
        _ = try await fixture.service.updateSettings(change, deviceID: fixture.peer)
    }

    @Test(arguments: ["message", "selected", "named", "ordinary"])
    func changingThePreferenceOnlyInvalidatesDependentWork(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await setPreference("Old preference RY82", in: f)
        let start = await f.service.store.snapshot()
        let route = try #require(ChatModelRoute(f.model, in: start.app))
        var selection = TurnSelection(revision: try #require(start.contextRevision))
        selection.modelID = f.model.id
        selection.preferenceRevision = start.app.settings.preferenceRevision
        if mode == "message" { selection.messageOnly = true }
        if mode == "selected" { selection.selectedOnly = true }
        let question = mode == "named" ? "Read schedule.md." : "Draft a short announcement."
        let file = ChatFileAttachment(name: "agenda.txt", text: "Meeting JX77")
        let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: mode == "selected" ? [file] : nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: mode == "message" || mode == "selected" ? selection : nil, expectedRoute: route)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let plan = try await chat.plan(claim)
        let before = await f.service.store.snapshot()
        let pin = try #require(before.context.requests[claim.run.id])
        let isolated = mode != "ordinary"
        try #require(pin.basis?.isolated == isolated)
        #expect(plan.input.preference?.text == (isolated ? nil : "Old preference RY82"))
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
        try policy.validate(before)
        try await setPreference("Replacement CF91", in: f)
        let after = await f.service.store.snapshot()
        if !isolated {
            #expect(throws: ApprovalExpired.self) { try policy.validate(after) }
            await #expect(throws: ApprovalExpired.self) {
                try await f.service.store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .ready)
            }
            #expect(after.context.calls.isEmpty)
            return
        }
        // Both the prepared plan and a fresh build of this frozen turn must
        // remain usable, without incorporating the new workspace preference.
        try policy.validate(after)
        _ = try await f.service.store.recordProgress(claim, stepID: UUID(), expectedStep: 0, phase: .ready)
        let rebuilt = try await chat.plan(claim)
        #expect(rebuilt.input.preference == nil)
        #expect(try rebuilt.input.reviewableText() == plan.input.reviewableText())
        #expect(rebuilt.input.attachments.first?.text == (mode == "selected" ? file.text : nil))
        #expect(!after.automaticAllowed(for: pin))
        let widened = ModelContext(applicationInstructions: plan.input.applicationInstructions,
            preference: .init(text: after.app.settings.preference, revision: after.app.settings.preferenceRevision),
            currentMessage: plan.input.currentMessage, attachments: plan.input.attachments)
            .including(plan.input.blocks, localOnly: true, removalOrder: [])
        let altered = ContextPlan(purpose: .reply, input: widened, trace: plan.trace, dependencies: plan.dependencies)
        let denied = DispatchPolicy(claim: claim, model: f.model, plan: altered, registry: chat.registry)
        #expect(throws: ApprovalExpired.self) { try denied.validate(after) }
        try await chat.complete(claim, plan)
        let final = await f.service.store.snapshot()
        #expect(final.context.calls.count == 1 && final.runs.last?.status == .completed)
        let next = try await chat.submit("Write a thank-you note.")
        let ordinary = try await chat.plan(next)
        #expect(ordinary.input.preference?.text == "Replacement CF91")
    }

    @Test func sameTopicRetainsDistinctInstructionsAndFactsInTheirOriginalScopes() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await setPreference("Prefer plain text.", in: f)
        let area = try #require(f.project.areaID)
        let areaRule = ContextNote(scope: .area(area), type: .instruction,
                                   value: "Use bullets. Keep the original units.")
        let projectRule = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Use a table.")
        let shared = ContextNote(scope: .global, topic: "Ceramics", value: "Ceramics use glaze HM83.")
        let detail = ContextNote(scope: .project(f.project.id), topic: "Ceramics", value: "Ceramics weigh 4 kg.")
        try await f.service.store.update { state in
            for item in [projectRule, areaRule, shared, detail] {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(item)), device: f.peer)
            }
        }
        let question = "Describe our ceramics in one paragraph."
        let claim = try await chat.submit(question)
        let plan = try await chat.plan(claim)
        let input = plan.input
        #expect(input.preference?.text == "Prefer plain text.")
        #expect(input.currentMessage.text == question)
        let rules = input.blocks.filter { $0.kind == .instruction }
        #expect(rules.map(\.text) == [areaRule.value, projectRule.value])
        #expect(rules.map(\.label) == ["Area default", "Project default"])
        #expect(input.applicationInstructions.contains("current user request, Project default, Area default, workspace reply preference"))
        #expect(!input.applicationInstructions.contains(areaRule.value))
        #expect(Set(plan.trace.sources.filter { $0.kind == .memory }.map(\.location.id)) == [shared.id, detail.id])
        try await chat.complete(claim, plan)
        let state = await f.service.store.snapshot()
        let citations = try #require(state.context.traces[claim.run.id]).sources.filter { $0.kind == .instruction }
        #expect(citations.map(\.location.id) == [areaRule.id, projectRule.id])
        for link in citations {
            let saved = try #require(state.context.notes[link.location.id])
            #expect(link.location.version == saved.version)
            guard case .text(let original) = try state.citation(claim.run.id, key: link.id)
            else { Issue.record("Expected the original requirement"); continue }
            #expect(original == saved.value)
        }
    }
}
