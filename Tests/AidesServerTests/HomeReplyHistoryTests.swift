import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct HomeReplyHistoryTests {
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
