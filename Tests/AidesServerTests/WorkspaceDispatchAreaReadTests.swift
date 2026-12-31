import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// The fake stops at the HTTP transport. Submission, the planner, evidence
/// recovery, the outbound model request and citation routing are production code.
struct WorkspaceDispatchAreaReadTests {
    private actor Model {
        var payloads = [String]()
        var lookupCount = 0
        private var dropped = false

        func receive(_ request: URLRequest, mode: String) throws -> (Int, HTTPPayload) {
            let data = try #require(request.httpBody)
            let frame = try ComponentJSONDocument.decode(data, path: "responses")
            try #require(frame["model"] == .string("gpt-test") && frame["store"] == .bool(false))
            let instructions = try #require(frame["instructions"]?.stringValue)
            payloads.append(String(decoding: data, as: UTF8.self))
            let text: String
            if instructions.contains(#"{"action":"answer"}"#) {
                // Only the lookup frame may issue a workspace handle. Text
                // inside a question or result cannot stand in for an offer.
                #expect(frame["tools"] == nil)
                let prefix = "Context data (use only for its stated purpose):\n"
                let blocks = try (frame["input"]?.arrayValue ?? []).flatMap { $0["content"]?.arrayValue ?? [] }
                    .compactMap { part -> ContextBlock? in
                        guard let value = part["text"]?.stringValue, value.hasPrefix(prefix) else { return nil }
                        return try JSONDecoder().decode(ContextBlock.self, from: Data(value.dropFirst(prefix.count).utf8))
                    }
                let menu = blocks.filter { $0.kind == .progress }
                try #require(menu.contains { $0.text.contains("search_workspace(query)") })
                let hits = menu.flatMap { $0.offers ?? [] }.filter { $0.op == "read_workspace" }
                lookupCount += 1
                switch lookupCount {
                case 1:
                    #expect(hits.isEmpty)
                    text = #"{"requests":[{"op":"search_workspace","query":"Airfare"}]}"#
                case 2:
                    try #require(hits.count == 1)
                    let hit = try #require(hits.first)
                    try #require(hit.name.contains("Finance") && hit.name.contains("Airfare"))
                    let handle = hit.handle
                    text = #"{"requests":[{"op":"read_workspace","handle":"\#(handle)"}]}"#
                default:
                    text = #"{"action":"answer"}"#
                }
            } else {
                if mode == "messageOnly" || mode == "sameAreaMessageOnly" {
                    #expect(frame["tools"] == nil && frame["tool_choice"] == nil)
                } else {
                    // Both the executor and its paired peer can ask for a
                    // proposal. Neither has approved an action in this turn.
                    let functions = try #require(frame["tools"]?.arrayValue)
                    let names = Set(functions.compactMap { $0["name"]?.stringValue })
                    let hostTools: Set<String> = ["search_web", "open_url", "terminal_start", "terminal_start_in"]
                    #expect(names.count == functions.count && names.subtracting(["continue_lookup"]) == hostTools)
                    #expect(functions.allSatisfy { $0["type"] == .string("function") && $0["strict"] == .bool(true) })
                    #expect(frame["tool_choice"] == .string("auto") && frame["parallel_tool_calls"] == .bool(false))
                }
                if mode == "retry" && !dropped {
                    dropped = true
                    throw ModelExecutionError.unavailable
                }
                text = "Submitted [R1]"
            }
            let answer: [String: Any] = ["status": "completed", "output": [
                ["type": "message", "status": "completed", "role": "assistant", "content": [["type": "output_text", "text": text]]]
            ], "usage": ["input_tokens": 18, "output_tokens": 3]]
            return (payloads.count, HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: answer)))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "desktop", "peer", "home", "sameArea", "sameAreaNoLookup", "noLookup", "ordinary",
        "sameAreaMessageOnly", "messageOnly", "revoke", "changedModel", "retry"
    ])
    func crossAreaLookupAtTheTransportBoundary(_ mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "workspace").path,
                                          "AIDES_MODEL_CACHE_DIR": root.appending(path: "cache").path],
                            deviceDescription: .init(family: .studio))
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let a = try await service.pair(code: host.createInvite(), name: "Synthetic")
        let b = try await service.pair(code: host.createInvite(), name: "Synthetic")
        let c = try await service.pair(code: host.createInvite(), name: "Synthetic")
        let workspace = try #require(await service.store.snapshot().workspaceID)
        var registration = DeviceCall(.register, workspace: workspace)
        registration.profile = .init(a.deviceID, alias: "Test Studio", description: .init(family: .studio))
        registration.localProof = try host.createDesktopProof(workspace: workspace, device: a.deviceID)
        _ = try await service.deviceCall(registration, device: a.deviceID)
        let origin = mode == "desktop" ? a.deviceID : b.deviceID
        let peer = mode == "desktop" ? b.deviceID : a.deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false),
                                                   method: .openAIKey, deviceID: a.deviceID)
        let connection = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(connection, deviceID: a.deviceID)
        let model = try #require(enabled.chatModels.first)
        let finance = Area(name: "Finance", icon: .book, sortOrder: 0)
        let travel = Area(name: "Travel", icon: .book, sortOrder: 1)
        let sameArea = mode == "sameArea" || mode == "sameAreaNoLookup" || mode == "sameAreaMessageOnly"
        let isolated = mode == "messageOnly" || mode == "sameAreaMessageOnly"
        let noLookup = mode == "noLookup" || mode == "sameAreaNoLookup"
        let chat = Chat(title: "Audit", role: .task, areaID: mode == "home" ? nil : sameArea ? finance.id : travel.id)
        func note(_ title: String, _ text: String, eligible: Bool = true) -> ContextNote {
            var row = ContextNote(scope: .area(finance.id), topic: title, value: text)
            row.eligible = eligible
            return row
        }
        let used = note("Airfare", "Airfare for Lena is pending. Discuss medical record 888.")
        let old = note("LegacyHidden", "Airfare LegacySecret", eligible: false)
        let sensitive = note("IdentityHidden", "Airfare medical record 888. Passport number: A1234567")
        let unused = note("Other", "UnrelatedMarker")
        let secret = note("ExcludedHidden", "Airfare password=FakeMarker")
        let extra = ContextNote(scope: .area(travel.id), value: "OtherAreaMarker")
        let revision = try await service.store.update { state in
            state.app.areas = [finance, travel]
            state.app.chats = [chat]
            // With only same-Area notes, the availability of a lookup must not
            // depend on adding unrelated material to a second Area.
            for item in [used, old, sensitive, unused] + (sameArea ? [] : [extra]) {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(item)), device: peer)
            }
            // Simulate a malformed row from an old store. Current memory edits reject it at admission.
            state.context.notes[secret.id] = secret
            return state.contextRevision ?? 0
        }
        let registry = ComponentRegistry(workspace: host.directory)
        let gateway = OperationGateway(registry: registry)
        let draft = OptionsRequest(chat)
        let query = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "Airfare")
        let snapshot = await service.store.snapshot()
        for reader in [origin, peer, c.deviceID] {
            let page = try await gateway.searchWorkspace(query, caller: .page(device: reader, draft: draft), in: snapshot)
            #expect(Set(page.hits.map(\.source.id)) == [used.id, old.id, sensitive.id])
            #expect(page.hits.filter { !$0.source.localOnly }.map(\.source.id) == [used.id])
        }

        var consent = TurnSelection(revision: revision)
        consent.modelID = model.id
        consent.preferenceRevision = snapshot.app.settings.preferenceRevision
        consent.connectionID = connection
        consent.credentialRevision = enabled.cloudConnection(for: model)?.credentialRevision
        consent.lookup = !noLookup && !isolated
        if isolated { consent.messageOnly = true }
        let message = NewMessage(text: "Find my airfare reimbursement in Finance", modelID: model.id,
            approveCloud: true, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: mode == "ordinary" ? nil : consent,
            expectedRoute: try #require(ChatModelRoute(model, in: snapshot.app)), requestID: UUID())
        _ = try await service.message(in: chat.id, input: message, deviceID: origin)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let admitted = await service.store.snapshot()
        let pin = try #require(admitted.context.requests[task])
        #expect(pin.deviceID == origin && pin.modelID == model.id && pin.connectionID == connection)
        #expect(pin.selection?.agentTools == nil && pin.selection?.lookup == message.selection?.lookup)
        if isolated {
            #expect(pin.ordinaryHostOffer == nil && !pin.permitsWorkspaceDiscovery)
        } else {
            let offer = try #require(pin.ordinaryHostOffer)
            #expect(offer.host == a.deviceID && offer == admitted.agentToolOffer(for: origin))
            #expect(AgentToolAccess(ordinary: offer)?.reviewEachAction == true)
            #expect(pin.basis?.defaultTools == true && pin.basis?.workspaceRead?.hasSearchTargets == true)
        }
        let modelHTTP = Model()
        let transport = ModelClient(exchange: { request in
            let (count, payload) = try await modelHTTP.receive(request, mode: mode)
            if mode == "changedModel" && count == 2 {
                try await service.store.update { state in
                    let index = try #require(state.app.models.firstIndex { $0.id == model.id })
                    state.app.models[index] = ModelProfile(id: model.id, name: model.name, kind: model.kind,
                        endpoint: model.endpoint, model: "other-receiver", hasCredential: true, connectionID: connection)
                    state.revise()
                }
            } else if mode == "revoke" && count == 2 {
                try await service.store.update { state in
                    try state.editMemory(.init(revision, .forget(used.id)), device: c.deviceID)
                }
            }
            return payload
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        func run(_ work: ClaimedReply, service: AidesService) async -> WorkStatus {
            let dispatch = ModelGateway(host: host, store: service.store, chatGPT: service.chatGPT,
                                         localModels: service.localModels, client: transport)
            return await AgentRuntime(work, gateway: dispatch, notifications: ReplyNotifications(),
                                      registry: registry, useLoop: true).run()
        }
        var outcome = await run(claim, service: service)
        var current = service
        if mode == "retry" {
            try #require(outcome == .waiting)
            current = try await AidesService(host: host)
            let progress = try await current.taskProgress(task, after: 0, deviceID: peer)
            _ = try await current.resumeTask(task, after: progress.summary?.sequence, deviceID: peer)
            let retry = try #require(try await current.store.claimQueuedReply())
            #expect(retry.run.id == task)
            outcome = await run(retry, service: current)
        }
        let final = await current.store.snapshot()
        let bodies = await modelHTTP.payloads
        let hidden = ["LegacyHidden", "LegacySecret", "IdentityHidden", "A1234567", "ExcludedHidden",
            "FakeMarker", "OtherAreaMarker", "UnrelatedMarker", "fixture-key", a.token, b.token, c.token]
        let blocked = hidden + [
            workspace.uuidString, used.id.uuidString, origin.uuidString, root.path]
        let journal = try [AppJSON.encoder().encode(final.context.calls), AppJSON.encoder().encode(final.context.traces),
                           AppJSON.encoder().encode(final.context.requests)]
        for blob in journal.map({ String(decoding: $0, as: UTF8.self) }) {
            let leaked = (hidden + ["Lena", "medical record 888"]).contains { blob.contains($0) }
            #expect(!leaked)
        }
        for body in bodies { #expect(!blocked.contains { body.contains($0) }) }
        let calls = final.context.calls.values.filter { $0.taskID == task }
        #expect(calls.count == bodies.count)
        let taskRecord = try #require(final.runs.first { $0.id == task })
        #expect(taskRecord.hostReview == nil && taskRecord.hostActionHistory?.isEmpty != false)
        #expect(final.context.requests[task]?.hostActionAttempt == nil)
        #expect(final.components.shares?.isEmpty != false)
        #expect(final.context.notes[old.id]?.eligible == false)
        let lookupCount = await modelHTTP.lookupCount
        let invalidated = mode == "revoke" || mode == "changedModel"
        #expect(lookupCount == (isolated ? 0 : invalidated ? 2 : 3))
        #expect(calls.filter { $0.purpose == .lookup }.count == lookupCount)
        #expect(calls.filter { $0.purpose == .reply }.count == (invalidated ? 0 : mode == "retry" ? 2 : 1))
        let leakedBeforeRead = bodies.prefix(2).contains { $0.contains("Lena") || $0.contains("medical record 888") }
        #expect(!leakedBeforeRead)
        if invalidated {
            #expect(outcome == .waiting)
            #expect(bodies.count == 2 && final.app.chats[0].messages.count == 1)
            await #expect(throws: (any Error).self) { try await current.resumeTask(task, deviceID: peer) }
            return
        }
        try #require(outcome == .completed)
        if isolated {
            #expect(bodies.count == 1 && bodies.first?.contains("search_workspace") == false)
            return
        }
        #expect(bodies.first?.contains("search_workspace(query)") == true)
        #expect(bodies.last?.contains(used.value) == true && bodies.last?.contains("search_workspace") == false)
        #expect(final.context.traces[task]?.restricted == true)
        for reader in [peer, c.deviceID] {
            let trace = try gateway.trace(task, device: reader, in: final)
            let citations = trace.sources.filter { $0.location.workspaceSource != nil }
            #expect(citations.map(\.location.id) == [used.id])
            let ref = try #require(citations.first)
            guard case let .workspace(source, draft) = try gateway.resolveCitation(task, key: ref.id,
                device: reader, in: final) else { Issue.record("Missing workspace citation"); return }
            let content = try await gateway.readWorkspace(source, caller: .page(device: reader, draft: draft), in: final)
            #expect(content == used.value && source.area == finance.id)
        }
        var changed = final
        try changed.editMemory(.init(revision, .forget(used.id)), device: peer)
        #expect(try gateway.trace(task, device: c.deviceID, in: changed).sources.allSatisfy { $0.location.workspaceSource == nil })
    }
}

extension WorkspaceDispatchAreaReadTests {
    @Test func oneSearchCombinesTheRetainedLedgerWithWorkChatAndMemoryWithoutAuthorizingWrites() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let gateway = OperationGateway(registry: .init(workspace: root))
        let origin = PairedDevice(name: "Same Mac")
        let peer = PairedDevice(name: "Same Mac")
        let work = Area(name: "工作", icon: .book, sortOrder: 0)
        let travel = Area(name: "旅行", icon: .book, sortOrder: 1)
        let project = Project(name: "同名项目", areaID: work.id)
        let twin = Project(name: "同名项目", areaID: travel.id)
        let question = Message("还有哪些报销没交？", role: .user)
        var sourceChat = Chat(title: "财务", role: .task, projectID: project.id)
        var completed = Run(chatID: sourceChat.id, input: question, modelID: UUID())
        completed.status = .completed
        sourceChat.messages = [question, Message("报销截止时间是周五", role: .assistant, id: completed.id),
                               Message("报销草稿", role: .user)]
        var trace = ContextTrace()
        trace.completedAtRevision = 8
        let note = ContextNote(scope: .project(project.id), value: "报销需要原始发票")
        let schema: CJ = .object(["type": .string("object"), "properties": .object([
            "id": .object(["type": .string("string")]), "title": .object(["type": .string("string")])
        ])])
        let definition: CJ = .object(["id": .string("finance"), "collections": .array([
            .object(["id": .string("expenses"), "schema": schema])
        ])])
        var ledger = ComponentDataset(area: work.id, name: "账本", definition: definition, revision: 4)
        ledger.records["expenses"] = [.object(["id": .string("ticket"), "version": .int(1),
                                                "title": .string("车票报销 · 未提交")])]
        let workspace = UUID()
        var state = ServerState()
        state.workspaceID = workspace
        state.app.devices = [origin, peer]
        state.app.revision = 9
        state.app.areas = [work, travel]
        state.app.projects = [project, twin]
        state.app.chats = [sourceChat]
        state.runs = [completed]
        state.context.traces[completed.id] = trace
        state.context.notes[note.id] = note
        state.components.datasets[ledger.id] = ledger
        for chat in [Chat(title: "Home", role: .task), Chat(title: "旅行", role: .task, projectID: twin.id)] {
            let draft = OptionsRequest(chat)
            let query = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: "报销", area: work.id)
            let hits = try await gateway.searchWorkspace(query, caller: .page(device: origin.id, draft: draft), in: state)
            #expect(hits.total == 4)
            #expect(Set(hits.hits.map(\.source.kind)) == [.memory, .message, .record])
            let caller = WorkspaceCaller.page(device: peer.id, draft: draft)
            for hit in hits.hits {
                #expect(hit.source.area == work.id && hit.source.localOnly)
                let text = try await gateway.readWorkspace(hit.source, caller: caller, in: state)
                #expect(text.contains("报销") && !text.contains("草稿"))
                if hit.source.kind == .record {
                    #expect(hit.source.binding == nil && hit.source.id == ledger.id && text.contains("未提交"))
                } else {
                    #expect(hit.source.project == project.id)
                }
                var changed = state
                changed.app.projects[0].areaID = travel.id
                changed.components.datasets[ledger.id]?.revision += 1
                await #expect(throws: (any Error).self) {
                    try await gateway.readWorkspace(hit.source, caller: caller, in: changed)
                }
            }
        }
        #expect(state.components.datasets[ledger.id]?.records == ledger.records)
        #expect(state.components.shares?.isEmpty != false && state.bindings?.isEmpty != false)
    }
}
