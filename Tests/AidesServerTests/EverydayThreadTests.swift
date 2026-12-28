import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// The topic itself is named once. The next two user turns supply facts,
/// not a labeled task, an explicit correction or another copy of the topic.
struct EverydayThreadTests {
    enum Story {
        case classTrip, birdCount, ceramics, loan, tasting, ferry
        case canoe, garden, studio, dinner, posters
        case paint, printer, ferryDock, signal
        case key, booth, label, film, canyon
        case library, course, lemons, kiosk, raft, easels, roster

        var turns: [(String, String)] {
            switch self {
            case .raft: [
                ("The autumn rafting group with the older pupils leaves at daybreak. Bring a fleece.", "Noted."),
                ("Actually, we leave an hour later and need sandals.", "All right."),
                ("Undo the timing change. The sandals still stand.", "Thanks.")
            ]
            case .easels: [
                ("给妹妹的周日水彩社预留了六套画架。", "收到。"),
                ("Make that three sets instead, one each for the leaders.", "All right."),
                ("画架还是按原数准备，刚才缩减的说法作废。", "了解。")
            ]
            case .roster: [
                ("The Hillcrest library rota has Mo at the door at noon.", "OK."),
                ("I revised the plan. Li at four.", "Noted."),
                ("Keep Li but go back to noon.", "Noted.")
            ]
            case .library: [
                ("春季旧书交流日排在周四下午，四楼。我是志愿者。", "收到，届时需要一起安排引导和登记。"),
                ("改了！周二上午，去一楼。", "记下了，周二上午在一楼。"),
                ("楼层恢复之前那个，只是时间变了。", "明白，恢复四楼，周二上午。")
            ]
            case .course: [
                ("The creek rescue workshop uses a yellow folder and a steel badge.", "Noted. The folder is yellow and the badge is steel."),
                ("换成蓝色的，胸章也改用木片做。", "了解，颜色和材质都有了调整。"),
                ("撤回材质的变动，颜色不动。", "收到，材质回到最早那版。")
            ]
            case .lemons: [
                ("For the afternoon lemonade crew, put Jed at the gate and Fay at the till.", "All right."),
                ("Swap their jobs, please.", "OK. Fay will be at the gate."),
                ("Scratch that. No swap after all.", "Got it.")
            ]
            case .kiosk: [
                ("市集的咨询亭是哪天开放？我这里先排在周一，南门。", "我没有日程，暂按周一南门。"),
                ("我改到周二下午了，改在展廊。", "收到，周二下午在展廊。"),
                ("撤回改地点这一项，其他照办。", "好的。")
            ]
            case .classTrip: [
                ("昨天在河湾灯塔旁的木工教室给我和儿子报了亲子课。", "好呀。"),
                ("我们俩星期六下午去，带两把直尺。", "明白。"),
                ("那天还得把蓝色的旧围裙装上。", "好。")
            ]
            case .birdCount: [
                ("A neighbor invited me to a shoreline bird count on the salt flats.", "Where will you meet?"),
                ("I'll meet Mira by the north stairway at dawn.", "At dawn, noted."),
                ("She is bringing binoculars, so I only need the clipboard.", "Understood.")
            ]
            case .ceramics: [
                ("North tram depot is holding a pottery swap. We have a stall there.", "Who confirmed your space?"),
                ("摊位租给我们的是孟欣，找她就可以。", "记下了。"),
                ("她留的分机是 503，下午四点后再拨。", "好。")
            ]
            case .loan: [
                ("北窗旁那套彩铅暂时借给段墨了。", "收到。"),
                ("还之前麻烦提醒段墨把帆布袋也一起送来。", "需要辨认一下吗？"),
                ("袋子外面绣了一尾橙色的鱼。", "知道了。")
            ]
            case .ferry: [
                ("My parents are taking a spring ferry crossing to Windmill Island.", "Sounds good."),
                ("Outbound seats face the harbor near the stairs.", "Understood."),
                ("Return seats are beside the orange rail.", "Noted.")
            ]
            case .tasting: [
                ("At yesterday's tasting we added a seasonal jam on ticket RD72.", "What size did you settle on?"),
                ("Nia chose half pints for this one.", "Got it."),
                ("Each of those fits inside a reed sleeve.", "Half pints in sleeves.")
            ]
            case .canoe: [
                ("We have a family canoe trip on Fox River this weekend.", "Lovely."),
                ("But the south gate is closed until noon.", "Good to know."),
                ("Use the paved path behind the school for access.", "I will keep that in mind.")
            ]
            case .garden: [
                ("楼顶菜园的番茄已经移栽了。", "好的。"),
                ("西边一排还没浇水。", "我记下了。"),
                ("东边的不用浇，小于已经浇过了。", "清楚了。")
            ]
            case .studio: [
                ("周末几位朋友在东堤画室练水彩。", "了解。"),
                ("The meeting point is the corner kiosk next to the tram.", "OK."),
                ("Meet at nine, bring two wide brushes.", "Understood.")
            ]
            case .dinner: [
                ("每月的家庭晚餐定在靠海小筑。", "收到了。"),
                ("一桌不要花生，小赵会过敏。", "我会提醒。"),
                ("甜点也算，换成桂花冻吧。", "好。")
            ]
            case .posters: [
                ("The park office asked me to hang the summer concert posters.", "All right."),
                ("There are two spots, one above the café and one inside the station.", "Noted."),
                ("Only the latter allows tape. Bring clips for the former.", "OK.")
            ]
            case .key: [
                ("培训室 PX28 的门禁码暂定 DR51，侧门集合。", "我记下了侧门和临时代码。"),
                ("房东后来把它换成了 KG92，集合地点也挪到北门。", "明白，我会记住这两处调整。"),
                ("地点这项变更作废，号码还是按更新的。", "好的。")
            ]
            case .booth: [
                ("The puppet fair at Sunnyside library will use the blue booth and a paper sign.", "Got it."),
                ("We've switched to the round one and a felt sign.", "I will keep those changes together."),
                ("Revert the sign change only. The round one is final.", "Understood.")
            ]
            case .label: [
                ("遥控车编程赛的小组贴纸上印的队名是海松，底色用米色。", "明白了，队名和底色都收到了。"),
                ("上周大家碰过面后决定换成深灰底，队名改成远帆。", "两项一起改。"),
                ("只撤销底色那一项，文字保持最新的。", "好的，保留其余调整。")
            ]
            case .film: [
                ("My student film premiere will be at the old courthouse, initially with a garden reception.", "Got it."),
                ("今天改了，散场后去北街的露台，开始时间也往后推到七点。", "知道了，时间和地点都变了。"),
                ("撤回刚才改时间的部分，地点照旧按新的。", "明白了。")
            ]
            case .canyon: [
                ("我请向导安排了榆树峡谷徒步，周四清早从石阶出发。", "好，记下了。"),
                ("He moved the start to the upper bridge and changed our day to Sunday.", "Thanks for the update."),
                ("Only the day change was cancelled. The new starting point still stands.", "Got it.")
            ]
            case .paint: [
                ("观星营地入口的木门准备刷成灰蓝色。", "了解。"),
                ("改成松绿色。", "好的。"),
                ("撤回上次修改。", "已撤回。")
            ]
            case .printer: [
                ("The printer for our astronomy book is West Station.", "Noted."),
                ("Correction, use Hillside instead.", "Understood."),
                ("Undo the last change.", "OK.")
            ]
            case .ferryDock: [
                ("观星营地的集合地原先定在南河渡口。", "明白。"),
                ("后来改到东站。", "好。"),
                ("刚才的修改作废，还是原来的地方。", "收到。")
            ]
            case .signal: [
                ("The entrance sign for the science tent should be silver.", "Thanks."),
                ("I changed my mind. Use purple.", "Done."),
                ("Actually, scratch that last change.", "OK.")
            ]
            }
        }

        var question: String {
            switch self {
            case .library: "春季旧书交流日什么时候到？去哪一层？请把修订和我最后的要求都考虑进去。"
            case .course: "Can you help? For the creek rescue workshop, what colour and material should I order now?"
            case .lemons: "Who will be where at the afternoon lemonade crew handover? Please account for our last exchange."
            case .roster: "For the Hillcrest library rota, who is opening and at what time?"
            case .raft: "Could you help with this? For the autumn rafting group with the older pupils, when should we arrive and what do we bring?"
            case .easels: "你能帮我回忆一下妹妹的水彩社要准备多少套画架？"
            case .kiosk: "按刚才讨论的结果，我对外要怎么介绍市集的咨询亭？开放时间和具体地点各是什么？"
            case .classTrip: "河湾灯塔旁的木工教室亲子课哪天去，得带哪些东西？"
            case .birdCount: "For that shoreline bird count, whom am I meeting, where and what should I take along?"
            case .ceramics: "For the pottery swap at North tram depot, who is the contact and how can I reach them?"
            case .loan: "北窗旁那套彩铅归还时还要配什么，怎么认出来？"
            case .ferry: "For the spring ferry crossing to Windmill Island, where are the outbound and return seats?"
            case .tasting: "For our seasonal jam on ticket RD72, who chose the size, which size and how is it packed?"
            case .canoe: "How do we get to the Fox River canoe trip? Mention any obstacle."
            case .garden: "楼顶菜园的番茄，今天浇水时具体该注意些什么？"
            case .studio: "东堤画室练水彩，帮我写个碰面时间地点和工具提醒。"
            case .dinner: "这回靠海小筑的家庭晚餐需要怎么交代忌口和甜点？"
            case .posters: "What should I bring to put up the summer concert posters, and where should I put them?"
            case .key: "我在做最后一遍出门前核对。请问培训室 PX28 的集合位置和门禁码具体是什么？要按最后的决定回答，无法确认的一项请标明。"
            case .booth: "Can you remind me which booth and sign I need for the puppet fair at Sunnyside library? I need the final combination after all of my revisions."
            case .label: "麻烦帮我整理一下，遥控车编程赛的小组贴纸最后应该印成什么样？两项请说清楚。"
            case .film: "For my student film premiere, where do people meet afterwards and does the later time still apply? Tell me only what I actually settled on."
            case .canyon: "明天要给朋友发通知，榆树峡谷徒步的出发地点与日期分别怎么写？请各用一句短话，不要凭空补充。"
            case .paint: "观星营地入口的木门最后该刷成什么颜色？"
            case .printer: "Who should print our astronomy book?"
            case .ferryDock: "观星营地最后在哪里集合？"
            case .signal: "What color did I finally choose for the entrance sign of the science tent?"
            }
        }
    }

    private func background(_ chat: ContinuityConversation, _ distance: Int) async throws {
        let subjects = ["薄雾", "晨星", "玻璃", "云层", "红砖", "晚风", "百叶窗", "钟摆",
                        "树荫", "钟楼", "纸伞", "苔藓", "露珠", "屋瓦", "回声", "凉亭"]
        let styles = ["轻巧", "沉静", "诙谐", "朴素"]
        for i in 0..<distance {
            let noun = subjects[i % subjects.count]
            let tone = styles[i / subjects.count]
            let (prompt, reply) = switch (i + i / subjects.count) % 4 {
            case 0: ("练笔时想用\(tone)的口吻描写\(noun)，请给一句短评。", "把\(noun)放在画面的远处，留一处空白，反而容易写出\(tone)的感觉。不要为了押韵而增加形容词。")
            case 1: ("Draft a \(tone) metaphor using the Chinese noun \(noun) for a study of contrasting light.", "Treat \(noun) as a pause in the light. Carry the mood in the rhythm and keep the final image simple.")
            case 2: ("给孩子讲故事时，我希望能用\(noun)开篇，节奏\(tone)一点，请写一句引子。", "夜幕刚降临，\(noun)旁边传来几声轻轻的叩响，像是给沉睡的城市捎来了一封短信。")
            default: ("Prepare a brief caption featuring \(noun) and make its tone feel \(tone), suitable for a landscape study.", "At the edge of the frame, \(noun) catches a glimmer of soft light. It invites a closer look without explaining the scene.")
            }
            try await chat.reply(prompt, answer: reply)
        }
    }

    @Test func parallelFactsSupplyDifferentPartsOfTheCurrentQuestion() async throws {
        try await consecutiveFactsStayWithTheirSpeakers(28, .ferry)
    }

    @Test(arguments: [3, 19, 28, 64], [Story.classTrip, .birdCount, .ceramics, .loan, .tasting])
    func consecutiveFactsStayWithTheirSpeakers(_ distance: Int, _ story: Story) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var ids = [UUID]()
        for (user, reply) in story.turns {
            let sent = try await chat.reply(user, peer: ids.count == 2, answer: reply)
            ids += [sent.claim.origin, sent.claim.run.id]
        }
        try await background(chat, distance)
        let claim = try await chat.submit(story.question, peer: true)
        let normal = try await chat.plan(claim)
        let state = await chat.service.store.snapshot()
        var small = f.model
        small.contextLength = 4096
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run, model: f.model,
                                            registry: chat.registry, base: base)
        let direct = try session.plan(.reply, model: small)
        var retried = normal
        while !ContextBudget(model: small, purpose: .reply).accommodates(retried.input) {
            try #require(try retried.trimOptional())
        }
        for (label, plan) in [("normal", normal), ("small", direct), ("refit", retried)] {
            let kept = plan.input.history.filter { $0.sourceMessageID.map(ids.contains) == true }
            let positions = kept.compactMap { $0.sourceMessageID.flatMap(ids.firstIndex(of:)) }
            #expect(positions == Array(0..<6), "\(label)")
            #expect(kept.map(\.text) == story.turns.flatMap { [$0.0, $0.1] }, "\(label)")
            #expect(kept.map(\.role) == [.user, .assistant, .user, .assistant, .user, .assistant], "\(label)")
            let policy = DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry)
            try policy.validate(state)
        }
    }
}

extension EverydayThreadTests {
    @Test(arguments: [
        "My uncle closed his repair shop early today.",
        "There's a new shop on the shoreline.",
        "New topic. My uncle closed his repair shop.",
        "Translate “This bird count is off” for my uncle.",
        "Another ticket RD41 covers his repair."
    ])
    func adjacentFactsAboutAnotherSubjectDoNotFollowTheAnchor(_ fact: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let story = Story.birdCount
        let seed = try await chat.reply(story.turns[0].0, answer: "Noted.")
        try await chat.reply(fact, answer: "I see.")
        let other = try await chat.reply("He will reopen after a knee operation.", answer: "Thanks.")
        try await background(chat, 28)
        let claim = try await chat.submit(story.question, peer: true)
        var small = f.model
        small.contextLength = 4096
        var plan = try await chat.plan(claim)
        while !ContextBudget(model: small, purpose: .reply).accommodates(plan.input) {
            try #require(try plan.trimOptional())
        }
        if !TaskContext.startsScope(fact) {
            #expect(plan.input.history.contains { $0.sourceMessageID == seed.claim.origin })
        }
        #expect(!plan.input.history.contains { $0.sourceMessageID == other.claim.origin })
        #expect(try !plan.input.reviewableText().contains("knee operation"))
    }
}

extension EverydayThreadTests {
    @Test(arguments: [Story.canoe, .garden, .studio, .dinner, .posters])
    func shortDetailsInAnAlreadyAvailableThread(_ story: Story) async throws {
        try await consecutiveFactsStayWithTheirSpeakers(28, story)
    }

    @Test func aSharedPronounDoesNotTieTwoSubjectsTogether() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let anchor = Story.canoe.turns[0]
        let topic = try await chat.reply(anchor.0, answer: anchor.1)
        try await chat.reply("We bought a cello this morning.", answer: "Congratulations.")
        try await chat.reply("It will arrive on Tuesday.", answer: "Great.")
        try await background(chat, 28)
        let claim = try await chat.submit(Story.canoe.question, peer: true)
        var small = f.model
        small.contextLength = 4096
        var plan = try await chat.plan(claim)
        while !ContextBudget(model: small, purpose: .reply).accommodates(plan.input) {
            try #require(try plan.trimOptional())
        }
        #expect(plan.input.history.contains { $0.sourceMessageID == topic.claim.origin })
        let body = try plan.input.reviewableText()
        #expect(!body.contains("cello") && !body.contains("Tuesday"))
    }
}

extension EverydayThreadTests {
    @Test(arguments: [Story.library, .course, .lemons, .kiosk, .raft, .easels, .roster])
    func revisedFactsAcrossQuestions(_ story: Story) async throws {
        try await consecutiveFactsStayWithTheirSpeakers(28, story)
    }

    @Test(arguments: [Story.key, .booth, .label, .film, .canyon])
    func partialReversalWithNaturalFollowUp(_ story: Story) async throws {
        try await consecutiveFactsStayWithTheirSpeakers(28, story)
    }

    @Test(arguments: [Story.paint, .printer, .ferryDock, .signal])
    func rollbackInsideTheRecentWindow(_ story: Story) async throws {
        try await consecutiveFactsStayWithTheirSpeakers(28, story)
    }
}

extension EverydayThreadTests {
    @Test(arguments: [
        "另一栋楼 LT72 的集合地点换成石桥，门禁码另发。",
        "帮我翻译“把集合地点换成石桥，门禁码另发”。",
        "新任务，集合地点换成石桥，门禁码另发。"
    ])
    func matchingFieldOfAnUnrelatedChangeDoesNotMakeItPartOfTheDecision(_ other: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let initial = Story.key.turns[0]
        let original = try await chat.reply(initial.0, answer: initial.1)
        let foreign = try await chat.reply(other, answer: "好。")
        try await chat.reply("地点这项变更作废，号码还是按更新的。", answer: "知道了。")
        try await background(chat, 28)
        let claim = try await chat.submit(Story.key.question, peer: true)
        var plan = try await chat.plan(claim)
        var model = f.model
        model.contextLength = 4096
        while !ContextBudget(model: model, purpose: .reply).accommodates(plan.input) {
            try #require(try plan.trimOptional())
        }
        let visible = Set(plan.input.history.compactMap(\.sourceMessageID))
        #expect(!visible.contains(foreign.claim.origin))
        #expect(try !plan.input.reviewableText().contains("石桥"))
        if !TaskContext.startsScope(other) { #expect(visible.contains(original.claim.origin)) }
    }
}

extension EverydayThreadTests {
    @Test(arguments: [0, 1, 2, 3])
    func weakMatchesMustNotSplitAnEarlierChange(_ variant: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let story: [String] = variant < 2
            ? ["影片放映聚会的入口是南台。", "I moved it to the west door.", "撤销上次修改。"]
            : ["The rehearsal supper is at Lakeside. Doors open at five.",
               "改为在溪谷，六点进。", "撤回地点变更，时间照旧。"]
        var ids = [UUID]()
        for (i, message) in story.enumerated() {
            let item = try await chat.reply(message, peer: i == 1, answer: "收到。")
            ids += [item.claim.origin, item.claim.run.id]
        }
        try await background(chat, 28)
        let last = [
            ("怎么搭配早餐？", "搭配一杯牛奶即可。"),
            ("同事聚会的饮料准备多少合适？", "要考虑人数。"),
            ("What does supper mean?", "The last meal of the day."),
            ("请把这个标题译成英文：乐队排练", "Band rehearsal.")
        ][variant]
        try await chat.reply(last.0, answer: last.1)
        let question = variant < 2 ? "影片放映聚会的入口在哪里？" :
            "Can you remind me where and when the rehearsal supper is? Please check my updates first."
        let claim = try await chat.submit(question, peer: true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let base = try ChatContextPreparation.prepare(work: claim.run, model: f.model, snapshot: state)
        var session = try await TurnSession(pin, latest: fixedState(state), work: claim.run,
            model: f.model, registry: chat.registry, base: base)
        var small = f.model
        small.contextLength = 4096
        var shrunk = try await chat.plan(claim)
        while !ContextBudget(model: small, purpose: .reply).accommodates(shrunk.input) {
            try #require(try shrunk.trimOptional())
        }
        for plan in [try session.plan(.reply, model: small), shrunk] {
            let visible = plan.input.history.compactMap { $0.sourceMessageID.flatMap(ids.firstIndex(of:)) }
            #expect(visible == Array(ids.indices))
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
    }
}
