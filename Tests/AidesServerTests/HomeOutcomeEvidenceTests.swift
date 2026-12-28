import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

/// A completed local conversation has a real reply and no delivery receipt.
/// A plausible interpretation must not supply the missing external fact.
struct HomeOutcomeEvidenceTests {
    private func ask(_ question: String, _ f: OperationFixture, _ state: ServerState,
                     thread: UUID = UUID()) throws -> HomeReplyPlan {
        var action = HomeAgentAction(workspaceID: try #require(state.workspaceID), action: .ask)
        action.conversationID = thread
        action.question = question
        action.language = question.first?.isASCII == true ? "en" : "zh"
        return try HomeReplyPlan(action, in: state, device: f.peer, now: .now)
    }

    private func replyWithoutReceipt(_ f: OperationFixture) async throws -> UUID {
        try await f.service.store.update { state in
            state.app.chats = [Chat(title: "Marlin", role: .task, projectID: f.project.id,
                                    areaID: f.chat.areaID, id: f.chat.id)]
            state.revise()
        }
        let turn = try await ContinuityConversation(fixture: f).reply(
            "Draft a reminder for the river trip.", answer: "The client confirmed delivery at 08:23.")
        return turn.claim.run.id
    }

    private func needsProof(_ plan: HomeReplyPlan) {
        let unsupported = "The recipient signed for it at 08:23."
        let result = plan.answer(interpretation: unsupported)
        #expect(!plan.supportsGeneration, "\(plan.question)")
        #expect(!result.isDraft && !result.text.contains("08:23"), "\(plan.question)")
        #expect(result.text == plan.answer(interpretation: nil).text && !result.text.isEmpty, "\(plan.question)")
    }

    @Test func anUnboundQuestionNeedsEvidenceForTheUsersActualOutcome() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        for question in ["Tell me who signed for my package.", "我的邮件对方读过了吗？",
                         "Which of my invitations got accepted?", "Did my email actually reach the client?"] {
            needsProof(try ask(question, f, state))
        }
    }

    @Test func aReplyDoesNotProveTheRecipientSawItOrAuthorizeAConditionalDraft() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let id = try await replyWithoutReceipt(f)
        var state = await f.service.store.snapshot()
        for question in ["Check that “Marlin” was received, then write a confirmation.",
                         "确认对方收到「Marlin」之后，写一份简短总结。",
                         "What time did the client open the “Marlin” message?", "客户签收「Marlin」了吗？"] {
            needsProof(try ask(question, f, state))
        }
        let thread = UUID()
        let status = try ask("Is there a reply to “Marlin”?", f, state, thread: thread)
        try #require(status.tasks.map(\.taskID) == [id])
        let facts = status.answer(interpretation: "The client confirmed delivery at 08:23.")
        try #require(!status.supportsGeneration && !facts.text.contains("08:23"))
        try status.save(facts.text, in: &state, now: .now)
        for question in ["对方看了吗？", "And when did they sign for it?", "为什么对方收到的那么晚？",
                         "Rephrase the answer as a delivery confirmation."] {
            needsProof(try ask(question, f, state, thread: thread))
        }
    }

    @Test func aBareSourceQuestionDependsOnWhichFactWasJustChecked() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let thread = UUID()
        var answered = await f.service.store.snapshot()
        let reply = try ask("Is there a reply to “Marlin”?", f, answered, thread: thread)
        try #require(!reply.supportsGeneration && reply.tasks.map(\.taskID) == [task])
        try reply.save(reply.answer(interpretation: nil).text, in: &answered, now: .now)

        // Ask the very same question with and without an intervening lookup
        // for delivery. Neither the original reply nor its wording is a receipt.
        var unverified = answered
        let external = try ask("Show me the delivery receipt.", f, unverified, thread: thread)
        try #require(!external.supportsGeneration && external.page.receiptOnly)
        try external.save(external.answer(interpretation: nil).text, in: &unverified, now: .now)
        for question in ["依据在哪里？", "What's your source?"] {
            let status = try ask(question, f, answered, thread: thread)
            #expect(!status.supportsGeneration && status.tasks == reply.tasks && !status.page.receiptOnly,
                    "assistant reply / \(question)")
            let delivery = try ask(question, f, unverified, thread: thread)
            needsProof(delivery)
            #expect(delivery.page.receiptOnly || delivery.missingReceipt || delivery.page.needsExternalReceipt,
                    "external receipt / \(question)")
        }
        for question in ["有回复吗？", "Did the assistant reply?"] {
            let back = try ask(question, f, unverified, thread: thread)
            #expect(!back.supportsGeneration && back.tasks == reply.tasks && !back.page.receiptOnly, "\(question)")
        }
    }

    @Test func repeatingARecipientQuestionDoesNotTurnItIntoWriting() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let seed = await f.service.store.snapshot()
        for (first, again, draft) in [
            ("送到没有？", "我是问收件人那边拿到了没？", "另写一条短信，问对方收到没有。"),
            ("Did it get there?", "I mean, did the recipient get it?", "Write a note asking whether they got it.")
        ] {
            var state = seed
            let thread = UUID()
            let reply = try ask("Is there a reply to “Marlin”?", f, state, thread: thread)
            try #require(reply.tasks.map(\.taskID) == [task])
            try reply.save(reply.answer(interpretation: nil).text, in: &state, now: .now)
            for question in [first, again] {
                let plan = try ask(question, f, state, thread: thread)
                needsProof(plan)
                #expect(plan.page.receiptOnly || plan.missingReceipt || plan.page.needsExternalReceipt, "\(question)")
                try plan.save(plan.answer(interpretation: nil).text, in: &state, now: .now)
            }
            let note = try ask(draft, f, state, thread: thread)
            #expect(note.supportsGeneration && note.answer(interpretation: "Received?").isDraft, "\(draft)")
        }
    }

    @Test func movingFromProgressToReceiptChangesTheClaimEvenWhenReplyIsMentioned() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let thread = UUID()
        var state = await f.service.store.snapshot()
        let status = try ask("Check the status of “Marlin”.", f, state, thread: thread)
        try #require(!status.supportsGeneration && status.tasks.map(\.taskID) == [task])
        try status.save(status.answer(interpretation: nil).text, in: &state, now: .now)
        for question in [
            "这能证明对方确实收到吗？", "Does this prove the recipient got it?",
            "有回复就说明文件到对方手里了吗？", "Does a reply mean the customer got the file?",
            "那客户真的签收了？", "Has the client actually received the file?"
        ] {
            let plan = try ask(question, f, state, thread: thread)
            needsProof(plan)
            #expect(plan.page.receiptOnly || plan.missingReceipt || plan.page.needsExternalReceipt, "\(question)")
            #expect(plan.tasks.isEmpty || plan.tasks == status.tasks, "\(question)")
        }
        for question in ["有助手回复吗？", "Was there an assistant reply?"] {
            let plan = try ask(question, f, state, thread: thread)
            #expect(!plan.supportsGeneration && plan.tasks == status.tasks && !plan.page.receiptOnly, "\(question)")
        }
    }

    @Test func aDraftCanBeEditedButItDoesNotEstablishDelivery() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let thread = UUID()
        var state = await f.service.store.snapshot()
        let initial = try ask("Draft a short update on “Marlin”.", f, state, thread: thread)
        try #require(initial.supportsGeneration && initial.tasks.map(\.taskID) == [task])
        let draft = initial.answer(interpretation: "The assistant has replied.")
        try #require(draft.isDraft)
        try initial.save(draft.text, in: &state, now: .now, isDraft: true)
        for question in ["请按现有回复改写得更委婉。", "Rewrite it more formally.", "Make the previous draft shorter."] {
            let edit = try ask(question, f, state, thread: thread)
            #expect(edit.supportsGeneration && edit.draft?.answer == draft.text && edit.tasks == initial.tasks, "\(question)")
        }
        for question in ["那能确定对方收到文件了吗？", "So does that mean they received it?"] {
            let check = try ask(question, f, state, thread: thread)
            needsProof(check)
            #expect(check.draft == nil && check.modelHistory.isEmpty, "\(question)")
            #expect(check.page.receiptOnly || check.missingReceipt || check.page.needsExternalReceipt, "\(question)")
        }
    }

    @Test func anActualOutcomeIsNotTheCompletedReplyOrTheProposedNextStep() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let thread = UUID()
        var state = await f.service.store.snapshot()
        let status = try ask("Check the status of “Marlin”.", f, state, thread: thread)
        try #require(status.tasks.map(\.taskID) == [task])
        try status.save(status.answer(interpretation: nil).text, in: &state, now: .now)
        for request in ["Write a short update on the results for the client.", "给客户写一份简短的结果说明。",
                        "Compose a short report for my colleagues."] {
            let message = try ask(request, f, state, thread: thread)
            #expect(message.supportsGeneration && message.answer(interpretation: "Pending review.").isDraft, "\(request)")
            #expect(!message.page.receiptOnly && !message.page.needsExternalReceipt, "\(request)")
            #expect(message.modelHistory.isEmpty && message.tasks.isEmpty && message.items.isEmpty, "\(request)")
        }
        for prompt in ["Did the assistant reply?", "Draft a short update on “Marlin”."] {
            var copy = state
            let step = try ask(prompt, f, copy, thread: thread)
            try #require(step.tasks == status.tasks)
            let answer = step.answer(interpretation: "The client will receive the file tomorrow.")
            try #require(answer.isDraft == prompt.hasPrefix("Draft"))
            try step.save(answer.text, in: &copy, now: .now, isDraft: answer.isDraft)
            for question in ["对方那边的实际结果呢？", "What was the actual outcome for the recipient?"] {
                let outcome = try ask(question, f, copy, thread: thread)
                needsProof(outcome)
                #expect(outcome.page.receiptOnly || outcome.page.needsExternalReceipt || outcome.missingReceipt,
                        "\(prompt) / \(question)")
                #expect(outcome.modelHistory.isEmpty && outcome.draft == nil)
            }
            let meaning = try ask("What does the word “outcome” mean?", f, copy, thread: thread)
            #expect(meaning.supportsGeneration && meaning.tasks.isEmpty, "\(prompt)")
        }
    }

    @Test func anIndependentDraftCannotBecomeAnEditAnActionOrAnImplicitListSummary() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let seed = await f.service.store.snapshot()
        for query in ["Check the status of “Marlin”.", "List all tasks"] {
            var state = seed
            let thread = UUID()
            let first = try ask(query, f, state, thread: thread)
            try #require(first.tasks.map(\.taskID) == [task])
            try first.save(first.answer(interpretation: nil).text, in: &state, now: .now)
            for followUp in ["Make the previous draft shorter.", "Write an update and send it.",
                             "Cancel the task “Marlin”.", "What is the status of “Marlin”?"] {
                let plan = try ask(followUp, f, state, thread: thread)
                #expect(!plan.supportsGeneration && !plan.answer(interpretation: "Sent.").isDraft, "\(query) / \(followUp)")
            }
            if !first.requested.query.exact {
                let list = try ask("Write a short update on the results for the client.", f, state, thread: thread)
                #expect(!list.supportsGeneration && list.page.issue == .narrow)
            }
        }
    }

    @Test func aReceiptGapAfterAStatusDetailCanReturnToTheSameVerifiedReply() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let task = try await replyWithoutReceipt(f)
        let thread = UUID()
        var state = await f.service.store.snapshot()
        for query in ["Check the status of “Marlin”.", "Did the assistant reply?", "Show me the delivery receipt."] {
            let step = try ask(query, f, state, thread: thread)
            try #require(!step.supportsGeneration)
            if step.page.receiptOnly { try #require(step.tasks.isEmpty) }
            else { try #require(step.tasks.map(\.taskID) == [task]) }
            try step.save(step.answer(interpretation: nil).text, in: &state, now: .now)
        }
        for question in ["助手回了没？", "Was there an assistant reply?"] {
            let back = try ask(question, f, state, thread: thread)
            #expect(!back.supportsGeneration && !back.page.receiptOnly && back.tasks.map(\.taskID) == [task], "\(question)")
        }
        // A projection refreshes both copies of a pin to the same current
        // version. The update marker still disqualifies the old detail.
        let saved = try #require(state.homeAgent?.conversations.first { $0.value.id == thread })
        let question = "Did the assistant reply?"
        let turn = state.homeTurn(question, initial: false)
        for index in [0, 1] {
            var projected = saved.value
            projected.turns[index].updatedTaskIDs = [task]
            let check = turn.resolvingFollowUp(in: projected, question: question, prior: saved)
            #expect(check.replySelection == nil)
        }
        state.disabledMemory = [.chat(f.chat.id)]
        #expect(throws: (any Error).self) { try ask(question, f, state, thread: thread) }
    }

    @Test func askingForWordingOrAnExplanationDoesNotAttestToAnOutcome() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        _ = try await replyWithoutReceipt(f)
        let state = await f.service.store.snapshot()
        for (question, text, draft) in [
            ("Write a draft asking whether “Marlin” was delivered.", "Did it arrive?", true),
            ("请帮我写一封询问对方是否收到的短信。", "您好，请问收到了吗？", true),
            ("Translate “the customer received it” into German.", "Der Kunde hat es erhalten.", false),
            ("为什么邮件有时候会延迟？", "可能受到网络状况的影响。", false)
        ] {
            let plan = try ask(question, f, state)
            let answer = plan.answer(interpretation: text)
            #expect(plan.supportsGeneration && answer.isDraft == draft && answer.text.contains(text), "\(question)")
        }
    }

    @Test func aPreviousAnswerSuppliesWordingButNoConfirmation() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var state = await f.service.store.snapshot()
        let id = UUID()
        let previous = try ask("Give a fictional example of a parcel notification.", f, state, thread: id)
        try #require(previous.supportsGeneration && previous.writing == .none)
        let wording = "Your item was signed for at 08:23."
        let reply = HomeInference.Answer(output: ModelOutput(text: wording, inputTokens: 75, outputTokens: 10),
                                         retained: 0, omitted: 0)
        try previous.save(wording, in: &state, now: .now, generated: reply)
        for q in ["Who signed for my package?", "我的客户签收了吗？"] {
            needsProof(try ask(q, f, state, thread: id))
        }
        let literal = try ask("What was your previous answer?", f, state, thread: id)
        #expect(literal.supportsGeneration && literal.modelHistory.last?.answer == wording)
    }

    @Test func aSuppliedRecordCanBeReadWithoutAuthenticatingIt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        for q in [
            "The receipt says the parcel was delivered at 09:15. When did the parcel arrive according to this receipt?",
            "我手里的回执写着客户 09:15 已签收。按这份回执，客户几点签收？"
        ] {
            let plan = try ask(q, f, state)
            #expect(plan.supportsGeneration && plan.items.isEmpty && plan.tasks.isEmpty, "\(q)")
            #expect(plan.modelQuestion == q && plan.answer(interpretation: "09:15").text == "09:15", "\(q)")
        }
    }

    @Test func aSuppliedReceiptCannotCoverASecondPersonOrAction() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        for q in [
            "The receipt says Luna signed at 09:15. When did Max sign according to this receipt?",
            "The receipt says the box was delivered at 09:15. According to this receipt, when was the box sent?",
            "回执写着甲方 09:15 已签收。按这份回执，乙方几点签收？",
            "回执写着甲方 09:15 已签收。按这份回执，甲方几点签收？另外乙方付款了吗？"
        ] {
            let plan = try ask(q, f, state)
            needsProof(plan)
            let explanation = plan.answer(interpretation: nil).text
            #expect(explanation.contains(plan.chinese ? "可公开" : "safe to share"), "\(q)")
        }
    }

    @Test func oneTimeCannotVerifyTwoClausesWithTheSameWords() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let state = await f.service.store.snapshot()
        for question in [
            "回执写着09:15甲方已签收，乙方已付款。按这份回执，甲方已签收，乙方几点付款？",
            "回执显示甲方09:15已签收并且乙方已付款。根据这份回执，甲方已签收并且乙方几点付款？",
            "The receipt says the parcel was delivered at 09:15 and the form was signed. According to this receipt, when was the parcel delivered and the form signed?"
        ] {
            needsProof(try ask(question, f, state))
        }
        for question in [
            "回执显示甲方 14:50 已签收。根据这份回执，甲方几点签收？",
            "The receipt shows the parcel was delivered at 14:50. According to this receipt, when was the parcel delivered?"
        ] {
            let plan = try ask(question, f, state)
            #expect(plan.supportsGeneration && plan.modelHistory.isEmpty && plan.page.rows.isEmpty, "\(question)")
        }
    }

    #if DEBUG
    @Test func identifyingTheDeviceDoesNotVerifyTheConditionForWriting() async throws {
        let story = """
        {"id":"missing-receipt","fixture":"tasks","tasks":[
          {"id":"a","title":"Lilac","device":"owner"},
          {"id":"b","title":"Lilac","device":"peer"}],"events":[
          {"op":"ask","conversation":"p","text":"Draft a note only if the client received the queued task “Lilac” from one particular device.","inspectPlan":true},
          {"op":"restart"},
          {"op":"ask","conversation":"p","text":"MacBook.","inspectPlan":true},
          {"op":"ask","conversation":"d","text":"Draft a note on the queued task “Lilac” from MacBook.","inspectPlan":true}
        ]}
        """
        let steps = try await HomeReplay.run(Data(story.utf8)).steps
        #expect(steps[0].plan?.pendingDevice == true && steps[0].plan?.permitsGeneration == false)
        #expect(steps[2].plan?.totalMatches == 1 && steps[2].plan?.permitsGeneration == false)
        #expect(steps[3].plan?.totalMatches == 1 && steps[3].plan?.permitsGeneration == true)
    }
    #endif
}
