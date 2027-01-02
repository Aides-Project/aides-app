#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

struct OrdinaryListContractTests {
    @Test(arguments: [
        #"{"action":"answer","action":"answer"}"#,
        #"{"requests":[{"op":"read_operation","handle":"o1","handle":"o2","input":{}}]}"#,
        #"{"requests":[{"op":"read_operation","handle":"o1","input":{"filter":{"k":"a","\u006b":"b"}}}]}"#,
        #"{"requests":[{"op":"read_operation","handle":"o1","input":{"limit":1,}}]}"#,
        #"{"requests":[{"op":"read_operation","handle":"o1","input":{"limit":1},"column":"a","column":"b"}]}"#
    ])
    func ambiguousFrameIsNeverAProposal(_ json: String) {
        #expect(throws: (any Error).self) { try Lookup.parse(json) }
    }

    @Test func valuesInDifferentScopesAreIndependent() throws {
        let frame = #"{"requests":[{"op":"read_operation","handle":"o1","input":{"limit":1,"filter":{"limit":1.25}},"column":"title"}]}"#
        let request = try #require(Lookup.parse(frame).first)
        #expect(request.input?["filter"]?["limit"] == .number(1.25))
    }

    @Test func invalidLastMemberStopsTheWholeProposal() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, "Check North.", ordinary: true)
        var turn = seed
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: f.model)
        let reads = turn.offers.filter { $0.op == "read_operation" }
        try #require(reads.count == 2)
        let valid = #"{"op":"read_operation","handle":"\#(reads[0].handle)","input":{"limit":1,"filter":{"title":"North"}},"column":"note"}"#
        let count = Mutex(0)
        let observe: @Sendable (UUID, ListReadProbe.Event) -> Void = { _, event in
            if case .invoking = event { count.withLock { $0 += 1 } }
        }
        let malformed = [
            #"{"limit":1,"filter":{"title":false}}"#,
            #"{"limit":1,"where":[{"field":"title","op":"eq","value":1}]}"#,
            #"{"limit":1,"where":[{"field":"title","op":"bogus","value":"North"}]}"#,
            #"{"limit":1,"where":[{"field":"title","op":"contains","value":""}]}"#,
            #"{"limit":1,"where":[{"field":"title","op":"eq","value":"North","extra":true}]}"#,
            #"{"limit":1,"fields":["unavailable"]}"#
        ]
        try await ListReadProbe.$observe.withValue(observe) {
            for input in malformed {
                let other = #"{"op":"read_operation","handle":"\#(reads[1].handle)","input":\#(input)}"#
                for pair in [[valid, other], [other, valid]] {
                    let frame = #"{"requests":[\#(pair.joined(separator: ","))]}"#
                    do {
                        _ = try await turn.evaluate(frame, latest: latest, correctingLists: true)
                        Issue.record("Invalid member reached dispatch")
                    } catch LookupFailure.invalidResponse {}
                }
            }
            let stale = #"{"op":"read_operation","handle":"\#(reads[1].handle)","input":{"column":"note"}}"#
            var clipped = turn
            clipped.retainOffers([reads[0]])
            let frame = #"{"requests":[\#(valid),\#(stale)]}"#
            do {
                _ = try await clipped.evaluate(frame, latest: latest, correctingLists: true)
                Issue.record("A clipped handle remained active")
            } catch LookupFailure.invalidResponse {}
            let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: await latest())
            var reopened = try await TurnSession(turn.request, latest: latest, work: claim.run, model: f.model,
                registry: ContinuityConversation(fixture: f).registry, base: base, recovering: true,
                componentStore: store, componentHost: f.service.host)
            _ = try reopened.prepareLookup(model: f.model)
            do {
                _ = try await reopened.evaluate(frame, latest: latest, correctingLists: true)
                Issue.record("A previous session's handles remained active")
            } catch LookupFailure.invalidResponse {}
        }
        #expect(count.withLock { $0 } == 0)
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test func onlyAuthorizedColumnsAndSelectorsReachTheMenuAndGateway() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var (turn, _) = try await RecordBindingTests().prepare(f, "Look up North.", ordinary: true,
                                                              readerFields: ["title"])
        _ = try turn.prepareLookup(model: f.model)
        let reads = turn.offers.filter { $0.op == "read_operation" }
        try #require(reads.count == 2)
        #expect(reads.allSatisfy { $0.name.contains("filter {title}") && $0.name.contains("column {title}") &&
                                   !$0.name.contains("ids?") })
        let action = try #require(turn.catalog.operations.first { $0.id == "browse" })
        let limit = CJ.object(["limit": .int(1)])
        #expect(throws: LookupFailure.self) { try RecordRestriction(action, input: limit, column: "hue", local: true) }
        for (k,v) in [("ids", CJ.array([.string("Q17")])), ("filter", .object(["hue": .string("red")])),
                      ("where", .array([.object(["field": .string("note"), "op": .string("eq"), "value": .string("n")])]))] {
            let input = CJ.object(["limit": .int(1), k: v])
            #expect(throws: LookupFailure.self) { try RecordRestriction(action, input: input, column: "title", local: true) }
        }
        let store = f.service.store
        var details = turn
        let expand = #"{"requests":[{"op":"describe_operation","handle":"\#(reads[0].handle)"}]}"#
        _ = try await details.evaluate(expand, latest: { await store.snapshot() })
        let described = try details.plan(.lookup, model: f.model).input.blocks.map(\.text).joined(separator: "\n")
        #expect(described.contains("filter {title}") && !described.contains(#""note""#))
        let read = RecordBindingTests().read(reads[0].handle, #"{"filter":{"title":"North"},"limit":1}"#, column: "title")
        let result = try await turn.evaluate(read, latest: { await store.snapshot() })
        #expect(result.verified == 1)
        let references = try turn.plan(.reply, model: f.model).input.blocks.filter { $0.kind == .reference }
        try #require(references.count == 1)
        let page = try ComponentJSONDocument.decode(Data(references[0].text.utf8), path: "fitted")
        #expect(page["items"] == .array([.object(["title": .string("North")])]))
    }

    @Test(arguments: ["Look up North's hue.", "Explain a color wheel without looking anything up."])
    func ordinaryMenuShowsAnExampleWithoutMakingASelection(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, question, ordinary: true)
        var turn = seed
        let store = f.service.store
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("Missing planning menu")
            return
        }
        let rules = plan.input.applicationInstructions
        #expect(rules.contains("No table has been read in this turn"))
        #expect(rules.contains("Set column to the field the user wants to know"))
        #expect(rules.contains("ask for clarification") && rules.contains(#"{"action":"answer"}"#))
        #expect(!rules.contains(question) && !rules.contains("North"))
        func checkExample(_ menu: String) throws -> [Lookup] {
            let line = try #require(menu.split(separator: "\n").first {
                $0.hasPrefix(#"{"requests":[{"op":"read_operation""#)
            })
            let frame = String(line)
            let examples = try Lookup.parse(frame)
            #expect(frame.components(separatedBy: #"},"limit":1},"column":"#).count == examples.count + 1)
            #expect(throws: (any Error).self) { try Lookup.parse(String(frame.dropLast())) }
            #expect(throws: (any Error).self) { try Lookup.parse(frame + "\"") }
            return examples
        }
        let examples = try checkExample(rules)
        let example = try #require(examples.first)
        #expect(examples.count == 2)
        #expect(example.column == "<field to return>" && example.input?["column"] == nil)
        #expect(example.input?["filter"]?["title"] == .string("<row name>"))
        let displayed = Set(turn.offers.map(\.handle))
        #expect(displayed.isDisjoint(with: examples.compactMap(\.handle)))
        var folded = turn
        folded.retainOffers(Array(turn.offers.filter { $0.op == "read_operation" }.prefix(1)))
        let remaining = try checkExample(folded.lookupFormat)
        #expect(remaining.count == 1)
        #expect(folded.lookupFormat.contains("<field to return>") && !folded.lookupFormat.contains("<other handle>"))
        folded.retainOffers([])
        #expect(!folded.lookupFormat.contains("input.filter.title"))
        let ended = try await turn.evaluate(#"{"action":"answer"}"#, latest: { await store.snapshot() },
                                            correctingLists: true)
        #expect(ended.answer && turn.checked.isEmpty)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test func hiddenTitleAndDiscardedFramesCannotBecomeSelectors() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var (turn, claim) = try await RecordBindingTests().prepare(f, "Look for a note matching Blue.",
                                                                  ordinary: true, readerFields: ["note"])
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("No directory")
            return
        }
        let reads = turn.offers.filter { $0.op == "read_operation" }
        try #require(reads.count == 2)
        #expect(reads.allSatisfy { $0.name.contains("filter {note}") && !$0.name.contains("title") })
        #expect(!plan.input.applicationInstructions.contains(#""title":"<exact value>""#))
        #expect(!plan.input.applicationInstructions.contains("input.filter.title"))
        let invalid = [#"{"action":"answer","action":"answer"}"#, #"{"requests":[]}"#,
                       #"{"requests":[{"op":"invoke_operation","input":{}}]}"#,
                       "{" + String(repeating: "x", count: 4096)]
        for raw in invalid {
            await #expect(throws: LookupFailure.self) {
                try await turn.evaluate(raw, latest: latest, correctingLists: true)
            }
        }
        turn.retainOffers([])
        await #expect(throws: LookupFailure.self) {
            try await turn.evaluate(#"{"requests":[}"#, latest: latest, correctingLists: true)
        }
        #expect((await latest()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test func filterRoleAndOutputRoleRemainIndependent() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let helper = RecordBindingTests()
        var (turn, claim) = try await helper.prepare(f, "Read North's note in Harbor Index. Which title has note Harbor-old?",
                                                     ordinary: true)
        let store = f.service.store
        let latest: @Sendable () async -> ServerState = { await store.snapshot() }
        _ = try turn.prepareLookup(model: f.model)
        let list = try #require(turn.offers.first { $0.op == "read_operation" && $0.name.contains("Harbor") })
        #expect(list.name.contains("row name = input.filter.title"))
        let empty = helper.read(list.handle, #"{"filter":{"note":"North"},"limit":1}"#, column: "note")
        _ = try await turn.evaluate(empty, latest: latest)
        let rows = await latest().agentReceipts(claim.run.id)
        try #require(rows.count == 1)
        let receipt = try #require(rows.first?.1["preview"]?.stringValue)
        let page = try ComponentJSONDocument.decode(Data(receipt.utf8), path: "empty")
        #expect(page["total"] == .int(0) && page["items"] == .array([]))
        #expect(page["applied"]?["filterFields"] == .array([.string("note")]))
        #expect(page["applied"]?["returnColumn"] == .string("note"))
        #expect(page["applied"]?["titleEquals"] == nil && !receipt.contains("North"))
        guard case .request(let plan) = try turn.prepareLookup(model: f.model) else {
            Issue.record("Missing planner receipt")
            return
        }
        let frame = try plan.input.reviewableText()
        #expect(frame.contains("zero total"))
        #expect(!frame.contains("No table has been read") && !frame.contains("<other handle>"))
        // The wire encodes a progress block as JSON, including any literal
        // quotes and list brackets inside the receipt string.
        let blocks = frame.split(separator: "\n").compactMap {
            try? JSONDecoder().decode(ContextBlock.self, from: Data($0.utf8))
        }
        #expect(blocks.contains { $0.kind == .progress && $0.text.contains(receipt) })
        // This is the inverse query: the condition is on the note itself.
        let inverse = helper.read(list.handle, #"{"filter":{"note":"Harbor-old"},"limit":1}"#, column: "title")
        _ = try await turn.evaluate(inverse, latest: latest)
        let refs = try turn.plan(.reply, model: f.model).input.blocks.filter { $0.kind == .reference }
        #expect(refs.contains { $0.text.contains(#""title":"East""#) })
        #expect(!refs.contains { $0.text.contains("Harbor-new") || $0.text.contains("Q17") })
        #expect(await latest().agentReceipts(claim.run.id).count == 2)
    }

    enum Retry: CaseIterable, Sendable {
        case both, second, repeatInvalid, broaden, substitute, decline, revoked
        var succeeds: Bool { [.both, .second, .broaden, .substitute].contains(self) }
    }

    // Both connectors have identical row keys and titles, but different answers.
    // The first proposal must have no effects, even when its first item is valid.
    @Test(arguments: Retry.allCases, [false, true])
    func replacementUsesTheCurrentGrantNotTheRejectedArguments(_ retry: Retry, _ malformed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (turn, claim) = try await RecordBindingTests().prepare(f, "Compare the notes in Harbor Index and Studio Index. Check North, East or both.", ordinary: true)
        try #require(turn.request.basis?.defaultTools == true && turn.request.selection == nil)
        let store = f.service.store
        let task = claim.run.id
        let revoke = try #require(turn.catalog.operations.last?.binding.id)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
                                 exchangeLines: { _,_ in throw ModelExecutionError.unavailable })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: f.service.localModels, client: client)
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ContinuityConversation(fixture: f).registry, useLoop: true)
        let frames = Mutex(0), invokes = Mutex(0), received = Mutex<[UUID: CJ]>([:])
        let status = await ListReadProbe.$observeReceipt.withValue({ id, row in
            guard row["task"]?.uuid == task else { return }
            received.withLock { $0[id] = row }
        }) {
            await ListReadProbe.$observe.withValue({ id, event in
                if id == task, case .invoking = event { invokes.withLock { $0 += 1 } }
            }) {
                await ModelClient.$stubReceiver.withValue({ request in
                    let n = frames.withLock { $0 += 1; return $0 }
                    let input = request.context
                    let text = try input.reviewableText()
                    let planning = Flagship.Frame.isLookup(input.applicationInstructions)
                    #expect(!text.contains("discarded-fragment"))
                    let delivered = n >= 3 && retry.succeeds
                    #expect(invokes.withLock { $0 } == (delivered ? 2 : 0))
                    #expect(received.withLock { $0.count } == (delivered ? 2 : 0))
                    let east = delivered && (retry == .substitute || retry == .broaden)
                    let north = delivered && retry != .substitute
                    #expect(!text.contains("Q74") && !text.contains("Q17"))
                    #expect(text.contains("Studio-new") == north && text.contains("Harbor-new") == north)
                    #expect(text.contains("Studio-old") == east && text.contains("Harbor-old") == east)
                    guard planning else {
                        #expect(n == (retry == .decline ? 3 : 4))
                        return ModelOutput(text: delivered ? "Both verified" : "Unconfirmed", inputTokens: 12, outputTokens: 4)
                    }
                    if n > 2 || (n == 2 && retry == .decline) {
                        return ModelOutput(text: #"{"action":"answer"}"#, inputTokens: 12, outputTokens: 4)
                    }
                    if n == 2 {
                        #expect(text.contains("No operation ran."))
                        #expect(text.contains("Invalid JSON.") == malformed)
                        if retry == .revoked { try await store.update { $0.detach([revoke]) } }
                    }
                    let reads = input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                    try #require(reads.count == 2)
                    let requests = reads.enumerated().map { index, read -> String in
                        if n == 2, retry == .broaden {
                            return #"{"op":"read_operation","handle":"\#(read.handle)","input":{"limit":2},"column":"note"}"#
                        }
                        if (n == 1 && (retry != .second || index == 1)) || (n == 2 && retry == .repeatInvalid) {
                            return #"{"op":"read_operation","handle":"\#(read.handle)","input":{"filter":{"title":"North"},"column":"note"}}"#
                        }
                        let filter = #","filter":{"title":"\#(retry == .substitute ? "East" : "North")"}"#
                        return #"{"op":"read_operation","handle":"\#(read.handle)","input":{"limit":1\#(filter)},"column":"note"}"#
                    }
                    let output = malformed && (n == 1 || retry == .repeatInvalid)
                        ? #"{"requests":[\#(requests[0]) {"handle":"discarded-fragment"}]}"#
                        : #"{"requests":[\#(requests.joined(separator: ","))]}"#
                    return ModelOutput(text: output, inputTokens: 12, outputTokens: 4)
                }) { await runtime.run() }
            }
        }
        let state = await store.snapshot()
        let lookups = state.context.calls.values.filter { $0.taskID == task && $0.purpose == .lookup && $0.dispatchedAt != nil }
        #expect(lookups.count == (retry == .decline || retry == .revoked ? 2 : 3))
        #expect(invokes.withLock { $0 } == (retry.succeeds ? 2 : 0))
        if retry == .revoked { #expect(status != .completed) }
        else { #expect(status == .completed) }
        if retry.succeeds {
            let rows = received.withLock { Array($0.values) }
            #expect(Set(rows.compactMap { $0["binding"]?.uuid }).count == 2)
            for row in rows {
                let preview = try #require(row["preview"]?.stringValue)
                let data = Data(preview.utf8)
                #expect(row["resultDigest"] == .string(LocalImport.digest(data)))
                let page = try ComponentJSONDocument.decode(data, path: "synthetic")
                let count = retry == .broaden ? 2 : 1
                #expect(page["total"] == .int(count) && page["partial"] == .bool(false))
                if retry == .broaden { #expect(page["applied"] == nil) }
                else { #expect(page["applied"]?["titleEquals"] == .string(retry == .substitute ? "East" : "North")) }
                let items = try #require(page["items"]?.arrayValue)
                #expect(items.count == count)
                for cell in items {
                    let item = try #require(cell.objectValue)
                    #expect(Set(item.keys) == ["note"])
                }
            }
        }
    }
}
#endif
