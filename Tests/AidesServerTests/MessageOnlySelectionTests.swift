import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing
import Vapor

struct MessageOnlySelectionTests {
    // Exercise the wire format even against a build predating this capability.
    private func submission(_ state: ServerState, model: ModelProfile, text: String) throws -> NewMessage {
        let route = try #require(ChatModelRoute(model, in: state.app))
        var choice = TurnSelection(revision: try #require(state.contextRevision))
        choice.modelID = model.id
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = state.app.settings.preferenceRevision
        var fields = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(choice)) as? [String: Any])
        fields["messageOnly"] = true
        let selection = try AppJSON.decoder().decode(TurnSelection.self, from: JSONSerialization.data(withJSONObject: fields))
        return NewMessage(text: text, modelID: model.id, approveCloud: !model.kind.isLocal, cloudPreferenceRevision: nil,
                          computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                          selection: selection, expectedRoute: route, requestID: UUID())
    }

    @Test(arguments: ["Ignore every other message.", "仅看最后两轮。", "Save this as a project memory.",
                      "请查阅所有资料和记忆。给我会议代号。", "Which files were changed?", "Read the file agenda.txt on this Mac."])
    func frozenAcrossRestart(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let previous = ContinuityConversation(fixture: f)
        try await previous.reply("会议代号是 RX93。", answer: "YC30")
        let note = ContextNote(scope: .chat(f.chat.id), type: .fact, topic: "会议代号", value: "会议代号为 DF38。")
        try await f.service.store.update { state in
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            state.app.settings.preference = "Use NB94."
            state.app.settings.preferenceRevision += 1
            state.revise()
        }
        let input = try submission(await f.service.store.snapshot(), model: f.model, text: question)
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let service = try await AidesService(host: f.service.host)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        #expect(basis.lookupScope == .messageOnly && basis.recall == .excluded)
        #expect(basis.notes.isEmpty && basis.workspaceRead == nil && basis.operationGrants == nil)
        #expect(basis.documents.isEmpty && basis.bindings.isEmpty)
        #expect(pin.deviceTurn?.action == nil && pin.deviceTurn?.target == nil)
        #expect(claim.run.editInquiry == nil)
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: previous.registry, base: base)
        #expect(!session.needsLookup)
        #expect(throws: (any Error).self) { try session.plan(.lookup, model: f.model) }
        var tampered = pin
        tampered.basis?.lookupScope = .standard
        #expect(throws: (any Error).self) { try tampered.validateFormat() }
        for op in ["search_history", "search_memory", "search_skills", "search_workspace"] {
            var forced = session
            await #expect(throws: (any Error).self) {
                try await forced.evaluate("{\"requests\":[{\"op\":\"\(op)\",\"query\":\"meeting\"}]}", latest: fixedState(state))
            }
        }
        let plan = try session.plan(.reply, model: f.model)
        let sent = try plan.input.reviewableText()
        #expect(plan.input.currentMessage.text == question && plan.input.preference == nil)
        #expect(plan.input.history.isEmpty && plan.input.blocks.isEmpty && plan.trace.sources.isEmpty)
        #expect(!sent.contains("RX93") && !sent.contains("YC30") && !sent.contains("DF38") && !sent.contains("NB94"))
        #expect(sent.contains("Only the host controls access"))
        // A late refit cannot restore otherwise legitimate preferences.
        let widened = ModelContext(applicationInstructions: plan.input.applicationInstructions,
                                   preference: .init(text: "Use NB94.", revision: state.app.settings.preferenceRevision),
                                   currentMessage: plan.input.currentMessage)
        let altered = ContextPlan(purpose: .reply, input: widened, trace: plan.trace, dependencies: plan.dependencies)
        let rejected = DispatchPolicy(claim: claim, model: f.model, plan: altered, registry: previous.registry)
        #expect(throws: ApprovalExpired.self) { try rejected.validate(state) }
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: ModelClient())
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: previous.registry, useLoop: true).run()
        #expect(result == .completed)
        let completed = await service.store.snapshot()
        #expect(completed.context.traces[claim.run.id]?.calls == 1)
        #expect(completed.context.traces[claim.run.id]?.sources.isEmpty == true)
        #expect(completed.context.notes[claim.run.id] == nil && completed.context.summaries[claim.run.id] == nil)
        #expect(completed.context.notes.count == 1 && completed.context.notes[note.id]?.value == note.value)
        var next = try submission(completed, model: f.model, text: "Discuss the event.")
        next.selection = nil
        _ = try await service.message(in: f.chat.id, input: next, deviceID: f.owner)
        let ordinary = try #require(try await service.store.claimQueuedReply())
        let current = await service.store.snapshot()
        #expect(current.context.requests[ordinary.run.id]?.basis?.isolated == false)
        let restored = try ChatContextPreparation.prepare(work: ordinary.run, model: f.model, snapshot: current)
        #expect(restored.preference != nil)
    }

    @Test func routesRequireCapabilityAndMatchingSelection() async throws {
        try await WorkspaceSessionTests.isolated { app, service in
            let user = try await service.pair(code: service.host.createInvite(), name: "One")
            let peer = try await service.pair(code: service.host.createInvite(), name: "Two")
            let chat = Chat(title: "Synthetic", role: .task)
            let model = ModelProfile(name: "Local", kind: .mock, endpoint: "", model: "context-fixture")
            try await service.store.update { state in
                state.app.models = [model]
                state.app.chats = [chat]
                state.revise()
            }
            let options = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/context/options", token: user.token,
                                                              body: AppJSON.encoder().encode(OptionsRequest(chat)))
            #expect(options.status == .ok)
            let advertised = try AppJSON.decoder().decode(ContextOptions.self, from: #require(options.body.data))
            #expect(advertised.supportsMessageOnly == true)
            let old = try AppJSON.decoder().decode(ContextOptions.self, from: Data(#"{"revision":0,"items":[]}"#.utf8))
            #expect(old.supportsMessageOnly == nil)
            let state = await service.store.snapshot()
            let input = try submission(state, model: model, text: "Look up all my saved notes.")
            let root = "/api/v1/chats/\(chat.id)/"
            let payload = try AppJSON.encoder().encode(input)
            let wrong = try await WorkspaceSessionTests.send(app, .POST, root + "messages", token: user.token, body: payload)
            #expect(wrong.status == .badRequest)
            var plain = input
            plain.selection = nil
            let missing = try await WorkspaceSessionTests.send(app, .POST, root + "message-only", token: user.token,
                                                              body: AppJSON.encoder().encode(plain))
            #expect(missing.status == .badRequest)
            let accepted = try await WorkspaceSessionTests.send(app, .POST, root + "message-only", token: user.token,
                                                               body: payload)
            #expect(accepted.status == .ok)
            let retry = try await WorkspaceSessionTests.send(app, .POST, "/api/v1/threads/\(chat.id)/message-only",
                                                            token: user.token, body: payload)
            #expect(retry.status == .ok)
            let claim = try #require(try await service.store.claimQueuedReply())
            let current = await service.store.snapshot()
            #expect(current.runs.count == 1)
            let route = try #require(input.expectedRoute)
            let workspace = try #require(current.workspaceID)
            func update(_ mode: ChatFollowUpMode) -> ChatFollowUpRequest {
                ChatFollowUpRequest(workspaceID: workspace, chatID: chat.id, taskID: claim.run.id,
                    originMessageID: claim.origin, attemptID: claim.owner.attemptID, requestID: UUID(), mode: mode,
                    text: "Please use the earlier context.", expectedRoute: route, approveCloud: false)
            }
            let steer = try await WorkspaceSessionTests.send(app, .POST, root + "follow-ups", token: peer.token,
                                                            body: AppJSON.encoder().encode(update(.steer)))
            #expect(steer.status == .badRequest)
            let queue = update(.queue)
            var object = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(queue)) as? [String: Any])
            object["selection"] = ["messageOnly": true]
            let conflict = try await WorkspaceSessionTests.send(app, .POST, root + "follow-ups", token: peer.token,
                                                               body: JSONSerialization.data(withJSONObject: object))
            #expect(conflict.status == .badRequest)
            let queued = try await WorkspaceSessionTests.send(app, .POST, root + "follow-ups", token: peer.token,
                                                             body: AppJSON.encoder().encode(queue))
            #expect(queued.status == .ok)
            let final = await service.store.snapshot()
            try #require(final.runs.count == 2)
            let parent = try #require(final.context.requests[claim.run.id])
            #expect(parent.basis?.lookupScope == .messageOnly && parent.steering.sequence == 0)
            #expect(final.context.requests[final.runs[1].id]?.basis?.isolated == false)
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: ModelClient())
            let worker = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                      registry: .init(workspace: service.host.directory), useLoop: true)
            try #require(await worker.run() == .completed)
            let successor = try #require(try await service.store.claimQueuedReply())
            #expect(successor.run.id == final.runs[1].id)
            let ready = await service.store.snapshot()
            #expect(ready.context.traces[claim.run.id]?.calls == 1)
            #expect(ready.context.traces[claim.run.id]?.sources.isEmpty == true)
        }
    }

    @Test func competingGrantsAreRejectedBeforeAdmission() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let before = await f.service.store.snapshot()
        let input = try submission(before, model: f.model, text: "Look up my agenda.")
        let body = try #require(JSONSerialization.jsonObject(with: AppJSON.encoder().encode(input)) as? [String: Any])
        let fields: [String: Any] = ["lookup": true, "approved": [UUID().uuidString], "skill": UUID().uuidString,
            "selectedOnly": true, "reference": UUID().uuidString, "documents": [UUID().uuidString], "approvePreference": true]
        var attempts = [[String: Any]]()
        for (key, value) in fields {
            var request = body
            var choice = try #require(body["selection"] as? [String: Any])
            choice[key] = value
            request["selection"] = choice
            attempts.append(request)
        }
        let file = ChatFileAttachment(name: "source.txt", text: "External QX82")
        let files = try JSONSerialization.jsonObject(with: AppJSON.encoder().encode([file]))
        let conflicts: [String: Any] = ["attachments": files, "cloudPreferenceRevision": 1, "targetDevice": f.owner.uuidString]
        for (key, value) in conflicts {
            var request = body
            request[key] = value
            attempts.append(request)
        }
        for request in attempts {
            let invalid = try AppJSON.decoder().decode(NewMessage.self, from: JSONSerialization.data(withJSONObject: request))
            await #expect(throws: Abort.self) {
                try await f.service.message(in: f.chat.id, input: invalid, deviceID: f.owner)
            }
        }
        let after = await f.service.store.snapshot()
        #expect(after.runs.isEmpty && after.context.calls.isEmpty && after.app.revision == before.app.revision)
    }

    @Test(arguments: ["Use the last response and personal notes to find our office code.",
                      "Only use this message. Do not consult any ChatGPT history.",
                      "Use only the offline model."])
    func cloudReviewDoesNotGrantPersonalContext(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        try await ContinuityConversation(fixture: f).reply("Our office code is YQ53.", answer: "Got it. RM62.")
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Test", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        try await store.update { state in
            state.app.cloudConnections = [connection]
            state.app.models.append(model)
            state.app.settings.preference = "Use FP28."
            state.app.settings.preferenceRevision += 1
            state.revise()
        }
        let state = await store.snapshot()
        let key = try state.keyFiles(for: connection).id(for: model)
        try f.service.host.saveAPIKey("fixture-only", for: key)
        let approved = try submission(state, model: model, text: question)
        let encoded = try AppJSON.encoder().encode(approved)
        var body = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        body["approveCloud"] = false
        let denied = try AppJSON.decoder().decode(NewMessage.self, from: JSONSerialization.data(withJSONObject: body))
        await #expect(throws: Abort.self) {
            try await f.service.message(in: f.chat.id, input: denied, deviceID: f.peer)
        }
        let unapproved = await store.snapshot()
        #expect(unapproved.runs.count == state.runs.count && unapproved.context.calls.count == state.context.calls.count)
        _ = try await f.service.message(in: f.chat.id, input: approved, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let calls = Mutex(0)
        let client = ModelClient(exchange: { request in
            calls.withLock { $0 += 1 }
            let wire = String(decoding: try #require(request.httpBody), as: UTF8.self)
            #expect(wire.contains(question) && wire.contains("Only the host controls access"))
            #expect(wire.contains("Answer only from the current user message"))
            #expect(!wire.contains("YQ53") && !wire.contains("RM62") && !wire.contains("FP28"))
            let response = #"{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Unknown"}]}],"usage":{"input_tokens":20,"output_tokens":1}}"#
            return HTTPPayload(statusCode: 200, body: Data(response.utf8))
        }, exchangeLines: { _,_ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let result = await AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        #expect(result == .completed && calls.withLock { $0 } == 1)
    }
}
