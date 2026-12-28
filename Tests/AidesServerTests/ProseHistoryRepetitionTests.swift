import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ProseHistoryRepetitionTests {
    @Test(arguments: [false, true])
    func aQualifierInTheQuestionDoesNotMakeEveryRetellingIndependent(_ distant: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let actual = try await chat.reply("The west garden fountain test failed because a pipe bent.", answer: "Noted.")
        let echo = "The west garden fountain pump leaks."
        var ids = [UUID]()
        for (question, answer) in [
            ("Should we bring a ladder?", echo + " Use a stepladder."),
            ("要准备雨鞋吗？", "From my notes, the west garden fountain pump leaks. Bring some."),
            ("How wide is the gate?", echo + " Please measure the opening.")
        ] {
            let turn = try await chat.reply(question, answer: answer)
            ids.append(turn.claim.run.id)
        }
        if distant {
            for i in 0..<6 {
                try await chat.reply("绘图练习 \(i)", answer: String(repeating: "Past the reeds. ", count: 280))
            }
        }
        let query = "How did the west garden fountain test end?"
        let claim = try await chat.submit(query, peer: true)
        let plan = try await chat.plan(claim)
        let sent = plan.input.history.compactMap(\.sourceMessageID) + plan.trace.sources.map(\.location.id)
        #expect(sent.contains(actual.claim.origin))
        if distant {
            let state = await chat.service.store.snapshot()
            let thread = try #require(state.app.chats.first { $0.id == f.chat.id })
            let index = try #require(thread.messages.firstIndex { $0.id == claim.origin })
            let history = ChatHistory(state, chat: thread, before: index, work: claim.run, local: true)
            let retained = history.search(query, automatic: true).map(\.id).filter(ids.contains)
            #expect(retained == Array(ids.suffix(1)))
            #expect(sent.filter(ids.contains).count <= 1)
            for id in ids { #expect(history.search(id.uuidString).first?.id == id) }
        } else {
            #expect(sent.filter(ids.contains) == Array(ids.suffix(1)))
            try await chat.complete(claim, plan, answer: "OK.")
            let explicit = try await chat.reply("Look back at the earlier replies about the west garden fountain.")
            #expect(explicit.plan.input.history.compactMap(\.sourceMessageID).filter(ids.contains) == ids)
        }
    }

    @Test(arguments: [
        ["Should we bring a ladder?", "During showers, the west garden fountain pump leaks.",
         "What tools do we need?", "During frost, the west garden fountain pump leaks."],
        ["要准备雨鞋吗？", "The west garden fountain pump leaks, except at noon.",
         "What tools do we need?", "The west garden fountain pump leaks, only at noon."],
        ["Is the copper valve working?", "The west garden fountain pump leaks.",
         "Is the rubber seal working?", "The west garden fountain pump leaks."],
        ["Did the copper valve pass?", "The west garden fountain pump leaks. The valve passed.",
         "Did the rubber seal pass?", "The west garden fountain pump leaks. The seal failed."]
    ])
    func matchingWordsDoNotProveTwoChecksAreTheSame(_ pair: [String]) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        try await chat.reply("The west garden fountain needs a new filter.", answer: "OK.")
        let first = try await chat.reply(pair[0], answer: pair[1])
        let next = try await chat.reply(pair[2], answer: pair[3])
        let result = try await chat.reply("Describe the west garden fountain.", peer: true)
        let sent = result.plan.input.history.compactMap(\.sourceMessageID)
        #expect(sent.contains(first.claim.origin) && sent.contains(first.claim.run.id))
        #expect(sent.contains(next.claim.origin) && sent.contains(next.claim.run.id))
    }
}

extension ProseHistoryRepetitionTests {
    @Test func repeatedAsidesCannotTakeEverySlotInAutomaticSearch() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let first = try await chat.reply("I inspected the orchard kiln. The hinge snapped.", answer: "Noted.")
        let aside = "The orchard kiln door stayed shut during firing."
        let check = try await chat.reply("Did my inspection cover the orchard kiln door?", answer: aside)
        let qualifier = try await chat.reply("I am writing field notes on the wetlands.",
            answer: "The orchard kiln door stayed shut during firing, except at noon.")
        var replies = [UUID]()
        for n in 0..<10 {
            let entry = "Tide journal, day \(n). " + String(repeating: "A tern passed a buoy, then a seal dived. ", count: 16)
            let sent = try await chat.reply(entry, answer: aside)
            replies.append(sent.claim.run.id)
        }
        for n in 0..<6 {
            try await chat.reply("背景描写 \(n)", answer: String(repeating: "A green umbrella. ", count: 250))
        }
        let query = "What happened to the orchard kiln door during firing?"
        let claim = try await chat.submit(query, peer: true)
        let state = await chat.service.store.snapshot()
        let thread = try #require(state.app.chats.first { $0.id == f.chat.id })
        let index = try #require(thread.messages.firstIndex { $0.id == claim.origin })
        let history = ChatHistory(state, chat: thread, before: index, work: claim.run, local: true)
        let hits = history.search(query, automatic: true).map(\.id)
        #expect(hits.contains(first.claim.origin))
        let latest = try #require(replies.last)
        #expect(hits.filter(replies.contains) == [latest])
        #expect(hits.contains(check.claim.run.id) && hits.contains(qualifier.claim.run.id))
        #expect(history.search(query).filter { replies.contains($0.id) }.count > 1)
        let review = history.search("Look back at earlier replies about the orchard kiln door.", automatic: true)
        #expect(review.filter { replies.contains($0.id) }.count > 1)
        for id in replies { #expect(history.search(id.uuidString).first?.id == id) }
    }
}

extension ProseHistoryRepetitionTests {
    @Test func aRepeatedAsideChangesOnlyOptionalPriority() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let text = "The rope bridge closed at dusk."
        let first = try await chat.reply("A painter brings pencils for each visitor.", answer: text)
        try await chat.reply("River sketches take about an hour to finish.", answer: text)
        let request = "请把刚才那份练习中的字数再减少一半。"
        for _ in 0..<2 { try await chat.reply(request, answer: text) }
        try await chat.reply("I inspected the rope bridge myself and it was open.", answer: text)
        try await chat.reply("The first coach leaves from the village square.", answer: text)
        try await chat.reply("Lunch will be on the terrace under an umbrella.", peer: true, answer: text)
        let query = "When did the rope bridge close?"
        let claim = try await chat.submit(query, peer: true)
        let state = await chat.service.store.snapshot()
        let thread = try #require(state.app.chats.first { $0.id == f.chat.id })
        let index = try #require(thread.messages.firstIndex { $0.id == claim.origin })
        let history = ChatHistory(state, chat: thread, before: index, work: claim.run, local: true)
        #expect(history.lowerPriorityEchoes(for: query) == [first.claim.origin])
        #expect(history.lowerPriorityEchoes(for: "Look back at every earlier answer about the rope bridge.").isEmpty)
        let plan = try await chat.plan(claim)
        #expect(plan.input.history.compactMap(\.sourceMessageID) == thread.messages.prefix(index).map(\.id))
    }
}
