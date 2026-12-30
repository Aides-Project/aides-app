#if DEBUG
import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Script the proposal, never the evidence. The caller owns the fixture
/// grant. Only use values the synthetic transport actually received.
actor ColumnChecks {
    typealias Table = Flagship.Package
    let columns: [Table:String]
    let names: [Table:String]
    let grants: Set<Table>
    let solo: Bool
    let failure: String?
    let split: Bool
    var proposed = Set<Table>()
    var delivered = [Table:[CJ]]()
    var child = [Table:[CJ]]()
    var menus = [Set<Table>]()

    init(_ columns: [Table:String], grants: Set<Table>, solo: Bool,
         names: [Table:String] = [:], failure: String? = nil, split: Bool = false) {
        self.columns = columns
        self.grants = grants
        self.solo = solo
        self.names = names
        self.failure = failure
        self.split = split
    }

    func receive(_ body: Data, stream: Bool = true) throws -> String {
        var request = URLRequest(url:URL(fileURLWithPath:"/"))
        request.httpBody = body
        let frame = try Flagship.Frame(request,expectsStream:stream)
        let obj = try #require(JSONSerialization.jsonObject(with:body) as? [String:Any])
        let rules = try #require(obj["instructions"] as? String)
        #expect(!rules.contains("titleReads") && !rules.contains("exactTitleFilter"))
        let wire = String(decoding:body,as:UTF8.self)
        #expect(!Table.allCases.flatMap(\.ids).contains(where:wire.contains))
        if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
        if !frame.reads.isEmpty {
            let offers = try frame.reads.map { offer in
                let table = try #require(Table.allCases.first { offer.name.contains($0.label) })
                return (table,offer)
            }
            let menu = Set(offers.map { $0.0 })
            #expect(menu == grants)
            menus.append(menu)
            var jobs = [CJ]()
            for (table,op) in offers where !proposed.contains(table) {
                guard let column = columns[table] else { continue }
                var fields: [String:CJ] = [
                    "handle":.string(op.handle),
                    "input":.object(["filter":.object(["title":.string(names[table] ?? "Kite")]),"limit":.int(1)]),
                    "column":.string(column)
                ]
                fields[solo ? "op" : "goal"] = .string(solo ? "read_operation" : "Verify " + table.label)
                if let failure, jobs.count + 1 == columns.count {
                    switch failure {
                    case "field": fields["column"] = .string("undeclared")
                    case "handle": fields["handle"] = .string("expired")
                    case "page": fields["input"] = .object(["limit":.int(101)])
                    case "revision": fields["input"] = .object(["limit":.int(1),"revision":.int(-1)])
                    default: throw Flagship.Failure.invalidFiles
                    }
                }
                proposed.insert(table)
                jobs.append(.object(fields))
                if split { break }
            }
            if jobs.isEmpty { return #"{"action":"answer"}"# }
            return try SubagentProtocol.json(CJ.object([solo ? "requests" : "spawn":.array(jobs)]))
        }
        if rules.contains("Next step only.") { return #"{"action":"answer"}"# }
        let delegated = rules.contains("Read-only subagent")
        let references = frame.blocks.filter { $0.kind == .reference }
        let expected = failure == nil ? columns.keys.filter { grants.contains($0) }.count : 0
        #expect(references.count == (delegated ? 1 : expected))
        #expect(Set(references.map(\.citation)).count == references.count)
        for ref in references {
            let table = try #require(Table.allCases.first { ref.label.contains($0.label) })
            let column = try #require(columns[table])
            let page = try AppJSON.decoder().decode(Flagship.Page.self,from:Data(ref.text.utf8))
            #expect(page.ids.isEmpty && !page.partial && page.items.count == page.total)
            #expect(page.items.allSatisfy { $0.objectValue?.count == 1 && $0[column] != nil })
            let actual = page.items.compactMap { $0[column] }
            let literal = names[table] ?? "Kite"
            let verified = RealComponentFixture.emptyLists.contains(table) ? [] : table.records.filter { $0["title"] == .string(literal) }.compactMap { $0[column] }
            #expect(actual == verified)
            if delegated { child[table] = actual }
            else { delivered[table] = actual }
        }
        if delegated {
            let source = try #require(references.first)
            return try SubagentProtocol.json(CJ.object(["report":.string("Verified"),"quotes":.array([.string(source.text)])]))
        }
        return "Reviewed."
    }
}

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentSelectorTests {
    @Test(arguments:[false,true],["handle","field","revision","page"])
    func invalidSecondSelectorFailsBeforeBothReads(_ solo: Bool, _ fault: String) async throws {
        for route in [SubagentFixture.Route.subscription,.openai] {
            let check = ColumnChecks([.notes:"body",.tasks:"status"],grants:[.notes,.tasks],solo:solo,failure:fault)
            let report = try await SubagentFixture.observe("请两位助手分别核实任务和笔记。",
                grants:"both",solo:solo,clock:.init(),billing:route) { body,_ in
                .text(try await check.receive(body,stream:route == .subscription))
            }
            let proposed = await check.proposed
            #expect(proposed.count == 2)
            #expect(report.receipts.isEmpty && report.calls.allSatisfy { $0.subagent == nil })
            #expect(await check.delivered.isEmpty)
        }
    }
}
#endif
