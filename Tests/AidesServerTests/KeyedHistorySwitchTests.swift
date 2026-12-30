import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct KeyedHistorySwitchTests {
    @Test(arguments: [
        "New task. Is ‘Pier QT68 beacon LS72’ a complete sentence?",
        "新任务。请校对这句「Pier QT68 beacon LS72」。",
        "New task. Theatre QT68 beacon LS72.",
        "New task. Pier QT68 now uses LS72.",
        "新任务。Pier 的 QT68 改为 LS72。"
    ])
    func theSameIdentifierCannotPromoteOrEraseAStatement(_ other: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture: f)
        let old = try await chat.reply("Pier QT68 beacon WB13.", answer: "OK.")
        let second = try await chat.reply(other, answer: "Noted.")
        let claim = try await chat.submit("Return to the pier. What is the QT68 beacon?", peer:true)
        let view = try await chat.verifyWindow(claim)
        #expect(view.recent.map(\.id) == [old.claim.origin,old.claim.run.id,second.claim.origin,second.claim.run.id])
        #expect(view.recent[2].text == other)
    }

    @Test(arguments: [false,true])
    func explicitSearchAcrossLanguagesKeepsTheOriginalSources(_ chinese: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let chat = ContinuityConversation(fixture:f)
        let first = chinese ? "任务 SS72 的场地是北座，门牌 DY66。" : "Order VL-54 label BV42."
        let edit = chinese ? "Move SS72 to the south building, door AP28." : "生产单 VL-54 的首件改为 TN82。"
        let query = chinese ? "SS72 当前场地的门牌呢？" : "What is the current label for VL-54?"
        let key = chinese ? "SS72" : "VL-54"
        let start = try await chat.reply(first, answer: "OK.")
        let changed = try await chat.reply(edit, peer:true, answer:"Noted.")
        for i in 0..<5 { try await chat.reply("Progress \(i)", answer: String(repeating: "data ", count: 1250)) }
        let request = try await chat.submit(query)
        let history = try await chat.verifyWindow(request)
        #expect(history.search(query).isEmpty)
        #expect(history.search(key).map(\.id) == [changed.claim.origin, start.claim.origin])
        #expect(history.search(key).map(\.text) == [edit, first])
        var withdrawn = await chat.service.store.snapshot()
        try withdrawn.editMemory(.init(withdrawn.memorySettings.revision, .exclude(changed.claim.origin,true)), device:f.owner)
        let thread = try #require(withdrawn.app.chats.first { $0.id == f.chat.id })
        let idx = try #require(thread.messages.firstIndex { $0.id == request.origin })
        let rebuilt = ChatHistory(withdrawn, chat: thread, before: idx, work:request.run, local:true)
        #expect(rebuilt.search(key).map(\.id) == [start.claim.origin])
        #expect(rebuilt.search(changed.claim.origin.uuidString).isEmpty)
    }
}
