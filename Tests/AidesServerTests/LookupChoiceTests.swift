#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Supply only the model's choices. Admission, live offers, execution, receipts,
/// context fitting, checkpointing and the answer transaction are production code.
struct LookupChoiceTests {
    @Test func eachReadHasItsOwnIOWindow() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await RecordBindingTests().prepare(f, "Compare North across both lists.", ordinary: true)
        let store = f.service.store
        let start = ContinuousClock.now
        let elapsed = Mutex(0)
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: await live())
        var turn = try await TurnSession(seed.request, latest: live, work: claim.run, model: f.model,
            registry: ContinuityConversation(fixture: f).registry, base: base,
            now: { start + .seconds(elapsed.withLock { $0 }) }, componentStore: store, componentHost: f.service.host)
        _ = try turn.prepareLookup(model: f.model)
        let reads = turn.offers.filter { $0.op == "read_operation" }.map { offer in
            #"{"op":"read_operation","handle":"\#(offer.handle)","input":{"filter":{"title":"North"},"limit":1},"column":"note"}"#
        }
        try #require(reads.count == 2)
        elapsed.withLock { $0 = 7 }
        let batch = #"{"requests":[\#(reads.joined(separator: ","))]}"#
        let observed = try await ListReadProbe.$observe.withValue({ task, event in
            if task == claim.run.id, case .returned = event { elapsed.withLock { $0 += 3 } }
        }) {
            try await turn.evaluate(batch, latest: live)
        }
        #expect(elapsed.withLock { $0 } == 13)
        #expect(observed.verified == 2 && observed.missing == 0)
        let reply = try turn.plan(.reply, model: f.model).input.reviewableText()
        #expect(reply.contains("Harbor-new") && reply.contains("Studio-new"))
        #expect((await live()).agentReceipts(claim.run.id).count == 2)
    }

    @Test func incompleteFrameDoesNotFreezeTheNextOperation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (_, claim) = try await RecordBindingTests().prepare(f, "Match the two lists by title and read the Studio notes.", ordinary: true)
        let store = f.service.store
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
            localModels: f.service.localModels, client: ModelClient(
                exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable }))
        let prep = TurnPreparation(claim: claim, gateway: gateway, registry: ContinuityConversation(fixture: f).registry,
                                   clock: .init(), useLoop: true)
        let calls = Mutex(0)
        let result = try await ModelClient.$stubReceiver.withValue({ request in
            let n = calls.withLock { $0 += 1; return $0 }
            try #require(n <= 3)
            let input = request.context
            let wire = try input.reviewableText()
            let next: String
            if n == 3 {
                #expect(wire.contains("Studio-new") && wire.contains("Studio-old"))
                next = #"{"action":"answer"}"#
            } else {
                #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
                let menu = input.blocks.flatMap { $0.offers ?? [] }.filter { $0.op == "read_operation" }
                let first = try #require(menu.first { $0.name.contains("Harbor") })
                let last = try #require(menu.first { $0.name.contains("Studio") })
                if n == 1 {
                    // A valid item without a closing root bracket cannot be executed.
                    next = #"{"requests":[{"op":"read_operation","handle":"\#(first.handle)","input":{"limit":1},"column":"title"}]"#
                } else {
                    #expect(wire.contains("Invalid JSON.") && wire.contains("compose"))
                    #expect(!wire.contains("one exact string filter"))
                    next = #"{"compose":[{"handle":"\#(first.handle)","input":{"limit":2},"column":"title"},{"handle":"\#(last.handle)","input":{"limit":2},"match":"title","column":"note"}]}"#
                }
            }
            return ModelOutput(text: next, inputTokens: 22, outputTokens: 6)
        }) {
            try await prep.prepare(f.model, state: await store.snapshot())
        }
        let final = try result.input.reviewableText()
        #expect(final.contains("Studio-new") && final.contains("Studio-old"))
        #expect(!final.contains("Harbor-new") && !final.contains("Harbor-old"))
        #expect(calls.withLock { $0 } == 3)
        #expect((await store.snapshot()).agentReceipts(claim.run.id).count == 3)
    }

    enum Path: CaseIterable, Sendable {
        case direct, twoMisses, corrections, reread, batch, clarify

        var proposals: Int {
            switch self {
            case .direct, .batch: 2
            case .twoMisses: 4
            case .corrections: 6
            case .reread: 5
            case .clarify: 1
            }
        }
        var gateways: Int {
            switch self {
            case .direct, .corrections: 1
            case .twoMisses: 3
            case .reread: 2
            case .batch: 7
            case .clarify: 0
            }
        }
    }

    @Test(arguments: Path.allCases)
    func modelChoosesWhichLookupToMake(_ path: Path) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let question = "In Harbor Index check the note for invoice F-62. The merchant may be Moor and date may be 2025-01-14."
        let (seed, claim) = try await RecordBindingTests().prepare(f, question, ordinary: true, invoices: true)
        let target = try #require(seed.catalog.operations.first { $0.component == "Harbor Index" })
        let store = f.service.store
        let id = claim.run.id
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
            localModels: f.service.localModels, client: ModelClient(
                exchange: { _ in throw ModelExecutionError.unavailable },
                exchangeLines: { _, _ in throw ModelExecutionError.unavailable }))
        let runtime = AgentRuntime(claim, gateway: gateway, notifications: ReplyNotifications(),
                                   registry: ContinuityConversation(fixture: f).registry, useLoop: true)
        let frames = Mutex(0), calls = Mutex(0), rows = Mutex<[CJ]>([])
        let answer = path == .clarify ? "Which source?" : "Harbor-new"
        let result = await ListReadProbe.$observeReceipt.withValue({ _, row in
            if row["task"]?.uuid == id { rows.withLock { $0.append(row) } }
        }) {
            await ListReadProbe.$observe.withValue({ task, event in
                if task == id, case .invoking = event { calls.withLock { $0 += 1 } }
            }) {
                await ModelClient.$stubReceiver.withValue({ request in
                    let n = frames.withLock { $0 += 1; return $0 }
                    try #require(n <= path.proposals + 1)
                    let input = request.context
                    let frame = try input.reviewableText()
                    #expect(frame.contains(question))
                    #expect(!frame.contains("must-not-be-sent") && !frame.contains("Studio-new"))
                    func output(_ text: String) -> ModelOutput {
                        .init(text: text, inputTokens: 40, outputTokens: 12)
                    }
                    if n == path.proposals + 1 {
                        #expect(!Flagship.Frame.isLookup(input.applicationInstructions))
                        #expect(frame.contains("Harbor-new") == (path != .clarify))
                        return output(answer)
                    }
                    try #require(Flagship.Frame.isLookup(input.applicationInstructions))
                    if path == .reread && (n == 3 || n == 4) {
                        #expect(input.applicationInstructions.contains("No new operation"))
                        #expect(calls.withLock { $0 } == 1)
                    }
                    if n == path.proposals {
                        if path == .reread { #expect(frame.contains("checked again")) }
                        return output(#"{"action":"answer"}"#)
                    }
                    let op = try #require(input.blocks.flatMap { $0.offers ?? [] }.first {
                        $0.op == "read_operation" && $0.name.contains("Harbor")
                    })
                    let handle = op.handle
                    func item(_ key: String, _ value: String, offset: Bool = false, recheck: Bool = false) -> String {
                        let page = offset ? #","offset":0"# : ""
                        let fresh = recheck ? #","recheck":true"# : ""
                        return #"{"op":"read_operation","handle":"\#(handle)","input":{"filter":{"\#(key)":"\#(value)"},"limit":1\#(page)},"column":"note"\#(fresh)}"#
                    }
                    let read = item("invoice", "F-62")
                    let actions: [String]
                    switch path {
                    case .corrections where n <= 4:
                        #expect(calls.withLock { $0 } == 0)
                        if n > 1 { #expect(frame.contains("Invalid filter field")) }
                        actions = [item("unlisted", "F-62")]
                    case .twoMisses where n == 1: actions = [item("merchant", "Moor")]
                    case .twoMisses where n == 2: actions = [item("issued", "2025-01-14")]
                    case .reread: actions = [item("invoice", "F-62", offset: n.isMultiple(of: 2), recheck: n == 4)]
                    case .batch: actions = (0..<6).map { item("invoice", "unused-\($0)") } + [read]
                    default: actions = [read]
                    }
                    return output(#"{"requests":[\#(actions.joined(separator: ","))]}"#)
                }) { await runtime.run() }
            }
        }
        let final = await store.snapshot()
        try #require(result == .completed, "\(String(describing: final.runs.first?.error))")
        #expect(final.app.chats.first?.messages.last?.text == answer)
        #expect(frames.withLock { $0 } == path.proposals + 1)
        #expect(calls.withLock { $0 } == path.gateways)
        let observed = rows.withLock { $0 }
        #expect(observed.count == path.gateways)
        #expect(observed.allSatisfy { $0["binding"]?.uuid == target.binding.id })
        let actual = try observed.map { row in
            try ComponentJSONDocument.decode(Data(try #require(row["preview"]?.stringValue).utf8), path: "invoice")
        }
        if path != .clarify {
            #expect(actual.last?["items"] == .array([.object(["note": .string(answer)])]))
            #expect(final.context.traces[id]?.sources.contains { $0.location.id == target.binding.id } == true)
        }
        if path == .twoMisses {
            #expect(actual.prefix(2).allSatisfy { $0["total"] == .int(0) })
            #expect(actual[0]["applied"]?["filterFields"] == .array([.string("merchant")]))
            #expect(actual[1]["applied"]?["filterFields"] == .array([.string("issued")]))
        }
    }
}
#endif
