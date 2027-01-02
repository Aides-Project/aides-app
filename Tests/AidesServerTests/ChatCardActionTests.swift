import AidesCore
@testable import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ChatCardActionTests {
    private static func row(_ id: String, title: String = "Same title", status: String = "open",
                            version: Int = 1) -> CJ {
        .object(["id": .string(id), "version": .int(version), "title": .string(title),
                 "priority": .string(id == "A" ? "low" : "high"), "status": .string(status),
                 "due": .string(id == "A" ? "2026-01-01" : "2026-01-02")])
    }

    @Test func actionMustPreserveEveryBoundField() throws {
        let data = Data(#"""
        {"layout":[{"type":"table","source":"rows","children":[
            {"type":"input","id":"label","initialField":"title","required":true},
            {"type":"date","id":"when","initialField":"due"},
            {"type":"picker","id":"kind","options":["low","high"],"initialField":"priority"},
            {"type":"segmented","id":"state","options":["open","done"],"initialField":"status"},
            {"type":"button","action":"finish"}]}],
         "actions":[{"id":"finish","input":{"revision":"$data.rows.revision","records":[
            {"id":"$row.id","version":"$row.version","title":"$state.label","due":"$state.when",
             "priority":"$state.kind","status":"$state.state"}]}}]}
        """#.utf8)
        let view = try JSONDecoder().decode(CJ.self, from: data)
        let action = try #require(view["actions"]?.list.first)
        let shown: [String:CJ] = ["items.title": .string("Same title"), "items.due": .string("2026-01-02"),
                                 "items.priority": .string("high"), "items.status": .string("open")]
        let value = try ChatCardEdit.completedRow(Self.row("B"), displayed: shown, view: view, source: "rows", editor: action)
        #expect(value == Self.row("B", status: "done"))
        for row in [Self.row("A"), Self.row("B", title: "Changed"), Self.row("B", status: "done")] {
            #expect(throws: (any Error).self) {
                try ChatCardEdit.completedRow(row, displayed: shown, view: view, source: "rows", editor: action)
            }
        }
        for edit in [("$row.version", "1"), ("$state.label", "$state.kind"), ("$data.rows", "$data.another"),
                     ("open", "cancel"), ("initialField", "other")] {
            let bad = String(decoding: data, as: UTF8.self).replacingOccurrences(of: edit.0, with: edit.1)
            let copy = try JSONDecoder().decode(CJ.self, from: Data(bad.utf8))
            let changed = try #require(copy["actions"]?.list.first)
            #expect(throws: (any Error).self) {
                try ChatCardEdit.completedRow(Self.row("B"), displayed: shown, view: copy, source: "rows", editor: changed)
            }
        }
    }

    #if DEBUG
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_TASKS_ZIP"] != nil),
          arguments: ["confirm", "deny", "rename", "complete", "disable", "revoke", "peer", "wire",
                      "migrateLegacyPause", "removeSource", "leaveAndRejoin", "uninstall"])
    func installedTaskRow(_ scenario: String) async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_TASKS_ZIP"])
        let archive = try Data(contentsOf: URL(fileURLWithPath: path))
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let area = try #require(f.chat.areaID)
        // The Tasks archive includes service connectors even when only the
        // workspace dataset is used. Negotiate the whole archive at install.
        let installer = OperationGateway(registry: ComponentRegistry(workspace: registry.workspace, testImports: true))
        let revision = await service.store.snapshot().contextRevision ?? 0
        let result = try await installer.manage(.object([
            "action": .string("install"), "revision": .int(revision),
            "zip": .string(archive.base64EncodedString()), "hostCapabilities": HostCapability.advertisement
        ]), device: f.owner, service: service)
        let installation = try result.identifier("installation")
        // Deliberately duplicate Area, connector, dataset and row names. No
        // navigation or gesture may fall back to the other grant by label.
        let other = Area(name: "Coding", icon: .hammer, sortOrder: 1)
        let (binding, dataset, page) = try await service.store.update { state -> (UUID, UUID, UUID) in
            let installed = try #require(state.installed?[installation.uuidString])
            #expect(installed.source == LocalImport.digest(archive))
            let key = CJ.string(installed.storageKey)
            state.app.areas.append(other)
            state.components.areaMembers = [area: [installed.storageKey], other.id: [installed.storageKey]]
            state.contextRevision = state.contextRevision ?? 0
            func bind(_ area: UUID, in state: inout ServerState) throws -> (UUID, UUID, UUID) {
                let created = try state.editDataset(.object(["action": .string("createDataset"), "installation": key,
                    "area": .id(area), "entry": .string("tasks"), "name": .string("Plans")]), in: registry)
                let id = try created.identifier("dataset")
                state.components.datasets[id]?.records["tasks"] = [Self.row("A"), Self.row("B")]
                try state.saveBinding(.object(["installation": key, "area": .id(area), "entry": .string("tasks"),
                    "kind": .string("connector"), "operations": .array([.string("list"), .string("save")]),
                    "dataset": .id(id)]), registry: registry, device: f.owner)
                let connector = try #require(state.bindings?.last?.id)
                try state.saveBinding(.object(["installation": key, "area": .id(area), "entry": .string("tasks"),
                    "kind": .string("view"), "connector": .id(connector)]), registry: registry, device: f.owner)
                return (connector, id, try #require(state.bindings?.last?.id))
            }
            let selected = try bind(area, in: &state)
            _ = try bind(other.id, in: &state)
            return selected
        }
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var choice = TurnSelection(revision: await latest().contextRevision ?? 0)
        choice.lookup = true
        choice.modelID = f.model.id
        choice.approved = [binding]
        let input = NewMessage(text: "Read the tasks list.", modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: choice)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let task = claim.run.id
        let initial = await latest()
        let request = try #require(initial.context.requests[task])
        let context = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(request, latest: latest, work: claim.run, model: f.model, registry: registry,
            base: context, componentStore: service.store, componentHost: service.host)
        let prompt = try turn.plan(.lookup, model: f.model).input.reviewableText()
        let op = try #require(turn.catalog.operations.first { $0.binding.id == binding && $0.id == "list" })
        let range = try #require(prompt.range(of: op.handle + "-[0-9A-Fa-f]{8}", options: .regularExpression))
        let command = #"{"requests":[{"op":"invoke_operation","handle":"\#(prompt[range])","input":{"sort":"due"}}]}"#
        let observation = try await turn.evaluate(command, latest: latest)
        #expect(observation.verified == 1)
        let plan = try turn.plan(.reply, model: f.model)
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: ModelClient())
        let answer = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: f.model, result: answer, trace: plan.trace)
        }
        let state = await latest()
        let original = try #require(state.app.chats.first?.messages.first { $0.id == task })
        let block = try #require(original.presentation?.blocks.first { $0.kind == "component" })
        let id = try #require(block.componentChatID)
        let card = try state.chatCard(task: task, id: id, device: f.peer)
        #expect(card.rows.count == 2 && card.action == "edit" && card.page == page)
        let sibling = try #require(state.components.datasets.values.first { $0.area == other.id })
        #expect(card.binding == binding)
        let destination = try state.chatCardDestination(task: task, id: id, device: f.peer, index: 1)
        #expect(destination["view"] == .id(page))
        #expect(destination["record"] == .string("B") && destination["recordVersion"] == .int(1))
        #expect(!turn.catalog.operations.contains { $0.binding.area == other.id })
        if scenario == "wire" {
            try await exerciseEndpoint(service: service, task: task, card: id)
            let current = await latest()
            #expect(current.components.datasets[dataset]?.records["tasks"] ==
                    [Self.row("A"), Self.row("B", status: "done", version: 2)])
            return
        }
        let key = UUID()
        func call(_ phase: String, _ digest: CJ? = nil, index: Int = 1, number: UUID? = nil,
                  device: UUID? = nil) async throws -> CJ {
            var body: [String:CJ] = ["phase": .string(phase), "index": .int(index), "requestID": .id(number ?? key)]
            body["reviewDigest"] = digest
            return try await service.chatCardAction(task: task, card: id, body: .object(body), device: device ?? f.peer)
        }
        await #expect(throws: (any Error).self) { try await call("confirm", .string("forged")) }
        await #expect(throws: (any Error).self) { try await call("review", index: -1) }
        await #expect(throws: (any Error).self) { try await call("review", device: UUID()) }
        let review = try await call("review")
        let digest = try #require(review["reviewDigest"])
        #expect(review["status"] == .string("waiting"))
        #expect(review["review"]?["operation"] == .string("save"))
        #expect(try await call("review") == review)
        await #expect(throws: (any Error).self) { try await call("review", number: UUID()) }
        await #expect(throws: (any Error).self) { try await call("confirm", .string("forged")) }
        await #expect(throws: (any Error).self) { try await call("confirm", digest, index: 0) }
        let pending = await latest()
        let payload = try #require(pending.components.receipts[key]?["payload"])
        #expect(payload["input"]?["records"] == .array([Self.row("B", status: "done")]))
        await #expect(throws: (any Error).self) { try await service.invokePage(payload, device: f.peer) }
        #expect(pending.components.datasets[dataset]?.revision == 0)
        #expect(payload["project"] == .id(f.project.id))
        #expect(try pending.componentPending(area:area,device:f.owner)["items"]?.list.isEmpty == true)
        let warnings = try pending.componentPending(area:area,device:f.owner,project:f.project.id)
        #expect(warnings["items"]?.list.first?["binding"] == .id(page))
        #expect(warnings["items"]?.list.first?["id"] == nil)
        let completed = Self.row("B", status: "done", version: 2)
        switch scenario {
        case "migrateLegacyPause", "removeSource", "leaveAndRejoin", "uninstall":
            let gateway = OperationGateway(registry: registry)
            let workspace = try #require(state.workspaceID)
            func change(_ action: String, _ fields: [String: CJ]) async throws {
                var request = fields
                request["action"] = .string(action)
                request["revision"] = .int(await latest().contextRevision ?? 0)
                _ = try await gateway.manage(.object(request), device: f.owner, service: service)
            }
            switch scenario {
            case "migrateLegacyPause":
                try await service.store.update { current in
                    current.components.pausedAreas = [area]
                    try current.migratePausedComponents(registry: registry)
                    current.contextRevision = (current.contextRevision ?? 0) + 1
                    current.revise()
                }
                let snapshot = await latest()
                #expect(throws: (any Error).self) { try snapshot.activeBinding(binding) }
                #expect(snapshot.bindings?.contains { $0.area == other.id && $0.enabled } == true)
                #expect(throws: (any Error).self) { try snapshot.chatCard(task: task, id: id, device: f.peer) }
            case "leaveAndRejoin":
                let generation = try #require(state.installed?[card.installation.uuidString]?.generation)
                for action in ["leave", "join"] {
                    try await change(action, ["area": .id(area), "workspaceID": .id(workspace),
                                              "installation": .id(card.installation), "generation": .id(generation)])
                }
            case "removeSource":
                try await change("remove", ["binding": .id(binding)])
            default:
                try await change("uninstall", ["installation": .id(card.installation)])
            }
            // Late decisions may return a denial or fail closed. Neither
            // permits a write, substitution or a new review on this card.
            let late = try? await call("confirm", digest)
            #expect(late == nil || late?["status"] == .string("denied"))
            await #expect(throws: (any Error).self) { try await call("review", number: UUID()) }
            let reopened = try await AidesService(host: service.host)
            let restored = await reopened.store.snapshot()
            #expect(throws: (any Error).self) { try restored.chatCard(task: task, id: id, device: f.peer) }
            #expect(throws: (any Error).self) {
                try restored.chatCardDestination(task: task, id: id, device: f.peer, index: 1)
            }
            let history = try #require(restored.app.chats.first?.messages.first { $0.id == task })
            let projected = restored.projectChatCards(history, device: f.peer)
            #expect(projected.presentation?.blocks.contains { $0.kind == "component" } != true)
            #expect(restored.components.receipts[key]?["status"] == .string("denied"))
            #expect(restored.components.receipts[key]?["payload"] == nil)
            for collection in [dataset, sibling.id] {
                #expect(restored.components.datasets[collection]?.records["tasks"] == [Self.row("A"), Self.row("B")])
            }
        case "confirm":
            let result = try await call("confirm", digest)
            #expect(result["status"] == .string("ok"))
            #expect(result["timestamp"]?.intValue != nil)
            #expect(try await call("confirm", digest) == result)
            #expect(try await call("receipt") == result)
            let reopened = try await AidesService(host: service.host)
            let replay = try await reopened.chatCardAction(task: task, card: id, body: .object([
                "phase": .string("receipt"), "requestID": .id(key), "index": .int(1)]), device: f.peer)
            #expect(replay == result)
        case "peer":
            let other = try pending.reviewPage(key, payload: payload, device: f.owner)
            let proof = try #require(other["reviewDigest"])
            #expect(proof != digest)
            _ = try await service.invokePage(.object(["action": .string("approve"), "approval": .id(key),
                "allow": .bool(true), "reviewDigest": proof, "binding": .id(page), "area": .id(area),
                "project": .id(f.project.id),
                "version": try #require(payload["version"]), "presentationVersion": .int(4),
                "hostCapabilities": HostCapability.advertisement]), device: f.owner)
            #expect(try await call("receipt")["status"] == .string("ok"))
        case "deny":
            #expect(try await call("deny", digest)["status"] == .string("denied"))
            #expect(try await call("confirm", digest)["status"] == .string("denied"))
        default:
            try await service.store.update { current in
                switch scenario {
                case "disable": current.bindings?.removeAll { $0.id == page }
                case "revoke": current.app.devices.removeAll { $0.id == f.peer }
                default:
                    let value = scenario == "rename" ? Self.row("B", title: "New title", version: 2) : completed
                    current.components.datasets[dataset]?.records["tasks"] = [Self.row("A"), value]
                    current.components.datasets[dataset]?.revision += 1
                }
                current.revise()
            }
            await #expect(throws: (any Error).self) { try await call("confirm", digest) }
        }
        let final = await latest()
        let didWrite = scenario == "confirm" || scenario == "peer"
        let expected = scenario == "rename" ? Self.row("B", title: "New title", version: 2) :
            (didWrite || scenario == "complete" ? completed : Self.row("B"))
        #expect(final.components.datasets[sibling.id]?.records["tasks"] == [Self.row("A"), Self.row("B")])
        #expect(final.components.datasets[sibling.id]?.revision == 0)
        #expect(final.components.datasets[dataset]?.records["tasks"] == [Self.row("A"), expected])
        #expect(final.components.datasets[dataset]?.revision == (expected == Self.row("B") ? 0 : 1))
        #expect(final.components.receipts[key]?["source"] == .string("view"))
        #expect(final.components.receipts[key]?["device"] == .id(f.peer))
        if didWrite {
            #expect(final.components.receipts[key]?["payload"] == nil)
            #expect(final.components.receipts[key]?["resultDigest"] != nil)
            #expect(throws: (any Error).self) { try final.chatCard(task: task, id: id, device: f.peer) }
        }
    }

    /// Use the actual paired HTTP responder and negotiated display header.
    /// Run with two devices racing for review of one row.
    private func exerciseEndpoint(service: AidesService, task: UUID, card: UUID) async throws {
        let left = try await service.pair(code: service.host.createInvite(), name: "Left")
        let right = try await service.pair(code: service.host.createInvite(), name: "Right")
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            @Sendable func send(_ raw: String, token: String, negotiated: Bool = true) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: token)
                if negotiated { headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version) }
                let path = "/api/v1/chat/" + task.uuidString + "/cards/" + card.uuidString + "/action"
                let request = Request(application: app, method: .POST, url: URI(string: path), headers: headers,
                                      collectedBody: ByteBuffer(string: raw), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            let a = UUID().uuidString, b = UUID().uuidString
            let review = #"{"phase":"review","index":1,"requestID":"\#(a)"}"#
            let duplicate = #"{"index":0,"phase":"review","index":1,"requestID":"\#(a)"}"#
            let forged = #"{"id":"B","phase":"review","index":1,"requestID":"\#(a)"}"#
            #expect(try await send(review, token: left.token, negotiated: false).status == .badRequest)
            #expect(try await send(duplicate, token: left.token).status == .badRequest)
            let fractional = review.replacingOccurrences(of: "index\":1", with: "index\":1.00000000000000000001")
            #expect(try await send(fractional, token: left.token).status == .badRequest)
            #expect(try await send(forged, token: left.token).status == .conflict)
            #expect(try await send(review, token: "not-a-session").status == .unauthorized)
            async let first = send(review, token: left.token)
            async let second = send(review.replacingOccurrences(of: a, with: b), token: right.token)
            let responses = try await [first, second]
            let winner = try #require(responses.firstIndex { $0.status == .ok })
            #expect(responses[1 - winner].status == .conflict)
            #expect(responses[winner].headers.first(name: .cacheControl) == "no-store")
            let key = winner == 0 ? a : b
            let token = winner == 0 ? left.token : right.token
            let other = winner == 0 ? right.token : left.token
            let details = try JSONDecoder().decode(CJ.self, from: #require(responses[winner].body.data))
            let digest = try details.field("reviewDigest")
            let confirm = #"{"phase":"confirm","index":1,"requestID":"\#(key)","reviewDigest":"\#(digest)"}"#
            #expect(try await send(confirm, token: other).status == .conflict)
            let answer = try await send(confirm, token: token)
            #expect(answer.status == .ok)
            let result = try JSONDecoder().decode(CJ.self, from: #require(answer.body.data))
            #expect(result["status"] == .string("ok"))
            let query = #"{"phase":"receipt","index":1,"requestID":"\#(key)"}"#
            let receipt = try await send(query, token: token)
            #expect(try JSONDecoder().decode(CJ.self, from: #require(receipt.body.data)) == result)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
    #endif
}
