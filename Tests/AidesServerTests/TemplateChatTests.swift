#if DEBUG
import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// Use independently generated ZIPs. The template's component ID is deliberately irrelevant.
struct TemplateChatTests {
    private func archive(_ variable: String) throws -> LocalImport {
        let path = try #require(ProcessInfo.processInfo.environment[variable])
        return try ComponentArchive.unpack(Data(contentsOf: URL(fileURLWithPath: path)))
    }

    private func reply(_ f: OperationFixture, text: String, grant: UUID, read: String? = nil) async throws -> Message {
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let latest: @Sendable () async -> ServerState = { await service.store.snapshot() }
        var selection = TurnSelection(revision: await latest().contextRevision ?? 0)
        selection.modelID = f.model.id
        selection.lookup = true
        if read != nil { selection.approved = [grant] } else { selection.skill = grant }
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, selection: selection)
        _ = try await service.message(in: f.chat.id, input: input, deviceID: f.owner)
        let claim = try #require(try await service.store.claimQueuedReply())
        let initial = await latest()
        let request = try #require(initial.context.requests[claim.run.id])
        let context = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        var turn = try await TurnSession(request, latest: latest, work: claim.run, model: f.model, registry: registry,
            base: context, componentStore: service.store, componentHost: service.host)
        if let read {
            #expect(!turn.catalog.operations.contains { $0.id == "save" })
            let prompt = try turn.plan(.lookup, model: f.model).input.reviewableText()
            let op = try #require(turn.catalog.operations.first { $0.binding.id == grant && $0.id == read })
            let range = try #require(prompt.range(of: op.handle + "-[0-9A-Fa-f]{8}", options: .regularExpression))
            let args = read == "list" ? #"{"limit":20}"# : "{}"
            let command = #"{"requests":[{"op":"invoke_operation","handle":"\#(prompt[range])","input":\#(args)}]}"#
            let observation = try await turn.evaluate(command, latest: latest)
            #expect(observation.verified == 1)
        } else {
            #expect(turn.catalog.operations.isEmpty)
        }
        let plan = try turn.plan(.reply, model: f.model)
        if read == nil {
            #expect(plan.input.blocks.contains { $0.kind == .skill && $0.text.contains("Keep quoted text") })
        }
        let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: registry)
        let gateway = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
            localModels: service.localModels, client: ModelClient())
        let answer = try await gateway.invoke(policy)
        try await service.store.update { state in
            try state.completeReply(policy.claim, model: f.model, result: answer, trace: plan.trace)
        }
        let state = await latest()
        let message = try #require(state.app.chats.first?.messages.first { $0.id == claim.run.id })
        let legacy = try #require(state.chatState(for: f.peer).chats.first?.messages.first { $0.id == message.id })
        #expect(!legacy.text.isEmpty && legacy.text == message.text && legacy.presentation == nil)
        let current = ChatProjection.$enabled.withValue(true) { state.chatState(for: f.peer) }
        let projected = try #require(current.chats.first?.messages.first { $0.id == message.id })
        #expect(projected.presentation == message.presentation)
        return projected
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_SKILL_TEMPLATE_ZIP"] != nil))
    func starterOnlyLoadsTheSelectedSkill() async throws {
        let package = try archive("AIDES_SKILL_TEMPLATE_ZIP")
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let registry = ComponentRegistry(workspace: f.service.host.directory)
        let area = try #require(f.chat.areaID)
        let skill = try await f.service.store.update { state -> UUID in
            try registry.install(package, state: &state)
            let installed = try #require(state.installed?.values.first)
            try installed.requireClient(.object(["hostCapabilities": HostCapability.capabilities(for: "0.8.2")]))
            #expect(installed.manifest.entries.map { $0.0 } == [.skill])
            state.components.areaMembers = [area: [installed.storageKey]]
            let id = try #require(installed.manifest.skills?.first?.id)
            try state.saveBinding(.object(["installation": .string(installed.storageKey), "area": .id(area),
                "kind": .string("skill"), "entry": .string(id), "manual": .bool(true)]), registry: registry, device: f.owner)
            return try #require(state.bindings?.last?.id)
        }
        let answer = try await reply(f, text: "Tighten this sentence. In the month of May we sent 23 surveys.", grant: skill)
        #expect(answer.presentation?.blocks.contains { $0.kind == "component" } != true)
        let state = await f.service.store.snapshot()
        #expect(state.components.receipts.isEmpty && state.context.chatCards.isEmpty)
    }

    private static func book(_ status: String = "open", version: Int = 1) -> CJ {
        .object(["id": .string("A"), "title": .string("Synthetic atlas"), "status": .string(status), "version": .int(version)])
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_TEMPLATE_ZIP"] != nil),
          arguments: ["confirm", "deny", "no-save", "no-view", "revoke", "empty"])
    func readingList(_ scenario: String) async throws {
        let package = try archive("AIDES_CHAT_TEMPLATE_ZIP")
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let registry = ComponentRegistry(workspace: service.host.directory)
        let area = try #require(f.chat.areaID)
        let initial: [CJ] = scenario == "empty" ? [] : [Self.book()]
        let (binding, dataset, page) = try await service.store.update { state -> (UUID, UUID, UUID?) in
            try registry.install(package, state: &state)
            let installed = try #require(state.installed?.values.first)
            #expect(throws: StorageError.self) {
                try installed.requireClient(.object(["hostCapabilities": HostCapability.capabilities(for: "0.8.2")]))
            }
            try installed.requireClient(.object(["hostCapabilities": HostCapability.advertisement]))
            let key = CJ.string(installed.storageKey)
            state.components.areaMembers = [area: [installed.storageKey]]
            let result = try state.editDataset(.object(["action": .string("createDataset"), "installation": key,
                "area": .id(area), "entry": .string("books"), "name": .string("Synthetic shelf")]), in: registry)
            let dataset = try result.identifier("dataset")
            state.components.datasets[dataset]?.records["books"] = initial
            let allowed = scenario == "no-save" ? ["count", "list"] : ["count", "list", "save"]
            try state.saveBinding(.object(["installation": key, "area": .id(area), "entry": .string("books"),
                "kind": .string("connector"), "operations": .array(allowed.map(CJ.string)),
                "dataset": .id(dataset)]), registry: registry, device: f.owner)
            let connector = try #require(state.bindings?.last?.id)
            try state.saveBinding(.object(["installation": key, "area": .id(area), "entry": .string("count"),
                "kind": .string("widget"), "connector": .id(connector)]), registry: registry, device: f.owner)
            if scenario == "no-view" { return (connector, dataset, nil) }
            try state.saveBinding(.object(["installation": key, "area": .id(area), "entry": .string("reading"),
                "kind": .string("view"), "connector": .id(connector)]), registry: registry, device: f.owner)
            return (connector, dataset, try #require(state.bindings?.last?.id))
        }
        func fetch(_ operation: String, _ question: String) async throws -> ComponentChatCard {
            let answer = try await reply(f, text: question, grant: binding, read: operation)
            let ids = answer.presentation?.blocks.compactMap(\.componentChatID) ?? []
            let id = try #require(ids.first)
            #expect(ids.count == 1)
            let snapshot = await service.store.snapshot()
            let record = try snapshot.checkedChatCard(task: answer.id, id: id, device: f.peer)
            #expect(record.source.id == binding && record.source.position.hasPrefix("operation/" + operation + "/0/"))
            let card = record.card
            if let page, !card.rows.isEmpty {
                let destination = try snapshot.chatCardDestination(task: answer.id, id: id, device: f.peer, index: 0)
                #expect(destination["view"] == .id(page))
                #expect(destination["record"] == (operation == "list" ? .string("A") : nil))
            } else {
                #expect(throws: (any Error).self) {
                    try snapshot.chatCardDestination(task: answer.id, id: id, device: f.peer, index: 0)
                }
            }
            #expect(card.binding == binding && card.operation == operation && card.page == page)
            #expect(throws: (any Error).self) { try snapshot.chatCard(task: answer.id, id: id, device: UUID()) }
            return card
        }
        let key = UUID()
        func call(_ card: ComponentChatCard, _ phase: String, _ digest: CJ? = nil) async throws -> CJ {
            var body: [String:CJ] = ["phase": .string(phase), "index": .int(0), "requestID": .id(key)]
            body["reviewDigest"] = digest
            return try await service.chatCardAction(task: card.task, card: card.id, body: .object(body), device: f.peer)
        }
        let count = try await fetch("count", "我的书单里有几本书？")
        #expect(count.rows == [["total": .int(initial.count)]] && count.action == nil)
        await #expect(throws: (any Error).self) { try await call(count, "review") }
        let list = try await fetch("list", "Show my reading list with reading status.")
        #expect(list.rows == initial.map { _ in ["items.title": .string("Synthetic atlas"), "items.status": .string("open")] })
        let writable = !["no-save", "no-view", "empty"].contains(scenario)
        #expect(list.action == (writable ? "edit" : nil))
        if writable {
            let review = try await call(list, "review")
            let digest = try #require(review["reviewDigest"])
            #expect(review["status"] == .string("waiting") && review["review"]?["operation"] == .string("save"))
            let pending = await service.store.snapshot()
            #expect(pending.components.datasets[dataset]?.records["books"] == initial)
            let receipt = try #require(pending.components.receipts[key])
            #expect(receipt["source"] == .string("view") && receipt["device"] == .id(f.peer))
            #expect(receipt["payload"]?["input"]?["records"] == .array([Self.book("done")]))
            if scenario == "revoke" {
                try await service.store.update { state in
                    state.bindings?.removeAll { $0.id == page }
                    state.revise()
                }
                await #expect(throws: (any Error).self) { try await call(list, "confirm", digest) }
            } else {
                let outcome = try await call(list, scenario, digest)
                #expect(outcome["status"] == .string(scenario == "confirm" ? "ok" : "denied"))
                #expect(try await call(list, "confirm", digest) == outcome)
                #expect(try await call(list, "receipt") == outcome)
            }
        } else {
            await #expect(throws: (any Error).self) { try await call(list, "review") }
            #expect(await service.store.snapshot().components.receipts[key] == nil)
        }
        let reopened = try await AidesService(host: service.host)
        let final = await reopened.store.snapshot()
        let data = try #require(final.components.datasets[dataset])
        #expect(data.records["books"] == (scenario == "confirm" ? [Self.book("done", version: 2)] : initial))
        #expect(data.revision == (scenario == "confirm" ? 1 : 0))
        if scenario == "confirm" { #expect(final.components.receipts[key]?["resultDigest"] != nil) }
        if scenario == "confirm" || scenario == "revoke" {
            #expect(throws: (any Error).self) { try final.chatCard(task: list.task, id: list.id, device: f.peer) }
        } else {
            // Compare every wire field at the same ISO 8601 timestamp precision as the persisted card.
            let expected = try AppJSON.decoder().decode(ComponentChatCard.self, from: AppJSON.encoder().encode(list))
            #expect(try final.chatCard(task: list.task, id: list.id, device: f.peer) == expected)
        }
    }
}
#endif
