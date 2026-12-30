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

    @Test(arguments: FixtureSourceChoice.allCases,
          ["Draft a short announcement.", "Read schedule.md.", "Don't use my saved preference."])
    func changingThePreferenceOnlyInvalidatesDependentWork(_ mode: FixtureSourceChoice, _ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await setPreference("Old preference RY82", in: f)
        let start = await f.service.store.snapshot()
        let file = ChatFileAttachment(name: "agenda.txt", text: "Meeting JX77")
        let input = try mode.submission(question, state: start, model: f.model,
                                        file: mode == .selectedOnly ? file : nil)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let plan = try await chat.plan(claim)
        let before = await f.service.store.snapshot()
        let pin = try #require(before.context.requests[claim.run.id])
        let isolated = mode != .ordinary
        #expect(plan.input.currentMessage.text == question)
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
        #expect(rebuilt.input.attachments.first?.text == (mode == .selectedOnly ? file.text : nil))
        #expect(pin.basis?.notes.isEmpty == true)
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

    @Test(arguments: ["Describe our ceramics in one paragraph.", "Only use the last two turns. Ignore defaults."])
    func onlyStandingInstructionsAreAttachedWithoutALookup(_ question: String) async throws {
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
        #expect(!plan.trace.sources.contains { $0.kind == .memory })
        let visible = try input.reviewableText()
        #expect(!visible.contains(shared.value) && !visible.contains(detail.value))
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
        let secondQuestion = "Find my airfare reimbursement in Finance."
        let frames = Mutex<[(purpose: ContextPurpose, body: String)]>([])
        let client = ModelClient(exchange: { outbound in
            let bytes = try #require(outbound.httpBody)
            let body = String(decoding: bytes, as: UTF8.self)
            let frame = try ComponentJSONDocument.decode(bytes, path: "request")
            let planning = Flagship.Frame.isLookup(try #require(frame["instructions"]?.stringValue))
            let second = body.contains(secondQuestion)
            frames.withLock { $0.append((planning ? .lookup : .reply, body)) }
            // Change only after dispatch of the second reply. Planning the
            // first message must not stale a grant that has yet to be given.
            if !planning && second && mode == "changedDuring" {
                let change = SettingsChange(defaultModelID: nil, reviewModelID: nil, clearReviewModel: nil,
                                            preference: "Replacement DW72")
                _ = try await service.updateSettings(change, deviceID: f.peer)
            }
            let answer = planning ? #"{"action":"answer"}"# : second ? "Reply RG36" : "Reply AK27"
            let text = String(decoding: try JSONEncoder().encode(answer), as: UTF8.self)
            let json = #"{"status":"completed","output":[{"type":"message","status":"completed","role":"assistant","content":[{"type":"output_text","text":\#(text)}]}],"usage":{"input_tokens":21,"output_tokens":4}}"#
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
        let status = try await run(secondQuestion, selection: selection, change: mode != "approved" && mode != "changedDuring")
        let state = await service.store.snapshot()
        let sent = frames.withLock { $0 }
        let second: [ContextPurpose] = switch mode {
        case "changedBefore": []
        case "selected": [.reply]
        default: [.lookup, .reply]
        }
        let expected: [ContextPurpose] = [.lookup, .reply] + second
        try #require(sent.map(\.purpose) == expected)
        let calls = state.context.calls.values.sorted { $0.reservedAt < $1.reservedAt }
        #expect(calls.map(\.purpose) == expected)
        #expect(calls.allSatisfy { $0.dispatchedAt != nil && $0.receivedAt != nil && $0.inputTokens == 21 && $0.outputTokens == 4 })
        for (i, frame) in sent.enumerated() {
            let body = frame.body
            let secondReply = i >= 2 && frame.purpose == .reply
            #expect(body.contains(secondQuestion) == (i >= 2))
            #expect(!body.contains("VW64") && !body.contains("DW72"))
            #expect(body.contains("search_workspace") == (frame.purpose == .lookup))
            #expect(body.contains("PY83") == (secondReply && allowsPreference))
            #expect(body.contains("GE29") == (i < 2 || (secondReply && mode != "selected")))
            #expect(body.contains("AK27") == (secondReply && mode != "selected"))
            #expect(body.contains("TJ51") == (i >= 2))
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
