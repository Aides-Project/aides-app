import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct VerifiedReplyTableTests {
    @Test func hostSelectsLabelsAndCountsWithoutAcceptingProposedValues() throws {
        let csv = "month,category,amount\nJan,food,10\nJan,books,15\nFeb,food,20\nFeb,books,\n"
        let table = try #require(VerifiedReplyTable(csv: csv))
        let proposal = CJ.object(["kind": .string("line"), "title": .string("Fake")])
        let chart = try #require(table.chart(proposal))
        #expect(chart["sample"] == .bool(false))
        #expect(chart["title"] == .string("amount · month"))
        #expect(chart["points"]?.arrayValue?.last?["y"] == nil)
        #expect(chart["points"]?.arrayValue?.first?["y"] == .number(10))
        #expect(table.chart(.object(["kind": .string("line"), "points": .array([])])) == nil)
        #expect(table.chart(.object(["kind": .string("donut")])) == nil)
        #expect(VerifiedReplyTable(csv: String(decoding: table.csv, as: UTF8.self))?.rows == table.rows)
    }

    @Test func malformedDataOrFormulasFailClosed() {
        for bad in ["  =HYPERLINK()", "＋SUM()", "@test", "-secret", "=", "\u{202E}evil"] {
            #expect(VerifiedReplyTable(csv: "key,value\n\(bad),1") == nil)
        }
        #expect(VerifiedReplyTable(csv: "label,label\nx,y") == nil)
        let proposal = CJ.object(["kind": .string("line")])
        #expect(VerifiedReplyTable(csv: "label,n\nx,-1")?.chart(proposal) != nil)
        for rows in ["x,NaN","x,1e309","x,1\nx,2","x,1\ny"] {
            #expect(VerifiedReplyTable(csv: "label,n\n" + rows)?.chart(proposal) == nil)
        }
    }

    @Test func storageResultsCannotPromotePartialPagesOrInternalIdentifiers() throws {
        let row: CJ = .object(["id": .string("secret"), "version": .number(3), "day": .string("Mon"), "min": .number(5)])
        let items: CJ = .array([row])
        #expect(VerifiedReplyTable(storage: .object(["items":items,"total":.number(2)])) == nil)
        #expect(VerifiedReplyTable(storage: .object(["items":items,"total":.number(1),"partial":.bool(true)])) == nil)
        let table = try #require(VerifiedReplyTable(storage: .object(["items":items,"total":.number(1)])))
        #expect(table.columns == ["day", "min"])
        #expect(!String(decoding: table.csv, as: UTF8.self).contains("secret"))
        let group: CJ = .object(["key":.string("Travel"),"sum":.string("3.21"),"total":.number(2)])
        #expect(VerifiedReplyTable(storage: .object(["groups":.array([group]), "total":.number(3)])) == nil)
        let grouped = try #require(VerifiedReplyTable(storage: .object(["groups":.array([group]), "total":.number(2)])))
        #expect(grouped.rows == [["Travel","3.21"]])
    }
}
