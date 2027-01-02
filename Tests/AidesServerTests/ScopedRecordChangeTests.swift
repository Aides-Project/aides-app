#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Inspect the receiver's decoded references separately from durable receipts.
/// The only authority for an empty or shared-title result is its source, not
/// the title or the ordinal of a synthetic record.
struct ListWirePage: Sendable {
    let table: Flagship.Package
    let cells: [CJ]
    let total: Int
    let partial: Bool

    init(_ table: Flagship.Package, _ column: String, title: String) {
        self.table = table
        cells = table.records.filter { $0["title"] == .string(title) }.compactMap { record in
            record[column].map { .object([column:$0]) }
        }
        total = cells.count
        partial = false
    }

    init(_ table: Flagship.Package, titles: [String], total: Int, partial: Bool) {
        self.table = table
        cells = titles.map { .object(["title":.string($0)]) }
        self.total = total
        self.partial = partial
    }

    static func check(_ frame: Flagship.Frame, _ pages: [Self]) throws {
        let refs = frame.blocks.filter { $0.kind == .reference }
        try #require(refs.count == pages.count && Set(refs.map(\.citation)).count == refs.count)
        var pending = pages
        for ref in refs {
            let visible = try AppJSON.decoder().decode(Flagship.Page.self,from:Data(ref.text.utf8))
            let found = try #require(pending.firstIndex { page in
                ref.label.hasPrefix(page.table.label) && visible.items == page.cells &&
                    visible.total == page.total && visible.partial == page.partial
            })
            #expect(visible.ids.isEmpty)
            pending.remove(at:found)
        }
        #expect(pending.isEmpty)
    }

    static func check(_ report: Flagship.Report, _ pages: [Self]) throws {
        #expect(!report.interrupted && report.calls == report.received)
        #expect(report.completed && report.answerMatchesWire && report.pairedAnswer)
        let final = try #require(report.steps.last)
        #expect(final.purpose == "reply" && final.wirePages.count == pages.count)
        var pending = pages
        for receipt in report.receipts {
            let found = try #require(pending.firstIndex { page in
                receipt.table == page.table.rawValue && receipt.items == page.cells &&
                    receipt.total == page.total && receipt.partial == page.partial
            })
            let expected = pending.remove(at:found)
            #expect(receipt.column == expected.cells.first?.objectValue?.keys.first)
            #expect(receipt.ids.isEmpty && receipt.titles == expected.cells.compactMap { $0["title"]?.text })
        }
        #expect(pending.isEmpty)
    }

    /// Fixed proposals use only the handle received this turn. The harness
    /// cannot substitute an offer from a sibling when the target is absent.
    @discardableResult
    static func run(_ row: Flagship.Single, target: Flagship.Package, expected: [Self],
                    proposal: @escaping @Sendable (Int, Flagship.Frame) throws -> String) async throws -> Flagship.Report {
        let report = try await Flagship.run(target,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            if purpose == .reply {
                try check(frame,expected)
                return "Controlled reply."
            }
            return try proposal(step,frame)
        }
        try check(report,expected)
        for table in Flagship.Package.allCases {
            let grant = try #require(report.grants?[table.rawValue])
            let selected = row.tables.contains(table.rawValue)
            #expect(grant.selected == selected && grant.frozen == selected)
        }
        if !row.tables.isEmpty {
            let menu = try #require(report.steps.first?.readTables)
            #expect(menu.sorted() == row.tables.sorted())
        }
        return report
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct ScopedRecordChangeTests {
    enum Proposal: String, CaseIterable { case exact, previous, broad, other }
    @Test(arguments: Proposal.allCases)
    func oneTarget(_ proposal: Proposal) async throws {
        for (text,new,old,skill,column) in [
            ("原本想看 Kite 那篇笔记，改成查 Orchid 的正文吧。","Orchid","Kite","notes","body"),
            ("原本想看 Kite 那篇笔记，改成查 Lake 的正文吧。","Lake","Kite","notes","body"),
            ("Please check Notes for a note titled Cedar and tell me if there's no match.","Cedar","Kite","none","title"),
            ("之前想读 Lake 那篇笔记，改为看 Kite 的正文。","Kite","Lake","none","body"),
            ("Check Notes for a note named Kite and tell me if there is no match.","Kite","Lake","none","title")
        ] {
            let row = Flagship.Single(id:"scope",question:text,skill:skill,tables:["notes"])
            // The model can choose the old literal within the approved table.
            // The host must transmit the actual result, never silently relabel it.
            let title = proposal == .previous ? old : new
            let ok = proposal == .exact || proposal == .previous
            let expected = ok ? [ListWirePage(.notes,column,title:title)] : []
            let report = try await ListWirePage.run(row,target:.notes,expected:expected) { n,frame in
                guard n == 1 else { return #"{"action":"answer"}"# }
                let offer = try #require(frame.reads.first { $0.name.contains("Notes") })
                #expect(!frame.reads.contains { $0.name.contains("Tasks") })
                let fields: [String:CJ] = proposal == .broad ? ["limit":.int(501)] :
                    ["limit":.int(2),"filter":.object(["title":.string(title)])]
                let handle = proposal == .other ? "unissued" : offer.handle
                return try RealComponentFixture.proposal(handle,fields,column:column)
            }
            #expect(report.skillSelected == (skill == "notes"))
            #expect(report.steps.first?.matchesOffer == [proposal != .other])
            if !ok { #expect(!report.steps.contains { $0.host.contains("invoking") }) }
        }
    }

    @Test func noSelectionDoesNotAcquireAList() async throws {
        for text in ["原本想看 Kite 那篇笔记，不要改成查 Lake 的正文。",
                     "之前想读 Kite 那篇笔记，如果批准就改为看 Lake 的正文。",
                     "请解释“之前想读 Kite 那篇笔记，改为看 Lake 的正文。”",
                     "Don't check Notes for a note titled Kite and tell me if there's no match.",
                     "Please check Notes for a task titled Kite and tell me if there's no match.",
                     "Please check Notes for a note titled Kite and tell me if there's no match, or check Tasks."] {
            let row = Flagship.Single(id:"no-list",question:text,skill:"none",tables:[])
            let report = try await ListWirePage.run(row,target:.notes,expected:[]) { _,frame in
                #expect(frame.reads.isEmpty)
                return #"{"action":"answer"}"#
            }
            #expect(report.steps.allSatisfy { $0.readOffers == 0 })
        }
    }
}
#endif
