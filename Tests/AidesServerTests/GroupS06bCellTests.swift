import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct GroupS06bCellTests {
    func cell(_ type: Int) throws -> LarkCell {
        let field = CJ.object(["field_id":.string("fldA"),"field_name":.string("Task"),"type":.int(type),
                                "property":.object(["options":.array([
                                    .object(["id":.string("opA"),"name":.string("Today")]),
                                    .object(["id":.string("opB"),"name":.string("Tomorrow")])
                                ])])])
        return try LarkCell(column:LarkColumn(field),selfID:"ou_self")
    }

    @Test func textEditsNeverFlattenRichOrUnknownContent() throws {
        let item = try cell(1)
        let text = CJ.object(["type":.string("text"),"text":.string("会议")])
        #expect(item.matches(.array([text]), .string("会议")))
        #expect(item.plain(.array([text,.object(["type":.string("mention")])])) == nil)
        #expect(item.plain(nil) == nil)
        #expect(throws: (any Error).self) { try item.encode("  ") }
        #expect(throws: (any Error).self) { try item.encode("a\u{202e}b") }
        #expect(throws: (any Error).self) { try item.encode(String(repeating:"a",count:4097)) }
    }

    @Test func exactValueTypesAndSelectionIDs() throws {
        #expect(try cell(2).encode("-12.5") == .number(-12.5))
        #expect(try cell(3).encode("opA") == .string("Today"))
        #expect(try cell(4).matches(.array([.string("Tomorrow"),.string("Today")]),cell(4).encode("opA,opB")))
        #expect(try cell(5).encode("1800000000000") == .int(1800000000000))
        #expect(try cell(7).encode("false") == .bool(false))
        #expect(try cell(11).encode("me") == .array([.object(["id":.string("ou_self")])]))
        #expect(try cell(11).plain(.array([.object(["id":.string("ou_other")])])) == nil)
        #expect(try cell(20).plain(.string("Computed")) == "Computed")
        for (kind,value) in [(2,"Infinity"),(2,"3.141592653589793"),(3,"Today"),(4,"opA,opA"),
                             (5,"2026-11-09"),(7,"yes"),(11,"ou_other"),(20,"formula"),(17,"link")] {
            #expect(throws: (any Error).self) { try cell(kind).encode(value) }
        }
    }
}
