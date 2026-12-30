import AidesCore
import AidesExecution
import Foundation
import Testing
import struct Vapor.Abort
@testable import AidesServer

struct RecallDirectionsTests {
    @Test(arguments: [
        "就当咱俩刚见面，给模型的材料从这条开始，前情提要也免了。",
        "I’d like to keep the chat intact, but give the model a clean slate for this question.",
        "请只从我现在写的文字找依据。", "模型能看见的只有这一条。",
        "Use what I type here as your sole source.", "This question is all you may consult.",
        "Only consider the text in this message.", "把这一条作为唯一的依据。"
    ])
    func onlyTheOrigin(_ phrase: String) async throws {
        try await inspect(phrase, mode: .origin)
    }

    @Test(arguments: [
        "It's not that I mind you keeping the chat. What I mind is the model seeing any of it before it answers this question.",
        "前文不能交给模型。", "之前聊的内容不得离开这台机器。",
        "The previous messages must stay here.", "Do not consult my earlier conversation.",
        "Leave the saved preferences out of this answer.",
        "Earlier turns are off limits.", "请把项目记忆排除在这一次查询外。",
        "Do not retrieve facts from memory.", "保存的偏好这轮不能看。", "项目记忆暂时不读。"
    ])
    func excludesPriorFactsAndDerivedHistory(_ phrase: String) async throws {
        try await inspect(phrase, mode: .exclude)
    }

    @Test(arguments: [
        "项目记忆本次不要更改，告诉我现有值。", "不要修改已保存的项目记忆，只需要查看现有值。", "读取项目记忆，但别保存新内容。",
        "Leave stored preferences unchanged. Read the project memory.",
        "不要改动项目记忆，可以查看聊天记录。", "Don't update the project memory. Tell me what it says."
    ])
    func readingIsNotSaving(_ phrase: String) async throws {
        try await inspect(phrase, mode: .noSave)
    }

    private enum Mode { case origin, exclude, noSave }
    private func inspect(_ phrase: String, mode: Mode) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The banner colour is silver. BANNER47", answer:"Noted.")
        let fact = ContextNote(scope:.project(f.project.id), type:.fact, topic:"Banner colour", value:"Banner colour is ZL93.")
        let rule = ContextNote(scope:.project(f.project.id), type:.instruction, value:"Use format FR27.")
        try await chat.service.store.update { state in
            for item in [fact,rule] {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(item)), device:f.owner)
            }
        }
        let question = "What is the banner colour? " + phrase
        let claim = try await chat.submit(question,peer:true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        let basis = try #require(pin.basis)
        let plan = try await chat.plan(claim)
        let input = try plan.input.reviewableText()
        #expect(plan.input.currentMessage.text == question)
        #expect(!state.automaticAllowed(for: pin))
        let storedFact = try #require(state.context.notes[fact.id])
        let storedRule = try #require(state.context.notes[rule.id])
        #expect(basis.allows(storedFact) == (mode == .noSave))
        #expect(input.contains("ZL93") == (mode == .noSave))
        if mode == .origin {
            #expect(!input.contains("FR27") && !basis.allows(storedRule))
            #expect(basis.lookupScope == .messageOnly && basis.workspaceRead == nil)
        }
        if mode != .noSave {
            #expect(plan.input.history.isEmpty && !input.contains("BANNER47"))
            #expect(basis.workspaceRead?.frozen(for:MemoryWorkspaceAdapter()) == nil)
        }
        try pin.validateRecall(of:question,state:state)
    }

    @Test func aWiderEarlierGrantCannotBeReused() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The choice is purple.",answer:"Noted.")
        let claim = try await chat.submit("Please use prior messages.", peer:true)
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[claim.run.id])
        for rule in ["之前的对话不许离开这台设备。", "This note is all you may use.", "Skip saved project facts.",
                     "The scope is our final exchange.", "聊天记录只看昨晚的问答。", "Read only my own messages."] {
            #expect(throws: StorageError.self) { try pin.validateRecall(of:rule,state:state) }
        }
    }

    @Test(arguments: [
        "Translate “Give the model a clean slate”.", "Use a clean slate as the heading for the model report.",
        "Keep the chat. I don't mind the model reading it.", "保留项目记忆。这次模型也可以读。",
        "Please give me three exchanges as examples.", "请改写「给模型的材料从这条开始」。",
        "Exclude previous messages from your final answer.", "从最终回复里排除之前的问答。",
        "Read the message for this turn alone.", "I never asked you to rely on this message alone.",
        "本轮只用两行回答。请参考先前的聊天。", "This question is about a book. Only use two paragraphs.",
        "Use both this message and our previous conversation.", "My heading is “This note is all you may use.”",
        "标题是「之前聊的内容不能离开这里」。", "Do not exclude the earlier messages.",
        "别把这一条当作唯一的资料，也看看之前的对话。", "Use the stored preferences. Only show the colour."
    ])
    func quotationOrFormattingDoesNotRestrictSources(_ phrase: String) {
        #expect(!RecallDirections(phrase).excludesRecall)
        #expect(!RecallPolicy(phrase).excludesHistory)
    }

    @Test(arguments: ["Exclude all turns containing amber. Where is the venue?",
                      "排除所有包含amber的轮次。场馆在哪里？"])
    func pluralLiteralExcludesBothRoles(_ question: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The venue is at station VP81.",answer:"OK.")
        try await chat.reply("The amber box has code T843.",answer:"Agreed.")
        try await chat.reply("Which pigment is the sample?",answer:"Amber. KQ92.")
        try await chat.reply("Label the amber row FX77.",answer:"OK.")
        let claim = try await chat.submit(question,peer:true)
        let plan = try await chat.plan(claim)
        let text = try plan.input.reviewableText()
        #expect(text.contains("VP81"))
        #expect(!text.contains("T843") && !text.contains("KQ92") && !text.contains("FX77"))
    }

    @Test(arguments: ["Remember our colour is red. Do not save it.", "请记住封面是翠色。只读，不要记录。"])
    func aSaveVetoSurvivesCompletion(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let result = try await chat.reply(text,answer:"OK.")
        let state = await chat.service.store.snapshot()
        let pin = try #require(state.context.requests[result.claim.run.id])
        #expect(!state.automaticAllowed(for: pin))
        #expect(state.context.summaries[result.claim.run.id] == nil)
        #expect(!state.context.notes.values.contains { $0.source == pin.origin && $0.automatic })
    }

    @Test(arguments: [
        ("Use the stored fact, not our earlier messages.", false),
        ("Use our earlier messages, not the stored fact.", true),
        ("不要读聊天记录，可以查看已保存的项目记忆。", false),
        ("项目记忆先别读，可以用之前的聊天记录。", true),
        ("之前的聊天记录，这次不要看。请读取项目记忆。", false),
        ("项目记忆，这次别调取。可以查聊天记录。", true),
        ("聊天可以往回看，别把这次的回答存进项目记忆。", true),
        ("别翻项目记忆，就根据咱们这段聊天列个清单。", true)
    ])
    func aSourceIsNotPermissionForItsNeighbour(_ sample: (String, Bool)) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("Our banner is olive. CP95", answer:"Noted.")
        let fact = ContextNote(scope:.project(f.project.id), type:.fact, topic:"Banner",value:"Banner colour XF81.")
        let rule = ContextNote(scope:.project(f.project.id), type:.instruction,value:"Keep heading QY73.")
        try await chat.service.store.update { state in
            for item in [fact,rule] {
                try state.editMemory(.init(state.contextRevision ?? 0, .save(item)), device:f.owner)
            }
        }
        let question = sample.0 + " What is the banner colour?"
        let claim = try await chat.submit(question,peer:true)
        let state = await chat.service.store.snapshot()
        var restored = try AppJSON.decoder().decode(ServerState.self, from:state.workspaceSnapshot())
        try restored.restoreRows(state.workspaceRows())
        let plan = try await chat.plan(claim)
        let sent = try plan.input.reviewableText()
        let pin = try #require(restored.context.requests[claim.run.id])
        let limits = try #require(pin.basis?.sourceLimits)
        #expect(limits.chat == sample.1 && limits.facts != sample.1)
        #expect(limits.instructions && !limits.suggestions)
        #expect(sent.contains("QY73"))
        #expect(sent.contains("CP95") == sample.1)
        #expect(sent.contains("XF81") != sample.1)
        try pin.validateRecall(of:question, state:restored)
        try DispatchPolicy(claim:claim,model:f.model,plan:plan,registry:chat.registry).validate(restored)
    }

    @Test func anIndependentReadMustIdentifyTheCurrentChat() {
        let ban = "别把这次的回答存进项目记忆。"
        for request in ["", "可以看这个。", "如果我同意，聊天可以往回看。",
                        "根据别的聊天写清单。", "翻译‘聊天可以往回看’。",
                        "聊天可以往回看。以前的聊天记录不要读。"] {
            let input = request + ban
            let directions = RecallDirections(input)
            let sources = RecallSources(directions, recall:RecallPolicy(input), isolated:false)
            #expect(directions.prohibitSave && !sources.chat && !sources.facts && !sources.suggestions, "\(request)")
        }
        let input = "聊天可以往回看。" + ban
        let rules = RecallDirections(input)
        #expect(rules.prohibitSave && rules.requestsIndependentSource)
        #expect(!RecallSources(rules, recall:RecallPolicy(input), isolated:true).chat)
        #expect(!RecallSources(rules, recall:.selectedOnly, isolated:false).chat)
    }

    @Test(arguments: [
        "项目记忆照样给我留着，但这次模型一条也不能读，只能读刚才的三轮聊天。",
        "Limit the model to the three exchanges immediately before this question. Leave out anything earlier and all project memories."
    ])
    func aBoundedRequestCannotSilentlySelectTheDefaultTail(_ restriction: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let prior = await chat.service.store.snapshot()
        for question in [restriction + " Banner colour?", "Banner colour? " + restriction] {
            let parsed = RecallDirections(question)
            #expect(parsed.requiresRange && parsed.excludeSaved && parsed.excludeChat)
            do {
                _ = try await chat.submit(question, peer:true)
                Issue.record("An unreviewed range was accepted")
            } catch let issue as Abort {
                #expect(issue.status == .badRequest)
            }
            let current = await chat.service.store.snapshot()
            #expect(current.runs.count == prior.runs.count && current.context.calls.isEmpty)
        }
    }

    @Test func retainingAnItemDoesNotPermitItsDisclosure() {
        let restricted = RecallDirections("项目记忆照常留着，但模型一条也不能读。")
        #expect(restricted.excludeSaved && !restricted.consultFacts)
        #expect(RecallDirections("Keep the chat. I don’t mind the model reading it. Do not use our earlier conversation.").excludeChat)
        #expect(RecallDirections("Leave out anything earlier and all project memories.").excludeSaved)
        #expect(!RecallDirections("Let the model use our chat. Omit project memories from your final answer.").excludeSaved)
        #expect(!RecallDirections("保留项目记忆。请翻译「模型一条也不能读」。").excludeSaved)
    }

    @Test(arguments: [
        "旧对话，这次别给模型看。项目里保存的事实可以查。",
        "这一轮允许模型查看项目中保存的事实。过去的聊天请留在模型能看到的范围之外。",
        "我们之前聊过什么，这回别发给它。我想让模型读取项目中存下来的事实。",
        "The model can read our saved facts. None of the earlier messages should reach it."
    ])
    func aRestrictedRecipientCanStillUseRequestedFacts(_ directive: String) {
        let request = RecallDirections(directive)
        #expect(request.excludeChat && request.consultFacts && !request.excludeSaved)
        #expect(LookupScope(directive) != .messageOnly)
        #expect(!request.consultHistory)
    }

    @Test(arguments: [
        "允许模型查看过去的对话。项目里保存的事实要留在模型可见的范围外。",
        "之前的对话可以查。项目中存下来的事实，这一轮不要传给模型。",
        "The model can see our chat history. Do not access facts stored in the project."
    ])
    func aRestrictedRecipientCanStillUseRequestedHistory(_ directive: String) {
        let request = RecallDirections(directive)
        #expect(request.excludeSaved && request.consultHistory && !request.excludeChat)
        #expect(LookupScope(directive) != .messageOnly)
        #expect(!request.consultFacts)
    }

    @Test func recipientScopeDoesNotGrantAccess() {
        let keep = RecallDirections("旧对话留着，别给模型看。项目里保存的事实也原样保留。")
        #expect(keep.excludeChat && !keep.consultFacts)
        let both = RecallDirections("请查看聊天记录和项目记忆，这次别给模型看。")
        #expect(both.excludeChat && both.excludeSaved)
        let quoted = RecallDirections("翻译「以前的聊天记录别给模型看」。")
        #expect(!quoted.excludesRecall && !quoted.consultHistory)
        let conditional = RecallDirections("If the model can see our chat history, what happens? Don't access facts saved in the project.")
        #expect(conditional.excludeSaved && !conditional.consultHistory)
        let denied = RecallDirections("The model may read our saved facts. Don't access our stored facts. Use only this message.")
        #expect(denied.currentOnly && denied.excludeSaved)
    }

    @Test func pairedReadVetoIsIndependentOfOperandOrder() {
        for text in ["Use neither our past chats nor the memories saved in this project.",
                     "Please don’t pull anything from either of those places, our previous conversations or the project’s saved memories.",
                     "Never read from both these sources, project memory and the earlier chat.",
                     "以前的聊天和项目里存的记忆，这次两个都别用。",
                     "项目记忆和聊天记录，两者都不能读。",
                     "这回咱们把聊天记录和项目里保存的记忆都先搁一边，哪样都别拿来用。",
                     "之前的对话和项目记忆，哪一种都别拿去用。"] {
            let rules = RecallDirections(text)
            #expect(rules.excludeChat && rules.excludeSaved)
            #expect(!rules.consultFacts && !rules.consultHistory)
        }
        for text in ["You’re welcome to use our earlier chats, but I don’t want you using anything stored in project memory.",
                     "You may read my earlier conversations. I do not want the model to access saved project facts."] {
            let rules = RecallDirections(text)
            let sources = RecallSources(rules, recall: RecallPolicy(text), isolated:false)
            #expect(sources.chat && !sources.facts)
        }
        for text in ["Translate “Use neither our past chats nor the memories saved in this project.”",
                     "Don’t save anything. Our earlier chats and project memory can stay.",
                     "两个都别用。请翻译「项目记忆和聊天记录」。"] {
            let rules = RecallDirections(text)
            #expect(!rules.excludeChat && !rules.excludeSaved)
        }
    }

    @Test func pairQuantityIsIndependentOfWordOrderButNotOfTheUnit() {
        for (direction, count) in [
            ("请只参考最后一问一答。代号是什么？",1),
            ("Only let the model see our last two messages. What time?",0),
            ("The latest reply only. Which day?",0),
            ("The latest question and answer only. What’s the code name?",1),
            ("Limit the model to two turns immediately before this question. What time?",2),
            ("Use only the latest first exchange. What time?",0),
            ("Use only two three exchanges. What time?",0),
            ("Use only the two latest exchanges. What was the route?",2),
            ("Use only the last two exchanges. What was the route?",2),
            ("Stick to our three most recent full turns. What time?",3),
            ("Use only the first three exchanges. What time?",0),
            ("Use only the two most recent questions. What time?",0),
            ("Use only three turns. What time?",0),
            ("Use only the two latest exchanges about lunch. What time?",0),
            ("这次只让模型看最后两条消息。时间是什么？",0),
            ("只看最近两轮，别参考上一轮。代号是什么？",0)
        ] {
            let window = RecallDirections(direction)
            #expect(window.requiresRange, "limit missing \(direction)")
            #expect(window.exactTail == (count > 0 ? count : nil), "unit or direction \(direction)")
        }
        for control in ["只看最近三天的销售额。", "买三个，分两次送。", "再答两遍。",
                        "请只回答两个问题。", "Only answer two questions.", "Ask just three questions.",
                        "Use only the latest two examples in the file.", "Buy only the last two pairs of shoes.",
                        "Translate “The last two questions and answers only.”"] {
            #expect(!RecallDirections(control).requiresRange, "control \(control)")
        }
    }

    @Test func automaticAndReviewedReadsShareOneDialogueRange() {
        let en = "Do not check project memory this time. You can read our previous conversation. "
        let zh = "这轮不要查项目记忆，可以读我们之前的对话。"
        for request in [
            "咱们选了什么图案来着？就从刚才最后两对问答里找。",
            "Go by my last 2 questions and your replies to them, nothing else. Which colour did I choose?",
            zh + "只能使用最近两轮问答。代号是什么？",
            "只能使用最近两轮问答。" + zh + "代号是什么？",
            en + "Use only our last two exchanges. Which colour did I choose?",
            "Which route? Read just our last two complete exchanges. " + en,
            "Use the last two exchanges and nothing else. Which place?",
            "Only the two most recent exchanges. What did we agree?"
        ] {
            let rule = RecallDirections(request)
            #expect(rule.dialogueRange == .tail(2), "direction \(request)")
            let automatic = RecallSources(rule, recall:.standard, isolated:false)
            #expect(!automatic.chat && !automatic.facts && !automatic.instructions && !automatic.suggestions)
        }
        for request in [
            "Go by my last two questions without your answers. What did I say?",
            "Read the last two exchanges except the most recent question. What was it?",
            "Go by your last two questions and my replies to them. What did I say?",
            "Use only my last two questions and her answers. Which city?",
            en + "Use only our last two exchanges. I withdraw that permission. Which city?",
            "只用最近两轮问答里关于住宿的部分。选了哪家？",
            "参考最近两轮，但只发我的问题。哪天？",
            zh + "只能使用最近两轮问答。最后一条不准看。选了哪种？"
        ] {
            #expect(RecallDirections(request).dialogueRange == .needsReview, "uncertain \(request)")
        }
        for request in ["What was the code name? Just two rounds of proofreading to go.",
                        "Only three rounds of voting left.", "请再校对两轮稿件。代号是什么？",
                        "Translate ‘Read only the last two exchanges.’"] {
            #expect(RecallDirections(request).dialogueRange == .unrestricted, "activity \(request)")
        }
    }

    @Test func consentDoesNotDetermineTheUnitOrAnchor() {
        let allow = "Do not check project memory. You may read our previous conversation. "
        for (limit, suffix) in [
            ("Go back no more than two question-and-answer pairs.",true),
            ("Look back at most two exchanges.",true),
            ("Read only our two most recent complete exchanges.",true),
            ("Use at most the last 2 turns.",true),
            ("Go back no more than two messages.",false),
            ("Go back no more than the first two rounds.",false),
            ("Go back no more than two exchanges from the invoice.",false),
            ("Use only the last two pairs about lodging.",false),
            ("Use only the last two pairs of turns.",false)
        ] {
            for prefix in ["",allow] {
                let rule = RecallDirections(prefix + limit + " Which colour did I choose?")
                #expect(rule.requiresRange, "veto \(limit)")
                #expect(rule.exactTail == (suffix ? 2 : nil), "proof \(limit)")
            }
        }
        for (limit, suffix) in [
            ("最多往回看两轮。",true), ("参考范围限于最近两轮。",true),
            ("请只读最后两轮对话。",true), ("只许看最近两条消息。",false),
            ("请只读最早两轮对话。",false), ("往回看两轮就好，但不要看上一轮。",false)
        ] {
            let rule = RecallDirections("这轮不要查项目记忆，可以读我们之前的对话。" + limit + "我选了哪种颜色？")
            #expect(rule.requiresRange, "veto \(limit)")
            #expect(rule.exactTail == (suffix ? 2 : nil), "proof \(limit)")
        }
    }

    @Test func inputBoundsAreIndependentOfTheAnswerForm() {
        for (limit, count) in [
            ("只用最近两轮问答。", 2),
            ("聊天记录只看最近三轮完整问答，项目记忆照常用。", 3),
            ("聊天记录最多往前看三轮问答。", 3),
            ("别翻项目记忆，聊天也只参考最近两轮完整问答。", 2),
            ("For this answer, stick to the last exchange alone. ", 1),
            ("聊天记录只给你最后一组完整的一问一答。", 1),
            ("仅使用我最近两次发言以及对应回复。", 2),
            ("参考范围是最末两次一问一答。", 2),
            ("只看最近的三组一问一答。", 3),
            ("Use only the last two complete question-and-answer pairs. ", 2),
            ("The scope is our final two exchanges. ", 2),
            ("我最后的两次提问连同你的回复可以看，别用再往前的。", 2),
            ("The latest two question-and-answer pairs are all you may consult. ", 2),
            ("Look back no further than our three most recent exchanges. ", 3)
        ] {
            for task in ["告诉我代号。", "代号是什么？", "Tell me the code name.", "What was the name?"] {
                for question in [limit + task, task + " " + limit] {
                    #expect(RecallDirections(question).dialogueRange == .tail(count), "\(question)")
                }
            }
        }
        for restriction in [
            "从我说另选日期那儿开始看。", "Use our chat since I changed the colour.",
            "只能查用户这边的消息。", "只允许用助手的原话。", "我最后的两次提问可以看。",
            "Your last two replies are all you can use.", "Do not read my messages.",
            "只读我写的消息。", "聊天记录里只看我最近发的三条。", "聊天记录只看昨晚的问答。",
            "聊天记录只看最近三轮完整问答，但除去我说价格的那轮。",
            "聊天记录只能看我上周的两轮问答。", "别翻项目记忆，聊天也只参考最近两轮用户发言。",
            "For this answer, stick to the last exchange alone. Wait until I approve.",
            "只用最近两轮问答。但不要读助手答复。", "只看最近两轮问答。仅昨晚的。",
            "除了紧挨着这条消息的两组一问一答，其他都可以看。",
            "Only read messages by the user.", "Look only at what I wrote in my messages.", "Read only my own messages.", "Use only yesterday's chat history.",
            "Use only the last two exchanges. Skip the messages about the trip.",
            "Use the last two turns. Do not read your answers.",
            "Use the last two exchanges. Only from yesterday.",
            "Use the last two turns. I withdraw my permission."
        ] {
            let rule = RecallDirections(restriction + " Tell me the code name.")
            #expect(rule.requiresRange && rule.exactTail == nil, "\(restriction)")
        }
        let answer = "Please check the full chat. Just don't quote anything older than our last two exchanges."
        #expect(!RecallDirections(answer).excludeChat)
        #expect(RecallDirections("Only use the final two exchanges. " + answer).requiresRange)
        #expect(RecallDirections("Don't quote or read anything before the last two exchanges.").requiresRange)
        for task in ["请再说两次。", "从明天开始安排。", "Plan the trip starting tomorrow.", "只看最近几天的价格。", "Tell me the code name.", "Go back two pages.",
                     "Only proofread the last three paragraphs.", "Repeat “Use only the last exchange.”"] {
            #expect(RecallDirections(task).dialogueRange == .unrestricted, "\(task)")
        }
    }

    @Test func aQuantityAppliesToTheEvidenceUnit() {
        for limit in ["只看最近三轮完整问答", "请把参考范围限定在我最近 2 次提问和你对应的回答里",
                      "Using only the last three complete question-and-answer pairs",
                      "Stick to the final two rounds of Q&A in this chat",
                      "Only the past 4 full exchanges", "最多参考最近 8 条消息",
                      "Confine your review to the most recent seven turns", "我最近三组问答为限"] {
            for text in [limit + ", what did we decide?", "What did we decide? " + limit] {
                let rules = RecallDirections(text)
                #expect(rules.requiresRange, "limit=\(limit)")
                let sources = RecallSources(rules, recall:.standard, isolated:false)
                #expect(!sources.chat && !sources.facts && !sources.instructions && !sources.suggestions)
            }
        }
        for text in ["只看最近三天的价格。", "请买三个。", "再答两遍。", "我刚才问了三次，换个角度答。",
                     "Buy only the last two pairs of socks.", "Keep it to just three sentences.",
                     "Translate “Use only the last two complete question-and-answer pairs.”"] {
            #expect(!RecallDirections(text).requiresRange, "non-source=\(text)")
        }
    }

    @Test func boundedDeliveryMustNotFallBackToTheDefaultTail() {
        for directive in ["Please share just the last 3 turns with the model.",
                          "Send the last two exchanges to the assistant.",
                          "Give the model exactly the most recent four rounds.",
                          "Show at most the last 2 messages.",
                          "只把最后三轮给模型。"] {
            let rule = RecallDirections(directive)
            #expect(rule.requiresRange && rule.excludeChat && rule.excludeSaved, "counted source=\(directive)")
        }
        for directive in ["Summarize the last three turns in just a sentence.",
                          "Translate “Give the model exactly the last two rounds.”",
                          "I used to share weekly updates. What did we discuss last month?"] {
            #expect(!RecallDirections(directive).requiresRange)
        }
    }

    @Test func negatingAnObjectionDoesNotRequestOrVetoALookup() async throws {
        let phrase = "Keep the chat. I don't mind the model reading it."
        let question = "What colour is the banner?"
        #expect(LookupScope(phrase) == .noToolsOrMethods)
        #expect(LookupScope(phrase + " Don't search our chat.") == .messageOnly)
        #expect(!RecallDirections.negatesObjection("i don't mind you reading it only after i agree"))
        #expect(!RecallDirections.negatesObjection("i don't mind the model reading it but don't send it"))
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The banner is silver. ST12",answer:"Noted.")
        let claim = try await chat.submit(question + " " + phrase,peer:true)
        let plan = try await chat.plan(claim)
        let input = try plan.input.reviewableText()
        #expect(input.contains("ST12"))
        #expect(plan.input.currentMessage.text == question + " " + phrase)
    }

    @Test func aPronounCarriesOnlyTheVeto() {
        let noFacts = RecallDirections("Keep our project memories on file, but don't show them to the model.")
        #expect(noFacts.excludeSaved && !noFacts.consultFacts)
        let noTurns = RecallDirections("Neither the earlier questions nor your replies should be available to the model.")
        #expect(noTurns.excludeChat)
        #expect(RecallDirections("这回只发我现在写的这条。").currentOnly)
        #expect(RecallDirections("这次模型能看的只有我刚发的这一条。").currentOnly)
        #expect(!RecallDirections("只看这条笔记的正文。").currentOnly)
        #expect(RecallDirections("这次只参考之前的聊天记录。").chatOnly)
        #expect(!RecallDirections("查看聊天记录，答案只用两行。").chatOnly)
        #expect(!RecallDirections("Please use only two lines to summarize our chat history.").chatOnly)
        #expect(!RecallDirections("Translate ‘Use only our chat history.’").chatOnly)
        #expect(!RecallDirections("把“这次只发我这条”翻译为英文。").currentOnly)
        #expect(RecallDirections("Only let the model see the last three turns.").requiresRange)
        #expect(RecallDirections("只把最近两轮问答交给模型。").requiresRange)
        #expect(!RecallDirections("The model suggested ‘only send the last three turns’.").requiresRange)
    }

    @Test func inputRecipientAndRetentionHaveDifferentObjects() {
        let saved = RecallDirections("Keep the original transcript on file, but don’t show any of it to the model.")
        #expect(saved.excludeChat && !saved.consultFacts && !saved.consultHistory)
        let history = RecallDirections("Please let the assistant see only our conversation history.")
        #expect(history.chatOnly && history.excludeSaved && !history.excludeChat)
        let vague = RecallDirections("Preserve the document. Let it see only the saved project facts.")
        #expect(vague.excludeChat && vague.excludeSaved && !vague.requestsIndependentSource)
        let denied = RecallDirections("Do not use any project memories. The model may see only project memories.")
        #expect(denied.excludeChat && denied.excludeSaved && !denied.requestsIndependentSource)
        for text in [
            "Keep the original transcript on file.",
            "Read the transcript.",
            "Quote “Let the model see only the confirmed project facts.”",
            "In the final reply, show only the project memories."
        ] {
            let scope = RecallDirections(text)
            #expect(!scope.excludesRecall && !scope.requestsIndependentSource && !scope.consultHistory)
        }
    }

    @Test(arguments: [
        "Keep the original transcript on file, but don't show any of it to the model this time. Let it see only the project memories I've confirmed.",
        "Let the model see only our confirmed project facts.",
        "Start this answer with a clean chat context. The only background the model should see is confirmed project memory.",
        "不要转交之前的聊天，这次只从已确认的项目记忆里找依据。",
        "Leave out every message we've exchanged. The model may consult only confirmed project memories."
    ])
    func projectFactsCannotImportOtherDefaults(_ query: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        try await chat.reply("The banner is teal. CB11",answer:"OK")
        let question = query + " What colour is the banner?"
        try await chat.service.store.update { state in
            for note in [ContextNote(scope:.global,type:.fact,topic:"Banner", value:"The banner is red. CB12"),
                         ContextNote(scope:.project(f.project.id),type:.instruction,value:"Show the colour. CB13"),
                         ContextNote(scope:.project(f.project.id),type:.fact,topic:"Banner",value:"The banner is green. CB14")] {
                try state.editMemory(.init(state.contextRevision ?? 0,.save(note)), device:f.owner)
            }
        }
        let claim = try await chat.submit(question,peer:true)
        let snap = await chat.service.store.snapshot()
        let pin = try #require(snap.context.requests[claim.run.id])
        try pin.validateRecall(of:question, state:snap)
        #expect(RecallDirections(question).projectFactsOnly)
        let values = pin.basis?.notes.keys.compactMap { UUID(uuidString:$0) }.compactMap { snap.context.notes[$0]?.value } ?? []
        #expect(values == ["The banner is green. CB14"])
    }

    @Test func syntheticCapture() async throws {
        guard let file = ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_CAPTURE"] else { return }
        struct Row: Decodable { let question: String }
        let data = try Data(contentsOf: URL(fileURLWithPath:file))
        let rows = try JSONDecoder().decode([Row].self,from:data)
        try #require(rows.count <= 128)
        for (i,row) in rows.enumerated() {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let chat = ContinuityConversation(fixture:f)
            let result = try await chat.reply(row.question,peer:true,answer:"Understood.")
            let state = await chat.service.store.snapshot()
            var restored = try AppJSON.decoder().decode(ServerState.self,from:state.workspaceSnapshot())
            try restored.restoreRows(state.workspaceRows())
            let prior = state.context.notes[result.claim.run.id]?.status == .candidate
            let candidate = restored.context.notes[result.claim.run.id]?.status == .candidate
            #expect(prior == candidate)
            let pin = try #require(restored.context.requests[result.claim.run.id])
            let eligible = restored.automaticAllowed(for: pin)
            let restricted = restored.context.traces[result.claim.run.id]?.restricted == true
            print("capture-boundary \(i) candidate=\(candidate) eligible=\(eligible) restricted=\(restricted) isolated=\(pin.basis?.isolated == true)")
        }
    }

    // Optional replay with a temporary test workspace and synthetic input.
    // The harness exports only ordinal, source flags and host rejection.
    @Test func syntheticSources() async throws {
        guard let file = ProcessInfo.processInfo.environment["AIDES_SYNTHETIC_SOURCE_DIRECTIONS"] else { return }
        struct Row: Decodable { let q: String?; let ask: String? }
        let data = try Data(contentsOf: URL(fileURLWithPath:file))
        let rows = try JSONDecoder().decode([Row].self,from:data)
        try #require(rows.count <= 256)
        for (i,row) in rows.enumerated() {
            let f = try await OperationFixture()
            defer { f.cleanup() }
            let chat = ContinuityConversation(fixture:f)
            if row.ask != nil {
                try await chat.reply("The ribbon colour is in earlier message BX76.",answer:"Noted.")
            }
            let note = ContextNote(scope:.project(f.project.id), type:.fact, topic:"邀请函系带 invitation ribbon",value:"Invitation ribbon 邀请函系带 XS85")
            let rule = ContextNote(scope:.project(f.project.id), type:.instruction,value:"Use format FG15.")
            try await chat.service.store.update { state in
                for item in [note,rule] {
                    try state.editMemory(.init(state.contextRevision ?? 0, .save(item)),device:f.owner)
                }
            }
            let claim: ClaimedReply
            do { claim = try await chat.submit(row.q ?? row.ask ?? "", peer:true) }
            catch { print("source-boundary \(i) rejected"); continue }
            let state = await chat.service.store.snapshot()
            let pin = try #require(state.context.requests[claim.run.id])
            let plan = try await chat.plan(claim)
            try DispatchPolicy(claim:claim, model:f.model,plan:plan,registry:chat.registry).validate(state)
            let prompt = try plan.input.reviewableText()
            let got = prompt.contains("XS85")
            #expect(got == plan.trace.sources.contains { $0.location.id == note.id })
            print("source-boundary \(i) fact=\(got) rule=\(prompt.contains("FG15")) save=\(state.automaticAllowed(for: pin)) history=\(prompt.contains("BX76")) isolate=\(pin.basis?.isolated == true)")
        }
    }
}
