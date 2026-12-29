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
}
#endif
