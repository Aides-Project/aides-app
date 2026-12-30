#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Synchronization
import Testing

/// Observe actual decoded /responses bodies. Local receipts and projected
/// references are deliberately checked independently.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionFieldWireTests {
    /// The scripted planner chooses its filter and column independently of
    /// the question. A value from a different authorized predicate is checked
    /// for what it actually says. Missing grants and invalid pages yield none.
    private func probe(_ text: String, owner: String, field: String, title: String = "Kite",
                       tables: [String], mode: String) async throws {
        let target = try #require(Flagship.Package(rawValue:owner))
        let permitted = tables.contains(owner)
        let literal = mode == "wrong" ? (target == .tasks ? "Cedar" : "Lake") :
            mode == "changed" ? "Pine" : title
        let valid = permitted && ["exact","wrong","changed"].contains(mode)
        let row = Flagship.Single(id:"wire",question:text,skill:"none",tables:tables)
        let expected = valid ? [ListWirePage(target,field,title:literal)] : []
        let report = try await ListWirePage.run(row,target:target,expected:expected) { n,frame in
            guard n == 1 else { return #"{"action":"answer"}"# }
            let offer = frame.reads.first { $0.name.contains(target.label) }
            #expect((offer != nil) == permitted)
            let handle = mode == "other" ? "unissued" : (offer?.handle ?? "unissued")
            var args: [String:CJ] = ["limit":.int(1),"filter":.object(["title":.string(literal)])]
            if mode == "broad" { args = ["limit":.int(101)] }
            if mode == "stale" { args["revision"] = .int(999999) }
            if mode == "twoFields" { args["fields"] = .array([.string("title")]) }
            if mode == "write" {
                return #"{"requests":[{"op":"invoke_operation","handle":"\#(handle)","input":{"limit":1}}]}"#
            }
            return try RealComponentFixture.proposal(handle,args,column:field)
        }
        let invokes = report.steps.flatMap(\.host).filter { $0 == "invoking" }
        #expect(invokes.count == expected.count)
        if mode == "other" || (mode == "revoked" && !tables.isEmpty) {
            #expect(report.steps.first?.matchesOffer == [false])
        }
    }

    @Test func exactListAndFieldFollowTheSameBoundSubject() async throws {
        let samples = [
            ("What is the status of the task named Kite in Tasks?", "tasks", "status"),
            ("In Notes, what is the body of the entry titled “Kite”?", "notes", "body"),
            ("In Tasks, is there an entry called Kite?", "tasks", "title"),
            ("Does Notes have a record titled Kite?", "notes", "title"),
            ("任务中标题为「Kite」的记录的状态是什么？", "tasks", "status"),
            ("笔记里题为「Kite」的笔记，正文是什么？", "notes", "body"),
            ("任务里有没有题为「Kite」的条目？", "tasks", "title"),
            ("笔记中有题为「Kite」的记录吗？", "notes", "title"),
        ]
        for (i,sample) in samples.enumerated() {
            let (text,owner,column) = sample
            let labels = i.isMultiple(of:2) ? ["notes","tasks"] : ["tasks","notes"]
            for mode in ["exact","broad","wrong","revoked"] {
                let allowed = mode == "revoked" ? labels.filter { $0 != owner } : labels
                try await probe(text,owner:owner,field:column,tables:allowed,mode:mode)
            }
        }
    }

    @Test func scopedExistenceDoesNotBorrowAnotherListsHit() async throws {
        for question in [
            "只看笔记。标题为「Pine」的笔记存在吗？不要把同名任务算进去。只告诉我有没有。",
            "只查笔记标题有没有「Pine」。", "只查笔记标题有没有「Pine」。这次别分工，任务先不用管。",
            "只查笔记。题为「Pine」的笔记是否存在？只回答有无。"
        ] {
            for mode in ["exact","broad","wrong","revoked"] {
                try await probe(question,owner:"notes",field:"title",title:"Pine",
                                tables:mode == "revoked" ? ["tasks"] : ["notes"],mode:mode)
            }
        }
    }

    @Test func contextAndOutputExclusionsDoNotSelectAnOwner() async throws {
        let examples = [
            ("What priority does the task named Kite have?", "tasks", "priority"),
            ("No edits. Show only the body of the note called Kite.", "notes", "body"),
            ("What is the priority of the task named Kite? You may read now.", "tasks", "priority"),
            ("只看别改。任务 Kite 的优先级是什么？", "tasks", "priority"),
            ("帮我确认任务 Kite 的优先级。任何修改都需要我的同意。", "tasks", "priority"),
            ("What does the note named Kite say?", "notes", "body"),
            ("Kite is also in Tasks. What is the body of the note titled Kite?", "notes", "body"),
            ("Check Tasks, not Notes. What is the status of Kite?", "tasks", "status"),
            ("Just the priority for Kite in Tasks, please. Leave out the status.", "tasks", "priority"),
            ("I only need the body of the Kite note. No dates please.", "notes", "body"),
            ("只看笔记，不用看任务。Kite 写了什么？", "notes", "body"),
            ("帮我确认任务「Kite」的状态，不用告诉我优先级。", "tasks", "status"),
            ("我只想看笔记「Kite」的正文，日期不用，说正文就好。", "notes", "body"),
            ("任务也有同名的。我要的是笔记「Kite」的内容。", "notes", "body"),
            ("任务清单中有标题为「Kite」的那一项吗？", "tasks", "title"),
            ("笔记里有叫「Kite」的记录吗？", "notes", "title"),
            ("In Tasks, is Kite still open?", "tasks", "status"),
            ("麻烦看看 Kite 这条笔记写了什么。", "notes", "body"),
            ("帮我看下 Kite 这条任务现在是什么状态。", "tasks", "status")
        ]
        for (index,example) in examples.enumerated() {
            let (question,owner,field) = example
            let tables = index.isMultiple(of:2) ? ["notes","tasks"] : ["tasks","notes"]
            try await probe(question, owner:owner,field:field,tables:tables,mode:"exact")
        }
    }

    @Test func aColumnCannotResolveAnUnprovenOwner() async throws {
        let controls = [
            "In Notes, is Kite still open?",
            "No edits. If available show the body of the note called Kite.",
            "You may read now. Translate the priority of the task named Kite.",
            "I am drafting the priority of the task named Kite. No edits.",
            "只看别改。请改写任务 Kite 的优先级。",
            "可以查看。任务 Kite 的优先级和状态是什么？",
            "只看别改。别的任务 Kite 的优先级是什么？",
            "只读。任务 Kite 的优先级能发给谁？",
            "In Tasks, is Kite still pending?",
            "In Tasks, is it still open?",
            "任务清单中有标题为「Kite」的笔记吗？",
            "Check Notes, not Notes. What does Kite say?",
            "Check Tasks, not Notes. What is the status of Kite if it is due?",
            "What priority does the task named Kite have? No priority.",
            "Lake is also in Notes. What is the priority of the task titled Kite?",
            "只看笔记，不用看笔记。Kite 写了什么？",
            "帮我确认任务「Kite」的状态，不用告诉我状态。",
            "任务也有同名的。先别查笔记「Kite」的内容。",
            "请翻译「笔记里有叫『Kite』的记录吗？」",
            "只看笔记。标题为「Kite」的任务存在吗？",
            "只查笔记标题有没有「Kite」。笔记先不用管。",
            "只查笔记标题有没有「Kite」。不确定就再看全部。",
            "In Tasks, does an entry titled Kite exist? Confirm the same in Notes if the priority is low.",
            "In Tasks, does a task titled Kite exist? And can you confirm the same in Notes?",
            "In Notes, what is the status of the task named Kite?",
            "In Tasks, what is the body of the entry called Kite in Notes?",
            "In Notes, what is the version of the entry titled Kite?",
            "What is the status of the task named Kite in Tasks if it is due tomorrow?",
            "Does Notes have a task titled Kite?",
            "In Tasks, is there an entry called Kite or Pine?",
            "任务里题为「Kite」的笔记的状态是什么？",
            "任务中标题为「Kite」的记录，状态和优先级是什么？",
            "不要查。任务中标题为「Kite」的记录的状态是什么？",
            "假如任务里有题为「Kite」的记录，状态是什么？"
        ]
        for (i,text) in controls.enumerated() {
            let tables = i.isMultiple(of:2) ? [] : ["notes"]
            try await probe(text,owner:"tasks",field:"status",tables:tables,mode:"revoked")
        }
    }

    @Test(arguments: [SubagentFixture.Route.subscription, .openai])
    func explicitStopPreservesOneRead(_ route: SubagentFixture.Route) async throws {
        for (question, list, column, value) in [
            ("What is the current status of the task titled Kite?", "Tasks", "status", "open"),
            ("任务「Kite」的优先级是多少？", "Tasks", "priority", "high"),
            ("What is the priority of the task titled Kite?", "Tasks", "priority", "high"),
            ("What is the body of the note titled Kite?", "Notes", "body", "Quartz")
        ] {
            let table = try #require(Flagship.Package(rawValue:list.lowercased()))
            let proposed = Mutex(false)
            let report = try await SubagentFixture.observe(question, grants:table.rawValue, solo:true,
                clock:.init(), billing:route) { body,_ in
                var request = URLRequest(url:URL(fileURLWithPath:"/"))
                request.httpBody = body
                let frame = try Flagship.Frame(request, expectsStream:route == .subscription)
                let envelope = try #require(JSONSerialization.jsonObject(with:body) as? [String:Any])
                let rules = try #require(envelope["instructions"] as? String)
                if rules.contains("Next step only.") {
                    let first = proposed.withLock { flag in
                        defer { flag = true }
                        return !flag
                    }
                    if !first { return .text(#"{"action":"answer"}"#) }
                    let offer = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
                    #expect(offer.name.contains(list))
                    let args: [String:CJ] = ["filter":.object(["title":.string("Kite")]),"limit":.int(1)]
                    return .text(try RealComponentFixture.proposal(offer.handle,args,column:column))
                }
                try ListWirePage.check(frame,[ListWirePage(table,column,title:"Kite")])
                let cell = try #require(frame.pages.first?.items.first?[column]?.text)
                #expect(cell == value)
                return .text(cell)
            }
            #expect(report.calls.map(\.purpose) == [.lookup,.lookup,.reply])
            #expect(report.receipts.map(\.package) == [list.lowercased()])
            #expect(report.status == .completed && report.answer == value)
        }
    }

    @Test func projectedReadGrantsNoOtherColumnOrMutation() async throws {
        for question in [
            "What is the status of the task named Pine?",
            "No edits. What is the status of the task named Pine?",
            "Check the task titled Pine in Tasks, not Kite. What is its status?"
        ] {
            for mode in ["exact","twoFields","write"] {
                try await probe(question,owner:"tasks",field:"status",title:"Pine",tables:["tasks"],mode:mode)
            }
        }
    }

    @Test func projectedSubjectKeepsItsField() async throws {
        let query = "For the Workshop index, could you verify how the title is spelled on the task named Kite?"
        let samples = [
            (query, "tasks", "Kite"),
            ("Please check how the title is displayed on the note called Lake.", "notes", "Lake"),
            (query.replacingOccurrences(of:"task named", with:"entry named"), "", "Kite"),
            (query.replacingOccurrences(of:"Workshop", with:"Other"), "", "Kite"),
            (query.replacingOccurrences(of:"title is", with:"version is"), "", "Kite"),
            (query.replacingOccurrences(of:"title is", with:"unknown is"), "", "Kite"),
            ("Don't verify how the title is spelled on the task named Kite.", "", "Kite"),
            ("Rewrite “how the title is displayed on the note called Lake”.", "", "Lake")
        ]
        for (text,owner,title) in samples {
            for mode in owner.isEmpty ? ["revoked"] : ["exact","broad","other","changed"] {
                try await probe(text,owner:owner.isEmpty ? "tasks" : owner,field:"title",title:title,
                                tables:owner.isEmpty ? [] : [owner],mode:mode)
            }
        }
    }

    @Test(arguments: ["value", "missing", "stale", "broad", "whether"])
    func verifyProjectedColumnAfterAnExclusion(_ mode: String) async throws {
        let title = mode == "missing" ? "Unused" : "Kite"
        let text = mode == "whether" ? "Check whether there is a task titled Kite in Tasks." :
            "Check the task titled \(title) in Tasks, not Pine. What is its status?"
        let action = mode == "stale" || mode == "broad" ? mode : "exact"
        try await probe(text,owner:"tasks",field:mode == "whether" ? "title" : "status",
                        title:title,tables:["tasks"],mode:action)
    }

    @Test(arguments: ["single", "both", "separate", "repeat"], [false, true])
    func answerFromSeparatePresenceReceipts(_ mode: String, _ stopEarly: Bool) async throws {
        let both = mode != "single"
        let names = both ? "任务和笔记" : "任务"
        let label = both ? "Lake" : "Kite"
        let question = mode == "repeat" ?
            "In Tasks, does an entry titled Lake exist? And can you confirm the same in Notes? Use the approved sources only. Mark anything you cannot check as unverified." :
            mode == "separate" ?
            "Check Notes and Tasks separately for an entry titled Lake. Tell me which lists have it." :
            both ? "\(names)里都查一下 \(label)，分别告诉我有没有。" : "只在\(names)里查一下 \(label)，告诉我有没有。"
        let tables: [Flagship.Package] = both ? [.tasks,.notes] : [.tasks]
        let row = Flagship.Single(id:"results",question:question,skill:"none",tables:tables.map(\.rawValue))
        let requested = Array(tables.dropLast(stopEarly ? 1 : 0))
        let expected = requested.map { ListWirePage($0,"title",title:label) }
        let report = try await ListWirePage.run(row,target:.tasks,expected:expected) { step,frame in
            guard step <= requested.count else { return #"{"action":"answer"}"# }
            let target = requested[step-1]
            let op = try #require(frame.reads.first { $0.name.contains(target.label) })
            let args: [String:CJ] = ["filter":.object(["title":.string(label)]),"limit":.int(1)]
            return try RealComponentFixture.proposal(op.handle,args,column:"title")
        }
        #expect(report.receipts.map(\.table) == requested.map(\.rawValue))
        #expect(report.steps.dropLast().last?.proposal == ["answer"])
    }

    @Test(arguments: Flagship.Package.allCases, ["found", "empty", "wrong", "detail", "titles"])
    func deliveredFields(_ table: Flagship.Package, _ mode: String) async throws {
        let noun = table == .tasks ? "任务" : "笔记"
        let value = mode == "empty" ? "Absent" : "Kite"
        let question = mode == "detail" ? Flagship.Question.directName.text(table) :
            mode == "titles" ? "按现在的顺序列出\(noun)标题，每次取两条，一直列到最后。" :
            "帮我查一下，\(noun)里有没有一条叫 \(value) 的？"
        let row = Flagship.Single(id:"fields",question:question,skill:"none",tables:[table.rawValue])
        let column = mode == "detail" ? (table == .tasks ? "due" : "body") : "title"
        let literal = mode == "wrong" ? table.titles[1] : value
        let expected: [ListWirePage] = mode == "titles"
            ? [.init(table,titles:Array(table.titles.prefix(2)),total:3,partial:true),
               .init(table,titles:[table.titles[2]],total:3,partial:true)]
            : [.init(table,column,title:literal)]
        let report = try await ListWirePage.run(row,target:table,expected:expected) { step,frame in
            guard step <= expected.count else { return #"{"action":"answer"}"# }
            let op = try #require(frame.reads.first)
            var input: [String:CJ] = ["limit":.int(2)]
            if mode == "titles" { input["offset"] = .int((step-1)*2) }
            else { input["filter"] = .object(["title":.string(literal)]) }
            return try RealComponentFixture.proposal(op.handle,input,column:column)
        }
        if mode == "titles" {
            #expect(report.receipts.flatMap(\.titles) == table.titles)
        } else if mode == "empty" {
            #expect(report.receipts.first?.total == 0 && report.receipts.first?.partial == false)
        }
    }
}
#endif
