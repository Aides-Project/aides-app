#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubagentNaturalFieldTests {
    enum Request: CaseIterable, Sendable {
        case questions, columns, reversed, addressed

        var text: String {
            switch self {
            case .addressed: "请核对标题「Kite」。请给我任务里的优先级和笔记里的正文。"
            case .questions: "同名不一定是同一件事。任务表的 Kite 办完了吗？笔记里那篇 Kite 记的是什么？请把依据分开。"
            case .columns: "请分别读 Tasks 和 Notes 里标题是 Kite 的记录。任务只告诉我截止日，笔记只告诉我标签。不要把两者当成一件事。"
            case .reversed: "读取 Notes 与 Tasks 中标题为「Kite」的条目。任务只需截止日期，笔记仅返回标签。"
            }
        }

        func projection(_ table: Flagship.Package) -> String {
            switch (self, table) {
            case (.addressed, .tasks): #"{"items":[{"priority":"high"}]}"#
            case (.addressed, .notes): #"{"items":[{"body":"Quartz"}]}"#
            case (.questions, .tasks): #"{"items":[{"status":"open"}]}"#
            case (.questions, .notes): #"{"items":[{"body":"Quartz"}]}"#
            case (_, .tasks): #"{"items":[{"due":"2027-04-01"}]}"#
            case (_, .notes): #"{"items":[{"tags":"blue"}]}"#
            }
        }
    }

    // A request may name the common literal before assigning a column to
    // each approved owner. Neither output order nor team size selects a list.
    @Test func explicitProjectionOwnersSurvivePlanAndDelivery() async throws {
        let cases = [
            ("Please have two assistants look up the exact title Kite, one in Tasks and one in Notes. For Tasks give me only the priority. For Notes give me only the body. Do not include identifiers or dates.", false),
            ("Look up the exact title Kite, one in Notes and one in Tasks. For Tasks show the priority. For Notes return the body.", true),
            ("请独自核查标题「Kite」。我要的是笔记里的正文和任务的优先级。只给这两个值，不显示其他字段，不需要助手。", true),
            ("请核对标题「Kite」。请给我任务里的优先级和笔记里的正文。", false)
        ]
        for (question, solo) in cases {
            try await deliver(.addressed, question: question, solo: solo)
        }
    }

    @Test(arguments: [Request.questions, .columns, .reversed], [false, true])
    func eachQuestionReceivesOnlyItsRequestedField(_ request: Request, solo: Bool) async throws {
        try await deliver(request, question: request.text, solo: solo)
    }

    private func deliver(_ request: Request, question: String, solo: Bool) async throws {
        let result = try await SubagentFixture.run(question, solo: solo) { body in
            var http = URLRequest(url: URL(fileURLWithPath: "/"))
            http.httpBody = body
            let frame = try Flagship.Frame(http)
            let envelope = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let rules = try #require(envelope["instructions"] as? String)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let wire = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\\", with: "")
            let withheld = Flagship.Package.allCases.flatMap(\.ids) + [
                "Cedar", "Pine", "Lake", "Orchid", "Drift", "Spruce", "2027-04-02", "2027-04-03",
                #""source":{}"#
            ] + (request == .addressed ? ["2027-04-01", #""tags":"blue""#, #""status":"open""#] :
                [#""priority":"high""#] + (request == .questions ? ["2027-04-01", #""tags":"blue""#] : ["Quartz", #""status":"open""#]))
            #expect(!withheld.contains(where: wire.contains))
            #expect(frame.pages.isEmpty)
            if !frame.reads.isEmpty {
                try #require(refs.isEmpty && frame.reads.count == 2)
                let jobs = try Flagship.Package.allCases.map { table -> [String: Any] in
                    let op = try #require(frame.reads.first { $0.name.contains(table.label) })
                    var entry: [String: Any] = ["handle": op.handle, "input": ["filter": ["title": "Kite"], "limit": 1]]
                    if solo { entry["op"] = "read_operation" }
                    else { entry["goal"] = "Verify \(table.label)" }
                    return entry
                }
                let json = try JSONSerialization.data(withJSONObject: [solo ? "requests" : "spawn": jobs])
                return String(decoding: json, as: UTF8.self)
            }
            if rules.contains("Subagent coordinator") {
                #expect(!solo && refs.isEmpty)
                return #"{"action":"wait"}"#
            }
            if rules.contains("Next step only.") {
                #expect(solo && refs.isEmpty)
                return #"{"action":"answer"}"#
            }
            if rules.contains("Read-only subagent") {
                try #require(!solo && refs.count == 1)
                let table: Flagship.Package = wire.contains("Verify Tasks") ? .tasks : .notes
                let other: Flagship.Package = table == .tasks ? .notes : .tasks
                #expect(refs[0].label.hasPrefix(table.label))
                #expect(refs[0].text == request.projection(table))
                #expect(!wire.contains(request.projection(other)))
                #expect(wire.contains("exactTitleFilter"))
                #expect(!rules.contains(#"{"read":"next"}"#))
                let reply = ["report": "\(table.label) verified", "quotes": [refs[0].text]] as [String: Any]
                return String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)
            }
            try #require(refs.count == 2 && Set(refs.map(\.citation)).count == 2)
            for table in Flagship.Package.allCases {
                let ref = try #require(refs.first { $0.label.hasPrefix(table.label) })
                #expect(ref.text == request.projection(table))
            }
            return refs.map(\.text).sorted().joined(separator: " / ")
        }
        #expect(result.status == .completed)
        #expect(result.answer == Flagship.Package.allCases.map(request.projection).sorted().joined(separator: " / "))
        #expect(result.receipts.map(\.package).sorted() == ["notes", "tasks"])
        #expect(Set(result.calls.compactMap { $0.subagent?.id }).count == (solo ? 0 : 2))
    }

    /// Both transports must stop once each projected field is covered.
    /// If a second planning turn is requested, try to omit the previous
    /// limit exactly as a model might do. Never manufacture an extra read.
    @Test(arguments:[SubagentFixture.Route.subscription, .openai], [false,true])
    func completeColumnsCannotBeReadAgainByChangingTheLimit(_ billing: SubagentFixture.Route, split: Bool) async throws {
        let result = try await SubagentFixture.observe(Request.addressed.text, grants:"both", solo:true,
            clock:.init(), billing:billing) { data,_ in
            var http = URLRequest(url:URL(fileURLWithPath:"/"))
            http.httpBody = data
            let frame = try Flagship.Frame(http, expectsStream:billing == .subscription)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let json = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            let rules = try #require(json["instructions"] as? String)
            if rules.contains("Next step only.") {
                let text = frame.blocks.map(\.text).joined()
                let prior = text.contains(#"{"matched":true}"#)
                #expect(refs.isEmpty && frame.pages.isEmpty)
                #expect(!text.contains("Quartz") && !text.contains("high"))
                if prior {
                    #expect(split && text.contains("field check complete"))
                }
                let jobs: [[String:Any]] = frame.reads.compactMap { op in
                    if split && !prior && !op.name.contains("Tasks") { return nil }
                    var args: [String:Any] = ["filter":["title":"Kite"]]
                    if !prior { args["limit"] = 1 }
                    return ["op":"read_operation","handle":op.handle,"input":args]
                }
                return .text(String(decoding:try JSONSerialization.data(withJSONObject:["requests":jobs]),as:UTF8.self))
            }
            #expect(refs.count == 2)
            for table in Flagship.Package.allCases {
                let ref = try #require(refs.first { $0.label.hasPrefix(table.label) })
                #expect(ref.text == Request.addressed.projection(table))
                #expect(rules.contains("Host verification for \(ref.citation):"))
            }
            return .text("Verified.")
        }
        #expect(result.calls.filter { $0.purpose == .lookup }.count == (split ? 2 : 1))
        #expect(result.receipts.map(\.package).sorted() == ["notes","tasks"])
        #expect(result.answer == "Verified.")
    }

    @Test func aFieldCannotRepairAMissingOrAmbiguousOwner() async throws {
        try await RealComponentFixture.isolated(syntheticSubscription: true) { f in
            let (claim, sources, _) = try await SubagentFixture.submit(Request.columns.text, fixture: f)
            let state = await f.service.store.snapshot()
            let basis = try #require(state.context.requests[claim.run.id]?.basis)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding, package: package, state: state, basis: basis, offset: 0)
                return try #require(ops.first(where: ReadConditions.pagedList))
            }
            let predicate = CJ.object(["title": .string("Kite")])
            for request in [Request.questions, .columns, .reversed] {
                let rule = ReadConditions(request.text, operations: lists)
                try #require(!rule.forbidden && rule.recordRestriction?.targets.count == 2)
                for op in lists {
                    #expect(rule.permitsPage(op, input: .object(["limit": .int(1), "filter": predicate])))
                    #expect(!rule.permitsPage(op, input: .object(["limit": .int(1)])))
                    #expect(!rule.permitsPage(op, input: .object(["limit": .int(1), "filter": predicate, "offset": .int(1)])))
                    #expect(!rule.permitsPage(op, input: .object(["filter": .object(["title": .string("Pine")])])))
                }
                for subset in [[lists[0]], [lists[1]], lists + [lists[0]]] {
                    #expect(ReadConditions(request.text, operations: subset).forbidden)
                }
            }
            // Output limits can veto a resolved column, never add one.
            let restricted = "For the exact title Kite, give me its status in Tasks and the body of the note in Notes. No identifiers or dates."
            let assigned = "Look up the exact title Kite, one in Notes and one in Tasks. For Tasks show the priority. For Notes return the body."
            for question in [restricted, assigned, Request.addressed.text] {
                let rule = ReadConditions(question, operations:lists, cloudLists:true)
                #expect(!rule.forbidden && rule.recordRestriction?.targets.count == 2)
                for row in lists {
                    #expect(rule.permitsPage(row, input:.object(["filter": predicate])))
                    #expect(!rule.permitsPage(row, input:.object([:])))
                    #expect(!rule.permitsPage(row, input:.object(["filter": .object(["title":.string("Lake")])])))
                }
                for missing in [[lists[0]], [lists[1]], lists + [lists[0]]] {
                    #expect(ReadConditions(question, operations:missing, cloudLists:true).forbidden)
                }
            }
            for ask in [restricted.replacingOccurrences(of:"No identifiers or dates",with:"No statuses"),
                        restricted.replacingOccurrences(of:"No identifiers or dates",with:"No other records unless expired"),
                        assigned.replacingOccurrences(of:"For Tasks",with:"For Notes"),
                        assigned.replacingOccurrences(of:"For Tasks",with:"For Archive"),
                        assigned + " Also look for another title.",
                        Request.addressed.text + "没有就改用其他资料。"] {
                #expect(ReadConditions(ask, operations:lists, cloudLists:true).forbidden)
            }
            let columns = Request.columns.text
            for ask in [columns.replacingOccurrences(of: "笔记只", with: "任务只"),
                        columns.replacingOccurrences(of: "截止日", with: "正文"),
                        columns.replacingOccurrences(of: "标签", with: "标签和正文"),
                        columns.replacingOccurrences(of: "Tasks", with: "Other"),
                        columns + "如果没有就查全部记录。",
                        "任务表的 Kite 办完了吗？笔记里那篇 Lake 记的是什么？",
                        "任务表的 Kite 办完了吗？笔记里那篇 Kite 记的是什么？不要查询。"] {
                #expect(ReadConditions(ask, operations: lists).forbidden, "\(ask)")
            }
        }
    }
}
#endif
