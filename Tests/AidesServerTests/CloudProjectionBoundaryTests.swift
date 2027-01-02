import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Use the admitted route and the provider's serialized HTTP body. Both
/// exchanges are replaced, and the only component operation is local storage.
struct CloudProjectionBoundaryTests {
    private func switchToCloud(_ f: OperationFixture) async throws -> ChatModelRoute {
        let connection = CloudConnection(method: .openAIKey, isEnabled: true, modelCount: 1, credentialRevision: 1)
        let model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture",
                                 hasCredential: true, connectionID: connection.id)
        try await f.service.store.update { state in
            state.app.models.append(model)
            state.app.cloudConnections = [connection]
            state.revise()
        }
        let state = await f.service.store.snapshot()
        let key = try state.keyFiles(for: connection).id(for: model)
        try f.service.host.saveAPIKey("isolated-provider-key", for: key)
        _ = try await f.service.selectChatModel(model.id, in: f.chat.id, deviceID: f.peer)
        return try #require(ChatModelRoute(model, in: state.app))
    }

    private func send(_ question: String, from f: OperationFixture, to route: ChatModelRoute,
                      approved: [UUID] = [], method: UUID? = nil, lookup: Bool = false,
                      revoke: UUID? = nil, destination: Chat? = nil,
                      withdrawNote: UUID? = nil, workspace: WorkspaceSource? = nil) async throws -> [String] {
        let service = f.service
        let start = await service.store.snapshot()
        var selection = TurnSelection(revision: try #require(start.contextRevision))
        selection.modelID = route.modelID
        selection.connectionID = route.connectionID
        selection.credentialRevision = route.credentialRevision
        selection.preferenceRevision = start.app.settings.preferenceRevision
        selection.approved = approved
        selection.lookup = lookup
        selection.skill = method
        selection.workspaceSources = workspace.map { [$0] }
        let input = NewMessage(text: question, modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil,
            selection: approved.isEmpty && !lookup && workspace == nil ? nil : selection, expectedRoute: route)
        _ = try await service.message(in: destination?.id ?? f.chat.id, input: input, deviceID: f.peer)
        if let revoke {
            try await service.store.update { state in
                let index = try #require(state.bindings?.firstIndex { $0.id == revoke })
                state.bindings?[index].eligible = false
                state.revise()
            }
        }
        if let withdrawNote {
            try await service.store.update { state in
                try state.editMemory(.init(state.contextRevision ?? 0, .forget(withdrawNote)), device: f.owner)
            }
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let bytes = try #require(request.httpBody)
            let wire = String(decoding: bytes, as: UTF8.self)
            let n = bodies.withLock { $0.append(wire); return $0.count }
            let frame = try ComponentJSONDocument.decode(bytes, path: "request")
            let instructions = try #require(frame["instructions"]?.stringValue)
            let planning = Flagship.Frame.isLookup(instructions)
            #expect(frame["tools"] == nil)
            let hidden = ["isolated-provider-key", "SECRET-FIELD", "LOCAL-ONLY", "Use the original catalog.",
                          f.owner.uuidString, f.peer.uuidString, f.chat.id.uuidString, f.root.path]
            #expect(!hidden.contains { wire.contains($0) })
            let text: String
            if !planning {
                text = destination == nil ? "Public response GW76." : "Checked [R1]"
            } else if destination != nil {
                if n == 1 {
                    text = #"{"requests":[{"op":"search_workspace","query":"Citrine"}]}"#
                } else if n == 2 {
                    let handle = try #require(wire.firstMatch(of: /w[0-9a-f]{12}/)?.output)
                    text = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
                } else { text = #"{"action":"answer"}"# }
            } else if lookup && n == 1 {
                let handle = try #require(wire.firstMatch(of: /o1-[0-9a-fA-F]{8}/)?.output)
                text = #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":1},"column":"title"}]}"#
            } else {
                // Default discovery offers do not require a read. Return the
                // planner's stop action, not a malformed answer or a retry.
                text = #"{"action":"answer"}"#
            }
            let stub: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 27, "output_tokens": 4]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: stub))
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                   localModels: service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
            registry: ComponentRegistry(workspace: service.host.directory), useLoop: true)
        let status = await runtime.run()
        let sent = bodies.withLock { $0 }
        let finish = await service.store.snapshot()
        let calls = finish.context.calls.values.filter { $0.taskID == claim.run.id && $0.dispatchedAt != nil }
        let ordered = calls.sorted { $0.reservedAt < $1.reservedAt }
        try #require(ordered.count == sent.count)
        for (index, call) in ordered.enumerated() {
            let purpose: ContextPurpose = index == sent.count - 1 ? .reply : .lookup
            let frame = try ComponentJSONDocument.decode(Data(sent[index].utf8), path: "request")
            let rules = try #require(frame["instructions"]?.stringValue)
            #expect(Flagship.Frame.isLookup(rules) == (purpose == .lookup))
            #expect(call.purpose == purpose && call.receivedAt != nil && call.modelID == route.modelID)
            #expect(call.inputTokens == 27 && call.outputTokens == 4 && call.attemptID == claim.owner.attemptID)
        }
        #expect(status == (revoke == nil && withdrawNote == nil ? .completed : .waiting))
        return sent
    }

    @Test func onlyANewApprovedMessageSendsSavedChatTextAndNotPrivateStores() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let decision = try await chat.reply("Remember our mosaic trim is TEXT-Ruby.", answer: "ANSWER-Jade.")
        let change = try await chat.reply("更正，镶嵌画饰边改为 TEXT-Blue。", answer: "ANSWER-Reply.")
        let rule = try await f.service.store.update { state -> UUID in
            try #require(state.context.notes[decision.claim.run.id] == nil)
            var note = ContextNote(scope:.chat(f.chat.id),type:.decision,
                                   value:"Our mosaic trim is LOCAL-ONLY-Carnelian.",source:decision.claim.origin)
            try state.loadLegacyLinkedNote(note)
            note = try #require(state.context.notes[note.id])
            note.eligible = true
            try state.editMemory(.init(state.memorySettings.revision, .save(note)), device: f.owner)
            #expect(state.context.notes[note.id]?.eligible == false)
            // Model a staged legacy summary that outlives this local turn.
            state.context.summaries[change.claim.run.id] = .init(chatID: f.chat.id, user: change.claim.origin,
                reply: change.claim.run.id, excerpt: "Mosaic trim LOCAL-ONLY-Archive", revision: state.app.revision)
            var shared = ContextNote(scope: .project(f.project.id), type: .instruction, value: "Use heading PUBLIC-Slate.")
            shared.eligible = true
            try state.editMemory(.init(state.contextRevision ?? 0, .save(shared)), device: f.owner)
            return shared.id
        }
        let initial = await f.service.store.snapshot()
        let route = try await switchToCloud(f)
        let switched = await f.service.store.snapshot()
        let visible = try switched.currentChatDocument(chatID: f.chat.id, device: f.peer)
        let transcript = ["TEXT-Ruby", "ANSWER-Jade", "TEXT-Blue", "ANSWER-Reply"]
        #expect(visible.entries.count == 4 && zip(visible.entries, transcript).allSatisfy { $0.text.contains($1) })
        #expect(switched.context.calls.count == initial.context.calls.count)
        #expect(switched.runs.count == initial.runs.count)
        let denied = NewMessage(text: "Not approved LJ99.", modelID: route.modelID, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, expectedRoute: route)
        await #expect(throws: (any Error).self) {
            _ = try await f.service.message(in: f.chat.id, input: denied, deviceID: f.peer)
        }
        let afterDenial = await f.service.store.snapshot()
        #expect(afterDenial.runs.count == initial.runs.count && afterDenial.context.calls.count == initial.context.calls.count)
        #expect(!afterDenial.app.chats[0].messages.contains { $0.text == denied.text })
        let first = try await send("What was the mosaic trim? Draft PJ34.", from: f, to: route)
        try #require(first.count == 2)
        #expect(transcript.allSatisfy { first[1].contains($0) })
        #expect(first.allSatisfy { $0.contains("PJ34") && !$0.contains("PUBLIC-Slate") })
        let next = try await send("Summarize the mosaic draft with a heading.", from: f, to: route, approved: [rule])
        try #require(next.count == 2)
        #expect(!next[0].contains("PUBLIC-Slate"))
        #expect(next[1].contains("PUBLIC-Slate") && next[1].contains("PJ34") && next[1].contains("GW76"))
    }

    @Test(arguments: ["method", "data", "withdraw"])
    func aSkillAndItsStorageAreSeparateOutboundChoices(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await AgentScaleTests().install(1, enabled: 1, perPackage: 1, on: f, guidance: "METHOD-JUNIPER.", paged: true, titled: true)
        let (skill, connector) = try await f.service.store.update { state -> (UUID, UUID) in
            let skill = try #require(state.bindings?.firstIndex { $0.kind == .skill })
            let data = try #require(state.bindings?.firstIndex { $0.kind == .connector })
            state.bindings?[skill].eligible = true
            state.bindings?[data].eligible = true
            let set = try #require(state.components.datasets.keys.first)
            state.components.datasets[set]?.records["rows"] = [
                .object(["id": .string("one"), "title": .string("ROW-HAZEL"), "token": .string("SECRET-FIELD")])]
            state.revise()
            return (try #require(state.bindings?[skill].id), try #require(state.bindings?[data].id))
        }
        let route = try await switchToCloud(f)
        if mode == "method" {
            let sent = try await send("Explain the Reading guide.", from: f, to: route, approved: [skill], method: skill)
            try #require(sent.count == 2)
            #expect(sent.allSatisfy { $0.contains("METHOD-JUNIPER") && !$0.contains("ROW-HAZEL") })
            return
        }
        let sent = try await send("Check Catalog 0. Read the first row.", from: f, to: route,
                                  approved: [connector], lookup: true, revoke: mode == "withdraw" ? connector : nil)
        if mode == "withdraw" {
            #expect(sent.isEmpty)
            return
        }
        try #require(sent.count == 3)
        #expect(!sent.contains { $0.contains("METHOD-JUNIPER") })
        #expect(!sent[0].contains("ROW-HAZEL"))
        #expect(sent[1].contains("ROW-HAZEL") && sent[2].contains("ROW-HAZEL"))
    }

    @Test(arguments: [true, false])
    func aSharedMessageDoesNotExportItsConversationTitle(_ automatic: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let local = ContinuityConversation(fixture: f)
        let other = Area(name: "Cards", icon: .book, sortOrder: 1)
        let destination = Chat(title: "Other project", role: .task, areaID: other.id)
        try await service.store.update { state in
            state.app.areas[0].name = "Copper workshop"
            state.app.areas.append(other)
            state.app.chats = [
                Chat(title: automatic ? "Draft" : "MapleShadow", role: .task, projectID: f.project.id,
                     areaID: f.chat.areaID, id: f.chat.id, awaitsAutomaticTitle: automatic),
                destination
            ]
            state.revise()
        }
        let first = try await local.reply("QuartzAroma for my local sketch.", answer: "LocalSketchOnly")
        if automatic {
            let blocked = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
            let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                localModels: service.localModels, client: blocked)
            let titles = ReplyFollowUp(gateway: gateway, registry: local.registry)
            await titles.schedule(first.claim)
            for _ in 0..<200 {
                if await service.store.snapshot().app.chats[0].awaitsAutomaticTitle != true { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            await titles.stop()
        }
        let route = try await switchToCloud(f)
        let approved = try await send("Citrine invitation for Tuesday. OakLantern.", from: f, to: route)
        try #require(approved.count == 1)
        let state = await service.store.snapshot()
        let draft = OptionsRequest(destination)
        let gateway = OperationGateway(registry: local.registry)
        let search = WorkspaceSearchRequest(workspace: try #require(state.workspaceID), draft: draft,
                                            query: "Citrine", kind: .message)
        let page = try await gateway.searchWorkspace(search, caller: .page(device: f.peer, draft: draft), in: state)
        let hit = try #require(page.hits.first)
        try #require(hit.title.contains(automatic ? "QuartzAroma" : "MapleShadow"))
        #expect(hit.excerpt.contains("OakLantern") && !hit.source.localOnly)
        let sent = try await send("Find my Citrine invitation in the workspace.", from: f, to: route,
                                  lookup: true, destination: destination)
        // Search, open, choose to stop, then answer. The search itself
        // discloses neither the message body nor the other chat's title.
        try #require(sent.count == 4)
        #expect(approved[0].contains("QuartzAroma") && approved[0].contains("LocalSketchOnly"))
        #expect(!approved[0].contains("MapleShadow"))
        for (step, body) in sent.enumerated() {
            #expect(!["QuartzAroma", "MapleShadow", "LocalSketchOnly"].contains { body.contains($0) },
                    "Unexpected local metadata on dispatch \(step)")
        }
        #expect(!sent[0].contains("OakLantern") && !sent[1].contains("OakLantern"))
        #expect(sent[2].contains("OakLantern") && sent[3].contains("OakLantern"))
        let result = await service.store.snapshot()
        let task = try #require(result.runs.first { $0.chatID == destination.id }?.id)
        let trace = try gateway.trace(task, device: f.owner, in: result)
        let citation = try #require(trace.sources.first { $0.location.workspaceSource == hit.source })
        guard case let .workspace(source, original) = try gateway.resolveCitation(task, key: citation.id, device: f.owner, in: result)
        else { Issue.record("Missing workspace citation"); return }
        let body = try await gateway.readWorkspace(source, caller: .page(device: f.owner, draft: original), in: result)
        #expect(body.contains("OakLantern"))
        var renamed = result
        var edited = Chat(title: "Changed", role: .task, projectID: f.project.id, areaID: f.chat.areaID, id: f.chat.id)
        edited.messages = result.app.chats[0].messages
        edited.modelID = result.app.chats[0].modelID
        renamed.app.chats[0] = edited
        #expect(throws: (any Error).self) { try renamed.validateWorkspaceSource(hit.source) }
        #expect(try gateway.trace(task, device: f.owner, in: renamed).sources.allSatisfy { $0.location.workspaceSource == nil })
    }
}

extension CloudProjectionBoundaryTests {
    @Test(arguments: ["isolated", "generated", "fallback", "revoked"])
    func automaticTitleUsesOnlyAnApprovedOpeningAndRechecksTheReceipt(_ mode: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let opening = "Draft an invitation HZ54."
        try await store.update { state in
            state.app.chats = [Chat(title: "New Chat", role: .task, projectID: f.project.id,
                                    areaID: f.chat.areaID, id: f.chat.id, awaitsAutomaticTitle: true)]
            state.revise()
        }
        let route = try await switchToCloud(f)
        let initial = await store.snapshot()
        var choice = TurnSelection(revision: try #require(initial.contextRevision))
        choice.modelID = route.modelID
        choice.connectionID = route.connectionID
        choice.credentialRevision = route.credentialRevision
        choice.preferenceRevision = initial.app.settings.preferenceRevision
        choice.messageOnly = true
        let input = NewMessage(text: opening + "\nSecond line VB82.", modelID: route.modelID, approveCloud: true,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, selection: mode == "isolated" ? choice : nil, expectedRoute: route)
        _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        let claim = try #require(try await store.claimQueuedReply())
        let count = Mutex(0)
        let client = ModelClient(exchange: { request in
            let wire = String(decoding: try #require(request.httpBody), as: UTF8.self)
            let step = count.withLock { $0 += 1; return $0 }
            #expect(wire.contains("HZ54") && !wire.contains("isolated-provider-key"))
            #expect(wire.contains("Write a short, specific title") == (step == 2))
            if mode == "revoked", step == 2 {
                try await store.update { state in
                    try state.removeFixtureExchange(containing: claim.origin)
                }
            }
            let result = step == 1 ? "Draft RG12." : (mode == "generated" ? "Welcome" : "---")
            let json: [String: Any] = ["status":"completed", "output":[["type":"message","role":"assistant",
                "content":[["type":"output_text","text":result]]]], "usage":["input_tokens":20,"output_tokens":1]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
        }, exchangeLines: { _,_ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(), registry: registry)
        try #require(await runtime.run() == .completed)
        let titles = ReplyFollowUp(gateway: gateway, registry: registry)
        await titles.schedule(claim)
        if mode != "isolated" {
            for _ in 0..<200 {
                let state = await store.snapshot()
                if state.context.calls.values.contains(where: { $0.purpose == .title && $0.receivedAt != nil }) { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        await titles.stop()
        let end = await store.snapshot()
        let expected = mode == "generated" ? "Welcome" : (mode == "fallback" ? opening : "New Chat")
        #expect(end.app.chats[0].title == expected)
        #expect(count.withLock { $0 } == (mode == "isolated" ? 1 : 2))
        #expect(end.context.calls.values.filter { $0.receivedAt != nil }.count == count.withLock { $0 })
    }
}

extension CloudProjectionBoundaryTests {
    @Test(arguments: [NoteType.fact, .decision])
    func aCheckedNoteIsSuppliedOnceWithoutLookup(_ kind: NoteType) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let route = try await switchToCloud(f)
        let store = f.service.store
        let (id, rule) = try await store.update { state -> (UUID, UUID) in
            let scope = ContextScope.project(f.project.id)
            let chosen = ContextNote(scope: scope, type: kind, topic: "Frame", value: "Frame is Juniper HX28.")
            let other = ContextNote(scope: scope, topic: "Glass", value: "Unselected Satin JW64.")
            let defaultRule = ContextNote(scope: scope, type: .instruction, value: "Prefer style JF19.")
            for var note in [chosen, other, defaultRule] {
                note.eligible = true
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            }
            return (chosen.id, defaultRule.id)
        }
        let first = try await send("Draft an invitation.", from: f, to: route, approved: [id])
        try #require(first.count == 2)
        #expect(!first[0].contains("HX28"))
        #expect(first[1].components(separatedBy: "Frame is Juniper HX28.").count == 2)
        #expect(first.allSatisfy { !$0.contains("JW64") && !$0.contains("JF19") })
        #expect(!first[1].contains("search_memory"))
        let snapshot = await store.snapshot()
        let task = try #require(snapshot.runs.first { $0.chatID == f.chat.id && $0.status == .completed }?.id)
        let trace = try #require(snapshot.context.traces[task])
        let source = try #require(trace.sources.first { $0.kind == .memory })
        #expect(source.location.id == id && source.location.version == 1)
        guard case let .text(original) = try snapshot.citation(task, key: source.id) else {
            Issue.record("Missing the exact saved value"); return
        }
        #expect(original == "Frame is Juniper HX28.")

        let next = try await send("继续，找一下记忆中的 Frame 和 Glass。", from: f, to: route, approved: [rule])
        try #require(next.count == 2)
        #expect(next[1].contains("JF19"))
        #expect(next.allSatisfy { !$0.contains("HX28") && !$0.contains("JW64") })
        try await store.update { state in
            var note = try #require(state.context.notes[id])
            note.value = "Frame is Birch QT81."
            try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
        }
        let changed = await store.snapshot()
        #expect(throws: (any Error).self) { try changed.citation(task, key: source.id) }
        let fresh = try await send("Continue.", from: f, to: route, approved: [id, rule])
        try #require(fresh.count == 2)
        #expect(fresh[1].contains("QT81") && fresh[1].contains("JF19"))
        #expect(fresh.allSatisfy { !$0.contains("HX28") && !$0.contains("JW64") })
        let before = await store.snapshot()
        let updated = try #require(before.context.traces.first {
            $0.value.sources.contains { $0.location.id == id && $0.location.version == 2 }
        })
        let key = try #require(updated.value.sources.first { $0.location.id == id }?.id)
        let revoked = try await send("Revise.", from: f, to: route, approved: [id], withdrawNote: id)
        #expect(revoked.isEmpty)
        let reopened = try await AidesService(host: f.service.host)
        let after = await reopened.store.snapshot()
        #expect(throws: (any Error).self) { try after.citation(updated.key, key: key) }
    }
}

extension CloudProjectionBoundaryTests {
    @Test func selectedMemoriesAreNotOptionalSearchHits() throws {
        let scope = ResolvedScope(workspaceID: UUID(), areaID: nil, projectID: nil, chatID: UUID(), revision: 2)
        let notes = (0..<17).map { index in
            var note = ContextNote(scope: .chat(scope.chatID), topic: "Frame \(index)",
                value: String(repeating: "paper ", count: 100) + "\(index)")
            note.version = 1
            note.eligible = true
            return note
        }
        let ids = Set(notes.map(\.id))
        let source = NoteSource(notes: notes, query: nil, cutoff: 2, excluded: [], selected: ids)
        let items = try source.items(in: scope, purpose: .reply, budget: 0)
        #expect(Set(items.map { $0.source.id }) == ids)
        #expect(items.allSatisfy { $0.required && !$0.localOnly })
        #expect(try source.items(in: scope, purpose: .lookup, budget: 4096).isEmpty)
        let missing = NoteSource(notes: Array(notes.dropLast()), query: nil, cutoff: 2, excluded: [], selected: ids)
        #expect(throws: StorageError.self) { try missing.items(in: scope, purpose: .reply, budget: 4096) }

        let input = ModelContext(applicationInstructions: "Host", currentMessage: .init(role: .user, text: "Draft."))
        let blocks = items.enumerated().map { index, item in
            ContextBlock(item.kind, citation: "R\(index + 1)", label: item.label, text: item.text)
        }
        var model = ModelProfile(name: "Synthetic", kind: .openAI, endpoint: "", model: "fixture", hasCredential: true)
        model.contextLength = 4096
        let budget = ContextBudget(model: model, purpose: .reply)
        #expect(throws: ModelExecutionError.inputLimit) { try budget.fit(input, blocks: blocks, scores: [:]) }
    }
}

extension CloudProjectionBoundaryTests {
    @Test(arguments: [true, false])
    func aWorkspacePickDoesNotGrantAmbientFacts(_ includeOther: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let route = try await switchToCloud(f)
        let (one, two) = try await f.service.store.update { state -> (UUID, UUID) in
            let first = ContextNote(scope: .project(f.project.id), topic: "Wisteria", value: "Wisteria VL38.")
            let second = ContextNote(scope: .project(f.project.id), topic: "Rain", value: "Rain NB62.")
            for var note in [first, second] {
                note.eligible = true
                try state.editMemory(.init(state.contextRevision ?? 0, .save(note)), device: f.owner)
            }
            return (first.id, second.id)
        }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let gateway = OperationGateway(registry: registry)
        let state = await f.service.store.snapshot()
        let draft = OptionsRequest(f.chat)
        let search = WorkspaceSearchRequest(workspace: try #require(state.workspaceID),
                                            draft: draft, query: "Wisteria", kind: .memory)
        let page = try await gateway.searchWorkspace(search, caller: .page(device: f.peer, draft: draft), in: state)
        let source = try #require(page.hits.first { $0.source.id == one }?.source)
        let sent = try await send("Compare with Rain.", from: f, to: route,
                                  approved: includeOther ? [two] : [], workspace: source)
        try #require(sent.count == 2)
        #expect(sent.allSatisfy { $0.components(separatedBy: "VL38").count == 2 })
        #expect(!sent[0].contains("NB62") && sent[1].contains("NB62") == includeOther)
        let finish = await f.service.store.snapshot()
        let task = try #require(finish.runs.first { $0.chatID == f.chat.id && $0.status == .completed }?.id)
        let trace = try #require(finish.context.traces[task])
        #expect(trace.sources.filter { $0.kind == .memory }.map { $0.location.id } == (includeOther ? [two] : []))
        #expect(trace.sources.contains { $0.kind == .reference && $0.location.workspaceSource == source })
    }
}
