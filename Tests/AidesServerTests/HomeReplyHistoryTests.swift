import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeReplyHistoryTests {
    @Test func aFrontedSubjectResolvesTheOriginalButAnUnboundRevisionNeedsItsImmediateSource() {
        let originals = ["There are 6 seats in the oak lounge.", "Prepare a catalogue.",
                         "For the oak lounge, make that 8 seats instead."]
        let question = "How many seats did we decide on for the oak lounge?"
        #expect(HomeReplyHistory.required(question, users: originals) == [0, 2])
        #expect(HomeReplyHistory.required(question, users: [originals[0], originals[2]], positions: [0, 2]) == [0, 1])
        let loose = ["Use the upper gallery in the museum.", "Correction: make that the lower gallery instead."]
        #expect(HomeReplyHistory.required("Which gallery did we agree on for the museum?",
                                           users: loose, positions: [0, 2]) == nil)
    }

    @Test func onlyTheFirstAmountChangesWhenLaterTurnsApplyAndConstrainIt() throws {
        for value in ["38", "67"] {
            let english = ["The spending cap is \(value) euros.", "That limit applies to our bakery.",
                           "Keep it, but require a receipt.", "Tabulate the products.", "Review the ingredients.", "Sort the recipes."]
            let chinese = ["花费上限是 \(value) 元。", "给烘焙坊用刚才那个标准。", "继续沿用，但需要收据。",
                           "整理商品清单。", "检查配料表。", "排列菜谱。"]
            for (users, questions) in [
                (english, ["After applying my restrictions, what amount did I ultimately allow for the bakery?",
                           "For the bakery, remind me of the amount I gave before the receipt requirement."]),
                (chinese, ["我之前给烘焙坊定的金额是多少？只说数字。", "算上后来补充的条件，我之前说的金额在烘焙坊是多少？"])
            ] {
                for question in questions {
                    let kept = try packedUsers(question, users: users, bulky: [0, 3, 4, 5])
                    #expect(kept == Array(users.prefix(3)))
                    #expect(kept.first?.contains(value) == true)
                    #expect(HomeReplyHistory.required(question, users: Array(users[1...2]), positions: [1, 2]) == nil)
                }
            }
        }
    }

    @Test func decisionSurvivesAdoptionThenWithdrawalOfAnUnrelatedCondition() throws {
        for (en, zh) in [("approved", "同意"), ("declined", "拒绝")] {
            let records = ["I \(en) the request.", "That decision concerns the orchid exhibit.",
                           "For the orchid exhibit, add an evening condition.", "Print a roster.",
                           "Withdraw the evening condition for the orchid exhibit. Keep the decision.", "Summarize the timetable."]
            let chinese = ["我\(zh)了申请。", "刚才这个决定针对兰花展。", "兰花展新增晚间条件。", "列出轮值表。",
                           "撤回兰花展的晚间条件，决定不变。", "整理时刻表。"]
            for (users, question) in [
                (records, "What was my original decision about the orchid exhibit after that condition was withdrawn?"),
                (chinese, "晚间条件撤销后，我之前对兰花展的决定是什么？")
            ] {
                let kept = try packedUsers(question, users: users, bulky: [0, 2, 3, 5])
                #expect(kept == [users[0], users[1], users[2], users[4]])
            }
        }
    }

    @Test func wholeAuthoredMaterialOutranksEvenARecentTableWithMoreQuestionWords() throws {
        let table = String(repeating: "Unrelated amounts after taxes, revised request, receipt, sample cost 999.\n", count: 90)
        for price in ["23", "41"] {
            let records = ["The budget for Marigold is \(price) dollars.", table,
                           "Change the due date for Marigold to Friday. Keep the budget.", table]
            let question = "What amount did I give for Marigold after the revised receipt request? Return only the exact cost."
            let kept = try packedUsers(question, users: records, bulky: [0, 1, 3])
            #expect(kept == [records[0], records[2]])
        }
    }

    @Test func anAmendmentDoesNotReplaceItsOnlyMatchingSourceTable() throws {
        let rows = String(repeating: "quantity 2, type H, stock 60\n", count: 130)
        for limit in ["35", "49"] {
            let records = ["Juniper capacity \(limit)\n" + rows, "Warehouse receipt\n" + rows,
                           "Juniper: change the opening day to Monday.", "Delivery figures\n" + rows]
            let ask = "What number did I give for Juniper after adjusting the schedule?"
            #expect(HomeReplyHistory.required(ask, users: records) == [0, 2])
            let kept = try packedUsers(ask, users: records, bulky: [0, 1, 3])
            #expect(kept == [records[0], records[2]])
        }
    }

    @Test func unresolvedPointersAndPlainQuestionsCannotSupplyUserDecisions() {
        let question = "What amount did I give for the riverside studio after the change?"
        #expect(HomeReplyHistory.required(question, users: ["How much would be reasonable?",
            "Use that figure for the riverside studio."]) == nil)
        #expect(HomeReplyHistory.required(question, users: ["Our ceiling was 71 euros.",
            "Use that figure for the riverside studio."], positions: [1, 3]) == nil)
        #expect(HomeReplyHistory.required("我之前给河畔画室定的金额是多少？", users: ["按之前那个数给河畔画室。"],
                                          positions: [3]) == nil)
        #expect(HomeReplyHistory.required("What is five times nine?", users: ["The cap was 93.",
            "Withdraw that figure."], positions: [0, 2]) == [])
    }

    @Test func sixTurnSwapsKeepTheOriginalAndTheFieldEvenWhenOnlyOneNamesTheObject() throws {
        // Only one user turn varies. The same adjacent, complete pair must
        // reach the model in both arms, including its distinguishing value.
        for value in ["RN-37", "YG-82"] {
            let english = ["The new label reads \(value).", "Use that label for the violet suitcase.",
                           "Sort the entries.", "Explain fractions.", "List some examples.", "Summarize the list."]
            let chinese = ["我在说白瓷茶壶。", "编号是 \(value)。", "整理下面的清单。", "合并重复项。", "列出例子。", "总结清单。"]
            for (question, users) in [("What label did I give the violet suitcase?", english),
                                      ("我之前说的白瓷茶壶编号是多少？", chinese)] {
                let needed = try #require(HomeReplyHistory.required(question, users: users))
                #expect(needed == [0, 1])
                let kept = try packedUsers(question, users: users, bulky: [2, 3, 4, 5])
                #expect(kept == Array(users.prefix(2)))
                #expect(kept.contains { $0.contains(value) })
            }
        }
    }

    @Test func aRepeatedKeyCanCarryAnUpdateOutsideTheHighestScoringTurn() throws {
        for value in ["Fjord", "Pine"] {
            let users = ["The winter cabin is listed under CC-57.", "Review this chart.", "CC-57: name = \(value).",
                         "List some recipes.", "Show the ingredients.", "Compare the dishes."]
            let question = "What name did I give the winter cabin?"
            let kept = try packedUsers(question, users: users, bulky: [1, 3, 4, 5])
            #expect(kept == [users[0], users[2]])
            #expect(HomeReplyHistory.required(question, users: users) == [0, 2])
        }
    }

    @Test func anUnverifiedQualifierOrDetachedAntecedentCannotBorrowASimilarValue() {
        let ask = "What label did I give the violet suitcase?"
        #expect(HomeReplyHistory.required(ask, users: ["The silver suitcase label is AB-10."], positions: [4]) == nil)
        #expect(HomeReplyHistory.required(ask, users: ["Use that label for the violet suitcase."], positions: [4]) == nil)
        #expect(HomeReplyHistory.required(ask, users: ["What label looks best?", "Use that label for the violet suitcase."]) == nil)
        #expect(HomeReplyHistory.required("我之前说的白瓷茶壶编号是多少？",
                                          users: ["玻璃茶壶编号是 AW-71。"]) == nil)
        #expect(HomeReplyHistory.required("我之前说的白瓷茶壶编号是多少？",
                                          users: ["编号是 AW-71。", "白瓷茶壶沿用这个编号。"], positions: [0, 3]) == nil)
    }

    @Test func onlyLinkedMentionsCanJointlyQualifyASingleObject() {
        let ask = "What label did I give the violet suitcase?"
        let linked = ["The violet one has label CP-40.", "That one is my suitcase."]
        #expect(HomeReplyHistory.required(ask, users: linked) == [0, 1])
        #expect(HomeReplyHistory.required(ask, users: ["A violet handbag has label L-7.", "The red suitcase is E-9."]) == nil)
        #expect(HomeReplyHistory.required(ask, users: ["This is my violet suitcase. Its label is KB-61."]) == [0])
        #expect(HomeReplyHistory.required("我之前说的白瓷茶壶编号是多少？",
                                          users: ["白瓷款编号是 AW-71。", "刚才那个是茶壶。"]) == [0, 1])
    }

    @Test func overflowKeepsCompactAuthoredContextAlongsideNamedEvidence() throws {
        let users = ["The passphrase will be wintergreen.", "Make a chart.", "My snowmobile label is LT-73.",
                     "Check the totals.", "Render a table.", "Count the rows."]
        let kept = try packedUsers("What label did I give my snowmobile?", users: users, bulky: [1, 3, 4, 5])
        #expect(kept == [users[0], users[2]])
    }

    @Test func packingDoesNotRebindAnUnrelatedCorrectionToTheNamedObject() throws {
        let users = ["The trailer label is SR-72.", "Here is the freight manifest.", "Its label is BF-38.",
                     "Show all rows.", "Review the sizes.", "Sort the list."]
        let kept = try packedUsers("What label did I give the trailer?", users: users, bulky: [1, 3, 4, 5])
        #expect(kept == [users[0]])
    }

    private func packedUsers(_ question: String, users: [String], bulky: Set<Int>) throws -> [String] {
        let needed = try #require(HomeReplyHistory.required(question, users: users))
        let ids = users.map { _ in UUID() }
        let noise = String(repeating: "Unrelated list entry.\n", count: 900)
        let messages = users.indices.flatMap { index in
            [ModelMessage(role: .user, text: users[index], localOnly: true, sourceMessageID: ids[index]),
             ModelMessage(role: .assistant, text: bulky.contains(index) ? noise : "Noted.", localOnly: true)]
        }
        var context = ModelContext(applicationInstructions: "Test", history: messages,
                                   currentMessage: .init(role: .user, text: question, localOnly: true))
            .prioritizing(citations: [], messages: Set(needed.map { ids[$0] }))
        while try context.inputBytes() > 65_536 {
            context = try HomeReplyHistory.reducing(context, requiredPairs: needed.count)
        }
        #expect(context.history.count.isMultiple(of: 2))
        return context.history.filter { $0.role == .user }.map(\.text)
    }

    @Test func implicitEditsCannotCrossOmittedUserTurns() {
        let question = "What label did I give my helmet?"
        let records = ["My helmet label was AS-17.", "Actually, use PT-8 instead."]
        #expect(HomeReplyHistory.required(question, users: records, positions: [0, 1]) == [0, 1])
        #expect(HomeReplyHistory.required(question, users: records, positions: [0, 2]) == nil)
        #expect(HomeReplyHistory.required("What about it?", users: records, positions: [0, 2]) == nil)
        #expect(HomeReplyHistory.required("What about it?", users: records, positions: [0, 1]) == [0, 1])
        let explicit = [records[0], "Correction: the helmet label is PT-8."]
        #expect(HomeReplyHistory.required(question, users: explicit, positions: [0, 2]) == [0, 1])
        let linked = [records[0], "Replace AS-17 with PT-8."]
        #expect(HomeReplyHistory.required(question, users: linked, positions: [0, 2]) == [0, 1])
        let chinese = ["羽毛球拍编号为 GD-7。", "更正，改成 JT-3。"]
        #expect(HomeReplyHistory.required("我之前说的球拍编号是多少？", users: chinese, positions: [2, 4]) == nil)
    }

    @Test func referencesNeedAPremiseAndCanLinkAWithdrawalAcrossTopics() {
        let records = ["Use QN-42 for the hanging lamp.", "Put the next invoice in a table.",
                       "Correction: QN-42 is no longer valid. Leave this blank."]
        #expect(HomeReplyHistory.required("Which code did I give the hanging lamp?", users: records) == [0, 2])
        #expect(HomeReplyHistory.required("What did I just say?", users: records) == [2])
        #expect(HomeReplyHistory.required("What was my parcel ID?", users: []) == nil)
        #expect(HomeReplyHistory.required("What was the date of the first moon landing?", users: []) == [])
        #expect(HomeReplyHistory.required("What is the serial number of my violin case?",
                                         users: ["The serial number of the bow is RC-4."], positions: [3]) == nil)
        #expect(HomeReplyHistory.required("What did I just say?", users: ["Use the spare one instead."],
                                         positions: [5]) == [0])
        #expect(HomeReplyHistory.required("Which code did I give the lamp?", users: ["What is the lamp code?"]) == nil)
        #expect(HomeReplyHistory.required("我的滑板编号是什么？", users: ["滑板编号是多少？"]) == nil)
        #expect(HomeReplyHistory.required("What did I do wrong here? 2+2=5", users: []) == [])
        #expect(HomeReplyHistory.required("换个话题，今天适合散步吗？", users: records, incomplete: true) == [])
    }

    @Test func sparseHistoryNeverRevivesAnOmittedTurnAtRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let workspace = try #require(await store.snapshot().workspaceID)
        let thread = UUID()
        let owner = f.owner
        @Sendable func plan(_ question: String, _ state: ServerState) throws -> HomeReplyPlan {
            var request = HomeAgentAction(workspaceID: workspace, action: .ask)
            request.question = question
            request.conversationID = thread
            request.language = "en"
            return try HomeReplyPlan(request, in: state, device: owner, now: .now)
        }
        let turns = ["My flute label is FS-9.", "My camera label is PQ-8.", "The flute label changed to AX-4.",
                     "What label did I give my flute?"]
        for (index, question) in turns.enumerated() {
            try await store.update { state in
                let current = try plan(question, state)
                let indices = index == 3 ? [0, 2] : Array(0..<index)
                let reply = HomeInference.Answer(output: ModelOutput(text: "Noted.", inputTokens: 250, outputTokens: 3),
                    retained: indices.count, omitted: index - indices.count, retainedIndices: indices)
                try current.save("Noted.", in: &state, now: .now, generated: reply)
            }
        }
        let reopened = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let followUp = try plan("What was my flute label?", reopened)
        #expect(followUp.modelHistory.map(\.question) == [turns[0], turns[2], turns[3]])
        #expect(!followUp.missingPrior)
        #expect(reopened.homeAgent?.conversations.first?.generalTail == 2)
        let omitted = try plan("What label did I give my camera?", reopened)
        #expect(omitted.missingPrior && !omitted.supportsGeneration)
        #expect(omitted.answer(interpretation: nil).text.contains("earlier context"))
    }

    @Test func onlyTheTailActuallyGeneratedAndRetainedByTheModelSurvivesRestart() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let snapshot = try await f.service.homeSnapshot(f.owner)
        let thread = UUID()
        let device = f.owner
        let workspace = snapshot.workspaceID
        @Sendable func plan(_ question: String, _ state: ServerState) throws -> HomeReplyPlan {
            var action = HomeAgentAction(workspaceID: workspace, action: .ask)
            action.conversationID = thread
            action.question = question
            action.language = "en"
            return try HomeReplyPlan(action, in: state, device: device, now: .now)
        }
        // Seed genuine host turns with a controlled local generation result.
        // The host must persist no unbounded copies of prompts or responses.
        for index in 0..<6 {
            try await store.update { state in
                let request = try plan("Section \(index) of the inventory. " + String(repeating: "abc ", count: 930), state)
                #expect(request.modelHistory.count == index)
                let answer = "Noted section \(index)."
                let reply = HomeInference.Answer(output: ModelOutput(text: answer, inputTokens: 128, outputTokens: 6),
                                                 retained: index, omitted: 0)
                try request.save(answer, in: &state, now: .now, generated: reply)
            }
        }
        let loaded = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let all = try plan("Which section was the first?", loaded)
        #expect(all.modelHistory.count == 6 && !all.missingPrior)
        let changeTopic = try plan("New topic: What is 17 plus 25?", loaded)
        #expect(changeTopic.supportsGeneration && changeTopic.modelHistory.isEmpty)
        let current = try plan("What is 17 plus 25?", loaded)
        let reduced = HomeInference.Answer(output: ModelOutput(text: "42", inputTokens: 700, outputTokens: 2),
                                           retained: 1, omitted: 5)
        try await store.commitHomeReply(current, text: "42", isDraft: false, generated: reduced, now: .now)
        let after = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let next = try plan("Add ten to your previous answer.", after)
        #expect(next.modelHistory.map(\.answer) == ["Noted section 5.", "42"])
        #expect(next.conversation.turns.count == 7 && next.conversation.turns.last?.omittedHistory == true)
        let earliest = try plan("What was my first question?", after)
        #expect(earliest.missingPrior && !earliest.supportsGeneration)
        #expect(earliest.answer(interpretation: nil).text.contains("earlier context"))
        try await store.commitHomeReply(next, text: "Local model unavailable.", isDraft: false, generated: nil, now: .now)
        let restored = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        let missing = try plan("Repeat your previous answer.", restored)
        #expect(missing.missingPrior && !missing.supportsGeneration && missing.modelHistory.isEmpty)
        let independent = try plan("New question: What is eight times seven?", restored)
        #expect(!independent.missingPrior && independent.modelHistory.isEmpty && independent.supportsGeneration)
        #expect(restored.runs.isEmpty && restored.context.calls.isEmpty)
    }
}
