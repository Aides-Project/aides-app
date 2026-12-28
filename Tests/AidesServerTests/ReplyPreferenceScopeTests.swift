import AidesCore
@testable import AidesExecution
import Synchronization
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

extension ReplyPreferenceScopeTests {
    // The HTTP transport is synthetic. Both messages use the same cloud
    // route, so recent history is legal unless this turn excludes it.
    @Test(arguments: ["ordinary", "selected", "changedBefore", "changedDuring", "approved"])
    func cloudHistoryAndOneTurnSourcesUseSeparateGrants(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let area = try #require(f.project.areaID)
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Cloud", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        let doc = try await service.store.update { state in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let key = try #require(state.installed?.keys.first)
            state.components.areaMembers = [area: [key]]
            var binding = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
            binding.eligible = true
            try state.bind(binding)
            let data = Data("Airfare request TJ51".utf8)
            let document = LibraryDocument(binding: binding.id, name: "ticket.md", digest: LocalImport.digest(data), version: 1)
            try LocalImport.makeDirectory(registry.file(document.id).deletingLastPathComponent())
            try data.write(to: registry.file(document.id), options: .withoutOverwriting)
            state.documents = [document]
            let other = Area(name: "Finance", icon: .book, sortOrder: 1)
            state.app.areas.append(other)
            var outside = ContextNote(scope: .area(other.id), topic: "Airfare", value: "Airfare code VW64")
            outside.eligible = true
            try state.editMemory(.init(state.contextRevision ?? 0, .save(outside)), device: f.peer)
            return document
        }
        try await setPreference("Old preference PY83", in: f)
        let start = await service.store.snapshot()
        let key = try start.keyFiles(for: connection).id(for: model)
        try service.host.saveAPIKey("fixture-only", for: key)
        let route = try #require(ChatModelRoute(model, in: start.app))
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { outbound in
            let body = String(decoding: try #require(outbound.httpBody), as: UTF8.self)
            let step = bodies.withLock { $0.append(body); return $0.count }
            if step == 2 && mode == "changedDuring" {
                let change = SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: nil,
                                            preference: "Replacement DW72")
                _ = try await service.updateSettings(change, deviceID: f.peer)
            }
            let answer = step == 1 ? "Reply AK27" : "Reply RG36"
            let json = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"\#(answer)"}]}],"usage":{"input_tokens":21,"output_tokens":4}}"#
            return HTTPPayload(statusCode: 200, body: Data(json.utf8))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        func run(_ text: String, selection: TurnSelection? = nil, change: Bool = false) async throws -> WorkStatus {
            let input = NewMessage(text: text, modelID: model.id, approveCloud: true,
                cloudPreferenceRevision: selection?.approvePreference == true ? selection?.preferenceRevision : nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: selection, expectedRoute: route)
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
            let claim = try #require(try await service.store.claimQueuedReply())
            if change { try await setPreference("Replacement DW72", in: f) }
            return await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                      registry: registry, useLoop: true).run()
        }
        try #require(try await run("Hello from GE29.") == .completed)
        var selection = TurnSelection(revision: try #require(start.contextRevision))
        selection.modelID = model.id
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = start.app.settings.preferenceRevision
        selection.documents = [doc.id]
        selection.approved = [doc.id]
        let allowsPreference = mode == "approved" || mode.hasPrefix("changed")
        if allowsPreference { selection.approvePreference = true }
        if mode == "selected" { selection.selectedOnly = true }
        let status = try await run("Find my airfare reimbursement in Finance.", selection: selection, change: mode != "approved" && mode != "changedDuring")
        let state = await service.store.snapshot()
        let sent = bodies.withLock { $0 }
        let count = mode == "changedBefore" ? 1 : 2
        try #require(sent.count == count)
        #expect(state.context.calls.count == count)
        #expect(state.context.calls.values.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 21 && $0.outputTokens == 4 })
        #expect(!sent[0].contains("TJ51") && !sent[0].contains("PY83"))
        for body in sent {
            #expect(!body.contains("VW64") && !body.contains("DW72") && !body.contains("search_workspace"))
        }
        if count == 2 {
            #expect(sent[1].contains("TJ51"))
            #expect(sent[1].contains("GE29") == (mode != "selected"))
            #expect(sent[1].contains("AK27") == (mode != "selected"))
            #expect(sent[1].contains("PY83") == allowsPreference)
        }
        if mode.hasPrefix("changed") {
            #expect(status == .waiting)
            #expect(!state.app.chats[0].messages.contains { $0.text == "Reply RG36" })
        } else {
            #expect(status == .completed)
            let task = try #require(state.runs.last?.id)
            #expect(state.context.traces[task]?.sources.map(\.location.id) == [doc.id])
        }
    }
}
