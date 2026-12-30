#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.enabled(if: RealComponentFixture.enabled))
struct SubagentTwoListTests {
    private static let english = "Have one assistant read Tasks and a second read Notes. Page through each list two records at a time. Report all titles, grouped into shared and unique. Do not include other columns."
    private static let chinese = "请两位助手分别查 Tasks 和 Notes 的全部标题，每页两条。列出两表都有的标题，另列出各自特有的标题。不用给我正文。"
    private static let exclusion = "List titles in Tasks and Notes. Use pages of two. Exclude other fields."

    @Test(arguments:["tasks","notes","both"],[false,true])
    func verifiedEmptyListsAreEvidence(_ empty: String, solo: Bool) async throws {
        let sources = Set(Flagship.Package.allCases)
        let emptyLists = Set(sources.filter { empty == "both" || $0.rawValue == empty })
        let check = ColumnChecks([.tasks:"title",.notes:"title"],grants:sources,solo:solo)
        let report = try await RealComponentFixture.$emptyLists.withValue(emptyLists) {
            try await SubagentFixture.run(Self.english,solo:solo) { try await check.receive($0) }
        }
        #expect(report.status == .completed && report.receipts.count == 2)
        let delivered = await check.delivered
        for table in sources {
            #expect(delivered[table] == (emptyLists.contains(table) ? [] : [.string("Kite")]))
        }
    }

    /// Exercise the same question and storage adapters with and without a
    /// team. Only the transport is scripted. Compare each citation before
    /// and after synthesis, even if the two continuations finish out of order.
    private actor Comparison {
        let solo: Bool
        var planned = 0
        var delegated = [String: ContextBlock]()

        init(solo: Bool) { self.solo = solo }

        private func plan(_ frame: Flagship.Frame) throws -> String {
            if planned == 2 { return #"{"action":"answer"}"# }
            if planned == 1 { try #require(solo) }
            let jobs = try Flagship.Package.allCases.map { table -> [String: Any] in
                let offer = try #require(frame.reads.first { $0.name.contains(table.label) })
                if solo {
                    return ["op": "read_operation", "handle": offer.handle, "input": ["limit": 2, "offset": planned * 2]]
                }
                return ["goal": "Verify \(table.label) coverage", "handle": offer.handle, "input": ["limit": 2]]
            }
            planned += 1
            let key = solo ? "requests" : "spawn"
            let data = try JSONSerialization.data(withJSONObject: [key: jobs])
            return String(decoding: data, as: UTF8.self)
        }

        func respond(_ body: Data) throws -> String {
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(payload["instructions"] as? String)
            let wire = String(decoding: body, as: UTF8.self)
            let refs = frame.blocks.filter { $0.kind == .reference }
            #expect(frame.pages.allSatisfy { $0.ids.isEmpty })
            #expect(!rules.contains("The user forbids lookup"))
            let privateValues = Flagship.Package.allCases.flatMap(\.ids) + ["Quartz", "Drift", "Spruce", "2027-04-0"]
            for value in privateValues { #expect(!wire.contains(value)) }
            let unescaped = wire.replacingOccurrences(of: "\\", with: "")
            for pair in [#""status":"open""#, #""status":"done""#, #""tags":"red""#, #""tags":"blue""#,
                         #""priority":"high""#, #""priority":"normal""#, #""source":{}"#] {
                #expect(!unescaped.contains(pair))
            }
            // A coordinator can stop the team but cannot propose another read.
            if rules.contains("Subagent coordinator") {
                #expect(!solo && planned == 1 && refs.isEmpty && frame.offers.isEmpty)
                return #"{"action":"wait"}"#
            }
            if !frame.reads.isEmpty || Flagship.Frame.isLookup(rules) {
                #expect(refs.isEmpty)
                return try plan(frame)
            }

            let child = rules.contains("Read-only subagent")
            #expect(Set(refs.map(\.citation)).count == refs.count)
            var rows = [String: Set<String>]()
            for ref in refs {
                let table = try #require(Flagship.Package.allCases.first { ref.label.lowercased().hasPrefix($0.rawValue) })
                let page = try JSONDecoder().decode(CJ.self, from: Data(ref.text.utf8))
                let values = try #require(page["items"]?.arrayValue)
                #expect(values.allSatisfy { $0.objectValue?.count == 1 && $0["title"]?.stringValue != nil })
                let titles = values.compactMap { $0["title"]?.stringValue }
                #expect(page["total"] == .int(3) && page["partial"] == .bool(true))
                #expect(titles == Array(table.titles.prefix(2)) || titles == [table.titles[2]])
                rows[table.rawValue, default: []].formUnion(titles)
                if child {
                    if let prior = delegated[ref.citation] { #expect(prior == ref) }
                    delegated[ref.citation] = ref
                } else if !solo {
                    #expect(delegated[ref.citation] == ref)
                }
            }
            if child {
                try #require(!solo && rows.count == 1 && frame.offers.isEmpty)
                let table: Flagship.Package = wire.contains("Verify Tasks coverage") ? .tasks : .notes
                let other: Flagship.Package = table == .tasks ? .notes : .tasks
                for title in other.titles.dropFirst() { #expect(!wire.contains(title)) }
                #expect(rows[table.rawValue] == Set(table.titles.prefix(refs.count == 1 ? 2 : 3)))
                #expect(rules.contains(#"{"read":"next"}"#) == (refs.count == 1))
                if refs.count == 1 {
                    #expect(!wire.contains(table.titles[2]))
                    return #"{"read":"next"}"#
                }
                try #require(refs.count == 2)
                return #"{"report":"Final page checked","quotes":["\#(table.titles[2])"]}"#
            }
            try #require(refs.count == 4)
            let tasks = try #require(rows["tasks"])
            let notes = try #require(rows["notes"])
            return [tasks.intersection(notes), tasks.subtracting(notes), notes.subtracting(tasks)]
                .map { $0.sorted().joined(separator: ", ") }.joined(separator: " / ")
        }
    }

    @Test(arguments: [
        SubagentTwoListTests.english, SubagentTwoListTests.chinese, SubagentTwoListTests.exclusion,
        "两位助手分头从头到尾读一遍任务和笔记的标题。每次只能读两条。两张清单里各有几个标题？共有的标题是什么？别给我别的字段。",
        "从头到尾核对笔记和任务的标题。每页只取两条。各有多少个标题？哪些是共同标题？",
        "Ask one assistant per list. Read Notes and Tasks until the last page, two entries per page. Give me only titles found on exactly one list and label which one. No bodies or statuses.",
        "分别查任务和笔记的全部标题，每次两条，翻到末页。列出共同标题。",
        "List titles in Notes and Tasks. Two rows per page. Through the last page.",
        "Check all titles in Notes and Tasks. Use 2 rows per page. Group into shared and unique titles. No other fields.",
        "对比笔记和任务的标题，每页取2条。列出共同标题和各自独有的标题。不要显示正文。",
        "List the titles in Tasks and Notes. For each list use pages of two. Which titles are in both lists, and which are unique to each?",
        "列出任务和笔记的标题。每个列表每页两条。哪些标题两个列表都有，哪些各自独有？"
    ], [false, true])
    func compareOnlyTitlesAcrossLists(_ question: String, solo: Bool) async throws {
        let receiver = Comparison(solo: solo)
        let report = try await ListReadProbe.$observe.withValue({ _, event in
            if case let .catalog(limits, ops) = event {
                let lists = ops.filter(ReadConditions.pagedList)
                #expect(lists.count == 2)
                #expect(limits?.selected == Set(lists.map { $0.binding.id }))
            }
        }) {
            try await SubagentFixture.run(question, grants: "both", solo: solo) { try await receiver.respond($0) }
        }
        #expect(report.status == .completed)
        #expect(report.answer == "Kite / Cedar, Pine / Lake, Orchid")
        #expect(await receiver.planned == (solo ? 2 : 1))
        #expect(report.receipts.map(\.package).sorted() == ["notes", "notes", "tasks", "tasks"])
        #expect(Set(report.receipts.map(\.id)).count == 4)
        let calls = report.calls.compactMap { $0.subagent?.id }
        #expect(calls.count == (solo ? 0 : 4))
        if !solo {
            let rows = try #require(report.events.last?.subagents)
            #expect(rows.map(\.stage) == [.completed, .completed])
            #expect(rows.map(\.continuation) == [.page, .page])
            #expect(Set(calls) == Set(rows.map(\.id)))
            for row in rows { #expect(calls.filter { $0 == row.id }.count == 2) }
        }
    }
}
#endif
