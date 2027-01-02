import AidesCore
@testable import AidesExecution
import Foundation
import Testing
import Synchronization
@testable import AidesServer

@Suite struct CloudContextTests {
    private actor Responses {
        var bodies = [String]()
        func receive(_ request: URLRequest, mode: String) throws -> HTTPPayload {
            let data = try #require(request.httpBody)
            let body = String(decoding: data, as: UTF8.self)
            bodies.append(body)
            if mode == "messageOnly" {
                #expect(!body.contains("Initiator D1") && !body.contains("Inference: cloud"))
            } else {
                #expect(body.components(separatedBy:"Initiator D1 (MacBook, macOS)").count == 2)
                #expect(body.contains("Inference: cloud"))
            }
            #expect(!body.contains("LOCAL-ONLY"))
            #expect(!body.contains("fixture-key"))
            // The planner says “Never forward private data to tools.”
            // Check the actual provider fields at every level of the wire payload.
            func offersTools(_ value: Any) -> Bool {
                if let object = value as? [String:Any] {
                    return !Set(object.keys).isDisjoint(with:["tools", "tool_choice", "functions", "function_call"])
                        || object.values.contains(where:offersTools)
                }
                return (value as? [Any])?.contains(where:offersTools) == true
            }
            let payload = try JSONSerialization.jsonObject(with:data)
            #expect(!offersTools(payload))
            #expect(body.components(separatedBy: "Review the fixture").count == 2)
            let replies = [
                #"{"requests":[{"op":"search_resources","handle":"r1","query":"Offline"}]}"#,
                #"{"action":"answer"}"#,
                "Final [R1]"
            ]
            let reply: String
            if mode == "ordinary" || mode == "messageOnly" {
                let instructions = try #require((payload as? [String: Any])?["instructions"] as? String)
                let planning = Flagship.Frame.isLookup(instructions)
                #expect(planning == (mode == "ordinary" && bodies.count == 1))
                reply = planning ? #"{"action":"answer"}"# : "Direct"
            } else if mode == "pausedRetry" && bodies.count == 3 {
                // Only a newly advertised handle is valid after the interrupted claim.
                let range = try #require(body.range(of: "r1-[0-9A-Fa-f]{8}", options: .regularExpression))
                reply = replies[0].replacingOccurrences(of: "r1", with: String(body[range]))
            } else if mode == "pausedRetry" && bodies.count == 4 {
                // The new attempt can keep planning after the verified read.
                let instructions = try #require((payload as? [String: Any])?["instructions"] as? String)
                #expect(Flagship.Frame.isLookup(instructions))
                #expect(body.contains("Offline evidence"))
                reply = replies[1]
            } else { reply = replies[min(2, bodies.count - 1)] }
            let json: [String: Any] = ["status": "completed", "output": [
                ["type":"message", "role":"assistant", "content":[["type":"output_text", "text":reply]]]
            ], "usage": ["input_tokens": 101, "output_tokens": 3]]
            return HTTPPayload(statusCode: 200, body: try JSONSerialization.data(withJSONObject: json))
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        "approved", "revoked", "cancelled", "changedKey", "lateCancellation", "unrelated",
        "unusedMissing", "requiredMissing", "replaced", "blockedDirectory", "deviceRevoked",
        "finalRevocation", "uncertainDelivery", "pausedRetry", "ordinary", "messageOnly", "uncertainFinal"
    ])
    func checksActualPayloadOnEachDispatch(_ mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id: "gpt-test", name: "Fixture")] })
        let device = try await service.pair(code: host.createInvite(), name: "Owner").deviceID
        let saved = try await service.saveCloudKey(.init(apiKey: "fixture-key", replace: false), method: .openAIKey, deviceID: device)
        let id = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(id, deviceID: device)
        let model = try #require(enabled.chatModels.first)
        let learning = Area(name: "Learning", icon: .book, sortOrder: 1)
        let area = Area(name: "Coding", icon: .book, sortOrder: 0)
        let chat = Chat(title: "Test", role: .task, areaID: area.id)
        let opened = Mutex<[UUID]>([])
        let registry = ComponentRegistry(workspace: host.directory, onDocumentRead: { id in
            opened.withLock { $0.append(id) }
        })
        let bytes = Data("Offline evidence".utf8)
        let doc = try await service.store.update { state -> LibraryDocument in
            state.app.areas = [area, learning]
            state.app.chats = [chat]
            try registry.install(LocalImport(at: ComponentTests.library), state: &state)
            var binding = ComponentBinding(area: area.id, component: try #require(state.installed?.keys.first), kind: .connector, entry: "documents")
            binding.eligible = true
            try state.bind(binding)
            let name = mode == "blockedDirectory" ? "sk-" + String(repeating: "x", count: 22) : "Standard.md"
            let doc = LibraryDocument(binding: binding.id, name: name, digest: LocalImport.digest(bytes), version: 1)
            try LocalImport.makeDirectory(registry.file(doc.id).deletingLastPathComponent())
            try bytes.write(to: registry.file(doc.id))
            state.documents = [doc]
            try state.editMemory(.init(0, .save(.init(scope: .area(area.id), type: .instruction, value: "LOCAL-ONLY"))), device: device)
            return doc
        }
        var consent = TurnSelection(revision: 1)
        consent.approved = [doc.id]
        if mode == "unusedMissing" {
            // Eligible and approved for discovery. Neither required nor read.
            let unused = Data("unused".utf8)
            let extra = LibraryDocument(binding: doc.binding, name: "Unrelated.md",
                                        digest: LocalImport.digest(unused), version: 1)
            try unused.write(to: registry.file(extra.id))
            try await service.store.update { state in
                state.documents?.append(extra)
            }
            consent.approved.append(extra.id)
        }
        if mode == "requiredMissing" { consent.documents = [doc.id] }
        consent.modelID = model.id
        consent.connectionID = id
        consent.credentialRevision = enabled.cloudConnection(for: model)?.credentialRevision
        consent.lookup = mode != "ordinary" && mode != "messageOnly"
        if mode == "messageOnly" {
            consent.approved = []
            consent.messageOnly = true
            consent.preferenceRevision = enabled.settings.preferenceRevision
        }
        let onlyRoute = mode == "messageOnly" ? ChatModelRoute(model, in: enabled) : nil
        let input = NewMessage(text: "Review the fixture", modelID: model.id, approveCloud: true, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, selection: consent,
            senderDescription:.init(family:.book), expectedRoute: onlyRoute)
        let queued = try await service.message(in: chat.id, input: input, deviceID: device)
        let work = try #require(queued.tasks.first)
        if mode == "unusedMissing" {
            let extraID = try #require(consent.approved.last)
            try FileManager.default.moveItem(at: registry.file(extraID), to: root.appending(path: "offline-copy"))
        }
        if mode == "requiredMissing" {
            try FileManager.default.moveItem(at: registry.file(doc.id), to: root.appending(path: "missing"))
        }
        let recorder = Responses()
        let paused = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        defer { paused.continuation.finish() }
        let client = ModelClient(exchange: { request in
            let payload = try await recorder.receive(request, mode: mode)
            switch mode {
            case "pausedRetry":
                if await recorder.bodies.count == 2 {
                    await withCheckedContinuation { paused.continuation.yield($0) }
                    throw ModelExecutionError.unavailable
                }
            case "deviceRevoked":
                _ = try await service.revoke(device)
            case "uncertainDelivery":
                throw ModelExecutionError.unavailable
            case "uncertainFinal":
                if await recorder.bodies.count == 3 { throw ModelExecutionError.unavailable }
            case "finalRevocation":
                if await recorder.bodies.count == 3 {
                    try await service.store.update { state in
                        state.documents = []
                        try state.editContext(1, device: device)
                    }
                }
            case "replaced":
                if await recorder.bodies.count == 2 {
                    try Data("Replacement".utf8).write(to: registry.file(doc.id))
                }
            case "unrelated":
                if await recorder.bodies.count == 1 {
                    try await service.store.update { state in
                        let note = ContextNote(scope: .area(learning.id), value: "Lecture notes")
                        try state.editMemory(.init(1, .save(note)), device: device)
                    }
                }
            case "revoked":
                try await service.store.update { state in
                    try state.editContext(1, device: device)
                    state.bindings?.removeAll()
                }
            case "lateCancellation":
                // The transport can complete after a second client has cancelled an in-flight final call.
                if await recorder.bodies.count == 3 {
                    _ = try await service.cancelTask(work.id)
                }
            case "cancelled": _ = try await service.cancelTask(work.id)
            case "changedKey":
                _ = try await service.saveCloudKey(.init(apiKey: "rotated-key", replace: true), method: .openAIKey, deviceID: device)
            default: break
            }
            return payload
        }, exchangeLines: { _, _ in throw ModelExecutionError.unavailable })
        let runner = JobRunner(host: host, store: service.store, chatGPT: service.chatGPT, localModels: service.localModels, client: client, registry: registry)
        let queue = Task { await runner.start() }
        if mode == "pausedRetry" {
            var iterator = paused.stream.makeAsyncIterator()
            guard let gate = await iterator.next() else { queue.cancel(); return }
            let inFlight = await service.store.snapshot()
            #expect(inFlight.context.requests[work.id]?.lookupCount == 2)
            #expect(inFlight.runs.first?.status == .running)
            gate.resume()
            while await service.store.snapshot().runs.first?.status == .running {
                try Task.checkCancellation()
                await runner.notifications.waitForTransition()
            }
            let waiting = await service.store.snapshot()
            #expect(waiting.runs.first?.status == .waiting)
            _ = try await service.resumeTask(work.id)
        }
        for _ in 0..<200 {
            if let status = await service.store.snapshot().runs.first?.status, status != .running && status != .queued { break }
            await runner.notifications.waitForTransition()
        }
        queue.cancel()
        await queue.value
        let final = await service.store.snapshot()
        let bodies = await recorder.bodies
        let calls = final.context.calls.values.filter { $0.taskID == work.id }
        #expect(calls.count == bodies.count)
        #expect(calls.allSatisfy { $0.dispatchedAt != nil })
        if mode == "pausedRetry" {
            #expect(Set(calls.map(\.attemptID)).count == 2)
            let ordered = calls.sorted { $0.reservedAt < $1.reservedAt }
            #expect(ordered.map(\.purpose) == [.lookup, .lookup, .lookup, .lookup, .reply])
            #expect(ordered.map { $0.receivedAt != nil } == [true, false, true, true, true])
            #expect(final.context.requests[work.id]?.lookupCount == 4)
            #expect(final.runs.first?.status == .completed && final.runs.count == 1)
            #expect(final.app.chats.first?.messages.map(\.text) == ["Review the fixture", "Final [R1]"])
            #expect(final.app.metrics.inputTokens == 404)
            #expect(final.context.traces[work.id]?.inputTokens == 303)
            #expect(bodies.last?.contains("Offline evidence") == true)
            return
        }
        if mode == "ordinary" || mode == "messageOnly" {
            let ordinary = mode == "ordinary"
            let purposes: [ContextPurpose] = ordinary ? [.lookup, .reply] : [.reply]
            #expect(calls.sorted { $0.reservedAt < $1.reservedAt }.map(\.purpose) == purposes)
            #expect(calls.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 101 })
            try #require(bodies.count == purposes.count)
            #expect(bodies[0].contains("Standard.md") == ordinary)
            #expect(bodies[0].contains("search_resources") == ordinary)
            let reply = try #require(bodies.last)
            #expect(!reply.contains("Standard.md") && !reply.contains("search_resources"))
            #expect(!bodies.contains { $0.contains("Offline evidence") })
            #expect(opened.withLock { $0.isEmpty })
            let trace = try #require(final.context.traces[work.id])
            #expect(trace.calls == purposes.count && !trace.sources.contains { $0.location.id == doc.id })
            #expect(final.app.chats[0].messages.map(\.text) == ["Review the fixture", "Direct"])
            let page = try await service.taskProgress(work.id, after: 0, deviceID: device)
            let phases: [TaskPhase] = ordinary ? [.queued, .started, .ready, .completed] : [.queued, .started, .completed]
            #expect(page.events.map(\.phase) == phases)
            return
        }
        if mode == "uncertainFinal" {
            let before = try await service.taskProgress(work.id, after: 0, deviceID: device)
            #expect(before.summary?.reason == .deliveryUnknown && before.summary?.status == .waiting)
            #expect(bodies.count == 3 && final.app.chats[0].messages.count == 1)
            #expect(calls.filter { $0.purpose == .reply && $0.receivedAt == nil }.count == 1)
            let reopened = try await AidesService(host: host)
            #expect(try await reopened.store.claimQueuedReply() == nil)
            let peer = try await reopened.pair(code: host.createInvite(), name: "Other Mac").deviceID
            let workspace = try #require(await reopened.store.snapshot().workspaceID)
            var registration = DeviceCall(.register, workspace: workspace)
            registration.profile = .init(peer, alias: "SECRET_ALIAS", description: .init(family: .mini))
            registration.localProof = try host.createDesktopProof(workspace: workspace, device: peer)
            _ = try await reopened.deviceCall(registration, device: peer)
            _ = try await reopened.resumeTask(work.id, after: before.summary?.sequence, deviceID: peer)
            let claim = try #require(try await reopened.store.claimQueuedReply())
            let gateway = ModelGateway(host: host, store: reopened.store, chatGPT: reopened.chatGPT,
                                       localModels: reopened.localModels, client: client)
            let attempt = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                       registry: registry, useLoop: false)
            #expect(await attempt.run() == .completed)
            let completed = await reopened.store.snapshot()
            #expect(completed.context.calls.count == 4)
            #expect(completed.consumedLookups(for: work.id) == 2)
            #expect(completed.app.metrics.requests == 3)
            #expect(completed.app.chats[0].messages.map(\.text) == ["Review the fixture", "Final [R1]"])
            let sent = await recorder.bodies
            #expect(sent.count == 4 && sent.last?.contains("Offline evidence") == true)
            #expect(sent.last?.contains("search_resources") == false)
            #expect(completed.context.requests[work.id]?.deviceTurn?.origin == device)
            #expect(sent.last?.contains("Initiator D1 (MacBook, macOS)") == true)
            #expect(sent.last?.contains("Workspace host D2") == false)
            let reopenedAgain = try await AidesService(host: host)
            #expect(try await reopenedAgain.store.claimQueuedReply() == nil)
            return
        }
        #expect(calls.allSatisfy { $0.attemptID == final.context.requests[work.id]?.attemptID })
        let reads = opened.withLock { $0 }
        #expect(reads.allSatisfy { $0 == doc.id })
        if ["approved", "unrelated", "unusedMissing"].contains(mode) {
            #expect(!reads.isEmpty)
            #expect(calls.filter { $0.purpose == .lookup }.count == 2)
            #expect(calls.filter { $0.purpose == .reply }.count == 1)
            #expect(calls.allSatisfy { $0.receivedAt != nil && $0.inputTokens == 101 })
            #expect(!bodies.contains { $0.contains("OTHER-AREA") || $0.contains("SIBLING-") })
            #expect(final.runs.first?.status == .completed)
            #expect(!bodies.contains { $0.contains("Lecture notes") })
            #expect(bodies.count == 3)
            #expect(bodies.first?.contains("Standard.md") == true)
            #expect(bodies.last?.contains("Offline evidence") == true)
            #expect(bodies.last?.contains("search_resources") == false)
            #expect(final.app.chats.first?.messages.map(\.text) == ["Review the fixture", "Final [R1]"])
            #expect(final.context.traces[work.id]?.inputTokens == 303)
            #expect(final.app.metrics.requests == 3)
            #expect(final.context.requests[work.id]?.lookupCount == 2)
            #expect(final.app.metrics.inputTokens == 303)
            #expect(final.app.metrics.outputTokens == 9)
        } else {
            let expected = ["lateCancellation": 3, "finalRevocation": 3, "requiredMissing": 0,
                            "blockedDirectory": 0, "replaced": 2][mode] ?? 1
            if expected <= 1 && mode != "requiredMissing" { #expect(reads.isEmpty) }
            if mode == "requiredMissing" { #expect(reads == [doc.id]) }
            if mode == "uncertainDelivery" {
                #expect(calls.first?.receivedAt == nil && final.app.metrics.requests == 0)
            }
            if ["revoked", "changedKey", "requiredMissing", "blockedDirectory", "replaced", "finalRevocation"].contains(mode) {
                await #expect(throws: (any Error).self) { try await service.resumeTask(work.id) }
                #expect(await service.store.snapshot().runs.first?.status == .waiting)
            }
            #expect(bodies.count == expected)
            #expect((final.context.requests[work.id]?.lookupCount ?? 0) == min(2, expected))
            #expect(final.runs.first?.status == (["lateCancellation", "cancelled", "deviceRevoked"].contains(mode) ? .cancelled : .waiting))
            if mode == "lateCancellation" {
                #expect(final.runs.first?.status == .cancelled)
                #expect(final.context.requests[work.id]?.lookupCount == 2)
                #expect(final.context.traces[work.id] == nil)
            }
            #expect(final.app.chats.first?.messages.count == 1)
            #expect(final.context.summaries[work.id] == nil)
        }
    }
}

extension CloudContextTests {
    @Test(.timeLimit(.minutes(1)))
    func pairedDevicesAlternateInOneCloudChat() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path], deviceDescription: .init(family: .studio))
        let service = try await AidesService(host: host, cloudCatalog: { _, _ in [.init(id:"gpt-test", name:"Fixture")] })
        let studio = try await service.pair(code:host.createInvite(), name:"SECRET_MacBook@private.example")
        let book = try await service.pair(code:host.createInvite(), name:"SECRET_Studio 192.0.2.1")
        let workspace = try #require(await service.store.snapshot().workspaceID)
        let chat = Chat(title:"Test",role:.task)
        let saved = try await service.saveCloudKey(.init(apiKey:"fixture-key",replace:false), method:.openAIKey,deviceID:studio.deviceID)
        let id = try #require(saved.cloudConnections?.first?.id)
        let enabled = try await service.enableCloudConnection(id,deviceID:studio.deviceID)
        let model = try #require(enabled.chatModels.first)
        try await service.store.update { $0.app.chats = [chat] }
        let proof = try host.createDesktopProof(workspace:workspace,device:studio.deviceID)
        for member in [studio,book] {
            var call = DeviceCall(.register,workspace:workspace)
            call.profile = .init(member.deviceID,alias:"SECRET_ALIAS",
                                 description:.init(family:member.deviceID == studio.deviceID ? .studio : .book))
            if member.deviceID == studio.deviceID { call.localProof = proof }
            _ = try await service.deviceCall(call,device:member.deviceID)
        }
        let bodies = Mutex<[String]>([])
        let client = ModelClient(exchange: { request in
            let data = try #require(request.httpBody)
            bodies.withLock { $0.append(String(decoding:data,as:UTF8.self)) }
            return HTTPPayload(statusCode:200,body:Data(#"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","content":[{"type":"output_text","text":"Fixture reply"}]}]}"#.utf8))
        }, exchangeLines: { _,_ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host:host,store:service.store,chatGPT:service.chatGPT,localModels:service.localModels,client:client)
        let registry = ComponentRegistry(workspace:host.directory)
        let question = "哈喽，我现在另外一台设备上和你聊天。你知道我现在是什么设备吗？"
        let messages = ["What is an Agent Loop?",question,question,"Hello","Hello","Which device am I using?"]
        let hidden = ["SECRET_", "private.example", "192.0.2.1", root.path, proof, studio.token, book.token,
                      studio.deviceID.uuidString,book.deviceID.uuidString,workspace.uuidString,"fixture-key","Tailscale"]
        for (i,text) in messages.enumerated() {
            let local = i.isMultiple(of:2)
            let sender = local ? studio.deviceID : book.deviceID
            let message = NewMessage(text:text,modelID:model.id,approveCloud:true,cloudPreferenceRevision:nil,
                                     computerObservation:nil,attachments:nil,toolkitResourceID:nil,toolkitMailAccountID:nil)
            _ = try await service.message(in:chat.id,input:message,deviceID:sender)
            let claim = try #require(try await service.store.claimQueuedReply())
            if i == 1 {
                let snapshot = await service.store.snapshot()
                let pin = try #require(snapshot.context.requests[claim.run.id])
                let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:snapshot)
                var session = try await TurnSession(pin,latest:fixedState(snapshot),work:claim.run,model:model,
                                                    registry:registry,base:base)
                let input = try session.plan(.reply,model:model).input
                let streaming = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable }, exchangeLines: { outbound,receive in
                    let data = try #require(outbound.httpBody)
                    let body = String(decoding:data,as:UTF8.self)
                    #expect(body.contains("Initiator D1 (MacBook, macOS)") && body.contains("Workspace host D2"))
                    #expect(!hidden.contains { body.contains($0) })
                    try await receive(Data(#"data: {"type":"response.output_text.delta","delta":"Test"}"#.utf8))
                    try await receive(Data(#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Test"}]}]}}"#.utf8))
                    return data.count
                })
                let request = ModelRequest(provider:.chatGPT,endpoint:URL(string:"https://api.openai.com/v1")!,
                                           model:"fixture",apiKey:"oauth-fixture",context:input)
                let output = try await streaming.generateStreaming(request) { text in #expect(text == "Test") }
                #expect(output.text == "Test")
            }
            let attempt = AgentRuntime(claim,gateway:gateway,notifications:ReplyNotifications(),registry:registry,useLoop:true)
            try #require(await attempt.run() == .completed)
            let state = await service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            #expect(pin.deviceID == sender && pin.deviceTurn?.origin == sender)
            #expect(pin.deviceTurn?.target == nil && pin.deviceTurn?.action == nil && pin.deviceTurn?.clarify == false)
            #expect(state.devices?.tickets.isEmpty == true)
            let sent = bodies.withLock { $0 }
            try #require(sent.count == i + 1)
            let body = sent[i]
            let wire = try ComponentJSONDocument.decode(Data(body.utf8), path: "request")
            // Both paired initiators reach the same host. Discovery and a
            // direct answer must leave no command, approval or execution.
            let functions = try #require(wire["tools"]?.arrayValue)
            #expect(functions.count == 4)
            #expect(Set(functions.compactMap { $0["name"]?.stringValue }) ==
                    ["search_web", "open_url", "terminal_start", "terminal_start_in"])
            let host = try #require(pin.ordinaryHostOffer)
            #expect(host.host == studio.deviceID && host.workspace == workspace && host.version == AgentToolOffer.currentVersion)
            #expect(state.runs.first { $0.id == claim.run.id }?.hostReview == nil)
            #expect(state.agentReceipts(claim.run.id).isEmpty)
            let calls = state.context.calls.values.filter { $0.taskID == claim.run.id }
            #expect(calls.map(\.purpose) == [.reply] && calls.first?.receivedAt != nil)
            #expect(body.components(separatedBy:"Initiator D1 (").count == 2)
            #expect(body.contains(local ? "Initiator D1 (Mac Studio, macOS)" : "Initiator D1 (MacBook, macOS)"))
            #expect(body.contains(local ? "Workspace host D1" : "Workspace host D2 (Mac Studio, macOS)"))
            #expect(body.contains("Inference: cloud") && !body.contains("Target:"))
            #expect(!hidden.contains { body.contains($0) })
            if i > 0 { #expect(body.contains("Fixture reply")) }
            if i == 1 { #expect(body.contains(question)) }
            if let trace = state.context.traces[claim.run.id] {
                let serialized = String(decoding:try JSONEncoder().encode(trace),as:UTF8.self)
                #expect(!hidden.contains { serialized.contains($0) })
            }
        }
        #expect(bodies.withLock { $0.count } == messages.count)
        let reopened = try await AidesService(host:host)
        let state = await reopened.store.snapshot()
        #expect(state.context.requests[state.runs[1].id]?.deviceTurn?.initiatorInfo?.family == .book)
        #expect(state.context.requests[state.runs[2].id]?.deviceTurn?.origin == studio.deviceID)
    }
}
