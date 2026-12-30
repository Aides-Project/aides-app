import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct NeutralHistoryTests {
    @Test(arguments: ["继续。", "现在最后需要几箱？", "Resume the task."])
    func compactOnlyUserDefinedRevisions(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let explanation = String(repeating: "运输途中请避免摔落。", count: 77)
        let english = question.hasPrefix("Resume")
        let original = english ? "Task: pack lamps\nBoxes: 31" : "任务：包装台灯\n件数：31箱"
        let change = english ? "Change the boxes to 43." : "件数调整为43箱。"
        let first = try await chat.reply(original, answer: explanation)
        let second = try await chat.reply(change, peer: true, answer: explanation)
        let claim = try await chat.submit(question)
        var plan = try await chat.plan(claim)
        #expect(plan.input.history.count == 4)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        let ids = [first.claim.origin, first.claim.run.id, second.claim.origin, second.claim.run.id]
        let fitted = plan.input.history.compactMap(\.sourceMessageID)
        #expect(fitted.count.isMultiple(of: 2))
        #expect(fitted == Array(ids.suffix(fitted.count)))
        #expect(!plan.input.blocks.contains { $0.kind == .history })
        #expect(!plan.trace.sources.contains { $0.kind == .history })
        var smaller = plan
        _ = try smaller.trimOptional()
        #expect(smaller.input.blocks.allSatisfy { $0.kind != .history })
        try await chat.complete(claim,plan)
    }

    @Test func trimmingKeepsOnlyWholeExchangesInOriginalOrder() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let extra = String(repeating: "运输途中请避免摔落。", count: 77)
        try await chat.reply("任务：选择灯具\n样式：两款", answer: "一款 A52，另一款 B31。" + extra)
        try await chat.reply("样式改为第二款。",answer:extra)
        let claim = try await chat.submit("继续。")
        var plan = try await chat.plan(claim)
        let original = plan.input.history.compactMap(\.sourceMessageID)
        #expect(original.count == 4)
        while try plan.trimOptional() {
            let retained = plan.input.history.compactMap(\.sourceMessageID)
            #expect(retained.count.isMultiple(of: 2))
            #expect(retained == Array(original.suffix(retained.count)))
            #expect(!plan.input.blocks.contains { $0.kind == .history })
        }
    }

    // Distinct, ordinary exchanges. None requires older-history search
    // and no single large answer is responsible for window pressure.
    private let interludes = [
        ("为什么海边的石头摸着很圆？",
         "碎石被浪卷走，落下时互相碰撞，边角凸出来的部分先被磨掉。细沙随着水来回移动，也像砂纸一样慢慢磨平石面。附近如果只有一处礁石刚裂开，捡到的碎片可能还很尖。换到下游的沙滩再比较，形状就会不一样。"),
        ("How does a stage actor make a whisper audible?",
         "Much of the effect comes from contrasts. An actor can let the preceding sentence ring out, pause, and deliver the quiet line while facing the audience. Clear consonants and a slight change in rhythm suggest secrecy without losing the last few words. A scene partner turning closer helps sell the illusion."),
        ("画一条下雨的街道时怎样表现路面是湿的？",
         "先定好街道的透视和几处最亮的光源，再观察它们在地面上的方向。水洼里的招牌通常比原物暗，轮廓也会被风吹开的涟漪切断。可以从一条竖向的色带开始，用横向的短笔把颜色断开。靠路沿的积水比较平静，那里的倒影可以稍微清楚一些。干燥的地方留出粗糙的颗粒，不必让整条街都像镜子。最后添几片横在水面的落叶，观众就能看出水面和路面的距离。"),
        ("Why do muffins sometimes rise more on one side?",
         "Heat and batter distribution are worth checking separately. Some ovens have a hotter corner, and the edge of a crowded tray can block the flow of warm air. If every muffin leans in the same direction, try baking a single tray on the center rack. If the leaning varies from cup to cup, check where the batter lands when you fill the cups. A thick mixture can stay piled against one wall of the liner. Placing the scoop in the center and portioning each cup evenly makes the next batch easier to compare."),
        ("给朋友做一本小册子，跨页插图怎么避免中间的细节被装订挡住？",
         "先拿同样厚度的纸叠好，按准备采用的方式装成一个空白样本。翻到中间，看看页面能自然摊开到什么程度。靠内侧容易藏住的部分可以用淡铅笔划一条线。安排画面时，让人物的眼睛、手势和题字远离这条线，把树影、水面或者天空这样的连续背景放在书缝附近。做完以后印一份小样，按照成品的方向折起来，观察读者用一只手翻页时还能不能看到主要细节。"),
        ("How can I tell whether a bird is gliding or hovering?",
         "Choose a fixed landmark behind the bird, such as a branch or the corner of a roof. Watch whether the bird moves across that background and whether its height changes. A gliding bird usually travels forward with its wings extended. A hovering bird keeps roughly the same position over the ground while changing the angle of its wings or beating them rapidly. Strong headwinds can make this harder to judge. A bird facing the wind can appear nearly stationary even with its wings held perfectly still."),
        ("故事里的人物第一次进旧书店，可以从哪些细节开头？",
         "可以让人物先做一件很具体的事，比如收起湿伞，试图找个地方搁下它。门边的铁桶插满了卷起来的旧地图，柜台上的猫又占着唯一一块空地。人物只好把伞夹在胳膊下面，侧着身子穿过两排书架。接下来写伞尖碰到一摞杂志，露出封面上一张熟悉的脸。读者在跟着动作往前走的过程中，已经了解店里有多挤、东西是怎么摆的，还多了一个想继续往下看的理由。"),
        ("My sketches of trees all look alike. How can I practice different silhouettes?",
         "Look at a few trees from far enough away that individual leaves become hard to see. Draw only the outer boundary of each crown and the largest gaps between branches. An old tree growing in the open may spread sideways while a younger tree shaded by its neighbors reaches almost straight up. Next, fill each outline with one flat tone. Compare the weight on either side of the trunk and the places where the sky shows through. You can add smaller branches once the shapes are recognizable at a glance.")
    ]

    enum Scenario: CaseIterable { case revised, rollback, choice, privateSource }

    @Test(arguments: Scenario.allCases)
    func refitAfterTopicAndLanguageChanges(_ scenario: Scenario) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        var expected = [UUID]()
        var excluded = [UUID]()
        let question: String
        func interlude() async throws {
            for (ask, answer) in interludes.prefix(2) { try await chat.reply(ask, answer: answer) }
        }
        switch scenario {
        case .revised:
            try await chat.reply("The north pier lighting test starts at 17:40.", answer: "Noted.")
            try await interlude()
            let edit = try await chat.reply("Just heard back from the pier. The new time is 18:35.", answer: "Understood.")
            expected = [edit.claim.origin]
            question = "When does the north pier lighting test start now?"
        case .rollback:
            let original = try await chat.reply("周五合唱排练，礼堂用 T6F，伴奏稿用 B8C。", answer: "好的。")
            try await interlude()
            let both = try await chat.reply("Move the choir to H4M and replace the score with R8D.", answer: "Understood.")
            let undo = try await chat.reply("伴奏稿先不要换，换地点照旧。", answer: "知道了。")
            expected = [original.claim.origin, both.claim.origin, undo.claim.origin]
            question = "周五合唱排练去哪个礼堂，带哪份伴奏稿？"
        case .choice:
            let menu = try await chat.reply("Suggest two patterns for the winter scarf.",
                                            answer: "I'd suggest birch leaves G3Y or falling snow L7W.")
            let choice = try await chat.reply("就按后一个做，保持原配色。", answer: "好的。")
            expected = [menu.claim.origin, menu.claim.run.id, choice.claim.origin]
            question = "Which pattern did I choose for the winter scarf?"
        case .privateSource:
            let once = try await chat.reply("看下晨练的集合牌 D8S。", file: .init(name: "once", text: "J7X"),
                                            answer: "集合牌写着 F4V。")
            excluded = [once.claim.origin, once.claim.run.id]
            let actual = try await chat.reply("晨练的集合牌定为 K5B。", answer: "知道了。")
            try await interlude()
            expected = [actual.claim.origin]
            question = "晨练的集合牌最终用哪个编号？"
        }
        for (ask, answer) in interludes.dropFirst(2) { try await chat.reply(ask, answer: answer) }
        let claim = try await chat.submit(question, peer: true)
        try await chat.verifyOriginals(claim, ordered: expected)
        let initial = try await chat.plan(claim)
        var small = f.model
        small.contextLength = 4096
        let budget = ContextBudget(model: small, purpose: .reply)
        #expect(!budget.accommodates(initial.input))
        var fitted = initial
        while !budget.accommodates(fitted.input) { try #require(try fitted.trimOptional()) }
        let state = await chat.service.store.snapshot()
        for plan in [initial, fitted] {
            let history = plan.input.history
            let ids = history.compactMap(\.sourceMessageID)
            #expect(ids == Array(initial.input.history.suffix(ids.count).compactMap(\.sourceMessageID)))
            #expect(history.count.isMultiple(of: 2))
            let rendered = try plan.input.reviewableText()
            for id in ids {
                let original = try #require(state.app.chats[0].messages.first { $0.id == id })
                #expect(history.contains {
                    $0.sourceMessageID == id && $0.role.rawValue == original.role.rawValue && $0.text == original.text
                })
                #expect(rendered.contains(original.text))
            }
            #expect(!ids.contains(where: excluded.contains))
            #expect(!plan.trace.sources.contains { excluded.contains($0.location.id) })
            if !excluded.isEmpty {
                for marker in ["D8S", "J7X", "F4V"] { #expect(!rendered.contains(marker)) }
            }
            #expect(plan.trace.calls == 1)
            #expect(plan.trace.estimatedBytes == (try plan.input.inputBytes()))
            try DispatchPolicy(claim: claim, model: f.model, plan: plan, registry: chat.registry).validate(state)
        }
        try await chat.complete(claim, fitted)
    }
}
