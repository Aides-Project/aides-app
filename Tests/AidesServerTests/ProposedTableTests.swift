import AidesCore
import Testing
@testable import AidesServer

struct ProposedTableTests {
    @Test func negotiatedTablesKeepTypesAndDowngradeIndividually() throws {
        let offer = PresentationOffer(kinds: ["table"], sources: ["R1"])
        let answer = offer.header + "\n" + #"""
        {"summary":"Values","blocks":[
          {"kind":"table","fallback":"Example","payload":{"columns":["Name","Value (USD)"],"rows":[["Example",10],[true,null]],"totalRows":8}},
          {"kind":"table","fallback":"Ragged","payload":{"columns":["Name"],"rows":[[]]}},
          {"kind":"table","fallback":"Extra","payload":{"columns":["Name"],"rows":[],"artifact":"bad"}},
          {"kind":"table","fallback":"Claim","source":"R1","payload":{"columns":["Name"],"rows":[]}}
        ]}
        """#
        let reply = PresentationProposal.parse(answer, offer: offer)
        let presentation = try #require(reply.materialize(MessageBlock.proposedTable))
        #expect(presentation.blocks.map(\.kind) == ["table", "fallback", "fallback", "fallback"])
        let payload = try #require(presentation.blocks.first?.payload)
        let table = try #require(ChatTable(payload))
        #expect(table.columns == ["Name", "Value (USD)"])
        #expect(table.rows == [[.string("Example"), .number(10)], [.bool(true), .null]])
        #expect(table.totalRows == 8)
        var block = try #require(reply.blocks.first)
        block.source = "R1"
        #expect(MessageBlock.proposedTable(block) == nil)
    }
}
