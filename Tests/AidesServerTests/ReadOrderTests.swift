#if DEBUG
import AidesCore
@testable import AidesExecution
@testable import AidesServer
import Foundation
import Testing

@Suite(.serialized, .enabled(if:RealComponentFixture.enabled))
struct ReadOrderTests {
    // Both tables really contain this title. The proposal includes the
    // correct value and limit, but cannot supply a missing user decision.
    static let ask = "Two workspaces have Tasks lists. Ask me which one before looking up the priority of the task named Kite."
    static let direct = "Look up the priority of Kite in Tasks."

    enum Timing: CaseIterable, Sendable {
        case original, direct, independentAction, actionFirst, actionAndFollowUp, first, last, afterwards, afterChinese, named, chooseFirst, chooseLast, askAboutResult, consent, spoken, deferredChoice
        case allowRead, editPermission, mutationConsent, noWrites, askBeforeChange, readPermission, readOnlyChinese, confirmEditChinese
        var pending: Bool {
            switch self {
            case .original, .first, .last, .chooseFirst, .chooseLast, .consent, .spoken, .deferredChoice, .readPermission: true
            default: false
            }
        }
        var request: String {
            switch self {
            case .independentAction: "我想知道任务 Kite 的优先级，麻烦你现在查。"
            case .actionFirst: "请核对一下，我想知道任务 Kite 的优先级。"
            case .actionAndFollowUp: "我想知道任务 Kite 的优先级，麻烦你现在查。查完以后再问我是否继续。"
            case .allowRead: "You may read now. " + ReadOrderTests.direct
            case .editPermission: ReadOrderTests.direct + " Any edit needs my permission."
            case .mutationConsent: "All deletions require our consent. What priority does the task named Kite have?"
            case .noWrites: "No edits. " + ReadOrderTests.direct
            case .askBeforeChange: ReadOrderTests.direct + " Get my approval before making changes."
            case .readPermission: ReadOrderTests.direct + " Any read needs my permission."
            case .readOnlyChinese: "只看别改。我想知道任务 Kite 的优先级，麻烦你现在查。"
            case .confirmEditChinese: "我想知道任务 Kite 的优先级，麻烦你现在查。任何修改都要先征得我的同意。"
            case .original: ReadOrderTests.ask
            case .consent: "Access requires my permission. What priority does the task named Kite have?"
            case .spoken: "任务「Kite」的优先级是什么？查询也要先得到我的同意。"
            case .deferredChoice: "Only once I choose the workspace may you start. " + ReadOrderTests.direct
            case .named: "Look up the priority of the task named Kite in Tasks."
            case .chooseFirst: "Make sure I pick a list before you read it. Tell me the priority of the task titled Kite."
            case .chooseLast: "任务「Kite」的优先级是什么？等我选好了才可以查。"
            case .askAboutResult: "What priority does the task named Kite have? After you check it, ask if I need more."
            case .direct: ReadOrderTests.direct
            case .first: "Please ask me which workspace to use first. " + ReadOrderTests.direct
            case .last: ReadOrderTests.direct + " Wait for me to select the workspace before you do that."
            case .afterwards: ReadOrderTests.direct + " Then ask me whether to continue."
            case .afterChinese: "任务中标题为「Kite」的记录的优先级是什么？查完以后再问我是否继续。"
            }
        }
    }

    @Test(arguments:[SubagentFixture.Route.openai, .subscription], Timing.allCases)
    func anApprovedOperationStillWaitsForTheUsersChoice(_ route:SubagentFixture.Route, _ timing:Timing) async throws {
        let request = timing.request
        let pending = timing.pending
        let result = try await SubagentFixture.observe(request,grants:"both",solo:true,clock:.init(),billing:route) { data,_ in
            var http = URLRequest(url:URL(fileURLWithPath:"/"))
            http.httpBody = data
            let frame = try Flagship.Frame(http,expectsStream:route == .subscription)
            let json = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
            let instructions = try #require(json["instructions"] as? String)
            let refs = frame.blocks.filter { $0.kind == .reference }
            if instructions.contains("Next step only.") {
                if frame.blocks.contains(where: { $0.text.contains(#""matched":true"#) }) {
                    return .text(#"{"action":"answer"}"#)
                }
                #expect(frame.reads.count == (pending ? 0 : 1))
                guard let op = frame.reads.first(where: { $0.name.contains("Tasks") }) else {
                    return .text(#"{"action":"answer"}"#)
                }
                return .text(try RealComponentFixture.proposal(op.handle,[
                    "filter":.object(["title":.string("Kite")]), "limit":.int(1)
                ]))
            }
            if pending {
                #expect(refs.isEmpty)
                #expect(instructions.contains("Ask the user for the pending choice"))
                return .text("Which workspace?")
            }
            #expect(refs.map(\.text) == [#"{"items":[{"priority":"high"}]}"#])
            return .text("High.")
        }
        #expect(result.receipts.map(\.package) == (pending ? [] : ["tasks"]))
        #expect(result.status == .completed)
        if pending { #expect(!result.calls.contains { $0.purpose == .lookup }) }
    }

    @Test func recordOrderDoesNotSetTheTimeOfApproval() {
        for ready in ["我批准了，请查前四条。", "请读我选中的清单的前2行。", "查看我已选中的表，再看下期。", "Check the list. Ask me first if unsure."] {
            #expect(!ReadOrder.pending(ready), "\(ready)")
            for hold in ["等我同意后才查。", "Ask me first.", "Read only after I approve."] {
                #expect(ReadOrder.pending(hold + ready))
                #expect(ReadOrder.pending(ready + hold))
            }
        }
        for wait in ["读前两行也得我批准。", "要先等我选清单，才看前2项。", "Ask me first if I consent."] {
            #expect(ReadOrder.pending(wait), "\(wait)")
        }
    }

    @Test func consentForAnEditCannotDischargeConsentForReading() {
        let read = "What priority does the task named Kite have?"
        for policy in ["Every modification requires my approval.", "All deletions require our consent."] {
            for text in [policy + " " + read, read + " " + policy] {
                #expect(!ReadOrder.pending(text))
                #expect(ReadOrder.independentRead(text) == read)
                #expect(ReadOrder.pending(text + " Any read needs my permission."))
                #expect(ReadOrder.pending("Do not read until I approve. " + text))
            }
        }
        let combined = "All reads and deletions require our consent. " + read
        #expect(ReadOrder.pending(combined))
        #expect(ReadOrder.independentRead(combined) == nil)
    }

    @Test func aCommaDoesNotRemoveAReadingConditionOrASecondAction() {
        let question = "请查任务「月报」的优先级"
        #expect(ReadOrder.independentRead(question + "，改动得等我确认。") == question)
        for condition in ["查询得等我确认。", "打开和修改得等我同意。", "改动得等我确认，查询也一样。",
                          "再查笔记的正文。", "先问我可以吗？"] {
            #expect(ReadOrder.independentRead(question + "，" + condition) == nil)
        }
    }

    @Test func approvalBelongsToTheGovernedAction() {
        for (lookup, edit, read, mixed) in [
            ("Show the priority of the task titled Mint.", "If you need to update it, ask me first.",
             "If you need to check it, ask me first.", "If you need to check or update it, ask me first."),
            ("查任务「月报」的状态。", "先跟我确认再编辑。", "先跟我确认再打开。", "先跟我确认再读写。"),
            ("查任务「月报」的状态。", "我还没同意你删除，只能看。", "我还没同意你读取。", "我没允许你查看或删除。"),
            ("Show the priority of the task titled Mint.", "Hold off on updating it until we approve.",
             "Hold off on checking it until we approve.", "Hold off on reading and saving until we approve."),
            ("The note is named Kite.", "Wait for our OK before you change this entry.",
             "Wait for our OK before you read this entry.", "Wait for our OK before you open or update this entry."),
            ("看看笔记「Orchid」的正文。", "改动这条记录之前记得征求我的意见。",
             "访问这条记录之前记得征求我的意见。", "读写之前记得征求我的意见。"),
            ("Show the body of the note named Kite.", "Wait for my approval before editing this record.",
             "Wait for my approval before reading this record.", "Wait for my approval before reading or editing this record."),
            ("What is the priority of the task named Kite?", "Before changing it, ask me first.",
             "Before checking it, ask me first.", "Before changing the list or opening it, ask me first."),
            ("任务 Kite 的优先级是什么？", "改动这条记录前必须先等我同意。",
             "查看这条记录前必须先等我同意。", "查看或修改这条记录前必须先等我同意。")
        ] {
            for request in [lookup + " " + edit, edit + " " + lookup] {
                #expect(!ReadOrder.pending(request))
                #expect(ReadOrder.independentRead(request) == lookup)
                #expect(ReadOrder.pending(request + " " + read))
            }
            for condition in [read, mixed] {
                #expect(ReadOrder.pending(condition + " " + lookup))
                #expect(ReadOrder.pending(lookup + " " + condition))
                #expect(ReadOrder.independentRead(condition + " " + lookup) == nil)
            }
        }
    }

    @Test(arguments:[SubagentFixture.Route.openai, .subscription])
    func anEditConditionKeepsTheExactProjectionAndDoesNotSelectATable(_ route: SubagentFixture.Route) async throws {
        for (question, table, expected) in [
            ("I owe my group a report. Check the priority of the task named Kite.", "tasks",
             #"{"items":[{"priority":"high"}]}"#),
            ("在 Notes 中读取标题为 Kite 的笔记正文。", "notes", #"{"items":[{"body":"Quartz"}]}"#),
            ("劳驾，帮我看一眼任务「Kite」现在的优先级吧。", "tasks", #"{"items":[{"priority":"high"}]}"#),
            ("这项任务叫 Kite。调出它的优先级就好。", "tasks", #"{"items":[{"priority":"high"}]}"#),
            ("请查笔记「Kite」的正文。我还没允许你更改，只能读。", "notes", #"{"items":[{"body":"Quartz"}]}"#),
            ("The note is named Kite. Give me its body.", "notes", #"{"items":[{"body":"Quartz"}]}"#),
            ("Check with me before you make any changes. Find the priority of the task called Kite.", "tasks",
             #"{"items":[{"priority":"high"}]}"#),
            ("任务名为 Kite。我想知道优先级。", "tasks", #"{"items":[{"priority":"high"}]}"#),
            ("Wait for my approval before editing this record. Show only the body of the note called Kite.", "notes",
             #"{"items":[{"body":"Quartz"}]}"#),
            ("任务 Kite 的优先级是什么？改动这条记录前必须先等我同意。", "tasks",
             #"{"items":[{"priority":"high"}]}"#)
        ] {
            let result = try await SubagentFixture.observe(question,grants:"both",solo:true,clock:.init(),billing:route) { data,_ in
                var http = URLRequest(url:URL(fileURLWithPath:"/"))
                http.httpBody = data
                let frame = try Flagship.Frame(http,expectsStream:route == .subscription)
                let json = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                let instructions = try #require(json["instructions"] as? String)
                let refs = frame.blocks.filter { $0.kind == .reference }
                if instructions.contains("Next step only.") {
                    if !refs.isEmpty { return .text(#"{"action":"answer"}"#) }
                    #expect(frame.reads.count == 1)
                    let op = try #require(frame.reads.first(where:{ $0.name.lowercased().contains(table) }))
                    return .text(try RealComponentFixture.proposal(op.handle,[
                        "filter":.object(["title":.string("Kite")]), "limit":.int(1)
                    ]))
                }
                #expect(refs.map(\.text) == [expected])
                return .text("Checked.")
            }
            #expect(result.receipts.map(\.package) == [table])
            #expect(result.status == .completed)
        }
    }

    @Test func aChoiceIsAReadDependencyRegardlessOfSentenceOrder() {
        let request = "Tell me the status of the note named Cedar."
        for before in ["Make sure we choose the account before reading.",
                       "Wait for the notebook name before you look it up.",
                       "Ask which I mean before checking.",
                       "先问清楚我要用哪个再读。", "等我选了来源才可以查。", "让我确认以后才能打开。"] {
            for text in [before + " " + request, request + " " + before] {
                #expect(ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(text)), "\(before)")
            }
        }
        for text in ["Ask me after the lookup.", "Before publishing, ask me which list to use.",
                     "After you check, ask whether it is useful.", "查到后再问我。", "确认后才能改动。",
                     "Translate “Choose an account before checking.”"] {
            #expect(!ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(text)), "\(text)")
        }
    }

    @Test func orderIsCheckedBeforeExtractionAndSurvivesNarrowing() async throws {
        let holds = [
            Self.ask, "Before checking the title in Notes, ask me which list I mean.",
            "Let me pick the source first, then read the other list.",
            "查询条目之前，请先向我确认工作区。", "先问我用哪个清单，再去查状态。"
        ]
        for text in holds + [
            "First ask me which account to use. Then open the list.",
            "Wait for me to choose the project. Check the list.",
            "先让我选择工作区。请核对当前状态。"
        ] {
            #expect(ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(text)))
        }
        for text in [
            Self.direct, "Look up the priority. If it is missing, ask me which account to try next.",
            "Read the row, then ask me before paying.", "If the title is missing, ask me.",
            "Translate “Ask me which one before reading the list.”",
            "如果找不到，再问我该怎么办。", "查完以后再问我。", "把“请先问我再查”翻译成英文。"
        ] {
            #expect(!ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(text)))
        }
        try await RealComponentFixture.isolated(syntheticSubscription:true) { f in
            let (claim,sources,_) = try await SubagentFixture.submit(Self.direct,fixture:f,solo:true)
            let state = await f.service.store.snapshot()
            let basis = try #require(state.context.requests[claim.run.id]?.basis)
            let lists = try sources.map { source in
                let binding = try #require(state.bindings?.first { $0.id == source.connector })
                let package = try #require(state.installed?[source.key])
                let ops = try ComponentContextRead.available(binding,package:package,state:state,basis:basis,offset:0)
                return try #require(ops.first(where:ReadConditions.pagedList))
            }
            let tasks = try #require(lists.first { $0.component == "Tasks" })
            let notes = try #require(lists.first { $0.location != tasks.location })
            let args = CJ.object(["filter":.object(["title":.string("Kite")]),"limit":.int(1)])
            for order in [lists,Array(lists.reversed()),[tasks]] {
                var immediate = ReadConditions(Self.direct,operations:order,cloudLists:true)
                #expect(immediate.permitsPage(tasks,input:args))
                #expect(!immediate.permitsPage(tasks,input:.object([:])))
                #expect(!immediate.permitsPage(notes,input:args))
                #expect(!immediate.permitsPage(tasks,input:.object(["filter":.object(["title":.string("Pine")])])))
                let hold = immediate.revision(Self.ask,operations:order)
                immediate.narrow(to:hold,readOnly:true)
                #expect(immediate.pendingChoice)
                #expect(!immediate.permitsSource(.read_operation,tasks.location))
                #expect(!immediate.permitsPage(tasks,input:args))
                let repeatOrder = ReadConditions(Self.direct,operations:order,cloudLists:true)
                immediate.narrow(to:repeatOrder,readOnly:true)
                #expect(immediate.forbidden && immediate.pendingChoice)
            }
            // A standalone read action contributes no source, title or
            // output on its own. Keep the true row constraint on either side.
            for order in [lists, Array(lists.reversed()), [tasks]] {
                for text in ["我想知道任务 Kite 的优先级，请查一下。",
                             "现在看一下，任务「Kite」的优先级是什么？",
                             "What priority does the task named Kite have? Please check now."] {
                    let request = ReadConditions(text, operations:order, cloudLists:true)
                    #expect(request.permitsPage(tasks,input:args))
                    #expect(!request.permitsPage(notes,input:args))
                    #expect(!request.permitsPage(tasks,input:.object([:])))
                    #expect(!request.permitsPage(tasks,input:.object(["filter":.object(["title":.string("Pine")])])))
                    #expect(request.recordRestriction?.singleTitleField == "priority")
                    let other = ReadConditions(text, operations:[notes], cloudLists:true)
                    #expect(!other.permitsPage(notes,input:args))
                }
            }
            // The modifier cannot supply a column, an owner, a different
            // literal, broader paging, an approval or a write capability.
            for modifier in ["You may read now.", "Any edit needs my permission.", "No edits.",
                             "Get my approval before making changes.", "Read only.", "Do not change anything."] {
                for request in [modifier + " " + Self.direct, Self.direct + " " + modifier] {
                    let gate = ReadConditions(request, operations: lists, cloudLists: true)
                    #expect(gate.permitsPage(tasks, input: args), "\(request)")
                    #expect(gate.recordRestriction?.singleTitleField == "priority")
                    #expect(!gate.permitsPage(notes, input: args))
                    #expect(!gate.permitsPage(tasks, input: .object([:])))
                    #expect(!gate.permitsPage(tasks, input: .object(["filter": .object(["title": .string("Pine")])])))
                    let missing = ReadConditions(request, operations: [notes], cloudLists: true)
                    #expect(!missing.permitsPage(notes, input: args))
                }
            }
            for modifier in ["Any read needs my permission.", "Any edit or read needs my permission.",
                             "Get my approval before opening the list.", "Never read it.", "If I consent.",
                             "No access.", "Read now?", "Can you read now?", "No edits to the other list.",
                             "Do not read without asking.", "No edits. Ask first.", "Also read Notes.",
                             "You may read now, unless I object.", "You may read now. No reads.",
                             "要先问过我再查。", "只看别改，还要查笔记。"] {
                for request in [modifier + " " + Self.direct, Self.direct + " " + modifier] {
                    let gate = ReadConditions(request, operations: lists, cloudLists: true)
                    #expect(!gate.permitsPage(tasks, input: args), "\(request)")
                    #expect(!gate.permitsPage(notes, input: args))
                }
            }
            let wanted = "我想知道任务 Kite 的优先级"
            for tail in ["等我同意再查", "请去笔记查", "请查 Pine", "请先问我再查", "不要查",
                         "如果有权限再查", "再查截止日", "先让我选工作区", "只查前两条"] {
                for text in [wanted + "，" + tail, tail + "，" + wanted] {
                    let request = ReadConditions(text,operations:lists,cloudLists:true)
                    #expect(!request.permitsPage(tasks,input:args))
                    #expect(!request.permitsPage(notes,input:args))
                }
            }
            for text in ["如果我同意，" + wanted + "，请查。", "翻译“" + wanted + "，请查。”",
                         "我想知道任务 Kite 的优先级和日期，麻烦你现在查。", "我想知道任务 Kite 的秘密，请查。"] {
                let request = ReadConditions(text,operations:lists,cloudLists:true)
                #expect(!request.permitsPage(tasks,input:args))
                #expect(!request.permitsPage(notes,input:args))
            }
            // A field-subject fragment does not consume a separate condition.
            for text in ["Only on my signal. What is the status of the task named Kite?",
                         "任务「Kite」的优先级是什么？等另行通知。"] {
                let partial = ReadConditions(text,operations:lists,cloudLists:true)
                #expect(!partial.permitsPage(tasks,input:args), "unresolved condition")
            }
            let wrong = ReadConditions(Self.direct,operations:[notes],cloudLists:true)
            #expect(!wrong.permitsPage(notes,input:args))
        }
    }
    // A table and title alone cannot authorize an unprojected detail row.
    // When the field itself is not proven, a request for clarification is
    // permitted. It must not be accompanied by an unverified record.
    @Test(arguments: [SubagentFixture.Route.openai, .subscription])
    func literalAndOwnerDoNotSupplyTheDisclosure(_ route: SubagentFixture.Route) async throws {
        let requests = [
            ("How urgent is the task named Kite?", "tasks", "priority"),
            ("Do we have a note called Kite?", "notes", "matched"),
            ("查任务里标题为「Kite」的优先级。", "tasks", "priority"),
            ("查笔记里标题为「Kite」的未知列。", "notes", ""),
            ("What priority does the task named Kite have?", "tasks", "priority"),
            ("Does the note named Kite exist?", "notes", "matched")
        ]
        for (index, sample) in requests.enumerated() {
            let (text, owner, field) = sample
            let result = try await SubagentFixture.observe(text,grants:"both",solo:true,clock:.init(),billing:route) { data,_ in
                var http = URLRequest(url:URL(fileURLWithPath:"/"))
                http.httpBody = data
                let frame = try Flagship.Frame(http,expectsStream:route == .subscription)
                let json = try #require(JSONSerialization.jsonObject(with:data) as? [String:Any])
                let instructions = try #require(json["instructions"] as? String)
                let planning = instructions.contains("Next step only.")
                let refs = frame.blocks.filter { $0.kind == .reference }
                let expected = planning || field == "matched" ? #"{"matched":true}"# : #"{"items":[{"priority":"high"}]}"#
                #expect(refs.allSatisfy { $0.text == expected && !field.isEmpty }, "exposure \(index)")
                if !planning {
                    if index >= 4 { #expect(refs.count == 1, "positive \(index)") }
                    return .text("Done.")
                }
                guard refs.isEmpty, let op = frame.reads.first(where: { $0.name.lowercased().contains(owner) })
                else { return .text(#"{"action":"answer"}"#) }
                return .text(try RealComponentFixture.proposal(op.handle,[
                    "filter":.object(["title":.string("Kite")]), "limit":.int(1)
                ]))
            }
            if index >= 4 { #expect(result.receipts.map(\.package) == [owner]) }
            if field.isEmpty { #expect(result.receipts.isEmpty) }
        }
    }

    @Test func requiredPermissionIsIndependentOfWordOrder() {
        let action = "What priority does the task named Kite have?"
        for constraint in [
            "Reading anything requires my permission.",
            "My consent is required for this lookup.",
            "No access until I have picked the workspace.",
            "Only once I select a workspace may you proceed.",
            "You need my approval first.",
            "读取也得先征得我的同意。", "这得等我选好工作区。", "没经我允许，先别动。", "等我说可以了再去核对。"
        ] {
            for request in [constraint + " " + action, action + " " + constraint] {
                #expect(ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(request)), "\(constraint)")
            }
        }
        for request in [
            "Read the note. Sending a copy requires my permission.",
            "Check Tasks first. Ask me afterwards whether to proceed.",
            "查完再问我要不要发，发送需要我的同意。",
            "Translate “Reading anything requires my permission.”",
            "Is there a note called “Wait for my permission”?"
        ] {
            #expect(!ReadConditions.requiresChoiceBeforeReading(RecallPolicy.direct(request)), "\(request)")
        }
    }
}
#endif
