#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Both HTTP adapters terminate in process. Use distinctive values for the
/// setting, the private prompt and the reply so a leak can be traced.
struct AboutMeOutboundTests {
    private static let name = "OrchidMyrtleQuartz"
    private static let draft = "VioletDraftRidge"
    private static let answer = "CrimsonLakeEcho"
    private static let zone = "Asia/Kolkata"

    private func submitPrivateDraft(_ f: OperationFixture, task: String? = nil) async throws {
        let service = f.service
        let base = await service.store.snapshot()
        let id = try #require(base.workspaceID)
        let route = try #require(ChatModelRoute(f.model, in: base.app))
        let selected = try await service.store.update { state in
            try state.seedLegacyDetail(.init(workspace: id, field: .preferredName, revision: 0,
                                        action: .set(Self.name)), device: f.owner)
            try state.editAboutMe(.init(workspace: id, field: .scheduleTimeZone, revision: 0,
                                        action: .set(Self.zone)), device: f.owner)
            let preview = try state.seedLegacyChoice(.init(workspace: id, draft: .init(f.chat), model: route), device: f.peer)
            var choice = TurnSelection(revision: state.contextRevision ?? 0)
            choice.modelID = route.modelID
            choice.preferenceRevision = state.app.settings.preferenceRevision
            let use = try #require(preview.use)
            choice.preferredName = use
            return choice
        }
        let input = NewMessage(text: task ?? ("Draft my introduction " + Self.draft), modelID: route.modelID, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: selected, expectedRoute: route, requestID: UUID())
        try await service.seedAcceptedName(in: f.chat.id, input: input, deviceID: f.peer)
    }

    // Test the actual paired input, not the semantic quality of a generated answer.
    // The same reference must stay attached to the requester across role reversals.
    @Test(arguments: [
        "请向霁禾介绍我自己，我负责核对场地。只介绍分工，不承诺完成时间。",
        "帮霁禾给我写欢迎消息，按我的称呼叫我。她负责带我看场地。",
        "代安澜给霁禾写便条，入口在东侧。不要提我。",
        "这次我叫秋声。给霁禾介绍我，排练时间由她确认。",
        "Write to Lee on my behalf. I can review the diagram if access is approved. Keep that condition.",
        "Tell Lee I will send the seating plan on Thursday. Keep the stated commitment."
    ])
    func nameReferenceBelongsToTheRequester(_ task: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await submitPrivateDraft(f, task: task)
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let state = await f.service.store.snapshot()
        let input = try state.preferredNamePlan(claim, model: f.model).input
        let block = try #require(input.blocks.first)
        #expect(input.localOnly && input.blocks.count == 1 && input.preference == nil && input.history.isEmpty)
        #expect(block.kind == .reference && block.citation == "P1" && block.text == Self.name)
        #expect(block.label == "Requester's preferred name")
        #expect(input.currentMessage.text == task)
        #expect(!input.applicationInstructions.contains(Self.name) && !input.applicationInstructions.contains(task))
        let rendered = try input.reviewableText()
        #expect(rendered.contains(block.label) && rendered.hasSuffix(task))
        #expect(rendered.components(separatedBy: Self.name).count == 2)
        #expect(state.context.details?.settings.preferredName.value == Self.name)
    }

    private func draft(_ f: OperationFixture, withdraw: Bool) async throws {
        let service = f.service
        try await submitPrivateDraft(f)
        let claim = try #require(try await service.store.claimQueuedReply())
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
        let pending = await service.store.snapshot()
        let id = try #require(pending.workspaceID)
        let waiting = try #require(pending.app.chats.first { $0.id == f.chat.id })
        #expect(pending.homeFactGrant(claim.run, in: waiting) == nil)
        #expect(pending.homeFactScope(claim.run, in: waiting) == nil)
        // The selection is restrictive even if its separate policy snapshot is missing.
        var partial = pending
        partial.context.requests[claim.run.id]?.basis = nil
        partial.context.requests[claim.run.id]?.basisVersion = nil
        #expect(partial.homeFactGrant(claim.run, in: waiting) == nil)
        let calls = Mutex(0)
        let result = await ModelClient.$stubReceiver.withValue({ request in
            calls.withLock { $0 += 1 }
            #expect(request.context.blocks.map(\.text) == [Self.name])
            #expect(request.context.currentMessage.text.contains(Self.draft))
            if withdraw {
                try await service.store.update { state in
                    try state.editAboutMe(.init(workspace: id, field: .preferredName, revision: 1,
                                                action: .clear), device: f.owner)
                }
            }
            return ModelOutput(text: Self.name + " " + Self.answer, inputTokens: 15, outputTokens: 4)
        }) { await runtime.run() }
        #expect(calls.withLock { $0 } == 1)
        let done = await service.store.snapshot()
        let chat = try #require(done.app.chats.first { $0.id == f.chat.id })
        #expect(done.homeFactGrant(claim.run, in: chat) == nil)
        #expect(done.homeFactScope(claim.run, in: chat) == nil)
        #expect(!chat.title.contains(Self.draft) && !chat.title.contains(Self.name))
        #expect(chat.messages.contains(where: { $0.text.contains(Self.answer) }) == !withdraw)
        #expect((result == .completed) == !withdraw)
        #expect(done.context.traces[claim.run.id]?.restricted == true)
        #expect(done.context.summaries[claim.run.id] == nil && done.context.notes[claim.run.id] == nil)
    }

    enum Interruption: Sendable, CaseIterable { case queuedRestart, restart, rename, clear, revoke, unavailable }

    @Test(arguments: Interruption.allCases)
    func privateTurnNeverOffersAnImpossibleResume(_ interruption: Interruption) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await submitPrivateDraft(f)
        let initial = await f.service.store.snapshot()
        let id = try #require(initial.runs.last?.id)
        let space = try #require(initial.workspaceID)
        let service: AidesService
        if interruption == .queuedRestart {
            service = try await AidesService(host: f.service.host)
        } else {
            let claim = try #require(try await f.service.store.claimQueuedReply())
            switch interruption {
            case .restart, .queuedRestart:
                service = try await AidesService(host: f.service.host)
            case .rename, .clear, .unavailable, .revoke:
                service = f.service
                if interruption == .revoke {
                    _ = try await service.revoke(f.peer, deviceID: f.owner)
                } else if interruption != .unavailable {
                    let edit = AboutMeEdit(workspace: space, field: .preferredName, revision: 1,
                        action: interruption == .clear ? .clear : .set("NewPrivateValue"))
                    try await service.store.update { try $0.seedLegacyDetail(edit, device: f.owner) }
                }
                let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                    localModels: service.localModels, client: ModelClient())
                let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                    registry: .init(workspace: service.host.directory), useLoop: true)
                let status = await ModelClient.$stubReceiver.withValue({ _ in
                    #expect(interruption == .unavailable)
                    throw ModelExecutionError.unavailable
                }) { await runtime.run() }
                #expect(status.isTerminal)
            }
        }
        let state = await service.store.snapshot()
        let task = try #require(state.runs.first { $0.id == id })
        let projected = try #require(state.chatState(for: f.owner).tasks.first { $0.id == id })
        #expect(projected.status.isTerminal && projected.status != .completed)
        if interruption != .revoke {
            #expect(projected.status == .failed && projected.error == RunSummary.reselectForNewMessage)
            let event = try await service.store.inspect { _, tx in try TaskLedger(tx).summary(id)?.display }
            let summary = try #require(event)
            #expect(summary.phase == .failed && projected.projected(for: summary)?.error == projected.error)
        }
        #expect(task.status.isTerminal && task.status != .completed)
        #expect(state.context.traces[id]?.restricted == true)
        #expect(state.context.calls.values.filter { $0.taskID == id && $0.dispatchedAt != nil }.count ==
            (interruption == .unavailable ? 1 : 0))
        #expect(state.context.nameChoices.isEmpty)
        let chat = try #require(state.app.chats.first { $0.id == f.chat.id })
        #expect(chat.messages.count == 1 && chat.messages.first?.text.contains(Self.draft) == true)
        #expect(state.homeFactGrant(task, in: chat) == nil)
        await #expect(throws: (any Error).self) { try await service.resumeTask(id, deviceID: f.owner) }
        let later = NewMessage(text: "Explain the next step.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: later, deviceID: f.owner)
        let next = try #require(try await service.store.claimQueuedReply())
        #expect(next.run.id != id)
        let after = await service.store.snapshot()
        #expect(after.context.requests[next.run.id]?.usesPreferredName == false)
    }

    @Test func removalDuringGenerationDiscardsLateOutput() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await draft(f, withdraw: true)
    }

    @Test(arguments: [CloudConnectionMethod.openAIKey, .qwenKey])
    func serializedCloudRequestsExcludePrivateDraftAndSetting(_ method: CloudConnectionMethod) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f, guidance: "Public method", paged: true, titled: true)
        try await draft(f, withdraw: false)
        let connection = CloudConnection(method: method, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Synthetic", kind: method.kind, endpoint: method.endpoint,
                                 model: method == .qwenKey ? "qwen4-max" : "fixture", hasCredential: true, connectionID: connection.id)
        let connector = try await service.store.update { state -> UUID in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            let index = try #require(state.bindings?.firstIndex { $0.kind == .connector })
            state.bindings?[index].eligible = true
            let set = try #require(state.components.datasets.keys.first)
            state.components.datasets[set]?.records["rows"] = [
                .object(["id": .string("one"), "title": .string("PublicHazelRow"), "token": .string("PrivateWillowField")])]
            state.revise()
            return try #require(state.bindings?[index].id)
        }
        let state = await service.store.snapshot()
        let key = try state.keyFiles(for: connection).id(for: model)
        try service.host.saveAPIKey("sk-fixture-offline-only", for: key)
        _ = try await service.selectChatModel(model.id, in: f.chat.id, deviceID: f.peer)
        let route = try #require(ChatModelRoute(model, in: state.app))
        for phase in ["followup", "unselected", "messageOnly", "lookup", "delegation", "typed"] {
            // Check the first cloud follow-up with the old setting still
            // present, then clear it. Clearing the setting must not release
            // the old draft. The user can still type the same name afresh.
            if phase == "unselected" {
                try await service.store.update { state in
                    let workspace = try #require(state.workspaceID)
                    try state.editAboutMe(.init(workspace: workspace, field: .preferredName,
                                                revision: 1, action: .clear), device: f.owner)
                }
            }
            let isolated = phase == "messageOnly"
            let review = phase == "delegation"
            let documents = review ? try await publicDocuments(f) : []
            let live = await service.store.snapshot()
            let workspace = try #require(live.workspaceID)
            let activeName = try live.aboutMe(workspace: workspace, device: f.peer).preferredName.value
            #expect(activeName == (phase == "followup" ? Self.name : nil))
            let saved = try #require(live.app.chats.first { $0.id == f.chat.id })
            #expect(saved.messages.contains { $0.text == Self.name + " " + Self.answer })
            for device in [f.peer, f.owner] {
                let document = try live.currentChatDocument(chatID: f.chat.id, device: device)
                #expect(!document.entries.contains {
                    $0.text.contains(Self.name) || $0.text.contains(Self.answer) || $0.text.contains(Self.draft)
                })
            }
            var choice = TurnSelection(revision: try #require(live.contextRevision))
            choice.modelID = route.modelID
            choice.connectionID = route.connectionID
            choice.credentialRevision = route.credentialRevision
            choice.preferenceRevision = live.app.settings.preferenceRevision
            choice.approved = isolated ? [] : [connector]
            choice.lookup = !isolated
            if isolated { choice.messageOnly = true }
            let lookup = phase == "lookup"
            if review {
                choice.documents = documents
                choice.analysisDocuments = documents
                choice.approved = documents
            }
            let question = review ? "Review these two selected documents, citing the line from each." :
                (lookup || isolated || phase == "unselected") ? "Check Catalog 0. Read the first row." :
                (phase == "typed" ? "Spell this word: " + Self.name : "Make it shorter. PublicAzure.")
            let input = NewMessage(text: question, modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
                computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil,
                selection: (lookup || review || isolated) ? choice : nil, expectedRoute: route, requestID: UUID())
            _ = try await service.message(in: f.chat.id, input: input, deviceID: f.peer)
            let claim = try #require(try await service.store.claimQueuedReply())
            let packets = Mutex<[String]>([])
            // Completed tasks discard ephemeral excerpts. Audit the live
            // receipt ID and the exact binding before cleanup on both routes.
            let observed = Mutex(Set<UUID>())
            @Sendable func capture(_ request: URLRequest) async throws -> String {
                let rows = await service.store.snapshot().agentReceipts(claim.run.id)
                for (id, row) in rows {
                    #expect(row["binding"]?.uuid == connector)
                    #expect(row["status"] == .string("excerpt"))
                    let preview = try #require(row["preview"]?.stringValue)
                    #expect(row["resultDigest"] == .string(LocalImport.digest(Data(preview.utf8))))
                    #expect(preview.contains("PublicHazelRow") && !preview.contains("PrivateWillowField"))
                    _ = observed.withLock { $0.insert(id) }
                }
                let data = try #require(request.httpBody)
                let wire = String(decoding: data, as: UTF8.self)
                let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
                let decoded = String(describing: json)
                let envelope = [request.url?.absoluteString ?? "", String(describing: request.allHTTPHeaderFields), wire, decoded].joined()
                for token in [Self.answer, Self.draft, Self.zone, "PrivateWillowField"] + (phase == "typed" ? [] : [Self.name]) {
                    #expect(!envelope.contains(token), "Restricted value in \(phase) request")
                }
                let call = packets.withLock { $0.append(decoded); return $0.count }
                if review && call <= 2 {
                    #expect(decoded.contains("PublicAmber") != decoded.contains("PublicPine"))
                    return decoded.contains("PublicAmber") ? "PublicAmber" : "PublicPine"
                }
                if lookup && call == 1 {
                    let handle = try #require(wire.firstMatch(of: /o1-[0-9a-fA-F]{8}/)?.output)
                    return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":1},"column":"title"}]}"#
                }
                if !review && !isolated && call == (lookup ? 2 : 1) { return #"{"action":"answer"}"# }
                return "Public reply."
            }
            let client = ModelClient(exchange: { request in
                #expect(method == .openAIKey)
                let text = try await capture(request)
                let answer: [String: Any] = ["status": "completed", "output": [
                    ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
                ], "usage": ["input_tokens": 27, "output_tokens": 4]]
                return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: answer))
            }, exchangeLines: { request, receive in
                #expect(method == .qwenKey)
                let text = try await capture(request)
                let answer: [String: Any] = ["choices": [["delta": ["content": text], "finish_reason": "stop"]]]
                let payload = try JSONSerialization.data(withJSONObject: answer)
                try await receive(Data("data: ".utf8) + payload)
                try await receive(Data(#"data: {"choices":[],"usage":{"prompt_tokens":27,"completion_tokens":4}}"#.utf8))
                try await receive(Data("data: [DONE]".utf8))
                return 200
            })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                       localModels: service.localModels, client: client)
            let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
            let result = await runtime.run()
            let sent = packets.withLock { $0 }
            #expect(result == .completed)
            let current = await service.store.snapshot()
            let calls = current.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
            try #require(sent.count == (lookup || review ? 3 : isolated ? 1 : 2), "\(phase)")
            #expect(calls.count == sent.count && calls.allSatisfy { $0.receivedAt != nil })
            if phase == "typed" {
                #expect(sent.allSatisfy { $0.contains(question) })
                let saved = try current.currentChatDocument(chatID: f.chat.id, device: f.peer)
                #expect(saved.entries.filter { $0.text.contains(Self.name) }.map(\.text) == [question])
            }
            if review {
                for word in ["PublicAmber", "PublicPine"] {
                    #expect(sent.prefix(2).filter { $0.contains(word) }.count == 1)
                    #expect(sent[2].contains(word))
                }
            } else {
                // A menu is not a read. Stop without executing even when
                // the same words on a separately approved request do read.
                #expect(calls.filter { $0.purpose == .lookup }.count == sent.count - 1)
                #expect(calls.filter { $0.purpose == .reply }.count == 1)
                #expect(sent[0].contains("read_operation") == !isolated)
                #expect(sent[0].contains(question) && !sent[0].contains("PublicHazelRow"))
                if lookup {
                    #expect(sent[1].contains("PublicHazelRow") && sent[2].contains("PublicHazelRow"))
                    #expect(observed.withLock { $0.count } == 1)
                    #expect(current.agentReceipts(claim.run.id).isEmpty)
                } else {
                    #expect(!sent.contains { $0.contains("PublicHazelRow") })
                    #expect(observed.withLock { $0.isEmpty })
                    #expect(current.agentReceipts(claim.run.id).isEmpty)
                }
            }
        }
    }
    private func publicDocuments(_ f: OperationFixture) async throws -> [UUID] {
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.chat.areaID)
        return try await f.service.store.update { state in
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            let key = try #require(state.installed?.values.first { $0.manifest.id != "synthetic0" }?.storageKey)
            var binding = ComponentBinding(area: area, component: key, kind: .connector, entry: "documents")
            binding.eligible = true
            try state.bind(binding)
            let documents = try ["PublicAmber", "PublicPine"].map { word in
                let bytes = Data(word.utf8)
                let doc = LibraryDocument(binding: binding.id, name: word + ".md", digest: LocalImport.digest(bytes), version: 1)
                try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
                try bytes.write(to: registry.file(doc.id))
                return doc
            }
            state.documents = documents
            state.revise()
            return documents.map(\.id)
        }
    }
}
#endif
