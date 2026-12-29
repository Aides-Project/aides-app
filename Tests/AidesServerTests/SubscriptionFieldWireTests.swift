#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

/// Observe actual decoded /responses bodies. Local receipts and projected
/// references are deliberately checked independently.
@Suite(.serialized, .enabled(if: RealComponentFixture.enabled))
struct SubscriptionFieldWireTests {
    // Two real installed lists contain the same title. The proposed filter
    // and the requested projection are independent of the order of approval.
    @Test func exactListAndFieldFollowTheSameBoundSubject() async throws {
        let samples = [
            ("What is the status of the task named Kite in Tasks?", "tasks", "status"),
            ("In Notes, what is the body of the entry titled “Kite”?", "notes", "body"),
            ("In Tasks, is there an entry called Kite?", "tasks", "matched"),
            ("Does Notes have a record titled Kite?", "notes", "matched"),
            ("任务中标题为「Kite」的记录的状态是什么？", "tasks", "status"),
            ("笔记里题为「Kite」的笔记，正文是什么？", "notes", "body"),
            ("任务里有没有题为「Kite」的条目？", "tasks", "matched"),
            ("笔记中有题为「Kite」的记录吗？", "notes", "matched"),
        ]
        for (i, sample) in samples.enumerated() {
            let (text, owner, column) = sample
            let labels = i.isMultiple(of: 2) ? ["notes","tasks"] : ["tasks","notes"]
            for mode in ["exact","broad","wrong","revoked"] {
                let allowed = mode == "revoked" ? labels.filter { $0 != owner } : labels
                let row = Flagship.Single(id:"boundField", question:text, skill:"none", tables:allowed)
                let correct = mode == "exact"
                let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                    #expect(frame.pages.isEmpty, "row \(i) \(mode)")
                    let refs = frame.blocks.filter { $0.kind == .reference }
                    if purpose == .reply {
                        let projection = column == "matched" ? #"{"matched":true}"# :
                            column == "status" ? #"{"items":[{"status":"open"}]}"# : #"{"items":[{"body":"Quartz"}]}"#
                        #expect(refs.map(\.text) == (correct ? [projection] : []), "row \(i) \(mode)")
                        if correct, let ref = refs.first, column != "matched" {
                            #expect(ref.label.contains("verified exact title filter"))
                        }
                        return "Checked."
                    }
                    #expect(refs.allSatisfy { $0.text == #"{"matched":true}"# })
                    if n != 1 { return #"{"action":"answer"}"# }
                    #expect(frame.reads.count == (mode == "revoked" ? 0 : 1), "row \(i) \(mode)")
                    guard let op = frame.reads.first else { return #"{"action":"answer"}"# }
                    #expect(op.name.lowercased().contains(owner))
                    let title = mode == "wrong" ? (owner == "tasks" ? "Pine" : "Lake") : "Kite"
                    let args: [String:CJ] = mode == "broad" ? [:] : ["filter":.object(["title":.string(title)])]
                    return try RealComponentFixture.proposal(op.handle,args)
                }
                #expect(result.receipts.map(\.table) == (correct ? [owner] : []), "row \(i) \(mode)")
                #expect(result.receipts.flatMap(\.ids) == (correct ? [owner == "tasks" ? "T17" : "N17"] : []))
                #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
            }
        }
    }

    @Test func scopedExistenceDoesNotBorrowAnotherListsHit() async throws {
        for (i, question) in [
            "只看笔记。标题为「Pine」的笔记存在吗？不要把同名任务算进去。只告诉我有没有。",
            "只查笔记标题有没有「Pine」。", "只查笔记标题有没有「Pine」。这次别分工，任务先不用管。",
            "只查笔记。题为「Pine」的笔记是否存在？只回答有无。"
        ].enumerated() {
            for mode in ["exact", "broad", "wrong", "revoked"] {
                let row = Flagship.Single(id:"scoped", question:question, skill:"none",
                                          tables:mode == "revoked" ? ["tasks"] : ["notes","tasks"])
                let exact = mode == "exact"
                let result = try await Flagship.run(.notes,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
                    let refs = frame.blocks.filter { $0.kind == .reference }
                    #expect(frame.pages.isEmpty && refs.allSatisfy { $0.text == #"{"matched":false}"# })
                    if purpose == .reply {
                        #expect(refs.count == (exact ? 1 : 0), "scope \(i) \(mode)")
                        return "Checked."
                    }
                    if step != 1 || frame.reads.isEmpty { return #"{"action":"answer"}"# }
                    try #require(frame.reads.count == 1 && frame.reads[0].name.lowercased().contains("notes"))
                    let title = mode == "wrong" ? "Lake" : "Pine"
                    let args: [String:CJ] = mode == "broad" ? [:] : ["filter":.object(["title":.string(title)])]
                    return try RealComponentFixture.proposal(frame.reads[0].handle,args)
                }
                #expect(result.receipts.map(\.table) == (exact ? ["notes"] : []), "scope \(i) \(mode)")
                #expect(result.receipts.flatMap(\.ids).isEmpty)
                #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
            }
        }
    }

    // Supply the same exact title to each list in both orders. The host
    // validates the entry and column before the synthetic planner acts.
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
            ("任务清单中有标题为「Kite」的那一项吗？", "tasks", "matched"),
            ("笔记里有叫「Kite」的记录吗？", "notes", "matched"),
            ("In Tasks, is Kite still open?", "tasks", "status"),
            ("麻烦看看 Kite 这条笔记写了什么。", "notes", "body"),
            ("帮我看下 Kite 这条任务现在是什么状态。", "tasks", "status")
        ]
        for (index, example) in examples.enumerated() {
            let (question, owner, field) = example
            let row = Flagship.Single(id:"field",question:question,skill:"none",
                                      tables:index.isMultiple(of:2) ? ["notes","tasks"] : ["tasks","notes"])
            let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
                let refs = frame.blocks.filter { $0.kind == .reference }
                #expect(frame.pages.isEmpty)
                if purpose == .reply {
                    let value = field == "body" ? "Quartz" : field == "priority" ? "high" : "open"
                    let single = #"{"items":[{"\#(field)":"\#(value)"}]}"#
                    #expect(refs.map(\.text) == [field == "matched" ? #"{"matched":true}"# : single], "field \(index)")
                    return "Verified."
                }
                #expect(refs.allSatisfy { $0.text == #"{"matched":true}"# })
                if step > 1 { return #"{"action":"answer"}"# }
                try #require(frame.reads.count == 1 && frame.reads[0].name.lowercased().contains(owner))
                return try RealComponentFixture.proposal(frame.reads[0].handle,["filter":.object(["title":.string("Kite")])])
            }
            #expect(result.receipts.map(\.table) == [owner], "field \(index)")
            #expect(result.receipts.flatMap(\.ids) == [owner == "tasks" ? "T17" : "N17"])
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
        for (i, text) in controls.enumerated() {
            let row = Flagship.Single(id:"noRead",question:text,skill:"none",tables:["tasks","notes"])
            let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                #expect(frame.reads.isEmpty, "control \(i)")
                #expect(frame.blocks.allSatisfy { $0.kind != .reference })
                if purpose == .reply { return "Needs clarification." }
                guard let op = frame.reads.first, n == 1 else { return #"{"action":"answer"}"# }
                return try RealComponentFixture.proposal(op.handle,["filter":.object(["title":.string("Kite")])])
            }
            #expect(result.receipts.isEmpty)
        }
    }

    // The receiver always asks for a larger window if invited to plan
    // again. The host must stop based on the actual projected result.
    @Test(arguments: [SubagentFixture.Route.subscription, .openai])
    func completeSubjectStopsAfterOneRead(_ route: SubagentFixture.Route) async throws {
        for (question, list, column, value) in [
            ("What is the current status of the task titled Kite?", "Tasks", "status", "open"),
            ("任务「Kite」的优先级是多少？", "Tasks", "priority", "high"),
            ("What is the priority of the task titled Kite?", "Tasks", "priority", "high"),
            ("What is the body of the note titled Kite?", "Notes", "body", "Quartz")
        ] {
            let report = try await SubagentFixture.observe(question, grants:"both", solo:true,
                clock:.init(), billing:route) { body,_ in
                var request = URLRequest(url:URL(fileURLWithPath:"/"))
                request.httpBody = body
                let frame = try Flagship.Frame(request, expectsStream:route == .subscription)
                let envelope = try #require(JSONSerialization.jsonObject(with:body) as? [String:Any])
                let rules = try #require(envelope["instructions"] as? String)
                let refs = frame.blocks.filter { $0.kind == .reference }
                #expect(frame.pages.isEmpty && !rules.contains("Kite"))
                if rules.contains("Next step only.") {
                    let offer = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
                    #expect(offer.name.contains(list) && refs.isEmpty)
                    let repeated = frame.blocks.contains { $0.text.contains(#"{"matched":true}"#) }
                    let input: [String:CJ] = ["filter":.object(["title":.string("Kite")]), "limit":.int(repeated ? 10 : 1)]
                    return .text(try RealComponentFixture.proposal(offer.handle,input))
                }
                let ref = try #require(refs.count == 1 ? refs.first : nil)
                #expect(ref.label.hasPrefix(list) && ref.label.contains("verified exact title filter"))
                #expect(ref.text == #"{"items":[{"\#(column)":"\#(value)"}]}"#)
                #expect(rules.contains("Host verification for \(ref.citation):"))
                #expect(rules.contains("exactly one matching record"))
                return .text("Checked.")
            }
            #expect(report.calls.map(\.purpose) == [.lookup,.reply])
            #expect(report.receipts.map(\.package) == [list.lowercased()])
            #expect(report.status == .completed && report.answer == "Checked.")
        }
    }

    // A field proof identifies the projected result. It need not be
    // permission to replace the original record command.
    @Test func projectedColumnAndSingleCommandAttestation() async throws {
        for question in [
            "What is the status of the task named Pine?",
            "No edits. What is the status of the task named Pine?",
            "Check the task titled Pine in Tasks, not Kite. What is its status?"
        ] {
            let row = Flagship.Single(id:"proofBoundary",question:question,skill:"none",tables:["notes","tasks"])
            let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                #expect(frame.pages.isEmpty)
                let refs = frame.blocks.filter { $0.kind == .reference }
                if purpose == .reply {
                    let ref = try #require(refs.count == 1 ? refs.first : nil)
                    #expect(ref.label.hasPrefix("Tasks"))
                    #expect(ref.text == #"{"items":[{"status":"open"}]}"#)
                    let data = try JSONSerialization.jsonObject(with:frame.roles) as? [String:Any]
                    let rules = try #require(data?["instructions"] as? String)
                    let tagged = ref.label.contains("verified exact title filter")
                    let attributed = rules.contains("Host verification for \(ref.citation):")
                    #expect(tagged && attributed)
                    return "Reviewed."
                }
                #expect(refs.allSatisfy { $0.text == #"{"matched":true}"# })
                guard n == 1 else { return #"{"action":"answer"}"# }
                let op = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
                #expect(op.name.contains("Tasks"))
                return try RealComponentFixture.proposal(op.handle,["filter":.object(["title":.string("Pine")])])
            }
            #expect(result.completed && result.answerMatchesWire && result.pairedAnswer)
            #expect(result.receipts.map(\.table) == ["tasks"])
            #expect(result.receipts.flatMap(\.ids) == ["T93"])
        }
    }

    // Record kind must still resolve the subject. A verb referring to a
    // column is neither a column itself nor authority to read the full row.
    @Test func projectedSubjectKeepsItsField() async throws {
        let query = "For the Workshop index, could you verify how the title is spelled on the task named Kite?"
        let samples = [
            (query, "tasks", "Kite", "T17"),
            ("Please check how the title is displayed on the note called Lake.", "notes", "Lake", "N42"),
            (query.replacingOccurrences(of:"task named", with:"entry named"), "", "Kite", ""),
            (query.replacingOccurrences(of:"Workshop", with:"Other"), "", "Kite", ""),
            (query.replacingOccurrences(of:"title is", with:"version is"), "", "Kite", ""),
            (query.replacingOccurrences(of:"title is", with:"unknown is"), "", "Kite", ""),
            ("Don't verify how the title is spelled on the task named Kite.", "", "Kite", ""),
            ("Rewrite “how the title is displayed on the note called Lake”.", "", "Lake", "")
        ]
        for (text, owner, title, expected) in samples {
            for mode in owner.isEmpty ? ["refuse"] : ["exact", "broad", "other", "changed"] {
                let row = Flagship.Single(id:"subject",question:text,skill:"none",tables:["tasks","notes"])
                let correct = mode == "exact"
                let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { n,purpose,frame in
                    #expect(frame.pages.isEmpty)
                    let refs = frame.blocks.filter { $0.kind == .reference }
                    if purpose == .reply {
                        if correct {
                            let item = try #require(refs.count == 1 ? refs.first : nil)
                            #expect(item.label.contains("verified exact title filter"))
                            let projection = try JSONDecoder().decode(CJ.self,from:Data(item.text.utf8))
                            #expect(projection == .object(["items":.array([.object(["title":.string(title)])])]))
                        } else { #expect(refs.isEmpty) }
                        return "Controlled answer."
                    }
                    #expect(refs.allSatisfy { $0.text == #"{"matched":true}"# })
                    guard n == 1 else { return #"{"action":"answer"}"# }
                    let offered = frame.reads
                    #expect(!owner.isEmpty && offered.count == 1 && offered[0].name.lowercased().contains(owner))
                    guard let selected = offered.first(where: {
                        mode != "other" || !$0.name.lowercased().contains(owner)
                    }) else { return #"{"action":"answer"}"# }
                    var args: [String:CJ] = ["limit":.int(2)]
                    if mode != "broad" { args["filter"] = .object(["title":.string(mode == "changed" ? "Pine" : title)]) }
                    return try RealComponentFixture.proposal(selected.handle, args)
                }
                #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
                #expect(result.receipts.count == (correct ? 1 : 0), "\(mode) \(owner)")
                #expect(result.receipts.flatMap(\.ids) == (correct ? [expected] : []))
            }
        }
    }

    @Test(arguments: ["value", "missing", "stale", "broad", "whether"])
    func verifyProjectedColumnAfterAnExclusion(_ mode: String) async throws {
        let title = mode == "missing" ? "Unused" : "Kite"
        let text = mode == "whether" ? "Check whether there is a task titled Kite in Tasks." :
            "Check the task titled \(title) in Tasks, not Pine. What is its status?"
        let row = Flagship.Single(id:"column",question:text,skill:"none",tables:["tasks","notes"])
        let refused = mode == "stale" || mode == "broad"
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            #expect(frame.pages.isEmpty)
            let refs = frame.blocks.filter { $0.kind == .reference }
            let wire = String(decoding:frame.roles,as:UTF8.self)
            #expect(!["T17","T42","N17","N42","2027-04-01","Quartz"].contains(where:wire.contains))
            if purpose == .reply {
                if refused {
                    #expect(refs.isEmpty)
                } else {
                    let ref = try #require(refs.count == 1 ? refs.first : nil)
                    switch mode {
                    case "whether": #expect(ref.text == #"{"matched":true}"#)
                    case "missing": #expect(ref.text == #"{"matched":false}"#)
                    default:
                        let result = try JSONDecoder().decode([String:[[String:String]]].self,from:Data(ref.text.utf8))
                        #expect(result.count == 1 && result["items"]?.count == 1)
                        let item = try #require(result["items"]?.first)
                        #expect(item.count == 1 && item["status"]?.isEmpty == false)
                    }
                }
                return "Controlled response."
            }
            guard step == 1 else {
                #expect(refs.allSatisfy { [#"{"matched":true}"#, #"{"matched":false}"#].contains($0.text) })
                return #"{"action":"answer"}"#
            }
            let op = try #require(frame.reads.count == 1 ? frame.reads.first : nil)
            #expect(op.name.lowercased().contains("tasks"))
            var input: [String:CJ] = ["limit":.int(2)]
            if mode != "broad" {
                input["filter"] = .object(["title":.string(mode == "stale" ? "Pine" : title)])
            }
            return try RealComponentFixture.proposal(op.handle,input)
        }
        #expect(result.receipts.count == (refused ? 0 : 1))
        if !refused {
            #expect(result.receipts.flatMap(\.ids) == (mode == "missing" ? [] : ["T17"]))
            #expect(result.events.last == "completed")
        }
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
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
        let row = Flagship.Single(id:"results",question:question,skill:"none",tables:["tasks","notes"])
        let result = try await Flagship.run(.tasks,.unrestricted,withSkill:false,single:row) { step,purpose,frame in
            let wire = String(decoding:frame.roles,as:UTF8.self)
            #expect(frame.pages.isEmpty)
            #expect(!["T17","T42","N17","N42","Quartz","2027-04-01"].contains(where:wire.contains))
            let count = both ? 2 : 1
            if purpose == .reply {
                let refs = frame.blocks.filter { $0.kind == .reference }
                let expected = stopEarly ? count - 1 : count
                #expect(refs.count == expected)
                for ref in refs {
                    let source = ref.label.lowercased().components(separatedBy:" · ").first
                    #expect(source == "tasks" || source == "notes")
                    let present = !both || source == "notes"
                    #expect(ref.text == (present ? #"{"matched":true}"# : #"{"matched":false}"#))
                }
                return "Controlled response."
            }
            guard step <= count - (stopEarly ? 1 : 0) else { return #"{"action":"answer"}"# }
            let target = step == 1 ? "tasks" : "notes"
            let op = try #require(frame.reads.first { $0.name.lowercased().contains(target) })
            return try RealComponentFixture.proposal(op.handle, ["filter":.object(["title":.string(label)])])
        }
        #expect(result.receipts.count == (both ? 2 : 1) - (stopEarly ? 1 : 0))
        if both || !stopEarly { #expect(result.events.contains("completed/insufficientEvidence") == stopEarly) }
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
    }

    @Test(arguments: Flagship.Package.allCases, ["found", "empty", "wrong", "detail", "titles"])
    func deliveredFields(_ table: Flagship.Package, _ mode: String) async throws {
        let noun = table == .tasks ? "任务" : "笔记"
        let value = mode == "empty" ? "Absent" : "Kite"
        let question = mode == "detail" ? Flagship.Question.directName.text(table) :
            mode == "titles" ? "按现在的顺序列出\(noun)标题，每次取两条，一直列到最后。" :
            "帮我查一下，\(noun)里有没有一条叫 \(value) 的？"
        let row = Flagship.Single(id:"fields",question:question,skill:"none",tables:[table.rawValue])
        let result = try await Flagship.run(table,.unrestricted,withSkill:false,single:row) { step, purpose, frame in
            let wire = String(decoding:frame.roles,as:UTF8.self)
            if mode != "detail" {
                let markers = table.ids + ["2027-04-0","Quartz","Drift","Spruce"]
                #expect(!markers.contains(where: wire.contains))
                #expect(frame.pages.isEmpty)
            }
            if purpose == .reply {
                let references = frame.blocks.filter { $0.kind == .reference }
                switch mode {
                case "detail":
                    #expect(frame.pages.flatMap(\.ids) == [table.ids[0]])
                    #expect(wire.contains(table == .tasks ? "2027-04-01" : "Quartz"))
                case "wrong": #expect(references.isEmpty)
                case "titles":
                    #expect(references.count == 2)
                    let pages = try references.map { try JSONDecoder().decode([String:[String]].self,from:Data($0.text.utf8)) }
                    #expect(pages == [["titles": Array(table.titles.prefix(2))], ["titles": [table.titles[2]]]])
                default:
                    #expect(references.map(\.text) == [mode == "empty" ? #"{"matched":false}"# : #"{"matched":true}"#])
                }
                return "Controlled response."
            }
            if mode == "titles" && step > 1 {
                #expect(!table.titles.contains(where: wire.contains))
            }
            guard let op = frame.reads.first, step == 1 || (step == 2 && mode == "titles") else {
                return #"{"action":"answer"}"#
            }
            var input: [String:CJ] = ["limit":.int(2)]
            if mode == "titles" { input["offset"] = .int((step-1)*2) }
            else { input["filter"] = .object(["title":.string(mode == "wrong" ? table.titles[1] : value)]) }
            return try RealComponentFixture.proposal(op.handle,input)
        }
        #expect(result.completed && result.pairedAnswer && result.answerMatchesWire)
        #expect(result.steps.last?.purpose == "reply")
        #expect(result.receipts.count == (mode == "titles" ? 2 : mode == "wrong" ? 0 : 1))
        if mode == "empty" || mode == "found" {
            #expect(!result.events.contains("completed/insufficientEvidence"))
        }
        let expected = mode == "titles" ? table.ids : ["found","detail"].contains(mode) ? [table.ids[0]] : []
        #expect(result.receipts.flatMap(\.ids) == expected)
    }
}
#endif
