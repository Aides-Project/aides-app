#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

@Suite(.enabled(if: RealComponentFixture.enabled))
struct SubagentRevisionTests {
    // Released synthetic regression. Replay the original proposal verbatim.
    static let question = """
    Can you have two people independently check these sheets, then tell me whether to approve the revised print order? Our all-in cap is $600. Both attachments were called “Booth print quote”. Please make it easy to trace each number to the right revision.
    Rev 2, Monday: 80 posters at $5.50 each, setup $45, delivery $35. Tax is 10% on posters and setup only.
    Rev 3, Tuesday, replaces Rev 2: 90 posters at $5 each, setup waived, delivery $60. Tax is 10% on posters only. The team needs at least 85 posters.
    """
    static let proposal = #"{"spawn":[{"goal":"Verify the earlier quote’s itemized total, taxable base, tax and compliance with the budget and quantity requirements. Identify the revision and date.","source":"I1"},{"goal":"Independently verify the revised quote’s itemized total, taxable base, tax and compliance with the budget and quantity requirements. Identify the revision and date.","source":"I2"}]}"#

    @Test func preserveFullRevisionHeaders() async throws {
        let input = SubagentMessage(Self.question)
        let menu = try JSONDecoder().decode([[String: String]].self, from: Data(input.menu.utf8))
        try #require(menu.count == 2)
        #expect(menu[0]["preview"]?.hasPrefix("Rev 2, Monday:") == true)
        #expect(menu[1]["preview"]?.hasPrefix("Rev 3, Tuesday, replaces") == true)
        #expect(!input.allows(goal: "Verify Tuesday", source: "I1"))
        #expect(!input.allows(goal: "Use setup $45", source: "I2"))
        let assignments = try #require(try SubagentProtocol.spawn(Self.proposal, local: false))
        for job in assignments {
            #expect(input.allows(goal: job.goal, source: job.source))
        }
        let result = try await SubagentFixture.historicalRun(Self.question, grants: "none") { body in
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(object["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            #expect(wire.contains("$600"))
            if rules.contains("\"spawn\"") { return Self.proposal }
            if rules.contains("Read-only subagent") {
                let old = wire.contains("earlier quote")
                // The trailing condition is inside Rev 3. The parent can
                // compare both quantities without copying it into Rev 2.
                #expect(wire.contains("at least 85 posters") != old)
                #expect(wire.contains("Rev 2, Monday: 80 posters at $5.50 each, setup $45, delivery $35.") == old)
                #expect(wire.contains("Rev 3, Tuesday, replaces Rev 2: 90 posters at $5 each, setup waived, delivery $60.") != old)
                #expect(!wire.contains(old ? "Tuesday" : "Monday"))
                #expect(wire.contains("Tax is 10% on posters and setup only.") == old)
                #expect(wire.contains("Tax is 10% on posters only.") != old)
                return old
                    ? #"{"report":"Rev 2: 440 + 45 = 485 taxable, tax 48.50, plus delivery 35 = 568.50. 80 posters. No verified minimum here.","quotes":["Rev 2, Monday: 80 posters","setup $45","10% on posters and setup only"]}"#
                    : #"{"report":"Rev 3: 450 taxable, tax 45, plus 60 = 555. Both limits met.","quotes":["Rev 3, Tuesday","90 posters at $5","10% on posters only"]}"#
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            #expect(wire.contains("at least 85 posters"))
            #expect(wire.contains("568.50") && wire.contains("555"))
            return "Rev 3 meets both constraints. No order was placed."
        }
        #expect(result.status == .completed && result.receipts.isEmpty)
        let rows = try #require(result.events.last?.subagents)
        #expect(rows.map(\.sourceOrdinal) == [1, 2])
        #expect(rows.map(\.stage) == [.completed, .completed])
        #expect(result.calls.compactMap { $0.subagent?.id }.count == 2)
    }
}
#endif
