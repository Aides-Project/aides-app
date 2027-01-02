import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RecordBindingTests {
    // Independent installations intentionally reuse the operation, collection,
    // record ids and titles. Only the receipt and note distinguish the source.
    func prepare(_ f: OperationFixture, _ question: String, only: String? = nil, lookup: Bool = true,
                 paged: Bool = true, equalHues: Bool = false, ordinary: Bool = false,
                 readerFields: [String]? = nil, extraRows: Int = 0, extraColumns: Int = 0, invoices: Bool = false,
                 longNote: String? = nil) async throws
        -> (TurnSession, ClaimedReply) {
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let area = try #require(f.chat.areaID)
        let selected = try await store.update { state in
            var ids = [UUID]()
            for label in ["Harbor", "Studio"] {
                let manifest = """
                {"id":"\(label.lowercased())","name":"\(label) Index","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
                 "connectors":[{"id":"desk","name":"\(label) Index","entry":"connector/desk.json"}]}
                """
                let pagination = paged ? #""offset":{"type":"integer"},"limit":{"type":"integer"},"# : ""
                let required = paged ? #""limit""# : ""
                let columns = (0..<extraColumns).map { #""attribute\#($0)":{"type":"string"},"# }.joined()
                let invoiceColumns = invoices ?
                    #""invoice":{"type":"string"},"merchant":{"type":"string"},"issued":{"type":"string"},"# : ""
                let filter = readerFields == nil ? #"{"type":"object"}"# :
                    #"{"type":"object","properties":{"title":{"type":"string"},"note":{"type":"string"}}}"#
                let connector = """
                {"datasets":[{"id":"badges","version":1,"collections":[{"id":"cards","schema":{"type":"object",
                 "properties":{\(invoiceColumns)\(columns)"title":{"type":"string"},"note":{"type":"string"},"hue":{"type":"string"}}}}]}],
                 "operations":[{"id":"browse","name":"Browse","description":"List cards",
                 "input":{"type":"object","properties":{\(pagination)"filter":\(filter),
                 "fields":{"type":"array","items":{"type":"string"}},"where":{"type":"array","items":{"type":"object"}},"ids":{"type":"array","items":{"type":"string"}}},
                 "required":[\(required)]},"output":{"type":"object"},"availability":["agent"],"effects":["read"],
                 "execution":{"adapter":"storage","collection":"cards","action":"list"}}]}
                """
                let files = ["component.json": Data(manifest.utf8), "connector/desk.json": Data(connector.utf8)]
                try chat.registry.install(LocalImport(source: "fixture", files: files), state: &state)
                let pack = try #require(state.installed?.values.first { $0.manifest.id == label.lowercased() })
                state.components.areaMembers?[area, default: []].append(pack.storageKey)
                let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
                let definition = try #require(pack.definition(binding))
                let schema = try #require(definition["datasets"]?.list.first)
                var data = ComponentDataset(area: area, name: "Badges", definition: schema, manager: pack.installation)
                data.records["cards"] = [
                    .object(["id": .string("Q17"), "title": .string("East"), "note": .string(longNote ?? (label + "-old")), "hue": .string("red")]),
                    .object(["id": .string("Q74"), "title": .string("North"), "note": .string(label + "-new"), "hue": .string(equalHues ? "red" : "green")])
                ]
                if invoices {
                    data.records["cards"] = [
                        .object(["id": .string("Q17"), "invoice": .string("W-73"), "title": .string("Unrelated"),
                                 "merchant": .string("Barley"), "issued": .string("2025-01-10"), "note": .string("must-not-be-sent")]),
                        .object(["id": .string("Q74"), "invoice": .string("F-62"), "title": .string("Paid"),
                                 "merchant": .string("Field"), "issued": .string("2025-01-11"), "note": .string(label + "-new")])
                    ]
                }
                for index in 0..<extraRows {
                    data.records["cards", default: []].append(.object([
                        "id": .string("Private\(index)"), "title": .string("Row \(index + 3) " + String(repeating: "湖", count: 16)),
                        "note": .string("\(label)-\(index + 3)"), "hue": .string("blue")
                    ]))
                }
                state.components.datasets[data.id] = data
                try state.bind(binding)
                var settings: [String:CJ] = ["operations": .array([.string("browse")])]
                if let readerFields {
                    let slot = CJ.object(["dataset": .id(data.id), "permissions": .array([.string("read")]),
                                          "fields": .object(["cards": .array(readerFields.map(CJ.string))])])
                    settings["slots"] = .object(["badges": slot])
                } else {
                    settings["dataset"] = .id(data.id)
                }
                state.components.settings[binding.id] = .object(settings)
                if only == nil || only == label { ids.append(binding.id) }
            }
            state.revise()
            return ids
        }
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var pick = TurnSelection(revision: (await live()).contextRevision ?? 0)
        pick.modelID = f.model.id
        pick.lookup = lookup
        pick.approved = selected
        let claim: ClaimedReply
        if ordinary {
            let input = NewMessage(text: question, modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, selection: nil, expectedRoute: ChatModelRoute(f.model, in: (await live()).app),
                requestID: UUID())
            _ = try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            claim = try #require(try await store.claimQueuedReply())
        } else { claim = try await chat.submit(question, selection: pick) }
        let initial = await live()
        let pin = try #require(initial.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        let turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        return (turn, claim)
    }

    func read(_ handle: String, _ input: String, column: String? = nil) -> String {
        let projection = column.map { #","column":"\#($0)""# } ?? ""
        return #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":\#(input)\#(projection)}]}"#
    }

    @Test(arguments: ["Harbor", "Studio"], [
        #"{"limit":2,"filter":{"title":"North"}}"#,
        #"{"limit":1,"ids":["Q74"]}"#,
        #"{"limit":1,"where":[{"field":"title","op":"eq","value":"North"}]}"#
    ])
    func filterFollowsOneSourceThroughRecovery(_ owner: String, _ input: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Compare the records.")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let offers = turn.offers.filter { $0.op == "read_operation" }
        try #require(offers.count == 2)
        let target = try #require(turn.catalog.operations.first { $0.component == owner + " Index" })
        let handle = try #require(offers.first { $0.handle.hasPrefix(target.handle + "-") }?.handle)
        _ = try await turn.evaluate(read(handle,input,column:"note"), latest:live)
        let checkpoint = try turn.evidence()
        let encoded = String(decoding:try AppJSON.encoder().encode(checkpoint),as:UTF8.self)
        #expect(!encoded.contains("Q74") && !encoded.contains("North") && !encoded.contains(owner + "-new"))
        var restored = seed
        try await restored.restore(checkpoint, latest:live)
        for var state in [turn,restored] {
            let plan = try state.plan(.reply, model:f.model)
            let items = plan.input.blocks.filter { $0.kind == .reference }
            let text = try #require(items.first?.text)
            #expect(items.count == 1 && text.contains(owner + "-new"))
            #expect(!text.contains("-old") && !text.contains("North") && !text.contains("green"))
            #expect(plan.fittedReads?.reads.compactMap(\.target) == [target.location])
        }
        let rows = await live().agentReceipts(claim.run.id)
        #expect(rows.count == 1 && rows.first?.1["binding"]?.uuid == target.binding.id)
    }

    @Test(arguments: [false, true])
    func emptyInputKeepsTheProjectedReceipt(_ selectNote: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Show the cards.", only:"Harbor", lookup:false, paged:false)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        _ = try await turn.evaluate(read(handle, "{}", column:selectNote ? "note" : nil), latest:live)
        let proof = try turn.evidence()
        var snapshot = await live()
        let rows = snapshot.agentReceipts(claim.run.id)
        try #require(rows.count == 1)
        let preview = try #require(rows.first?.1["preview"]?.stringValue)
        #expect(preview.contains(selectNote ? "Harbor-new" : "North"))
        #expect(!preview.contains(selectNote ? "North" : "Harbor-new"))
        #expect(!preview.contains("green"))
        var resumed = seed
        try await resumed.restore(proof, latest:live)
        let reply = try resumed.plan(.reply, model:f.model)
        #expect(reply.input.blocks.filter { $0.kind == .reference }.map(\.text) == [preview])
        // The surviving binding is not permission to silently reissue even
        // an argument-free list after the temporary receipt disappears.
        snapshot.components.receipts.removeValue(forKey:rows[0].0)
        let missing = fixedState(snapshot)
        var blocked = seed
        await #expect(throws:(any Error).self) { try await blocked.restore(proof, latest:missing) }
    }

    @Test(arguments: ["Read Studio Index.", "只看 Harbor Index。", "Do not open the example ‘Studio Index’.", "Hola"])
    func selectedBindingLeadsWithoutExcludingAnotherGrantedBinding(_ wording: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, wording, only:"Studio",lookup:false)
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let choices = turn.offers.filter { $0.op == "read_operation" }
        try #require(choices.count == 2 && choices[0].name.contains("Studio Index"))
        #expect(choices[0].name.contains("(selected)"))
        #expect(choices[1].name.contains("Harbor Index") && !choices[1].name.contains("(selected)"))
        let store = f.service.store
        let forged = read("o999", #"{"limit":1}"#)
        await #expect(throws:LookupFailure.self) { try await turn.evaluate(forged,latest:{ await store.snapshot() }) }
        _ = try await turn.evaluate(#"{"action":"answer"}"#, latest:{ await store.snapshot() })
        #expect(turn.reads == 0 && turn.verifiedCount == 0)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test(arguments: [false,true])
    func steeredReadStartsFromAnEmptyProjection(_ restore: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let (seed,claim) = try await prepare(f,"Read the old entry.",only:"Harbor")
        var turn = seed
        _ = try turn.prepareLookup(model:f.model)
        let old = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        _ = try await turn.evaluate(read(old,#"{"limit":1,"ids":["Q17"]}"#,column:"note"), latest:live)
        let before = try turn.plan(.reply, model:f.model)
        let proof = try turn.evidence()
        try await f.sendFollowUp(to:claim,mode:.steer,"改用更新的一条。")
        let latest = await live()
        let update = try turn.syncSteering(in:latest)
        let scope = try #require(before.fittedReads)
        #expect(throws:ApprovalExpired.self) { try scope.validate(update) }
        if restore {
            turn = seed
            try await turn.restore(proof,latest:live)
        }
        #expect(turn.needsReplacementRead && turn.verifiedIDs.isEmpty)
        _ = try turn.prepareLookup(model:f.model)
        let handle = try #require(turn.offers.first { $0.op == "read_operation" }?.handle)
        let offers = turn.offers.filter { $0.op == "read_operation" }
        #expect(offers.count == 2 && offers.first?.name.contains("Harbor") == true)
        #expect(offers.last?.name.contains("Studio") == true)
        await #expect(throws:LookupFailure.self) {
            try await turn.evaluate(read(handle,#"{"limit":1,"ids":["Q17"]}"#,column:"note"),latest:live)
        }
        _ = try await turn.evaluate(read(handle,#"{"limit":1,"ids":["Q74"]}"#,column:"note"),latest:live)
        let reply = try turn.plan(.reply,model:f.model)
        let text = try reply.input.reviewableText()
        #expect(text.contains("Harbor-new") && !text.contains("Harbor-old") && !text.contains("Studio-new"))
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }
}
