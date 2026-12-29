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

    @Test func aStrideCannotReplaceASeparateCapOrAWrongSource() async throws {
        let query = "List the titles in Tasks and Notes. Use pages of two. Which are unique to each?"
        try await RealComponentFixture.isolated(syntheticSubscription: true) { fixture in
            let (claim, sources, _) = try await SubagentFixture.submit(query, fixture: fixture)
            let state = await fixture.service.store.snapshot()
            let basis = try #require(state.context.requests[claim.run.id]?.basis)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
                return try #require(ops.first(where: ReadConditions.pagedList))
            }
            let zh = "列出任务和笔记的标题。每个列表每页两条。哪些标题两个列表都有，哪些各自独有？"
            #expect(ListTitleComparison.stride(zh, lists: lists) == 2)
            #expect(ReadConditions(zh, operations: lists).comparisonStride == 2)
            let conditions = ReadConditions(query, operations: lists)
            try #require(conditions.comparisonStride == 2)
            for op in lists {
                #expect(!conditions.permitsPage(op, input: .object(["limit": .int(3)])))
                #expect(!conditions.permitsPage(op, input: .object(["limit": .int(2), "offset": .int(2)])))
                #expect(!conditions.permitsPage(op, input: .object(["limit": .int(2), "filter": .object([:])])))
            }
            for text in [query + " Read only the first two rows.", query + " Use pages of three.",
                         query + " Stop after two records.", query.replacingOccurrences(of: "Notes", with: "Tasks"),
                         "对比任务和笔记的标题，每页两条。找出共同标题。只看前两条。"] {
                #expect(ListTitleComparison.stride(text, lists: lists) == nil)
            }
            for text in [Self.english, Self.chinese] {
                let limits = ReadConditions(text, operations: lists)
                let binding = try #require(limits.titleComparison)
                #expect(!limits.forbidden && limits.readOnly && limits.rowCeiling == 2)
                #expect(Set(binding.revisions.keys) == Set(lists.map(\.location)))
                for op in lists {
                    #expect(binding.contains(op))
                    #expect(limits.permitsPage(op, input: .object(["limit": .int(2)])))
                    #expect(!limits.permitsPage(op, input: .object(["limit": .int(3)])))
                    #expect(!limits.permitsPage(op, input: .object(["limit": .int(2), "offset": .int(2)])))
                }
                #expect(ReadConditions(text, operations: [lists[0]]).forbidden)
                #expect(ReadConditions(text, operations: lists + [lists[0]]).forbidden)
            }
            for text in [Self.english + " Also send priority.", Self.english + " Only read one page.",
                         Self.english + " Do not read Tasks.", Self.chinese + "别查笔记。",
                         Self.chinese + "全部只读两行。", Self.chinese + "另给我标签。",
                         Self.english.replacingOccurrences(of: "Notes", with: "Tasks"),
                         Self.chinese.replacingOccurrences(of: "Tasks", with: "Other"),
                         Self.chinese.replacingOccurrences(of: "两条", with: "0条")] {
                let limits = ReadConditions(text, operations: lists)
                #expect(limits.forbidden && limits.comparisonStride == nil)
                #expect(lists.allSatisfy { !limits.permitsSource(.read_operation, $0.location) })
            }
            #expect(ListTitleComparison.stride(query, lists: [lists[0]]) == nil)
            #expect(ListTitleComparison.stride(query, lists: lists + [lists[0]]) == nil)

            let exact = "Please have separate assistants look for the exact title Lake in Tasks and Notes. If a list is unavailable, leave it marked unchecked."
            let padding = String(repeating: "Please be concise. ", count: 60)
            let broad = CJ.object(["limit": .int(100)])
            for text in [padding + exact, exact + " " + padding, padding + "只查任务中题为「Pine」的记录的状态。",
                         padding + Self.exclusion, Self.exclusion + " Check one extra column.",
                         "List titles in Tasks and Notes. Use pages of two. Leave out everything else.",
                         "List titles in Tasks and Notes. Exclude every other field.",
                         "列出任务和笔记的标题，每页两条。其他字段一律不提供。"] {
                for offers in [lists, [lists[0]]] {
                    let limits = ReadConditions(text, operations: offers)
                    #expect(limits.forbidden, "\(text)")
                    for op in offers {
                        #expect(!limits.permitsSource(.read_operation, op.location))
                        #expect(!limits.permitsPage(op, input: broad))
                    }
                }
            }
        }
    }

    @Test func bothChildrenContinueIndependently() async throws {
        let report = try await SubagentFixture.run("List every title once.", grants: "both") { body in
            let payload = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(payload["instructions"] as? String)
            var request = URLRequest(url: URL(fileURLWithPath: "/"))
            request.httpBody = body
            let frame = try Flagship.Frame(request)
            let wire = String(decoding: body, as: UTF8.self)
            #expect(frame.pages.isEmpty && !wire.contains("Quartz") && !wire.contains("2027-04-"))
            if !frame.reads.isEmpty {
                let jobs = try ["Tasks", "Notes"].map { source in
                    let handle = try #require(frame.reads.first(where: { $0.name.contains(source) })).handle
                    return ["goal": "Verify \(source) coverage", "handle": handle, "input": ["limit": 2]] as [String: Any]
                }
                return String(decoding: try JSONSerialization.data(withJSONObject: ["spawn": jobs]), as: UTF8.self)
            }
            let pages = frame.titleReferences
            if rules.contains("Read-only subagent") {
                let task = wire.contains("Verify Tasks coverage")
                let first = task ? ["Kite", "Cedar"] : ["Kite", "Lake"]
                let next = task ? "Pine" : "Orchid"
                #expect(pages.first == first)
                #expect(!wire.contains(task ? "Lake" : "Cedar") && !wire.contains(task ? "Orchid" : "Pine"))
                if pages.count == 1 {
                    try #require(rules.contains(#"{"read":"next"}"#))
                    return #"{"read":"next"}"#
                }
                #expect(pages == [first, [next]])
                #expect(!rules.contains(#"{"read":"next"}"#))
                return #"{"report":"Final page checked","quotes":["\#(next)"]}"#
            }
            if rules.contains("Subagent coordinator") { return #"{"action":"wait"}"# }
            #expect(pages.count == 4)
            return Set(pages.flatMap { $0 }).sorted().joined(separator: ", ")
        }
        let rows = try #require(report.events.last?.subagents)
        #expect(rows.map(\.round) == [2, 2])
        #expect(rows.map(\.stage) == [.completed, .completed])
        #expect(rows.map(\.continuation) == [.page, .page])
        #expect(report.status == .completed && report.answer == "Cedar, Kite, Lake, Orchid, Pine")
        #expect(report.receipts.count == 4 && Set(report.receipts.map(\.id)).count == 4)
        #expect(report.calls.compactMap { $0.subagent?.id }.count == 4)
    }

    @Test(arguments: [false, true])
    func anUnboundRestrictionNeverReachesTheReadMenu(_ solo: Bool) async throws {
        let exact = "Look for the exact title Lake in Tasks and Notes. If a list is unavailable, mark it unchecked."
        for question in [String(repeating: "Check carefully. ", count: 64) + exact,
                         "List titles in Tasks and Notes. Use pages of two. Leave out everything else."] {
            let report = try await SubagentFixture.run(question, solo: solo) { body in
                var request = URLRequest(url: URL(fileURLWithPath: "/"))
                request.httpBody = body
                let frame = try Flagship.Frame(request)
                #expect(frame.reads.isEmpty && frame.pages.isEmpty)
                #expect(!frame.blocks.contains { $0.kind == .reference })
                return "Please clarify the query."
            }
            #expect(report.status == .completed && report.receipts.isEmpty)
            #expect(!report.calls.contains { $0.purpose == .lookup || $0.subagent != nil })
        }
    }

    @Test(arguments: ["tasks", "notes", "both"], [false, true])
    func verifiedEmptyListsAreEvidence(_ empty: String, solo: Bool) async throws {
        let tables = Flagship.Package.allCases
        let emptyLists = Set(tables.filter { empty == "both" || $0.rawValue == empty })
        let question = "List titles in Tasks and Notes. Use pages of four. Exclude other fields."
        let report = try await RealComponentFixture.$emptyLists.withValue(emptyLists) {
            try await SubagentFixture.run(question, solo: solo) { body in
                var request = URLRequest(url: URL(fileURLWithPath: "/"))
                request.httpBody = body
                let frame = try Flagship.Frame(request)
                let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
                let rules = try #require(json["instructions"] as? String)
                let wire = String(decoding: body, as: UTF8.self)
                let refs = frame.blocks.filter { $0.kind == .reference }
                #expect(frame.pages.isEmpty)
                for value in tables.flatMap(\.ids) + ["Quartz", "Drift", "Spruce", "2027-04-"] {
                    #expect(!wire.contains(value))
                }
                if rules.contains("Next step only.") {
                    #expect(refs.isEmpty)
                    if frame.blocks.contains(where: { $0.text.contains(#""returned":"#) }) {
                        return #"{"action":"answer"}"#
                    }
                    let jobs = try tables.map { table -> [String: Any] in
                        let offer = try #require(frame.reads.first { $0.name.contains(table.label) })
                        var job: [String: Any] = ["handle": offer.handle, "input": ["limit": 4]]
                        if solo { job["op"] = "read_operation" }
                        else { job["goal"] = "Verify \(table.label) coverage" }
                        return job
                    }
                    let key = solo ? "requests" : "spawn"
                    return String(decoding: try JSONSerialization.data(withJSONObject: [key: jobs]), as: UTF8.self)
                }
                if rules.contains("Subagent coordinator") {
                    #expect(!solo && refs.isEmpty)
                    return #"{"action":"wait"}"#
                }
                let child = rules.contains("Read-only subagent")
                try #require(refs.count == (child ? 1 : 2))
                var seen = Set<Flagship.Package>()
                for ref in refs {
                    let table = try #require(tables.first { ref.label.hasPrefix($0.label) })
                    let distinct = seen.insert(table).inserted
                    try #require(distinct)
                    let titles = emptyLists.contains(table) ? [] : table.titles
                    let page = try JSONDecoder().decode(CJ.self, from: Data(ref.text.utf8))
                    let expected = CJ.object(["titles": .array(titles.map(CJ.string)), "offset": .int(0),
                                              "returned": .int(titles.count), "total": .int(titles.count),
                                              "hasMore": .bool(false)])
                    #expect(page == expected)
                    if child {
                        #expect(!solo && !rules.contains(#"{"read":"next"}"#))
                        #expect(!wire.contains("exactTitleFilter"))
                        if titles.isEmpty { return #"{"report":"No rows","quotes":["\"total\":0"]}"# }
                        return #"{"report":"All titles checked","quotes":["Kite"]}"#
                    }
                }
                #expect(seen == Set(tables))
                #expect(!frame.blocks.contains { $0.label == "Lookup status" })
                return "Verified both lists."
            }
        }
        #expect(report.status == .completed && report.answer == "Verified both lists.")
        #expect(report.receipts.map(\.package).sorted() == ["notes", "tasks"])
        #expect(report.events.last?.missing == 0)
        if !solo {
            let rows = try #require(report.events.last?.subagents)
            #expect(rows.map(\.stage) == [.completed, .completed])
            #expect(rows.map(\.round) == [1, 1])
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

        private func plan(_ frame: Flagship.Frame, wire: String) throws -> String {
            for title in Flagship.Package.allCases.flatMap(\.titles) { #expect(!wire.contains(title)) }
            if planned == 2 { return #"{"action":"answer"}"# }
            if planned == 1 {
                try #require(solo)
                let preview = frame.blocks.map(\.text).joined()
                #expect(preview.components(separatedBy: #""returned":2"#).count == 3)
            }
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
            #expect(frame.pages.isEmpty)
            #expect(!rules.contains("The user forbids lookup"))
            let privateValues = Flagship.Package.allCases.flatMap(\.ids) + ["Quartz", "Drift", "Spruce", "2027-04-0"]
            for value in privateValues { #expect(!wire.contains(value)) }
            let unescaped = wire.replacingOccurrences(of: "\\", with: "")
            for pair in [#""status":"open""#, #""status":"done""#, #""tags":"red""#, #""tags":"blue""#,
                         #""priority":"high""#, #""priority":"normal""#, #""source":{}"#] {
                #expect(!unescaped.contains(pair))
            }
            if !frame.reads.isEmpty || rules.contains("Next step only.") {
                #expect(refs.isEmpty)
                return try plan(frame, wire: wire)
            }
            if rules.contains("Subagent coordinator") {
                #expect(!solo && refs.isEmpty && frame.offers.isEmpty)
                return #"{"action":"wait"}"#
            }

            let child = rules.contains("Read-only subagent")
            #expect(Set(refs.map(\.citation)).count == refs.count)
            var rows = [String: Set<String>]()
            for ref in refs {
                let table = try #require(Flagship.Package.allCases.first { ref.label.lowercased().hasPrefix($0.rawValue) })
                let page = try JSONDecoder().decode(CJ.self, from: Data(ref.text.utf8))
                let offset = try #require(page["offset"]?.intValue)
                try #require(offset == 0 || offset == 2)
                let titles = Array(table.titles.dropFirst(offset).prefix(2))
                let expected = CJ.object(["offset": .int(offset), "total": .int(3), "returned": .int(titles.count),
                                          "hasMore": .bool(offset == 0), "titles": .array(titles.map(CJ.string))])
                #expect(page == expected)
                let values = try #require(page["titles"]?.arrayValue)
                rows[table.rawValue, default: []].formUnion(values.compactMap(\.stringValue))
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
                #expect(ListTitleComparison.stride(question, lists: lists) == 2)
                #expect(limits?.comparisonStride == 2)
                #expect(limits?.forbidden == false)
            }
        }) {
            try await SubagentFixture.run(question, grants: "both", solo: solo) { try await receiver.respond($0) }
        }
        #expect(report.status == .completed)
        #expect(report.answer == "Kite / Cedar, Pine / Lake, Orchid")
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
