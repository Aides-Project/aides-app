#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Only synthetic paired stores and local exchange closures. Exercising a
/// separate grant here does not enable it on an existing host or client.
private extension ChatReader {
    func plan(_ purpose: ContextPurpose) async throws -> ContextPlan {
        if purpose == .lookup { return try await menu().plan }
        return try await handoff(purpose).plan
    }
}

struct ChatReaderTests {
    final class Fixture: Sendable {
        let service: AidesService
        let owner, peer: UUID
        let claim: ClaimedReply
        let model: ModelProfile
        let gateway: OperationGateway
        let permission = Mutex<ChatReadAccess.Approval?>(nil)
        let accounts = Mutex<[UUID:ChatReadFrame.Account]>([:])

        init(root: URL, turns: [[String]], window: Int, lookup: Bool, ask: String = "Which tag did I choose for Cove?") async throws {
            let host = try AidesServer.Host(environment: [
                "AIDES_DATA_DIR": root.appending(path:"workspace").path,
                "AIDES_MODEL_CACHE_DIR": root.appending(path:"cache").path
            ], deviceDescription:.init(family:.mini))
            let service = try await SubscriptionBudgetTests.subscriptionHost(host) {
                #","context_window":\#(window)"#
            }
            self.service = service
            gateway = OperationGateway(registry: ComponentRegistry(workspace: host.directory))
            owner = try await service.pair(code:host.createInvite(), name:"Owner").deviceID
            peer = try await service.pair(code:host.createInvite(), name:"Peer").deviceID
            let model = try await SubscriptionBudgetTests.authorize(service, device:owner)
            self.model = model
            let connection = try #require(model.connectionID)
            let app = try await service.enableCloudConnection(connection,deviceID:owner)
            let route = try #require(ChatModelRoute(model,in:app))
            let created = try await service.createChat(
                .init(title:"Museum",role:.task,projectID:nil,areaID:nil,id:nil),deviceID:owner)
            let chat = try #require(created.chats.first?.id)
            try await SubscriptionHistoryReplayTests.seed(turns, in:service, chat:chat,
                                                           owner:owner, route:route, model:model)
            let state = await service.store.snapshot()
            var selection = TurnSelection(revision:state.contextRevision ?? 0)
            selection.modelID = model.id
            selection.connectionID = connection
            selection.credentialRevision = route.credentialRevision
            selection.lookup = lookup
            let input = NewMessage(text:ask,modelID:route.modelID,approveCloud:true,
                                   cloudPreferenceRevision:nil,computerObservation:nil,attachments:nil,
                                   toolkitResourceID:nil,toolkitMailAccountID:nil,selection:lookup ? selection : nil,expectedRoute:route)
            _ = try await service.message(in:chat,input:input,deviceID:peer)
            let reserved = try await service.store.claimQueuedReply()
            claim = try #require(reserved)
        }

        func snapshot() async -> ChatReadAccess.Snapshot {
            let state = await service.store.snapshot()
            return live(state)
        }

        func live(_ state: ServerState) -> ChatReadAccess.Snapshot {
            .init(state: state, approval: permission.withLock { $0 }, accounts: accounts.withLock { $0 })
        }

        func approve(_ range: ClosedRange<Int>) async throws {
            let state = await service.store.snapshot()
            let messages = try #require(state.app.chats.first(where: { $0.id == claim.chatID })?.messages)
            let offer = try ChatReadAccess.offer(task: claim.run.id, firstUser: messages[range.lowerBound*2-2].id,
                                                 lastReply: messages[range.upperBound*2-1].id, in: state)
            permission.withLock { $0 = .init(version:1, id:UUID(), offer:offer) }
        }

        func bind() async throws -> ChatReader {
            try await ChatReader.bind(gateway: gateway, current: { await self.snapshot() })
        }

        func send(_ plan: ContextPlan, reader: ChatReader, answer: String, exchange: ProbeExchange? = nil, step: Int = 0) async throws -> CallResult {
            let policy = DispatchPolicy(claim:claim,model:model,plan:plan,registry:gateway.registry)
            let live = await snapshot()
            let handoff = try await reader.handoff(plan.purpose)
            try handoff.validate(plan, in:live)
            try policy.validate(live.state)
            let client = ModelClient(exchange: { _ in throw ProbeFailure.payload }, exchangeLines: { request, receive in
                guard let data = request.httpBody,
                      let envelope = try JSONSerialization.jsonObject(with:data) as? [String:Any],
                      envelope["store"] as? Bool == false, envelope["tools"] == nil,
                      envelope["previous_response_id"] == nil, plan.input.history.isEmpty
                else { throw ProbeFailure.payload }
                if let exchange {
                    let event = try await exchange.respond(to:data,input:plan.input,step:step)
                    try await receive(event)
                    return event.count
                }
                let check = ProbeExchange(folder:FileManager.default.temporaryDirectory, scripts:nil)
                try check.inspect(data,input:plan.input)
                let message: [String:Any] = ["type":"message","role":"assistant",
                    "content":[["type":"output_text","text":answer]]]
                let response: [String:Any] = ["status":"completed","output":[message],
                    "usage":["input_tokens":123,"output_tokens":10]]
                var event = Data("data: ".utf8)
                event.append(try JSONSerialization.data(withJSONObject:["type":"response.completed","response":response]))
                try await receive(event)
                return event.count
            })
            let transport = ModelGateway(host: service.host, store: service.store, chatGPT: service.chatGPT,
                                         localModels: service.localModels, client: client)
            let call = try await transport.invoke(policy)
            if plan.purpose == .lookup {
                try await transport.account(call,owner:claim.owner)
                let stamp = try handoff.account(call)
                accounts.withLock { $0[call.id] = stamp }
            } else {
                let claim = self.claim, model = self.model
                try await service.store.update { state in
                    try handoff.validate(plan, in: self.live(state), committingReply:call.id)
                    try policy.validate(state)
                    try state.completeReply(claim,model:model,result:call,trace:plan.trace,history:[])
                }
            }
            return call
        }

        func command(_ action: String, _ reader: ChatReader) async throws -> ChatReadReceipt {
            let plan = try await reader.plan(.lookup)
            let call = try await send(plan, reader:reader, answer:action)
            return try await reader.read(call)
        }
    }

    private func fixture(_ turns: [[String]], window: Int = 16_384, lookup: Bool = true,
                         _ run: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path:UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        try await HistoryClassification.$current.withValue(HistoryClassification()) {
            try await run(Fixture(root:root, turns:turns, window:window, lookup:lookup))
        }
    }

    let short = [["First", "OutsidePrivate"], ["Which options?", "For Cove, try amber or jade."],
                 ["选择第二个。", "已记下。"], ["再改成靛蓝。", "收到。"], ["Ends when?", "Friday."]]

    @Test func neitherApprovalIsImpliedByTheOther() async throws {
        try await fixture(short,lookup:false) { f in
            await #expect(throws: (any Error).self) { try await f.approve(1...4) }
        }
        try await fixture(short) { f in
            await #expect(throws: (any Error).self) { try await f.bind() }
            try await f.approve(2...5)
            let reader = try await f.bind()
            let direct = try await reader.plan(.reply)
            #expect(direct.trace.sources.isEmpty)
            #expect(direct.input.history.isEmpty)
            #expect(!direct.input.applicationInstructions.contains(ChatReadCommand.instructions))
            _ = try await f.send(direct, reader:reader, answer:"No history requested.")
            let end = await f.snapshot().state
            #expect(end.consumedLookups(for:f.claim.run.id) == 0)
        }
    }

    @Test func browseOpenAndReadBack() async throws {
        try await fixture(short) { f in
            try await f.approve(2...5)
            let reader = try await f.bind()
            let first = try await reader.plan(.lookup)
            #expect(first.input.history.isEmpty && first.trace.sources.isEmpty)
            #expect(!first.input.blocks.contains { $0.text.contains("amber") })
            let page = try await f.command(#"{"action":"browse","startAt":1,"maxItems":3}"#,reader)
            #expect(page.result == .directory && page.positions == [1,2,3] && page.nextStartAt == 4)
            let guide = try await reader.plan(.lookup)
            #expect(guide.input.blocks.contains { $0.text.contains("amber") && $0.text.contains("靛蓝") })
            #expect(guide.dependencies.lookup.count == 6)
            #expect(guide.trace.sources.isEmpty)
            let picked = try await f.command(#"{"action":"open","positions":[3,1,2]}"#,reader)
            #expect(picked.result == .originals && picked.positions == [1,2,3])
            let final = try await reader.plan(.reply)
            #expect(!final.input.blocks.contains { $0.citation == "directory" || $0.text.contains("OutsidePrivate") })
            #expect(final.input.blocks.filter { $0.kind == .reference }.map(\.text) == short[1...3].flatMap { $0 })
            #expect(final.trace.sources.count == 6)
            _ = try await f.send(final,reader:reader,answer:"靛蓝 [R5]")
            let end = await f.snapshot().state
            #expect(end.consumedLookups(for:f.claim.run.id) == 2)
            for (i, citation) in final.trace.sources.enumerated() {
                guard case let .workspace(address,draft) = try f.gateway.resolveCitation(f.claim.run.id,key:citation.id,
                                                                                         device:f.owner,in:end)
                else { throw ProbeFailure.receipt }
                let body = try await f.gateway.readWorkspace(address,caller:.page(device:f.owner,draft:draft),in:end)
                #expect(body.utf8.elementsEqual(short[1+i/2][i%2].utf8))
            }
        }
    }

    @Test func revokedGrantOrHistoryCannotBeReused() async throws {
        try await fixture(short) { f in
            try await f.approve(2...5)
            let reader = try await f.bind()
            let command = try await reader.plan(.lookup)
            let call = try await f.send(command, reader:reader, answer:#"{"action":"range","start":1,"end":2}"#)
            let altered = CallResult(id:call.id,output:.init(text:#"{"action":"all"}"#,inputTokens:123,outputTokens:10))
            await #expect(throws: (any Error).self) { try await reader.read(altered) }
            let receipt = try await reader.read(call)
            #expect(receipt.positions == [1,2])
            await #expect(throws: (any Error).self) { try await reader.read(call) }
            await #expect(throws: (any Error).self) { try await f.bind() }
            let final = try await reader.plan(.reply)
            let live = await f.snapshot()
            await #expect(throws: (any Error).self) { try await reader.validate(command, in:live) }
            var swapped = final
            swapped.trace.sources.swapAt(0,1)
            await #expect(throws: (any Error).self) { try await reader.validate(swapped, in:live) }
            let seal = try await reader.handoff(.reply)
            #expect(throws: (any Error).self) { try seal.validate(final, in:.init(state:live.state,approval:nil)) }
            var revoked = live.state
            try revoked.editMemory(.init(revoked.memorySettings.revision,.automatic(.chat(f.claim.chatID),false)),device:f.owner)
            let stale = f.live(revoked)
            await #expect(throws: (any Error).self) { try await reader.validate(final, in:stale) }
            try revoked.editMemory(.init(revoked.memorySettings.revision,.automatic(.chat(f.claim.chatID),true)),device:f.owner)
            let toggled = f.live(revoked)
            await #expect(throws: (any Error).self) { try await reader.validate(final, in:toggled) }
            f.permission.withLock { $0 = nil }
            await #expect(throws: (any Error).self) { try await reader.plan(.reply) }
            try await f.approve(2...5)
            await #expect(throws: (any Error).self) { try await reader.plan(.reply) }
        }
    }

    @Test func signedGapMustNotBecomeAContinuousRead() async throws {
        try await fixture(short) { f in
            try await f.approve(1...5)
            let chat = f.claim.chatID
            try await f.service.store.update { state in
                let slot = try #require(state.app.chats.firstIndex { $0.id == chat })
                let old = state.app.chats[slot].messages[3]
                state.app.chats[slot].messages[3] = Message(old.text, role: old.role, now: old.createdAt,
                                                          notificationKind: .reminder, id: old.id)
                state.revise()
            }
            try await f.approve(1...5)
            let reader = try await f.bind()
            let range = try await f.command(#"{"action":"range","start":1,"end":3}"#,reader)
            #expect(range.result == .invalid)
            let all = try await f.command(#"{"action":"all"}"#,reader)
            #expect(all.positions == [1,2,3,4])
            let reply = try await reader.plan(.reply)
            #expect(!reply.input.blocks.contains { $0.text.contains("amber") })
            #expect(reply.input.blocks.contains { $0.label.contains("after a gap") })
            #expect(reply.trace.sources.count == 8)
        }
    }

    @Test func laterMenusRetainAllDisplayedNumbersWithoutPromotingPreviews() async throws {
        try await fixture(short) { f in
            try await f.approve(1...5)
            let reader = try await f.bind()
            let earlier = try await f.command(#"{"action":"browse","maxItems":2}"#,reader)
            #expect(earlier.positions == [1,2])
            let later = try await f.command(#"{"action":"browse","startAt":3,"maxItems":3}"#,reader)
            #expect(later.positions == [3,4,5])
            let directory = try await reader.menu()
            #expect(directory.plan.trace.sources.isEmpty)
            #expect(directory.plan.dependencies.lookup.count == 10)
            #expect(!directory.plan.input.blocks.contains { $0.text.contains("amber") })
            let opened = try await f.command(#"{"action":"open","positions":[4,2]}"#,reader)
            #expect(opened.positions == [2,4])
            let result = try await reader.handoff(.reply)
            #expect(result.plan.trace.sources.map(\.id) == ["R3","R4","R7","R8"])
            let texts = result.plan.input.blocks.filter { $0.kind == .reference }.map(\.text)
            #expect(texts == short[1] + short[3])
            #expect(result.plan.input.blocks.contains { $0.label.contains("after a gap") })
        }
    }

    @Test func actualWindowControlsCompletePairs() async throws {
        var rows = (1...48).map { n in ["Card \(n) " + String(repeating:"a", count:170),
                                         "Recorded \(n) " + String(repeating:"b", count:195)] }
        rows[40] = ["两种方案呢？", "For Cove, try amber or jade."]
        rows[41] = ["选择第二个。", "已记下。"]
        rows[42] = ["改成靛蓝。", "好的。"]
        for size in [16384,32768] {
            try await fixture(rows,window:size) { f in
                try await f.approve(1...48)
                let reader = try await f.bind()
                let all = try await f.command(#"{"action":"all"}"#,reader)
                if size == 16384 {
                    #expect(all.result == .tooLarge && all.positions.isEmpty)
                    let hits = try await f.command(#"{"action":"search","terms":["COVE"],"followingPairs":1}"#,reader)
                    #expect(hits.hits == [41] && hits.positions == [41,42])
                    let more = try await f.command(#"{"action":"around","positions":[42],"precedingPairs":0,"followingPairs":2}"#,reader)
                    #expect(more.positions == [42,43,44])
                    let next = try await reader.menu()
                    #expect(next.plan.trace.calls == 4 && next.plan.trace.sources.count == 8)
                    let answer = try await f.command(#"{"action":"answer"}"#, reader)
                    #expect(answer.finished && answer.result == .answer)
                    await #expect(throws: (any Error).self) { try await reader.plan(.lookup) }
                } else {
                    #expect(all.result == .originals && all.positions.count == 48)
                }
                let final = try await reader.plan(.reply)
                let references = final.input.blocks.filter { $0.kind == .reference }
                #expect(references.count == (size == 16384 ? 8 : 96))
                #expect(references.contains { $0.text == "改成靛蓝。" })
                #expect(ContextBudget(model:f.model,purpose:.reply).accommodates(final.input))
                _ = try await f.send(final,reader:reader,answer:"靛蓝 [R85]")
            }
        }
    }

    @Test(arguments: [16_384, 32_768])
    func rollingWindowReopensWholePairsAndLimitsTheFinalDelivery(_ size: Int) async throws {
        let rows = (1...10).map { n in
            ["Direction \(n) " + String(repeating: "白鹭", count: 490),
             "Reply \(n) " + String(repeating: "倾听", count: 490)]
        }
        try await fixture(rows, window: size) { f in
            try await f.approve(1...10)
            let reader = try await f.bind()
            let tooLarge = try await f.command(#"{"action":"all"}"#, reader)
            #expect(tooLarge.result == .tooLarge && !tooLarge.finished && tooLarge.positions.isEmpty)
            for n in 1...10 {
                let receipt = try await f.command(#"{"action":"range","start":\#(n),"end":\#(n)}"#, reader)
                try #require(receipt.result == .originals && receipt.positions == [n] && !receipt.finished)
                let step = try await reader.menu().plan
                #expect(ContextBudget(model: f.model, purpose: .lookup).accommodates(step.input))
                let texts = step.input.blocks.filter { $0.kind == .reference }
                #expect(texts.count.isMultiple(of: 2))
                #expect(texts.suffix(2).map(\.text) == rows[n - 1])
                #expect(step.trace.sources.map(\.id) == texts.map(\.citation))
            }
            let clipped = try await reader.menu()
            #expect(!clipped.plan.trace.sources.contains { $0.id == "R1" })
            #expect(clipped.plan.input.applicationInstructions.contains("Folded pairs: 1"))
            #expect(!clipped.plan.trace.omissions.isEmpty)
            var revoked = await f.snapshot().state
            let slot = try #require(revoked.app.chats.firstIndex { $0.id == f.claim.chatID })
            revoked.app.chats[slot].messages.removeFirst(2)
            let changed = f.live(revoked)
            await #expect(throws: (any Error).self) { try await reader.validate(clipped.plan, in: changed) }

            let again = try await f.command(#"{"action":"answer","positions":[10,1]}"#, reader)
            #expect(again.result == .answer && again.finished && again.positions == [1,10])
            let final = try await reader.plan(.reply)
            #expect(final.trace.sources.map(\.id) == ["R1","R2","R19","R20"])
            #expect(final.dependencies.mandatory.count == 4 && final.dependencies.lookup.count == 16)
            #expect(final.input.blocks.filter { $0.kind == .reference }.map(\.text) == rows[0] + rows[9])
            #expect(ContextBudget(model: f.model, purpose: .reply).accommodates(final.input))
            #expect(final.input.blocks.contains { $0.citation == "R19" && $0.label.contains("after a gap") })
            // Once the host has accepted an answer selection, it cannot be
            // expanded again using another lookup or by rebinding the reader.
            await #expect(throws: (any Error).self) { try await reader.menu() }
            await #expect(throws: (any Error).self) { try await f.bind() }
            _ = try await f.send(final, reader: reader, answer: "Direction 1 and Direction 10 [R1] [R19]")
            let stored = await f.snapshot().state
            #expect(stored.consumedLookups(for: f.claim.run.id) == 12)
            #expect(stored.context.traces[f.claim.run.id]?.sources.map(\.id) == ["R1","R2","R19","R20"])
        }
    }

    @Test func answerSelectionNeverPromotesPreviewsOrUnopenedNumbers() throws {
        let approved: Set<Int> = [1,3,5]
        func selection(_ text: String) throws -> [[Int]] {
            let choice = try ChatReadCommand.parse(text)
            return try choice.select(count: 6, breaks: [], listed: [1,2,4], opened: approved) { _,_ in
                Issue.record("Answer selection performed a search.")
                return true
            }.groups
        }
        #expect(try selection(#"{"action":"answer"}"#).isEmpty)
        #expect(try selection(#"{"action":"answer","positions":[5,1]}"#) == [[1,5]])
        for invalid in ["[1,2]", "[1,6]", "[7]", "[0]", "[1,1]", "[]", "null"] {
            #expect(throws: (any Error).self) {
                try selection(#"{"action":"answer","positions":\#(invalid)}"#)
            }
        }
    }
}
#endif
