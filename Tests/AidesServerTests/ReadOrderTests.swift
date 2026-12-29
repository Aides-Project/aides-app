#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if:RealComponentFixture.enabled))
struct ReadOrderTests {
    // Both tables really contain this title. The proposal includes the
    // correct value and limit, but cannot supply a missing user decision.
    static let ask = "Two workspaces have Tasks lists. Ask me which one before looking up the priority of the task named Kite."
    static let direct = "Look up the priority of Kite in Tasks."

    @Test(arguments:[SubagentFixture.Route.openai, .subscription], [true,false])
    func anApprovedOperationStillWaitsForTheUsersChoice(_ route:SubagentFixture.Route, _ pending:Bool) async throws {
        let request = pending ? Self.ask : Self.direct
        let result = try await SubagentFixture.observe(request,grants:"both",solo:true,clock:.init(),billing:route) { data,_ in
            var http = URLRequest(url:URL(fileURLWithPath:"/"))
            http.httpBody = data
            let frame = try Flagship.Frame(http,expectsStream:route == .subscription)
            let json = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            let instructions = try #require(json["instructions"] as? String)
            let refs = frame.blocks.filter { $0.kind == .reference }
            if instructions.contains("Next step only.") {
                if frame.blocks.contains(where: { $0.text.contains(#""matched":true"#) }) {
                    return .text(#"{"action":"answer"}"#)
                }
                #expect(frame.reads.count == (pending ? 0 : 1))
                guard let op = frame.reads.first(where: { $0.name.contains("Tasks") }) else {
                    return .text(#"{"action":"answer"}"#)
                }
                return .text(try RealComponentFixture.proposal(op.handle,[
                    "filter":.object(["title":.string("Kite")]), "limit":.int(1)
                ]))
            }
            if pending {
                #expect(refs.isEmpty)
                #expect(instructions.contains("Ask the user for the pending choice"))
                return .text("Which workspace?")
            }
            #expect(refs.map(\.text) == [#"{"items":[{"priority":"high"}]}"#])
            return .text("High.")
        }
        #expect(result.receipts.map(\.package) == (pending ? [] : ["tasks"]))
        #expect(result.status == .completed)
        if pending { #expect(!result.calls.contains { $0.purpose == .lookup }) }
    }

    @Test func orderIsCheckedBeforeExtractionAndSurvivesNarrowing() async throws {
        let holds = [
            Self.ask, "Before checking the title in Notes, ask me which list I mean.",
            "Let me pick the source first, then read the other list.",
            "查询条目之前，请先向我确认工作区。", "先问我用哪个清单，再去查状态。"
        ]
        for text in holds {
            #expect(ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(text)))
        }
        for text in [
            Self.direct, "Look up the priority. If it is missing, ask me which account to try next.",
            "Read the row, then ask me before paying.", "If the title is missing, ask me.",
            "Translate “Ask me which one before reading the list.”",
            "如果找不到，再问我该怎么办。", "查完以后再问我。", "把“请先问我再查”翻译成英文。"
        ] {
            #expect(!ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(text)))
        }
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,sources,_) = try await SubagentFixture.submit(Self.direct,fixture:f,solo:true)
            let state = await f.service.store.snapshot()
            let basis = try #require(state.context.requests[claim.run.id]?.basis)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding,package:package,state:state,basis:basis,offset:0)
                return try #require(ops.first(where:ReadConditions.pagedList))
            }
            let tasks = try #require(lists.first { $0.component == "Tasks" })
            let notes = try #require(lists.first { $0.location != tasks.location })
            let args = CJ.object(["filter":.object(["title":.string("Kite")]),"limit":.int(1)])
            for order in [lists,Array(lists.reversed()),[tasks]] {
                var immediate = ReadConditions(Self.direct,operations:order,cloudLists:true)
                #expect(immediate.permitsPage(tasks,input:args))
                #expect(!immediate.permitsPage(tasks,input:.object([:])))
                #expect(!immediate.permitsPage(notes,input:args))
                #expect(!immediate.permitsPage(tasks,input:.object(["filter":.object(["title":.string("Pine")])])))
                let hold = immediate.revision(Self.ask,operations:order)
                immediate.narrow(to:hold,readOnly:true)
                #expect(immediate.pendingChoice)
                #expect(!immediate.permitsSource(.read_operation,tasks.location))
                #expect(!immediate.permitsPage(tasks,input:args))
                let repeatOrder = ReadConditions(Self.direct,operations:order,cloudLists:true)
                immediate.narrow(to:repeatOrder,readOnly:true)
                #expect(immediate.forbidden && immediate.pendingChoice)
            }
            let wrong = ReadConditions(Self.direct,operations:[notes],cloudLists:true)
            #expect(!wrong.permitsPage(notes,input:args))
        }
    }
}
#endif
