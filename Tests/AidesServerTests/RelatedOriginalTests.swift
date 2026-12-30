import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

extension ContinuityConversation {
    /// First send the same wording with no picks. Then have the paired
    /// user pick signed results in reverse order, including identical turns.
    /// This exercises the picker and the host's ordering, not a guessed join.
    func revisionSelection(_ question: String, picking ids: [UUID]) async throws -> TurnSelection {
        let ordinary = try await reply(question, peer: true, answer: "Please choose the originals.")
        #expect(ordinary.plan.trace.sources.isEmpty && ordinary.plan.verifiedIDs.isEmpty)
        #expect(Set(ordinary.plan.input.history.compactMap(\.sourceMessageID)).isDisjoint(with: ids))
        let state = await service.store.snapshot()
        let workspace = try #require(state.workspaceID)
        let chat = try #require(state.app.chats.first { $0.id == fixture.chat.id })
        let draft = OptionsRequest(chat)
        let gateway = OperationGateway(registry: registry)
        var picks = [WorkspaceSource]()
        for id in ids.reversed() {
            let original = try #require(chat.messages.first { $0.id == id && $0.role == .user })
            let query = String(original.text.prefix { !$0.isNewline }.prefix(60))
            let search = WorkspaceSearchRequest(workspace: workspace, draft: draft, query: query, kind: .message)
            let page = try await gateway.searchWorkspace(search, caller: .page(device: fixture.peer, draft: draft), in: state)
            let hit = try #require(page.hits.first { $0.source.id == id && $0.source.chat == chat.id })
            picks.append(hit.source)
        }
        var selection = TurnSelection(revision: state.contextRevision ?? 0)
        selection.modelID = fixture.model.id
        selection.workspaceSources = picks
        return selection
    }
}

struct RelatedOriginalTests {
    private func shift(_ chat: ContinuityConversation, _ n: Int, _ start: Int = 0) async throws {
        for i in start..<(start+n) {
            try await chat.reply("进度 \(i)", answer: String(repeating: "log ", count: 1300) + String(i))
        }
    }

    @Test(arguments: [true,false])
    func aCoincidenceCannotJoinTwoTopics(_ repeatCode: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let anchor = try await chat.reply("The riverside festival and nearby theater both use logo D4V.",answer:"OK.")
        try await shift(chat,3)
        let other = try await chat.reply(repeatCode ? "My dog wears tag D4V. Do I need a leash?" : "茶样 P8L 和水杯 R6G 到了。",
                                         answer:repeatCode ? "Check local rules." : "需要留茶样还是水杯？")
        if !repeatCode { try await chat.reply("Both, please.",answer:"OK.") }
        try await shift(chat,6,10)
        let question = "Which logo is assigned to the riverside festival?"
        let selected = try await chat.revisionSelection(question, picking: [anchor.claim.origin])
        let query = try await chat.submit(question, peer: true, selection: selected)
        let plan = try await chat.plan(query)
        let ids = plan.trace.sources.map(\.location.id)
        #expect(ids.contains(anchor.claim.origin))
        #expect(!ids.contains(other.claim.origin))
        #expect(try !plan.input.reviewableText().contains(other.plan.input.currentMessage.text))
        #expect(plan.verifiedIDs == [anchor.claim.origin])
    }

    @Test(arguments: ["one","two","other","quote","gap","aside"])
    func onlyAnExplicitRevisionCanBridgeARollback(_ sample: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let one = try await chat.reply("南湖集市的主入口牌，先用 V2S。",answer:"好的。")
        let two = try await chat.reply("主入口牌换成 J9K。",answer:"知道了。")
        try await shift(chat,2)
        let proposal = "Another revision to the gate sign at South Lake market. Use P4Z."
        let next: String
        switch sample {
        case "other": next = "The rehearsal room is ready. Use P4Z."
        case "quote": next = "A visitor wrote “\(proposal)”"
        default: next = proposal
        }
        let three = try await chat.reply(next,answer:"Logged.")
        if sample == "gap" { try await chat.reply("看下附件",file:.init(name:"once",text:"U6W"),answer:"好的。") }
        let count = sample == "two" ? "两" : "一"
        let change = sample == "aside" ? "南湖集市的主入口牌，今天还没印刷。" : "南湖集市的主入口牌，撤销最后\(count)次修改。"
        let confirm = try await chat.reply(change,answer:"好的。")
        try await shift(chat,6,10)
        let question = "南湖集市的主入口牌现在用哪个设计？只答编号。"
        let positive = sample == "one" || sample == "two"
        let chosen = positive ? [one, two, three, confirm] : [one, two, confirm]
        let originals = chosen.map(\.claim.origin)
        let selection = try await chat.revisionSelection(question, picking: originals)
        let claim = try await chat.submit(question, peer: true, selection: selection)
        var plan = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        for length in [65536,4096] {
            var model = f.model
            model.contextLength = length
            while !ContextBudget(model:model,purpose:.reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let ids = plan.trace.sources.map(\.location.id)
            #expect(ids.contains(three.claim.origin) == positive)
            #expect(ids == originals && plan.verifiedIDs == Set(originals))
            #expect(plan.input.blocks.filter { $0.kind == .reference }.map(\.text) ==
                    chosen.map { $0.plan.input.currentMessage.text })
            let text = try plan.input.reviewableText()
            #expect(!text.contains("U6W") && text.contains("P4Z") == positive)
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
            var revoked = state
            try revoked.editMemory(.init(revoked.contextRevision ?? 0, .exclude(two.claim.origin, true)), device: f.owner)
            #expect(throws: ApprovalExpired.self) { try policy.validate(revoked) }
        }
    }

    @Test(arguments: ["undo", "fragment", "candidate", "limited", "both", "gap", "unrelated"])
    func revisionsStayWithTheirOriginals(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let query: String
        var expected = [DispatchPolicy]()
        var prohibited = [String]()
        switch scenario {
        case "undo", "fragment":
            expected.append(try await chat.reply("明天去种树。先选坡上那排 F6T，树种用银杏 G9J。", answer:"要我准备午饭吗？"))
            try await chat.reply("坡上那排太远，改成路边的 H5P。带水壶吗？", answer:"可以。")
            try await shift(chat,3)
            expected.append(try await chat.reply("路边有施工，定园内那排 K8Y。树种也换红枫 E4C 吧。", answer:"我可以草拟一份通知。"))
            expected.append(try await chat.reply("不用了。刚才改的只撤回品种那一项。再问一下，需要带铲子吗？", answer:"不需要。"))
            query = scenario == "undo" ? "种树时我们最后要坐在哪一排？只给排号。" : "种树时最终选什么树种？只答序号。"
        case "candidate":
            try await chat.reply("《夏日》的片名还未确定，片尾定的是 G3Y。", answer:"片名待定。")
            try await shift(chat,2)
            expected.append(try await chat.reply("下面是一段彩排的例文，对应的是实际候选稿。原文是 “Title card approved — Y5P”.",answer:"知道了。"))
            expected.append(try await chat.reply("例文里的候选稿就定为正式片名。", answer:"收到。"))
            query = "《夏日》正式选定的片名是哪个？只给代号。"
        default:
            expected.append(try await chat.reply("The Sundial ticket office and parking lot both use printer Q4R. The counter uses B7J.", answer:"OK."))
            try await shift(chat,4)
            let unrelated = scenario == "unrelated"
            let change = try await chat.reply(unrelated ? "换个话题。露台的音响改成 T4F。" : "现在出了新版机器 T4F，我想替换。", answer:"具体换哪几处？")
            if scenario == "gap" {
                try await chat.reply("核对附件。", file:.init(name:"once", text:"W9N"), answer:"G6M")
                prohibited += ["W9N","G6M"]
            }
            let answer = try await chat.reply(scenario == "limited" ? "Apply that change to the parking lot only." : "Apply that change to both locations.", answer:"Understood.")
            if scenario == "gap" || unrelated {
                prohibited.append("T4F")
            } else {
                expected += [change,answer]
            }
            query = "Which printer should the Sundial ticket office use? Only give the code."
        }
        try await shift(chat,6,10)
        let origins = expected.map(\.claim.origin)
        let selection = try await chat.revisionSelection(query, picking: origins)
        let claim = try await chat.submit(query, peer: true, selection: selection)
        var plan = try await chat.plan(claim)
        let state = await f.service.store.snapshot()
        for length in [65536,4096] {
            var model = f.model
            model.contextLength = length
            while !ContextBudget(model:model,purpose:.reply).accommodates(plan.input) {
                try #require(try plan.trimOptional())
            }
            let text = try plan.input.reviewableText()
            let ids = plan.trace.sources.map(\.location.id)
            #expect(ids.filter(origins.contains) == origins, "Missing positions \(origins.indices.filter { !ids.contains(origins[$0]) })")
            #expect(plan.verifiedIDs == Set(origins))
            #expect(plan.input.blocks.filter { $0.kind == .reference }.map(\.text) ==
                    expected.map { $0.plan.input.currentMessage.text })
            for value in prohibited { #expect(!text.contains(value)) }
            #expect(plan.trace.calls == 1)
            #expect(plan.trace.estimatedBytes == (try plan.input.inputBytes()))
            let policy = DispatchPolicy(claim:claim, model:f.model, plan:plan, registry:chat.registry)
            try policy.validate(state)
            for source in expected where ids.contains(source.claim.origin) {
                var changed = state
                changed.context.traces[source.claim.run.id] = nil
                #expect(throws:ApprovalExpired.self) { try policy.validate(changed) }
            }
        }
    }
}
