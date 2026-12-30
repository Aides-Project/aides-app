#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.enabled(if: RealComponentFixture.enabled))
struct SubagentQuoteTests {
    @Test func retainRevisionsTotalsAndLimitsOnTheSubscriptionWire() async throws {
        let prompt = """
        Compare these two offers. Give the price after tax for each. Do not buy anything.

        Quote A, Rev 2
        Spruce charges 800 per unit for 5 units.
        Tax rate: 7.5%. Freight: 100 after tax.

        Quote B, Rev 3
        Willow charges 820 per unit for 5 units.
        Tax rate: 4%. Freight: 30 after tax.

        Shared budget: 4300. Give a recommendation and flag the exception.
        """
        let blocks = prompt.components(separatedBy: "\n\n")
        try #require(blocks.count == 4)
        let pair = try ReviewedPair.make(blocks[0] + "\n" + blocks[3], blocks[1], blocks[2])
        let result = try await SubagentFixture.runPair(pair) { body in
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(json["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            #expect(frame.reads.isEmpty)
            if rules.contains("Inline comparison planner") {
                #expect(wire.contains("I1") && wire.contains("I2") && !wire.contains("4300"))
                return #"{"spawn":[{"source":"I2","focus":"requirements"},{"source":"I1","focus":"requirements"}]}"#
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            #expect(wire.contains("4300") && wire.contains("Do not buy anything"))
            if rules.contains("Read-only subagent") {
                let a = wire.contains("Spruce")
                for bit in ["Quote A, Rev 2", "800 per unit", "7.5%", "100 after tax"] {
                    #expect(wire.contains(bit) == a)
                }
                for bit in ["Quote B, Rev 3", "Willow", "820 per unit", "4%", "30 after tax"] {
                    #expect(wire.contains(bit) != a)
                }
                return a ? #"{"report":"4000 + 300 + 100 = 4400 exceeds cap.","quotes":["Spruce charges 800","7.5%","100 after tax"]}"#
                    : #"{"report":"4100 + 164 + 30 = 4294 fits.","quotes":["Willow charges 820","4%","30 after tax"]}"#
            }
            #expect(wire.contains("4400 exceeds cap") && wire.contains("4294 fits"))
            #expect(wire.contains("Quote A, Rev 2") && wire.contains("Quote B, Rev 3"))
            return "Willow Rev 3 fits at 4294. Spruce Rev 2 exceeds the 4300 budget by 100."
        }
        #expect(result.status == .completed && result.receipts.isEmpty)
        let rows = try #require(result.events.last?.subagents)
        #expect(rows.map(\.sourceOrdinal) == [1, 2])
        #expect(rows.allSatisfy { $0.stage == .completed })
        #expect(result.calls.compactMap { $0.subagent?.id }.count == 2)
    }
}
#endif
