import AidesCore
import AidesExecution
import Foundation
import Synchronization
import Testing
@testable import AidesServer

struct HomeReplyHistoryTests {
    @Test func aClockFormatAfterTheQuestionIsNotAnIdentifierButARequestedDurationStillIs() {
        let users = ["The linen workshop meets at 16:10."]
        #expect(HomeReplyHistory.required("What time did I give the linen workshop? Reply with the 24-hour time.",
                                          users: users) == [0])
        #expect(HomeReplyHistory.required("What time did I give the 12-hour linen workshop? Use the 24-hour clock.",
                                          users: users) == nil)
        #expect(HomeReplyHistory.required("What time did I give the linen workshop? Check MX-3.",
                                          users: users) == nil)
    }

    @Test func repeatedModelNumbersAndTableProseDoNotJoinDistinctRecords() {
        let rows = String(repeating: "\nZX9 visitors: this is not the approved count. 9 visitors per entry.", count: 48)
        let sheet = String(repeating: "\nZX9 这个摊位的编号不是实际编号，条件未确认。", count: 48)
        for number in ["34", "68"] {
            let en = ["The honey kiosk has \(number) visitors." + rows, "Tea kiosk" + rows, "Cider kiosk" + rows,
                      "Flower kiosk" + rows, "Fruit kiosk" + rows, "For the honey kiosk, make that an indoor count."]
            let zh = ["薄荷摊位的编号是 \(number)。" + sheet, "花卉摊位" + sheet, "果汁摊位" + sheet,
                      "草莓摊位" + sheet, "香料摊位" + sheet, "薄荷摊位：刚才那个编号不变。"]
            #expect(HomeReplyHistory.required("How many visitors did we decide on for the honey kiosk?", users: en) == [0, 5])
            #expect(HomeReplyHistory.required("我之前说的薄荷摊位的编号是多少？", users: zh) == [0, 5])
        }
    }

    @Test func renamingConnectsTheOldDescriptionToLaterShortNameAndConditionalAcceptance() {
        let sheet = String(repeating: "Model Q2, shipment summary, previous figures not verified.\n", count: 50)
        for value in ["RN-31", "MD-94"] {
            let en = ["The copper paddle label was AT-55.", sheet, "Rename the copper paddle to Ripple.", sheet,
                      "Ripple now has label \(value).", "Keep it only if the water is calm."]
            let zh = ["黄铜船桨的编号是 AT-55。", sheet, "把黄铜船桨改名为波光。", sheet,
                      "波光的编号更正为 \(value)。", "只在无风时沿用它，其他条件不变。"]
            for (users, ask) in [(en, "What label did I give the copper paddle?"), (zh, "我之前说的黄铜船桨的编号是多少？")] {
                let kept = HomeReplyHistory.required(ask, users: users)
                #expect(kept == [0, 2, 4, 5])
                #expect(kept?.contains { users[$0].contains(value) } == true)
            }
        }
    }

    @Test func aSharedFieldAndObjectClassCannotOverrideAnAppearanceQualifier() {
        let cases = ["My bronze helmet label is TR-6.", "My silver helmet label is ZB-8."]
        #expect(HomeReplyHistory.required("What was my bronze helmet label?", users: cases) == [0])
        for value in ["84", "52"] {
            let users = ["银灰旅行箱的编号是 \(value)。", "深蓝旅行箱的编号是 24。", "粉色旅行箱的编号是 36。",
                         "深蓝旅行箱的编号改为 21。", "银灰旅行箱的编号保持不变。", "粉色旅行箱的编号改为 37。"]
            #expect(HomeReplyHistory.required("我之前说的银灰旅行箱的编号是多少？", users: users) == [0, 4])
        }
    }

    @Test func implicitRenamesRequireTheOriginalAdjacentUserTurn() {
        let query = "What label did I give Lumen?"
        let change = "Rename it to Lumen."
        #expect(HomeReplyHistory.required(query, users: [change]) == nil)
        #expect(HomeReplyHistory.required(query, users: ["The bench label is JK-31.", change], positions: [0, 2]) == nil)
        #expect(HomeReplyHistory.required(query, users: ["The bench label is JK-31.", change]) == [0, 1])
        #expect(HomeReplyHistory.required("我之前说的碧梧编号是多少？", users: ["把它改名为碧梧。"]) == nil)
    }

    @Test func anIsolatedFollowUpDoesNotTurnIntoAComparisonOfTheEntireArchive() {
        let records = ["One", "Two", "Three", "Four", "Five", "The train leaves at noon."]
        #expect(HomeReplyHistory.required("Can we calculate 9 times 11?", users: records) == [])
        #expect(HomeReplyHistory.required("What about it?", users: records) == [5])
        #expect(HomeReplyHistory.required("Compare those earlier results.", users: records) == Set(records.indices))
    }

    #if DEBUG
    @Test func attributionUsesOnlyOriginalPositionsAndDeduplicatesReasons() throws {
        let events = Mutex<[HomeReplyHistory.Attribution]>([])
        let users = ["The copper stand has label BR-41.", "Rename the copper stand to Fern.", "Fern now uses AX-83."]
        let selected = HomeReplyHistory.$attribution.withValue({ event in
            events.withLock { $0.append(event) }
        }) {
            HomeReplyHistory.required("Which label did I give the copper stand?", users: users, positions: [2, 5, 7])
        }
        #expect(selected == [0, 1, 2])
        let observed = events.withLock { $0 }
        #expect(Set(observed).count == observed.count)
        #expect(observed.contains { $0.position == 7 && $0.source == .rename && $0.relatedPosition == 5 })
        #expect(observed.contains { $0.position == 2 && $0.source == .object })
        let payload = String(decoding: try JSONEncoder().encode(observed), as: UTF8.self)
        #expect(!payload.contains("BR-41") && !payload.contains("Fern") && !payload.contains("copper"))
    }
    #endif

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


extension HomeReplyHistoryTests {
    @Test func aSuccessfulIndependentAnswerOwnsItsReferencesUntilAnExplicitReturn() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        for name in ["Brush", "Palette", "Easel"] {
            let chat = UUID()
            _ = try await f.service.createChat(.init(title: name, role: .task, projectID: nil, areaID: nil, id: chat),
                                           deviceID: f.owner)
            let input = NewMessage(text: "Synthetic", modelID: f.model.id, approveCloud: false,
                                   cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
                                   toolkitResourceID: nil, toolkitMailAccountID: nil)
            _ = try await f.service.message(in: chat, input: input, deviceID: f.owner)
        }
        let workspace = try await f.service.homeSnapshot(f.owner).workspaceID
        let owner = f.owner
        let id = UUID()
        @Sendable func plan(_ text: String, _ state: ServerState) throws -> HomeReplyPlan {
            var action = HomeAgentAction(workspaceID: workspace, action: .ask)
            action.conversationID = id
            action.question = text
            action.language = "en"
            return try HomeReplyPlan(action, in: state, device: owner, now: .now)
        }
        try await f.service.store.update { state in
            let initial = try plan("List the queued tasks", state)
            #expect(initial.tasks.count == 3)
            try initial.save(initial.answer(interpretation: nil).text, in: &state, now: .now)
            let request = try plan("Suggest two names for a park.", state)
            #expect(request.supportsGeneration && request.tasks.isEmpty)
            let answer = "1. Lake View\n2. Oak Green"
            let output = HomeInference.Answer(output: ModelOutput(text: answer, inputTokens: 21, outputTokens: 8), retained: 0, omitted: 0)
            try request.save(answer, in: &state, now: .now, generated: output)
        }
        let state = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        for phrase in ["The second one", "第二个", "Second item", "第2条", "How many in total?", "一共多少项？"] {
            let next = try plan(phrase, state)
            #expect(next.tasks.isEmpty && next.items.isEmpty && next.page.totalMatches == nil, "\(phrase)")
        }
        let ordinaryCount = try plan("How many in total?", state)
        #expect(ordinaryCount.modelHistory.map(\.answer) == ["1. Lake View\n2. Oak Green"])
        let back = try plan("Back to the earlier task list, how many in total?", state)
        #expect(back.page.totalMatches == 3)
        let definition = try plan("What does “archive” mean?", state)
        #expect(definition.supportsGeneration && definition.modelHistory.isEmpty)
        let answer = "It means to store something for later."
        let reply = HomeInference.Answer(output: ModelOutput(text: answer, inputTokens: 17, outputTokens: 9), retained: 0, omitted: 0)
        try await f.service.store.update { current in
            let currentPlan = try plan("What does “archive” mean?", current)
            try currentPlan.save(answer, in: &current, now: .now, generated: reply)
        }
        let reopened = try #require(try StateStore<ServerState>.readExisting(directory: f.service.host.directory))
        for line in ["Back to the earlier task list, how many in total?", "回到刚才清单，一共几项？"] {
            let returned = try plan(line, reopened)
            #expect(returned.page.totalMatches == 3 && returned.modelHistory.isEmpty, "\(line)")
        }
        let bare = try plan("How many in total?", reopened)
        #expect(bare.tasks.isEmpty && bare.page.totalMatches == nil)
        let repeatAnswer = try plan("Repeat your last response verbatim.", reopened)
        #expect(repeatAnswer.supportsGeneration && repeatAnswer.modelHistory.map(\.answer) == [answer])
    }

    @Test func historyPlanningCostsAcrossOneAssistantTurn() async throws {
        guard ProcessInfo.processInfo.environment["AIDES_HOME_TIME_SELECTION"] == "1" else { return }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var state = await f.service.store.snapshot()
        let workspace = try await f.service.homeSnapshot(f.owner).workspaceID
        let owner = f.owner, id = UUID()
        func plan(_ text: String) throws -> HomeReplyPlan {
            var action = HomeAgentAction(workspaceID: workspace, action: .ask)
            action.conversationID = id
            action.question = text
            action.language = "en"
            return try HomeReplyPlan(action, in: state, device: owner, now: .now)
        }
        for index in 0..<6 {
            let line = "Section \(index) of the inventory. " + String(repeating: "paper ", count: 320)
            let turn = try plan(line)
            let reply = HomeInference.Answer(output: ModelOutput(text: "Noted", inputTokens: 585, outputTokens: 2),
                                             retained: index, omitted: 0)
            try turn.save("Noted", in: &state, now: .now, generated: reply)
        }
        var samples: [Double] = []
        var counts = 0
        for index in 0..<22 {
            let turn = try plan("Which section was the first?")
            let start = DispatchTime.now().uptimeNanoseconds
            let allowed = turn.supportsGeneration
            let history = turn.modelHistory
            let positions = turn.modelHistoryIndices
            let result = turn.answer(interpretation: "The first was section zero.")
            let retained = turn.modelHistoryIndices
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            if index >= 2 { samples.append(ms) }
            if allowed && history.count == 6 && positions == retained && !result.text.isEmpty { counts += 1 }
        }
        samples.sort()
        print("HomeHostHistory debug host only warmup=2 n=20 p50ms=\(samples[9]) p95ms=\(samples[18])")
        #expect(counts == 22)
    }
}


extension HomeReplyHistoryTests {
    /// A direct timing comparison of the pre-b3f5210c0 host projection
    /// with the current plan on the same authorized inputs. No optimizer,
    /// tokenizer, model, network, durable write, rendering or system alerts.
    @Test func measurePrivateSelectionByHistoryDepth() async throws {
        guard ProcessInfo.processInfo.environment["AIDES_HOME_TIME_TREND"] == "1" else { return }
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = await f.service.store.snapshot()
        let workspace = try await f.service.homeSnapshot(f.owner).workspaceID
        let owner = f.owner
        func timed<T>(_ f: () throws -> T) rethrows -> (T, Double) {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try f()
            return (result, Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
        }
        func previousIndices(_ turn: HomeReplyPlan) -> [Int] {
            guard turn.page.focus == .general, !turn.standaloneExplanation, turn.writing == .none,
                  !HomeReplyHistory.freshTopic(turn.question) else { return [] }
            var result: [Int] = []
            for index in turn.generalIndices.reversed() {
                let item = turn.conversation.turns[index]
                guard item.tasks == nil, item.itemVersions == nil,
                      HomeWriting(question: HomeListIntent(item.question).subject.body) == .none,
                      HomeOverviewQuery(item.question).focus == .general else { break }
                result.insert(index, at: 0)
            }
            return result
        }
        for (kind, body) in [("short", "blue"), ("plain", String(repeating: "paper ", count: 320)),
                             ("symbols", String(repeating: "#%+~", count: 480)),
                             ("mixed", String(repeating: "雪a", count: 480))] {
            var state = original
            let id = UUID()
            func plan(_ text: String) throws -> HomeReplyPlan {
                var action = HomeAgentAction(workspaceID: workspace, action: .ask)
                action.conversationID = id
                action.question = text
                action.language = "en"
                return try HomeReplyPlan(action, in: state, device: owner, now: .now)
            }
            for depth in 0...6 {
                if depth > 0 {
                    let seed = try plan("Section \(depth) of the inventory. " + body)
                    let answer = HomeInference.Answer(output: ModelOutput(text: "Noted", inputTokens: 1, outputTokens: 1),
                                                      retained: depth - 1, omitted: 0)
                    try seed.save("Noted", in: &state, now: .now, generated: answer)
                }
                guard [0, 1, 3, 6].contains(depth) else { continue }
                var samples: [[Double]] = []
                for iteration in 0...3 {
                    let (request, build) = try timed { try plan("Which section was the first?") }
                    let (prior, oldIndex) = timed { previousIndices(request) }
                    let (selection, newIndex) = timed { request.modelHistoryIndices }
                    #expect(prior == selection && prior.count == depth)
                    let (_, oldRead) = timed {
                        HomeReplyHistory.assess(request.question, users: prior.map { request.conversation.turns[$0].question },
                                                positions: prior, incomplete: false)
                    }
                    let (_, cold) = timed { request.supportsGeneration }
                    let (_, hot) = timed { request.supportsGeneration }
                    let (_, gather) = timed { (request.modelHistory, request.modelHistoryIndices) }
                    let (_, check) = try timed { try request.check(state, now: .now) }
                    let (result, render) = timed { request.answer(interpretation: "Noted") }
                    var transient = state
                    let (_, commit) = try timed {
                        try request.save(result.text, in: &transient, now: .now,
                                         generated: .init(output: ModelOutput(text: result.text, inputTokens: 1, outputTokens: 1),
                                                          retained: depth, omitted: 0))
                    }
                    let (_, overhead) = timed { () }
                    // Timings here sum measured host stages only. Never
                    // extrapolate the cost of the old repeated lookups.
                    let total = build + cold + gather + hot + check + render + commit
                    if iteration > 0 { samples.append([oldIndex, newIndex, oldRead, cold, hot, build, gather, check, render, commit, total, overhead]) }
                }
                let columns = samples[0].indices.map { index in
                    String(format: "%.5f", samples.map { $0[index] }.sorted()[1])
                }.joined(separator: ",")
                print("HomePlanTrend kind=\(kind) bodyBytes=\(body.utf8.count) turns=\(depth) warmup=1 n=3 medianMS=\(columns)")
            }
        }
    }
}


extension HomeReplyHistoryTests {
    @Test func aUsedHistoryDecisionCannotAuthorizeALateCommit() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let workspace = try await f.service.homeSnapshot(f.owner).workspaceID
        let thread = UUID()
        var action = HomeAgentAction(workspaceID: workspace, action: .ask)
        action.conversationID = thread
        action.language = "en"
        action.question = "What does “glossary” mean?"
        var saved = await f.service.store.snapshot()
        let first = try HomeReplyPlan(action, in: saved, device: f.owner, now: .now)
        let definition = "A list of terms."
        let reply = HomeInference.Answer(output: ModelOutput(text: definition, inputTokens: 26, outputTokens: 5), retained: 0, omitted: 0)
        try first.save(definition, in: &saved, now: .now, generated: reply)
        action.question = "Repeat your last response verbatim."
        let active = try HomeReplyPlan(action, in: saved, device: f.owner, now: .now)
        try #require(active.supportsGeneration && active.modelHistory.count == 1)
        let inspection = try #require(active.inspection)
        #expect(inspection.result.required != nil && inspection.positions == [0])
        let output = HomeInference.Answer(output: reply.output, retained: 1, omitted: 0)
        for change in 0..<5 {
            var invalid = saved
            switch change {
            case 0: invalid.app.devices.removeAll { $0.id == f.owner }
            case 1: invalid.homeAgent?.settings.enabled = false
            case 2: invalid.homeAgent?.conversations[0].value.archived = true
            case 3: invalid.homeAgent?.conversations[0].value.turns[0] = .init(question: "Another question", answer: "Different")
            default: invalid.homeAgent?.conversations.removeAll()
            }
            let before = invalid.homeAgent?.conversations.first?.value
            #expect(throws: (any Error).self) { try active.save(definition, in: &invalid, now: .now, generated: output) }
            #expect(invalid.homeAgent?.conversations.first?.value == before)
        }
        #expect(throws: (any Error).self) { try HomeReplyPlan(action, in: saved, device: f.peer, now: .now) }
        action.question = "New topic. What is an index?"
        let fresh = try HomeReplyPlan(action, in: saved, device: f.owner, now: .now)
        #expect(fresh.modelHistory.isEmpty)
        saved.revise()
        try active.save(definition, in: &saved, now: .now, generated: output)
        #expect(saved.homeAgent?.conversations.first?.value.turns.count == 2)
    }
}
