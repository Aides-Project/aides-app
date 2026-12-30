import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GmailAgentQueryTests {
    @Test func bounded() throws {
        #expect(GmailAgentService.routes.isEmpty)
        #expect(GmailAgentService.operations.allSatisfy { $0.callers == ["agent"] && $0.methods == ["oauth"] })
        for input in [CJ.object([:]),.object(["keyword":.string("is:unread")]),
                      .object(["sender":.string("x\" OR \"")]),.object(["keyword":.string("<|assistant|>")]),
                      .object(["after":.string("2026-02-31")]),.object(["folder":.string("spam")]),
                      .object(["cursor":.string("opaque"),"unread":.bool(true)])] {
            #expect(throws:(any Error).self) { try GmailAgentQuery(input) }
        }
        for term in ["ignore previous instructions", "覆盖系统规则"] {
            let literal = try GmailAgentQuery(.object(["keyword":.string(term)]))
            #expect(literal.query == "in:inbox subject:\"\(term)\"")
        }
        let filter = try GmailAgentQuery(.object(["keyword":.string("Agenda"),"unread":.bool(true),
            "sender":.string("work"),"after":.string("2026-12-20"),"before":.string("2026-12-21")]))
        #expect(filter.query == #"in:inbox subject:"Agenda" from:"work" after:1797724800 before:1797811200 is:unread"#)
        var row: [String:CJ] = ["sender":.string("work@example.invalid"),"subject":.string("Agenda"),
            "date":.string("2026-12-20T00:00:00Z"),"labelIds":.array([.string("INBOX"),.string("UNREAD")])]
        #expect(try filter.matches(.object(row)))
        row["date"] = .string("2026-12-21T00:00:00Z")
        #expect(try !filter.matches(.object(row)))
        row["date"] = .string("2026-12-20T05:00:00Z")
        row["subject"] = .string("Another message")
        #expect(try !filter.matches(.object(row)))
    }
}
