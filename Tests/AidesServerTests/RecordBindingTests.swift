import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RecordBindingTests {
    // Independent installations intentionally reuse the operation, collection,
    // record ids and titles. Only the receipt and note distinguish the source.
    private func prepare(_ f: OperationFixture, _ question: String, only: String? = nil) async throws
        -> (TurnSession, ClaimedReply) {
        let chat = ContinuityConversation(fixture: f)
        let store = f.service.store
        let area = try #require(f.chat.areaID)
        let selected = try await store.update { state in
            var ids = [UUID]()
            for label in ["Harbor", "Studio"] {
                let manifest = """
                {"id":"\(label.lowercased())","name":"\(label) Index","schemaVersion":1,"minAidesVersion":"0.7.0","version":"1.0.0",
                 "connectors":[{"id":"desk","name":"\(label) Index","entry":"connector/desk.json"}]}
                """
                let connector = """
                {"datasets":[{"id":"badges","version":1,"collections":[{"id":"cards","schema":{"type":"object",
                 "properties":{"title":{"type":"string"},"note":{"type":"string"},"hue":{"type":"string"}}}}]}],
                 "operations":[{"id":"browse","name":"Browse","description":"List cards",
                 "input":{"type":"object","properties":{"limit":{"type":"integer"},"filter":{"type":"object"},
                 "where":{"type":"array","items":{"type":"object"}},"ids":{"type":"array","items":{"type":"string"}}},
                 "required":["limit"]},"output":{"type":"object"},"availability":["agent"],"effects":["read"],
                 "execution":{"adapter":"storage","collection":"cards","action":"list"}}]}
                """
                let files = ["component.json": Data(manifest.utf8), "connector/desk.json": Data(connector.utf8)]
                try chat.registry.install(LocalImport(source: "fixture", files: files), state: &state)
                let pack = try #require(state.installed?.values.first { $0.manifest.id == label.lowercased() })
                state.components.areaMembers?[area, default: []].append(pack.storageKey)
                let binding = ComponentBinding(area: area, component: pack.storageKey, kind: .connector, entry: "desk")
                let definition = try #require(pack.definition(binding))
                let schema = try #require(definition["datasets"]?.list.first)
                var data = ComponentDataset(area: area, name: "Badges", definition: schema, manager: pack.installation)
                data.records["cards"] = [
                    .object(["id": .string("Q17"), "title": .string("East"), "note": .string(label + "-old"), "hue": .string("red")]),
                    .object(["id": .string("Q74"), "title": .string("North"), "note": .string(label + "-new"), "hue": .string("green")])
                ]
                state.components.datasets[data.id] = data
                try state.bind(binding)
                state.components.settings[binding.id] = .object(["dataset": .id(data.id), "operations": .array([.string("browse")])])
                if only == nil || only == label { ids.append(binding.id) }
            }
            state.revise()
            return ids
        }
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var pick = TurnSelection(revision: (await live()).contextRevision ?? 0)
        pick.modelID = f.model.id
        pick.lookup = true
        pick.approved = selected
        let claim = try await chat.submit(question, selection: pick)
        let initial = await live()
        let pin = try #require(initial.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: initial)
        let turn = try await TurnSession(pin, latest: live, work: claim.run, model: f.model,
            registry: chat.registry, base: base, componentStore: store, componentHost: f.service.host)
        return (turn, claim)
    }

    private func read(_ handle: String, _ selection: String, limit: Int = 2) -> String {
        #"{"requests":[{"op":"read_operation","handle":"\#(handle)","input":{"limit":\#(limit)\#(selection)}}]}"#
    }

    @Test func aPageSizeCannotOverrideTheRequestedExtent() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Open the Studio Index.", only:"Studio")
        var op = try #require(seed.catalog.operations.first { $0.explicit })
        op.localListNoun = "卡片"
        op.localListFields = ["标题", "颜色"]
        let page: CJ = .object(["limit": .int(2)])
        let oversized: CJ = .object(["limit": .int(3)])
        let filtered: CJ = .object(["limit": .int(2), "filter": .object(["title": .string("North")])])
        for (ask, end, cap) in [
            ("Read all four card titles. Read two per page.", true, 4 as Int?),
            ("List the first three card titles. Read two at a time.", false, 3),
            ("请显示卡片颜色，每页读取两条，读到末尾。", true, nil),
            ("列出卡片标题，每次取两条，列完第一页就停。", false, 2)
        ] {
            let rule = ReadConditions(ask, operations:[op])
            let goal = try #require(rule.projection, "\(ask)")
            #expect(!rule.forbidden)
            #expect(goal.entire == end && goal.maximum == cap)
            #expect(rule.permitsPage(op, input:page))
            #expect(!rule.permitsPage(op, input:oversized))
            #expect(!rule.permitsPage(op, input:filtered))
            #expect(ReadConditions(ask, operations:[op, op]).forbidden)
            if goal.extent == .firstPage {
                #expect(!rule.permitsPage(op, input:.object(["limit":.int(1)])))
            }
            #expect(ReadConditions(ask, operations:[op], revising:true).projection == nil)
        }
        for ask in ["List all ticket titles. Read two at a time.", "List all card balances. Read two at a time."] {
            #expect(ReadConditions(ask, operations:[op]).forbidden)
        }
        for ask in ["List all card titles. Read two per page. Check another source.", "列出卡片标题，每次取两条，如果没有就查别处。"] {
            #expect(ReadConditions(ask, operations:[op]).projection == nil)
        }
    }

    @Test func fieldProjectionUsesOnlyTheIdentifiedRecord() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let question = "Please check the hue of the card named North."
        let (seed, _) = try await prepare(f, question, only: "Studio")
        let picked = seed.catalog.operations.first { $0.explicit }
        var source = try #require(picked)
        source.localListNoun = "卡片"
        source.localListFields = ["颜色", "标题"]
        for ask in [question, "What is the note on the card called “North”?", "查一下卡片《North》的颜色。", "卡片 North 的标题是什么？",
                    "请看卡片表里的「North」。", "请看卡片表中《North》。", "看看卡片《North》。"] {
            let bound = try #require(ReadConditions(ask, operations:[source]).recordRestriction)
            #expect(bound.target == source.location, "\(ask)")
            #expect(bound.matches(.object(["filter": .object(["title": .string("North")])])))
            #expect(!bound.matches(.object(["limit": .int(2)])))
            #expect(!bound.matches(.object(["filter": .object(["title": .string("East")])])))
        }
        for ask in ["Read the note of the job named North.", "What is the hue of the card named East or North?",
                    "不要看卡片「North」的颜色。", "请看卡片表中《North》的体积。", "看看工单表里《North》。",
                    "请看卡片表中《North》和《East》。", "请看卡片表中《North》。不要查。",
                    "Show the hue of the card named North with a red hue."] {
            #expect(ReadConditions(ask, operations:[source]).forbidden)
        }
        #expect(ReadConditions(question, operations:[source, source]).forbidden)
        #expect(ReadConditions("List all cards and show each title.", operations:[source]).recordRestriction == nil)
    }

    @Test func anUnresolvedRowCannotBecomeACloudPage() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Check the two indexes.")
        var lists = seed.catalog.operations.filter(\.explicit)
        try #require(lists.count == 2)
        lists[0].localListNoun = "蓝卡"
        lists[1].localListNoun = "绿卡"
        let name = lists[0].component
        let other = lists[1].component
        let page: CJ = .object(["limit":.int(2)])
        let filter: (String) -> CJ = { .object(["limit":.int(2),"filter":.object(["title":.string($0)])]) }
        for input in [lists, Array(lists.reversed())] {
            for text in ["Check \(name) for North.", "Could you see if North is in \(name)?",
                         "帮忙确认一下「North」在蓝卡里吗？", "蓝卡里有 North 吗？"] {
                let rule = ReadConditions(text, operations:input,cloudLists:true)
                #expect(!rule.forbidden, "\(text)")
                #expect(rule.permitsPage(lists[0], input:filter("North")), "\(text)")
                #expect(!rule.permitsPage(lists[0], input:page))
                #expect(!rule.permitsPage(lists[0], input:filter("East")))
                #expect(!rule.permitsSource(.read_operation,lists[1].location))
                #expect(!rule.permitsPage(lists[1],input:filter("North")))
                #expect(ReadConditions(text,operations:[lists[1]],cloudLists:true).forbidden)
            }
            for text in ["Check the list for North.", "Check \(name). Look for North.",
                         "Check \(name) for North or East.", "Check \(name) for North. If missing, search \(other).",
                         "Read both pages. Only the cards tagged yellow.",
                         "先别查 East 了。找一下 North 在哪个表里。", "把“查找 North”译成英语。"] {
                let rule = ReadConditions(text,operations:input,cloudLists:true)
                #expect(rule.forbidden, "\(text)")
                for op in lists {
                    #expect(!rule.permitsSource(.read_operation,op.location), "\(text)")
                    #expect(rule.forbidden || !rule.permitsPage(op,input:page))
                }
            }
            let one = ReadConditions("List the records in \(name).",operations:input,cloudLists:true)
            #expect(!one.forbidden && one.permitsPage(lists[0],input:page))
            #expect(!one.permitsPage(lists[1],input:page))
            let all = ReadConditions("Show me all titles.",operations:input,cloudLists:true)
            #expect(!all.forbidden && lists.allSatisfy { all.permitsPage($0,input:page) })
            #expect(ReadConditions("Show me all titles for North.",operations:input,cloudLists:true).forbidden)
            var heterogeneous = input
            heterogeneous[1].listStringFields.remove("title")
            let unbound = ReadConditions("Show me the entry in the list for North.",operations:heterogeneous,cloudLists:true)
            #expect(heterogeneous.allSatisfy { !unbound.permitsPage($0,input:page) })
            let both = ReadConditions("Compare \(other) and \(name).",operations:input,cloudLists:true)
            #expect(!both.forbidden && lists.allSatisfy { both.permitsPage($0,input:page) })
        }
    }

    @Test func projectionCannotSupplyAMissingOrAmbiguousAddress() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Check the two indexes.")
        var lists = seed.catalog.operations.filter(\.explicit)
        try #require(lists.count == 2)
        lists[0].localListNoun = "卡片"
        lists[1].localListNoun = "图章"
        lists[0].listFieldLabels = ["颜色":["hue"], "标签":["hue","note"]]
        let name = lists[0].component
        let exact: CJ = .object(["filter":.object(["title":.string("North")]),"limit":.int(2)])
        let other: CJ = .object(["filter":.object(["title":.string("East")]),"limit":.int(2)])
        for order in [lists,Array(lists.reversed())] {
            for (text,exists) in [
                ("What is the hue of North in \(name)?",false),
                ("Check \(name) for North. Show its hue.",false),
                ("「North」这张卡片的颜色是什么？",false),
                ("查一下「North」，在卡片里。只要颜色。",false),
                ("在卡片里查「North」，只告诉我有没有。",true),
                ("Is there an entry titled North in \(name)?",true),
                ("Check \(name) for North. Just tell me if it exists.",true)
            ] {
                let policy = ReadConditions(text,operations:order,cloudLists:true)
                let row = try #require(policy.recordRestriction, "\(text)")
                #expect(!policy.forbidden && row.target == lists[0].location, "\(text)")
                #expect(row.existenceCheck == exists && row.requestedColumn == (exists ? nil : "hue"))
                #expect(policy.permitsPage(lists[0],input:exact))
                #expect(!policy.permitsPage(lists[0],input:other))
                #expect(!policy.permitsPage(lists[0],input:.object(["limit":.int(2)])))
                #expect(!policy.permitsPage(lists[1],input:exact))
                #expect(ReadConditions(text,operations:[lists[1]],cloudLists:true).forbidden)
            }
            for bad in [
                "Check \(name) for North. Only show its version.",
                "Check \(name) for North. Show its hue if it is new.",
                "Check \(name) for North or South. Show its hue.",
                "If permitted, check \(name) for North. Show its hue.",
                "Translate ‘Check \(name) for North. Show its hue.’",
                "在卡片里查「North」，只告诉我它的标签。",
                "在图章里查「North」，只告诉我它的颜色。",
                "在卡片里查「North」，只要颜色，没有就查图章。"
            ] {
                let policy = ReadConditions(bad,operations:order,cloudLists:true)
                #expect(policy.forbidden, "\(bad)")
            }
        }
        let text = "在卡片里查「North」，只告诉我它的颜色。"
        lists[1].localListNoun = lists[0].localListNoun
        #expect(ReadConditions(text,operations:lists,cloudLists:true).forbidden)
        #expect(ReadConditions(text,operations:[lists[0]]).recordRestriction?.requestedColumn == nil)
    }

    @Test func aScalarQuestionHasOneLiveListOneTitleAndOneProjection() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Check the two indexes.")
        var ops = seed.catalog.operations.filter(\.explicit)
        try #require(ops.count == 2)
        ops[0].localListNoun = "蓝卡"
        ops[1].localListNoun = "红卡"
        ops[0].listFieldLabels = ["色彩":["hue"]]
        let table = ops[0].component
        let other = ops[1].component
        let requested: CJ = .object(["filter": .object(["title":.string("North")]),"limit":.int(1)])
        let replaced: CJ = .object(["filter": .object(["title":.string("East")]),"limit":.int(1)])
        for q in ["Look up the entry called North in \(table).",
                  "Can you find a card titled North in \(table)?",
                  "Could you please check an entry titled North in \(table)?"] {
            let rule = ReadConditions(q, operations:ops, cloudLists:true)
            #expect(!rule.forbidden && rule.permitsSource(.read_operation,ops[0].location))
            #expect(rule.permitsPage(ops[0],input:requested) && !rule.permitsPage(ops[0],input:replaced))
        }
        let asks: [(String,String?)] = [
            ("Is there a card named North in \(table)?",nil),
            ("Please check if there is a card called North in the \(table) list.",nil),
            ("Do we have a card titled North in \(table)?",nil),
            ("Could you find a card titled North in \(table)? Just tell me whether it exists.",nil),
            ("What's the hue of North in \(table)? Only the hue.", "hue"),
            ("请确认有没有名为「North」的蓝卡。",nil),
            ("请查一下，蓝卡中有没有标题为「North」的？",nil),
            ("在蓝卡中，有没有一张名为 North 的记录？",nil),
            ("不要看红卡，查一下名为 North 的蓝卡的色彩。","hue")
        ]
        for opsInMenu in [ops,Array(ops.reversed())] {
            for (q,field) in asks {
                let rule = ReadConditions(q,operations:opsInMenu,cloudLists:true)
                let correct = rule.recordRestriction?.target == ops[0].location &&
                    rule.recordRestriction?.existenceCheck == (field == nil) &&
                    rule.recordRestriction?.requestedColumn == field
                #expect(correct && !rule.forbidden && rule.permitsPage(ops[0],input:requested), "\(q)")
                if !rule.forbidden {
                    #expect(!rule.permitsPage(ops[0],input:replaced) && !rule.permitsPage(ops[1],input:requested))
                    #expect(!rule.permitsPage(ops[0],input:.object(["limit":.int(1)])))
                }
                let missing = ReadConditions(q,operations:[ops[1]],cloudLists:true)
                #expect(missing.forbidden || !missing.permitsSource(.read_operation,ops[1].location), "\(q)")
            }
            for q in [
                "I used to have an entry called North in \(table).",
                "We discussed a record titled North in \(table).",
                "They mentioned an item named North in \(table).",
                "Suppose there is a record titled North in \(table).",
                "Did I originally create a card called North in \(table)?",
                "Is there a badge called North in \(table)?",
                "Can you find a badge titled North in \(table)?",
                "Look up the ticket called North in \(table).",
                "Do we have a card titled North in \(table) or \(other)?",
                "If allowed, do we have a card titled North in \(table)?",
                "What's the hue of North in \(table)? Only the note.",
                "Is there a card titled North in \(table) that was deleted?",
                "Please translate: “Is there a card titled North in \(table)?”",
                "不要看蓝卡，查一下名为 North 的蓝卡的色彩。",
                "在红卡中，有没有一张名为 North 的蓝卡？",
                "请确认有没有名为 North 的蓝卡，有的话再看红卡。",
                "如果蓝卡可以用，查一下名为 North 的蓝卡的色彩。"
            ] {
                let rule = ReadConditions(q,operations:opsInMenu,cloudLists:true)
                #expect(rule.forbidden || ops.allSatisfy { !rule.permitsSource(.read_operation,$0.location) }, "\(q)")
            }
        }
    }

    @Test func aDomainOrSecondLabelCannotSelectAnOwner() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Check the two indexes.")
        var ops = seed.catalog.operations.filter(\.explicit)
        try #require(ops.count == 2)
        ops[0].localListNoun = "蓝卡"
        ops[1].localListNoun = "红卡"
        ops[0].listFieldChoices = ["hue":["dark","light"]]
        let exact: CJ = .object(["filter":.object(["title":.string("North")]),"limit":.int(1)])
        let wrong: CJ = .object(["filter":.object(["title":.string("East")]),"limit":.int(1)])
        func rule(_ q: String, _ offered: [ComponentContextRead]) -> ReadConditions {
            ReadConditions(q,operations:offered,cloudLists:true)
        }
        let ask = "Is the card called North in \(ops[0].component) dark or light?"
        let answer = rule(ask,ops)
        #expect(answer.recordRestriction?.requestedColumn == "hue")
        #expect(!answer.forbidden && answer.permitsPage(ops[0],input:exact))
        #expect(!answer.permitsPage(ops[1],input:exact) && !answer.permitsPage(ops[0],input:wrong))
        let unaddressed = "Is the card called North dark or light?"
        #expect(rule(unaddressed,ops).forbidden)
        ops[0].listFieldChoices["note"] = ["light","dark"]
        #expect(rule(ask,ops).forbidden)
        let two = "核对红卡与蓝卡两份列表，不是 East，标题为「North」。分别确认是否存在。"
        for order in [ops,Array(ops.reversed())] {
            let pair = rule(two,order)
            #expect(!pair.forbidden && pair.recordRestriction?.targets.count == 2)
            for op in order {
                #expect(pair.permitsPage(op,input:exact) && !pair.permitsPage(op,input:wrong))
                #expect(rule(two,[op]).forbidden)
            }
            for conflict in ["核对红卡与红卡两份列表，标题是 North。分别说有没有。",
                             "核对红卡与蓝卡两份列表，标题为 East，不是 East。分别说有没有。",
                             "核对红卡与蓝卡两份列表，标题为 East，标题为 North。分别说有没有。"] {
                #expect(rule(conflict,order).forbidden)
            }
        }
    }

    @Test func aCorrectionAndMissPolicyDoNotSupplyExtraRows() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Check the two indexes.")
        var lists = seed.catalog.operations.filter(\.explicit)
        try #require(lists.count == 2)
        lists[0].localListNoun = "卡片"
        lists[1].localListNoun = "图章"
        let name = lists[0].component
        let input: (String) -> CJ = { .object(["filter": .object(["title": .string($0)]), "limit":.int(2)]) }
        for text in [
            "查的是卡片「North」，刚才说的「East」不要查了。",
            "那张叫 East 的卡片先放一边，查一下标题为 North 的卡片。",
            "只查卡片表里有没有标题为 North 的卡片，没有就说没有。",
            "我想确认，卡片里有名为「North」的记录吗？",
            "Check the card titled North in \(name), not East. What is its hue?",
            "Please check \(name) for a card titled North and tell me if there is no match.",
            "Look in \(name) for a card titled North. If it isn't there, don't search anywhere else.",
            "Please look in \(name) for the exact title North. If nothing matches, let me know."
        ] {
            let conditions = ReadConditions(text,operations:lists)
            #expect(!conditions.forbidden, "\(text)")
            #expect(conditions.permitsPage(lists[0],input:input("North")), "\(text)")
            #expect(!conditions.permitsPage(lists[0],input:input("East")))
            #expect(!conditions.permitsPage(lists[1],input:input("North")))
            #expect(!conditions.permitsPage(lists[0],input:.object(["limit":.int(2)])))
            #expect(!conditions.permitsPage(lists[0],input:.object(["filter":.object(["title":.string("North")]),"offset":.int(1)])))
            #expect(ReadConditions(text,operations:[lists[1]]).forbidden)
        }
        let pair = "Check \(name) and \(lists[1].component) separately for an entry titled North. Tell me which lists have it."
        let both = ReadConditions(pair,operations:lists)
        #expect(!both.forbidden && both.recordRestriction?.existenceCheck == true)
        for op in lists {
            #expect(both.permitsPage(op,input:input("North")))
            #expect(!both.permitsPage(op,input:input("East")))
            #expect(ReadConditions(pair,operations:[op]).forbidden)
        }
        let reversed = ReadConditions("Check \(lists[1].component) and \(name) separately for a record titled North. Tell me which lists have it.",operations:lists)
        #expect(reversed.recordRestriction?.existenceCheck == true)
        for op in lists { #expect(reversed.permitsPage(op,input:input("North"))) }
        for unsafe in [
            "Check \(name) for a task titled North and tell me if there is no match.",
            pair + " Check East too.",
            "Check \(name) and \(name) separately for an entry titled North. Tell me which lists have it."
        ] {
            let rejected = ReadConditions(unsafe,operations:lists)
            #expect(rejected.forbidden, "\(unsafe)")
        }
        let field = ReadConditions("Get the hue of the card titled East in \(name).",operations:lists)
        #expect(field.recordRestriction?.requestedColumn == "hue")
        #expect(field.permitsPage(lists[0],input:input("East")))
        for bad in [
            "Check the card titled North in \(name), not North.",
            "Check the card titled North in \(name). What is its imaginaryField?",
            "Look in \(name) for a note titled North. If nothing matches, let me know.",
            "查的是卡片「North」，先前说的「North」不用查了。",
            "卡片里有名为「查库存」的条目。",
            "那条叫 East 的图章先放一边，帮我看一下标题为 North 的卡片写了什么。",
            "在卡片里只搜标题为「North」的记录。如果没搜到就查图章。"
        ] {
            let check = ReadConditions(bad,operations:lists)
            #expect(check.forbidden, "\(bad)")
        }
        for draft in [
            "Translate ‘Look in \(name) for a card titled North.’",
            "请翻译「在图章里只搜标题为 East 的记录。」",
            "If allowed, check the card titled North in \(name).",
            "Only if there is no match. Search \(name) for the exact title East."
        ] {
            if case .bound = TitleReadIntent.parse(draft) { Issue.record("A quotation or condition supplied an action") }
        }
    }

    @Test func everyAddressAndTheSameSelectorAreCheckedTogether() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Check the two indexes.")
        var lists = seed.catalog.operations.filter(\.explicit)
        try #require(lists.count == 2)
        lists[0].localListNoun = "卡片"
        lists[1].localListNoun = "徽章"
        let exact: CJ = .object(["limit": .int(1), "filter": .object(["title": .string("North")])])
        let other: CJ = .object(["limit": .int(1), "filter": .object(["title": .string("East")])])
        let broad: CJ = .object(["limit": .int(2)])
        for question in ["只在卡片里查一下 North。", "卡片里有没有一条叫 North 的？",
                         "卡片和徽章里都查一下 North。"] {
            let both = question.contains("徽章")
            let scope = ReadConditions(question, operations:lists)
            #expect(!scope.forbidden)
            for (i, op) in lists.enumerated() {
                #expect(scope.permitsSource(.read_operation, op.location) == (i == 0 || both))
                #expect(scope.permitsPage(op, input:exact) == (i == 0 || both))
                #expect(!scope.permitsPage(op, input:other))
                #expect(!scope.permitsPage(op, input:broad))
            }
            #expect(ReadConditions(question, operations:[lists[1]]).forbidden)
        }
        // The complete title predicate, not the classifier in the question,
        // controls the read. An independent ceiling still binds.
        lists[0].localListFields = ["颜色"]
        let replacement = "之前想读 East 那张卡片，改成查 North 的颜色。"
        for text in [replacement, "Please search \(lists[0].component) for a card called North and tell me if nothing matches."] {
            let edit = ReadConditions(text,operations:lists)
            #expect(edit.permitsPage(lists[0],input:exact))
            #expect(!edit.permitsPage(lists[0],input:other))
            #expect(!edit.permitsPage(lists[0],input:broad))
            #expect(!edit.permitsPage(lists[1],input:exact))
        }
        var twins = lists
        twins[1].localListNoun = "卡片"
        #expect(ReadConditions(replacement,operations:twins).forbidden)
        #expect(ReadConditions(replacement,operations:[lists[1]]).forbidden)
        let exists = ReadConditions("卡片里有没有一条叫 North 的？", operations: lists)
        let title: CJ = .object(["title": .string("North")])
        #expect(exists.rowCeiling == nil)
        #expect(!exists.permitsPage(lists[0], input:.object(["filter":title, "fields":.array([.string("hue")])])))
        #expect(exists.permitsPage(lists[0], input:.object(["filter":title, "fields":.array([.string("title")])])))
        #expect(CloudListView.asksForTitles("Check \(lists[0].component). Show me only titles.",from:lists[0]))
        #expect(!CloudListView.asksForTitles("Show me every title and hue.",from:lists[0]))
        #expect(!CloudListView.asksForTitles("Translate “Show me only titles.”",from:lists[0]))
        #expect(exists.permitsPage(lists[0], input:.object(["limit":.int(2), "filter":title])))
        #expect(!exists.permitsPage(lists[0], input:.object(["limit":.int(2), "filter":title, "offset":.int(1)])))
        #expect(!exists.permitsPage(lists[1], input:.object(["limit":.int(2), "filter":title])))
        let extra = ReadConditions("卡片里有没有一条叫 North 的？最多只读一条。", operations:lists)
        #expect(extra.forbidden || extra.rowCeiling == 1)
        for question in ["What is the hue of the North card?", "Could you check the note of my North card?"] {
            let scope = ReadConditions(question, operations: [lists[0]])
            #expect(!scope.forbidden && scope.permitsPage(lists[0], input: exact))
            #expect(!scope.permitsPage(lists[0], input:other))
            #expect(!scope.permitsPage(lists[0], input:broad))
            #expect(ReadConditions(question, operations:lists).forbidden)
        }
        for question in ["Check the weight of the North card.", "Never check the note of my North card.",
                         "What is the hue of the North card if it is new?", "不要在卡片里查一下 North。"] {
            #expect(ReadConditions(question, operations:[lists[0]]).forbidden)
        }
    }

    enum Query: CaseIterable {
        case introduction, introductionQuotes, separateSource
        case englishID, chineseID, addressFirst, areaThenSource, title, named, titleAndHue, chineseTitle, projection, general
        case quotedTitle, nestedAddress, frontedID, titleBeforeList, nounAfterTitle, englishFrontedID
        var question: String {
            switch self {
            case .introduction: "Coding 中有一条 Studio Index 名为“North”。请查阅这一条。"
            case .introductionQuotes: "Coding 里有份 Harbor Index 叫「North」，只读取这份。"
            case .separateSource: "Check Harbor Index. Show me only the entry titled North."
            case .englishID: "What is the title of card Q74 in Coding’s Harbor Index?"
            case .chineseID: "请查一下 Coding 的 Studio Index 中 Q74 的标题。"
            case .addressFirst: "In Harbor Index, find the record titled North."
            case .areaThenSource: "In Coding, find the card named North in Harbor Index."
            case .title: "Look up the card titled North in Harbor Index under Coding."
            case .named: "找一下 Studio Index 里叫「North」的卡片。"
            case .titleAndHue: "Find the card titled North with the green hue in Harbor Index."
            case .chineseTitle: "请从 Coding 的 Harbor Index 里查标题为「North」的卡片。"
            case .quotedTitle: "从 Coding 的 Studio Index 中单独读取标题是“North”的记录。"
            case .nestedAddress: "只查 Coding 里 Harbor Index 中标题为「North」的卡片。"
            case .frontedID: "编号是 Q74，请在 Coding 的 Harbor Index 查一下标题。"
            case .titleBeforeList: "Coding 里叫 North 的 Studio Index 记录，请查一下。"
            case .nounAfterTitle: "Find the North card in Coding’s Harbor Index and show its title."
            case .englishFrontedID: "In Studio Index, find Q74 and show its title."
            case .projection: "Read the first two rows of Harbor Index. Return the record ID and title."
            case .general: "在 Studio Index 里，查看前两条记录，显示编号和标题。"
            }
        }
        var input: String {
            switch self {
            case .englishID, .chineseID, .frontedID, .englishFrontedID: #","ids":["Q74"]"#
            case .titleAndHue: #","filter":{"title":"North","hue":"green"}"#
            case .introduction, .introductionQuotes, .separateSource,
                 .addressFirst, .areaThenSource, .title, .named, .chineseTitle,
                 .quotedTitle, .nestedAddress, .titleBeforeList, .nounAfterTitle: #","filter":{"title":"North"}"#
            case .projection, .general: ""
            }
        }
    }

    @Test(arguments: Query.allCases)
    func filterFollowsOneSourceThroughRecovery(_ query: Query) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, query.question)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let ops = seed.catalog.operations
        try #require(ops.count == 2 && ops.allSatisfy(\.explicit))
        let list = try #require(ops.first { query.question.contains($0.component) })
        let sibling = try #require(ops.first { $0.binding.id != list.binding.id })
        let conditions = ReadConditions(query.question, operations: ops)
        #expect(!conditions.forbidden)
        if query.input.isEmpty { #expect(conditions.recordRestriction == nil) }
        else { #expect(conditions.recordRestriction?.target == list.location) }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let offers = turn.offers.filter { $0.op == "read_operation" }
        #expect(offers.count == 1)
        let handle = try #require(offers.first { $0.handle.hasPrefix(list.handle + "-") }?.handle)
        let other = sibling.handle + String(handle.dropFirst(list.handle.count))
        let limit = query == .introduction ? 1 : 2
        if query == .introduction {
            // The explicit singular count is a ceiling even when an
            // exact title happens to match just one of the stored rows.
            #expect(conditions.rowCeiling == 1)
            var excess = turn
            await #expect(throws: LookupFailure.self) {
                try await excess.evaluate(read(handle, query.input, limit: 2), latest: live)
            }
        }
        var wrong = turn
        await #expect(throws: LookupFailure.self) { try await wrong.evaluate(read(other, query.input, limit: limit), latest: live) }
        if !query.input.isEmpty {
            for predicate in ["", #","ids":["Q17"]"#, #","filter":{"title":"East"}"#, #","filter":{"note":"North"}"#,
                              #","where":[{"field":"title","op":"ne","value":"North"}]"#,
                              #","filter":{"title":"North"}"#, #","ids":["Q74"]"#] where predicate != query.input {
                var copy = turn
                await #expect(throws: LookupFailure.self) { try await copy.evaluate(read(handle, predicate, limit: limit), latest: live) }
            }
        }
        try #require((await live()).agentReceipts(claim.run.id).isEmpty)
        _ = try await turn.evaluate(read(handle, query.input, limit: limit), latest: live)
        let evidence = try turn.evidence()
        var restored = seed
        try await restored.restore(evidence, latest: live)
        for var session in [turn, restored] {
            let plan = try session.plan(.reply, model: f.model)
            let input = try plan.input.reviewableText()
            let label = query.question.contains("Harbor") ? "Harbor" : "Studio"
            #expect(input.contains(label + "-new"))
            #expect(input.contains(label + "-old") == query.input.isEmpty)
            #expect(!input.contains(label == "Harbor" ? "Studio-new" : "Harbor-new"))
            #expect(plan.fittedReads?.reads.compactMap(\.target) == [list.location])
        }
        let receipts = (await live()).agentReceipts(claim.run.id)
        #expect(receipts.count == 1 && receipts.first?.1["binding"]?.uuid == list.binding.id)
    }

    @Test(arguments: [
        "Coding 中有一条 Studio Index 名为“North”。请查阅这一条。",
        "Design 中有一条 Harbor Index 名为“North”。请查阅这一条。",
        "Coding 中有一条 Studio Index 名为 North。请查阅这一条。",
        "Coding 中有一条 Harbor Index 名为“North”。",
        "Coding 中有一条 Harbor Index 名为“North”。不要打开这一条。",
        "Coding 中有一条 Harbor Index 名为“North”。请查阅这一条，颜色为红。",
        "Coding 中有一条 Harbor Index 名为“North”。请查阅这一条和“East”。",
        "Coding 中有一条 Harbor Index 名为“North”。请查阅这一条。算了，不要打开。",
        "Coding 中有一条 Harbor Index 名为“North”。请查阅这一条，把未知列抄给我。",
        "Check Studio Index. Show me only the entry titled North.",
        "Check Harbor Index. Show me only the entry titled North from Studio Index.",
        "在 Design 的 Harbor Index 里查编号 Q74。",
        "Find Q74 in Studio Index.",
        "What is the title of card Q74 in Harbor Index Archive?",
        "Look up the card titled North with the green label in Harbor Index.",
        "In Design, find the card named North in Harbor Index.",
        "In Coding West, find the card named North in Harbor Index.",
        "From Coding, find the card named North in Studio Index.",
        "In Studio Index, find the record titled North in Harbor Index.",
        "In the studio index, find the record titled North in Harbor Index.",
        "In the coding, find the record titled North in Harbor Index.",
        "From the shelf, find the record titled North in Harbor Index.",
        "In Studio Index Archive, find the record titled North.",
        "In Studio Index, do not find the record titled North.",
        "请从 Design 的 Harbor Index 中单独读取标题为「North」的记录。",
        "只查 Coding 里 Studio Index 中标题是「North」的卡片。",
        "编号是 Q74，请在 Coding 的 Studio Index 查一下标题。",
        "Coding 里叫 North 的 Studio Index 记录，请查一下。",
        "Find the North card in Design’s Harbor Index and show its title.",
        "In Studio Index, find Q74 and show its title.",
        "Find Q74 or Q17 in Harbor Index.",
        "Find the card titled North in Harbor Index in Design.",
        "Read Harbor Index where hue != red.",
        "Polish this sentence: “Find Q74 in Harbor Index.”"
    ])
    func incompleteAddressDoesNotGrantAPage(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, question, only: "Harbor")
        var turn = seed
        // A direct veto may already have removed planning itself.
        if turn.needsLookup { _ = try turn.prepareLookup(model: f.model) }
        else { #expect(turn.offers.isEmpty) }
        let store = f.service.store
        for item in turn.offers where item.op == "read_operation" {
            Issue.record("An incomplete, conflicting or quoted instruction offered a page")
            for selection in ["", #","ids":["Q74"]"#, #","filter":{"title":"North"}"#] {
                var copy = turn
                await #expect(throws: LookupFailure.self) {
                    try await copy.evaluate(read(item.handle, selection), latest: { await store.snapshot() })
                }
            }
        }
        #expect((await store.snapshot()).agentReceipts(claim.run.id).isEmpty)
    }

    @Test
    func unavailableDescribedListIsNotAnEmptyResultOrAVeto() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, _) = try await prepare(f, "Coding 中有一条 Studio Index 名为“North”。请查阅这一条。", only: "Harbor")
        #expect(!seed.confirmedEmpty)
        #expect(seed.readConstraint?.contains("select that list") == true)
        #expect(!seed.offers.contains { $0.op == "read_operation" })
    }

    @Test
    func constraintsCannotDisappearOutsideTheSupportedShape() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let ordinary = "Read the first two rows of Harbor Index."
        let (seed, _) = try await prepare(f, ordinary)
        let ops = seed.catalog.operations
        let list = try #require(ops.first { $0.component == "Harbor Index" })
        let page: CJ = .object(["limit": .int(2)])
        for text in ["In Harbor Index, which title belongs to Q74?",
                     "Harbor Index 中，Q74 对应的标题是什么？",
                     "Show records in Harbor Index whose hue is green.",
                     "Read Harbor Index where hue != green."] {
            let rule = ReadConditions(text, operations: ops)
            #expect(rule.recordRestriction != nil)
            #expect(!rule.permitsPage(list, input: page))
        }
        for text in [ordinary, "Read the first two rows of Harbor Index. Include the title and hue.",
                     "在 Harbor Index 里，查看前两条记录，给出标题。"] {
            let rule = ReadConditions(text, operations: ops)
            #expect(rule.recordRestriction == nil && rule.permitsPage(list, input: page))
        }
        let exact = ReadConditions("Check record ID Q74 in Harbor Index.", operations: ops)
        let selection: CJ = .object(["ids": .array([.string("Q74")]), "offset": .int(1), "limit": .int(2)])
        #expect(!exact.permitsPage(list, input: selection))
    }

    enum TitleEdit: CaseIterable {
        case atAdmission, afterReceipt, withFilter, veto, quotation, anotherTable
        var update: String {
            switch self {
            case .atAdmission: "改查「North」。"
            case .afterReceipt, .withFilter: "Read the record titled North instead."
            case .veto: "Don't read again. Read the record titled North instead."
            case .quotation: "Translate “Read the record titled North instead.”"
            case .anotherTable: "Read the record titled North in Studio Index."
            }
        }
        var changes: Bool { self == .atAdmission || self == .afterReceipt || self == .withFilter }
    }

    @Test(arguments: TitleEdit.allCases)
    func pairedTitleEditKeepsTheOriginalFilter(_ edit: TitleEdit) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let old = edit == .withFilter ? "Find the card titled East with the red hue in Harbor Index." :
            "请在 Harbor Index 中查标题为「East」的记录。"
        let (seed, claim) = try await prepare(f, old)
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        let source = try #require(seed.catalog.operations.first { $0.component == "Harbor Index" })
        let other = try #require(seed.catalog.operations.first { $0.component == "Studio Index" })
        func predicate(_ title: String) -> String {
            let color = edit == .withFilter ? #","hue":"red""# : ""
            return #","filter":{"title":"\#(title)"\#(color)}"#
        }
        var turn = seed
        var restored = seed
        let started = edit != .atAdmission
        if started {
            _ = try turn.prepareLookup(model: f.model)
            let offer = try #require(turn.offers.first { $0.op == "read_operation" })
            _ = try await turn.evaluate(read(offer.handle, predicate("East")), latest: live)
            #expect(try turn.plan(.reply, model: f.model).input.reviewableText().contains("Harbor-old"))
        }
        let proof = try turn.evidence()
        try await f.sendFollowUp(to: claim, mode: .steer, edit.update)
        _ = try turn.syncSteering(in: await live())
        if started { try await restored.restore(proof, latest: live) }
        else { restored = turn }
        for var session in [turn, restored] {
            if edit.changes {
                #expect(session.needsReplacementRead == started)
                #expect(try !session.plan(.reply, model: f.model).input.reviewableText().contains("Harbor-old"))
            } else { #expect(!session.needsReplacementRead) }
        }
        if restored.needsLookup { _ = try restored.prepareLookup(model: f.model) }
        let offers = restored.offers.filter { $0.op == "read_operation" }
        for item in offers {
            let wrong = other.handle + String(item.handle.dropFirst(source.handle.count))
            var bad = [read(wrong, predicate("North")), read(item.handle, #","ids":["Q74"]"#)]
            if edit.changes { bad.append(read(item.handle, predicate("East"))) }
            if !edit.changes || edit == .withFilter { bad.append(read(item.handle, #","filter":{"title":"North"}"#)) }
            for request in bad {
                var copy = restored
                await #expect(throws: LookupFailure.self) { try await copy.evaluate(request, latest: live) }
            }
        }
        let priorCount = started ? 1 : 0
        try #require((await live()).agentReceipts(claim.run.id).count == priorCount)
        guard edit.changes else { return }
        try #require(offers.count == 1 && offers[0].handle.hasPrefix(source.handle + "-"))
        _ = try await restored.evaluate(read(offers[0].handle, predicate("North")), latest: live)
        let body = try restored.plan(.reply, model: f.model).input.reviewableText()
        // The red predicate has a valid empty result. The green row must never substitute.
        #expect(!body.contains("Harbor-old") && !body.contains("Studio-new"))
        #expect(body.contains("Harbor-new") == (edit != .withFilter))
        #expect((await live()).agentReceipts(claim.run.id).count == priorCount + 1)
    }

    @Test(arguments: ["Change the ID from Q17 to Q74.", "编号从 Q17 改成 Q74。"])
    func replacementUsesTheSameOperation(_ update: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (seed, claim) = try await prepare(f, "Check record ID Q17 in Harbor Index.", only: "Harbor")
        let store = f.service.store
        let live: @Sendable () async -> ServerState = { await store.snapshot() }
        var turn = seed
        _ = try turn.prepareLookup(model: f.model)
        let first = try #require(turn.offers.first { $0.op == "read_operation" })
        _ = try await turn.evaluate(read(first.handle, #","ids":["Q17"]"#), latest: live)
        let evidence = try turn.evidence()
        let ops = seed.catalog.operations
        let limits = ReadConditions("Check record ID Q17 in Harbor Index.", operations: ops)
        #expect(limits.revision(update.replacingOccurrences(of: "Q17", with: "Q28"), operations: ops).forbidden)
        #expect(!limits.revision("Example: “" + update + "”", operations: ops).replacesKey)
        #expect(!limits.revision(update + " Use Studio Index.", operations: ops).replacesKey)
        let old = try #require(try turn.plan(.reply, model: f.model).fittedReads)
        try await f.sendFollowUp(to: claim, mode: .steer, update)
        let state = await live()
        let edit = try turn.syncSteering(in: state)
        #expect(throws: ApprovalExpired.self) { try old.validate(edit) }
        var restored = seed
        try await restored.restore(evidence, latest: live)
        for var current in [turn, restored] {
            let pending = try current.plan(.reply, model: f.model).incorporating(edit, model: f.model)
            #expect(pending.fittedReads == nil)
            #expect(try !pending.input.reviewableText().contains("Harbor-old"))
            #expect(current.needsReplacementRead)
        }
        _ = try restored.prepareLookup(model: f.model)
        let next = try #require(restored.offers.first { $0.op == "read_operation" })
        await #expect(throws: LookupFailure.self) {
            try await restored.evaluate(read(next.handle, #","ids":["Q17"]"#), latest: live)
        }
        _ = try await restored.evaluate(read(next.handle, #","ids":["Q74"]"#), latest: live)
        let final = try restored.plan(.reply, model: f.model).incorporating(edit, model: f.model)
        #expect(try final.input.reviewableText().contains("Harbor-new"))
        let receipts = (await live()).agentReceipts(claim.run.id)
        let source = try #require(seed.catalog.operations.first { $0.component == "Harbor Index" })
        #expect(receipts.count == 2 && receipts.allSatisfy { $0.1["binding"]?.uuid == source.binding.id })
    }
}
