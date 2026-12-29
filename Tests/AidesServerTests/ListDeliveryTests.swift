#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing
import Synchronization

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ListDeliveryTests {
    enum Example: CaseIterable, Sendable {
        case key, record, field, attributed, presence
        var question: String {
            switch self {
            case .key: "In Tasks, find T42 and tell me its title."
            case .record: "Workshop 里有篇 Aides Notes 笔记叫「Kite」。请只打开这篇，把正文原样抄给我。"
            case .attributed: "What is the priority of the task named Kite?"
            case .field: "在 Workshop 的 Aides Tasks 里查标题为「Kite」的任务，告诉我优先级。"
            case .presence: "Check whether the exact title Kite appears in both Tasks and Notes. No helpers."
            }
        }
        var owners: [Flagship.Package] {
            switch self {
            case .key, .field, .attributed: [.tasks]
            case .record: [.notes]
            case .presence: [.tasks,.notes]
            }
        }
        var projection: String {
            switch self {
            case .key: #"{"items":[{"title":"Cedar"}]}"#
            case .record: #"{"items":[{"body":"Quartz"}]}"#
            case .field, .attributed: #"{"items":[{"priority":"high"}]}"#
            case .presence: #"{"matched":true}"#
            }
        }
    }

    // Older hosts could read the same unique match at three limits.
    // Recreate those real receipts from independent sessions on one claim.
    // On recovery they are three citations of one result, not three matches.
    @Test func repeatedLegacyReceiptsKeepTheirOriginalCitations() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,_,_) = try await SubagentFixture.submit(Example.attributed.question,fixture:f,solo:true)
            let store = f.service.store
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            func open(_ recovering: Bool) async throws -> TurnSession {
                try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,recovering:recovering,componentStore:store,componentHost:f.service.host)
            }
            var reads = [VerifiedEvidence.Read]()
            var uses = Set<SourceUse>()
            for limit in [1,10,50] {
                var turn = try await open(false)
                _ = try turn.prepareLookup(model:model)
                let offer = try #require(turn.offers.first { $0.op == "read_operation" })
                let args: [String:CJ] = ["filter":.object(["title":.string("Kite")]),"limit":.int(limit)]
                _ = try await turn.evaluate(RealComponentFixture.proposal(offer.handle,args),latest:latest)
                reads += try turn.evidence().checked(for:request).operations
                uses.formUnion(turn.consulted)
            }
            let checkpoint = try VerifiedEvidence(request,consulted:uses,operations:reads)
            var turn = try await open(true)
            try await turn.restore(checkpoint, latest:latest)
            #expect(!turn.needsLookup && turn.titleFieldProofs.map(\.count) == [1])
            let input = try turn.plan(.reply,model:model).input
            let references = input.blocks.filter { $0.kind == .reference }
            #expect(Set(references.map(\.citation)).count == 3)
            for ref in references {
                #expect(ref.text == Example.attributed.projection)
                #expect(input.applicationInstructions.contains("Host verification for \(ref.citation):"))
            }
            #expect(await latest().agentReceipts(claim.run.id).count == 3)
        }
    }

    @Test(arguments: [Example.field, .key, .attributed])
    func resumeUsesTheSameVerifiedOutput(_ sample: Example) async throws {
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,sources,_) = try await SubagentFixture.submit(sample.question,fixture:f,solo:true)
            let store = f.service.store
            let latest: @Sendable () async -> ServerState = { await store.snapshot() }
            let state = await latest()
            let model = try #require(state.replyProfile(for:claim.run))
            let request = try #require(state.context.requests[claim.run.id])
            let base = try ChatContextPreparation.prepare(work:claim.run,model:model,snapshot:state)
            func open(_ recovering: Bool) async throws -> TurnSession {
                try await TurnSession(request,latest:latest,work:claim.run,model:model,registry:f.registry,
                    base:base,recovering:recovering,componentStore:store,componentHost:f.service.host)
            }
            var turn = try await open(false)
            _ = try turn.prepareLookup(model:model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            let args: [String:CJ] = sample == .key ? ["ids":.array([.string("T42")])] :
                ["filter":.object(["title":.string("Kite")])]
            _ = try await turn.evaluate(RealComponentFixture.proposal(offer.handle,args),latest:latest)
            let bytes = try AppJSON.encoder().encode(turn.evidence())
            let saved = try AppJSON.decoder().decode(VerifiedEvidence.self,from:bytes)
            let original = try turn.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            var restored = try await open(true)
            try await restored.restore(saved, latest:latest)
            let reply = try restored.plan(.reply,model:model).input.blocks.filter { $0.kind == .reference }
            #expect(reply == original && reply.map(\.text) == [sample.projection])
            let conditions = ReadConditions(sample.question,operations:restored.catalog.operations,cloudLists:true)
            let predicate = try #require(conditions.recordRestriction)
            let op = try #require(restored.catalog.operations.first { $0.location == predicate.target })
            let view = CloudListView.presence(predicate)
            let record = try saved.checked(for:request)
            var read = try #require(record.operations.first { $0.operation == .read_operation })
            let rows = await latest().agentReceipts(claim.run.id)
            let text = try #require(rows.first?.1["preview"]?.text)
            let preview = try view.block(read,text:text,label:"Tasks",op:op,planning:true)
            #expect(preview.text == #"{"matched":true}"# && preview.label.contains("verified exact"))
            read.titleRestriction = nil
            let unbound = try view.block(read,text:text,label:"Tasks",op:op,planning:true)
            #expect(unbound.text == #"{"evidence":"incomplete"}"# && unbound.label == "Tasks")
            let binding = try #require(sources.first { $0.package == .tasks })
            var pending = try await open(true)
            try await f.manage("remove",["binding":.id(binding.connector)])
            await #expect(throws:(any Error).self) { try await pending.restore(saved,latest:latest) }
            #expect(await latest().agentReceipts(claim.run.id).count == 1)
        }
    }

    @Test(arguments: [true,false], [true,false])
    func unresolvedScopeIsNotAnAuthorizationFinding(_ approved: Bool, solo: Bool) async throws {
        let report = try await SubagentFixture.observe("Can you find a task titled Kite in Notes?",
            grants:approved ? "both" : "none", solo:solo, clock:.init(), noLookup:!approved) { bytes,_ in
            let envelope = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
            let rules = try #require(envelope["instructions"] as? String)
            #expect(rules.contains("At least one list was approved for this turn.") == approved)
            #expect(rules.contains("No list was read.") == approved)
            #expect(!rules.contains("Next step only.") && !rules.contains(#""spawn""#))
            return .text("Please clarify the intended source.")
        }
        #expect(report.receipts.isEmpty && report.calls.map(\.purpose) == [.reply])
        #expect(report.status == .completed)
    }

    private actor Receiver {
        let sample: Example
        let direct: Bool
        var planned = false
        var child: ContextBlock?
        init(_ sample: Example, direct: Bool) {
            self.sample = sample
            self.direct = direct
        }
        func respond(_ bytes: Data) throws -> String {
            var http = URLRequest(url: URL(fileURLWithPath:"/"))
            http.httpBody = bytes
            let frame = try Flagship.Frame(http)
            let data = try #require(JSONSerialization.jsonObject(with:bytes) as? [String:Any])
            let rules = try #require(data["instructions"] as? String)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let wire = String(decoding:bytes, as:UTF8.self).replacingOccurrences(of:"\\",with:"")
            #expect(!["T17","N17","T93","N93","2027-04-", "Drift", "Spruce",
                       #""tags":"blue""#, #""status":"open""#, #""status":"done""#].contains(where:wire.contains))
            #expect(frame.pages.isEmpty)
            if sample == .presence { #expect(!rules.contains(#""spawn""#)) }
            if !planned {
                try #require(refs.isEmpty && frame.reads.count == sample.owners.count)
                planned = true
                let jobs = try sample.owners.map { table -> [String:Any] in
                    let op = try #require(frame.reads.first { $0.name.contains(table.label) })
                    let input: [String:Any] = sample == .key ? ["ids":["T42"]] : ["filter":["title":"Kite"]]
                    return ["handle":op.handle, "input":input, direct ? "op" : "goal":direct ? "read_operation" : "Verify the requested field"]
                }
                return String(decoding:try JSONSerialization.data(withJSONObject:[direct ? "requests" : "spawn":jobs]),as:UTF8.self)
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            if rules.contains("Next step only.") {
                #expect(refs.isEmpty)
                return #"{"action":"answer"}"#
            }
            try #require(refs.count == sample.owners.count)
            for owner in sample.owners {
                let ref = try #require(refs.first { $0.label.hasPrefix(owner.label) })
                #expect(ref.text == sample.projection)
                let scalar = sample == .field || sample == .record || sample == .attributed
                #expect(rules.contains("exactly one matching record") == scalar)
                if sample == .key {
                    #expect(!wire.contains("exactTitleFilter") && !rules.contains("Host verification:"))
                }
            }
            if rules.contains("Read-only subagent") {
                try #require(!direct && refs.count == 1)
                child = refs[0]
                let report: [String:Any] = ["report":"Verified","quotes":[refs[0].text]]
                return String(decoding:try JSONSerialization.data(withJSONObject:report),as:UTF8.self)
            }
            if !direct { #expect(refs.first == child) }
            return "Reviewed."
        }
    }

    @Test(arguments: Example.allCases, [false,true])
    func parentAndChildUseOneSelection(_ example: Example, solo: Bool) async throws {
        let direct = solo || example == .presence
        let receiver = Receiver(example,direct:direct)
        let peers = Mutex<[UUID]>([])
        let result = try await SubagentFixture.run(example.question,solo:solo, setup:{ fixture,_ in
            peers.withLock { $0 = [fixture.owner,fixture.peer] }
        }) {
            try await receiver.respond($0)
        }
        #expect(await receiver.planned)
        #expect(result.status == .completed && result.answer == "Reviewed.")
        #expect(result.receipts.map(\.package).sorted() == example.owners.map(\.rawValue).sorted())
        #expect(result.calls.contains { $0.subagent != nil } == !direct)
        let state = result.snapshot
        let task = result.taskID
        let request = try #require(state.context.requests[task])
        let chat = try #require(state.app.chats.first { $0.id == request.scope.chatID })
        let answer = try #require(chat.messages.first { $0.id == task })
        #expect(state.context.pendingChatCards[task] == nil)
        #expect(state.agentReceipts(task).isEmpty)
        let cards = state.context.chatCards[task] ?? []
        #expect(cards.isEmpty)
        let trace = try #require(state.context.traces[task])
        #expect(trace.sources.filter { $0.location.position.hasPrefix("operation/") }.count == example.owners.count)
        for peer in peers.withLock({ $0 }) {
            for enabled in [false,true] {
                let message = ChatProjection.$enabled.withValue(enabled) {
                    state.projectedMessage(answer,chatID:chat.id,deviceID:peer)
                }
                #expect(message.text == "Reviewed.")
                #expect(message.presentation?.blocks.compactMap(\.componentChatID).isEmpty != false)
            }
            for card in cards {
                let accessible = try? state.chatCard(task: task,id:card.card.id,device:peer)
                print("column-card projected=1 peer=\(peer == request.deviceID) fields=\(accessible?.fields.count ?? 0)")
                #expect(accessible == nil)
            }
        }
    }

    @Test func wholeEntryRetainsItsCardButAnUnscopedLegacyLocatorCannotReopenIt() async throws {
        let result = try await SubagentFixture.run("Look up the entry titled Kite in Tasks.",grants:"tasks",solo:true) { body in
            var http = URLRequest(url: URL(fileURLWithPath:"/"))
            http.httpBody = body
            let frame = try Flagship.Frame(http)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String:Any])
            let rules = try #require(json["instructions"] as? String)
            if rules.contains("Next step only.") {
                if !frame.pages.isEmpty { return #"{"action":"answer"}"# }
                let op = try #require(frame.reads.first)
                return try RealComponentFixture.proposal(op.handle,["filter":.object(["title":.string("Kite")])])
            }
            #expect(frame.pages.count == 1)
            return "Read."
        }
        var state = result.snapshot
        let task = result.taskID
        let record = try #require(state.context.chatCards[task]?.first)
        let pin = try #require(state.context.requests[task])
        let user = pin.deviceID
        let opened = try state.chatCard(task: task, id: record.card.id, device: user)
        #expect(!opened.rows.isEmpty)
        let bytes = try AppJSON.encoder().encode(record)
        var previous = try #require(JSONSerialization.jsonObject(with: bytes) as? [String:Any])
        let oldStamp = try state.actionStamp(pin)
        #expect(oldStamp != record.stamp)
        previous["stamp"] = oldStamp
        previous["seal"] = try TaskBasis.fingerprint([TaskBasis.fingerprint(record.card),
            TaskBasis.fingerprint(record.records),oldStamp,TaskBasis.fingerprint(record.source)])
        let legacy = try AppJSON.decoder().decode(ChatCardRecord.self,
            from: JSONSerialization.data(withJSONObject: previous))
        state.context.chatCards[task] = [legacy]
        #expect(throws: (any Error).self) { try state.chatCard(task: task, id: record.card.id, device: user) }
        let chat = try #require(state.app.chats.first { $0.id == pin.scope.chatID })
        let answer = try #require(chat.messages.first { $0.id == task })
        let modern = ChatProjection.$enabled.withValue(true) {
            state.projectedMessage(answer,chatID:chat.id,deviceID:user)
        }
        #expect(modern.presentation?.blocks.compactMap(\.componentChatID).isEmpty != false)
    }
}
#endif
