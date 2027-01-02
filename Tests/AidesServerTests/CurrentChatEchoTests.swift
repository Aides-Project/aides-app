import AidesCore
@testable import AidesServer
import Foundation
import Testing

/// Equal text does not give a second message the identity of its source.
struct CurrentChatEchoTests {
    @Test func repeatedValuesAreIndependentSavedMessages() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let conversation = ContinuityConversation(fixture: fixture)
        let a = try await conversation.reply("The bicycle tag is JM620.", answer: "Noted.")
        let b = try await conversation.reply("The boat tag is XR735.", answer: "Understood.")
        let copied = try await conversation.reply("请列出两个标签。", answer: "Bicycle JM620. Boat XR735.")
        let repeated = try await conversation.reply("Repeat the bicycle tag.", peer: true, answer: "Use JM620.")
        let other = try await conversation.reply("The desk code is JM620.", answer: "Desk code JM620.")
        let snapshot = await fixture.service.store.snapshot()
        let answers = [a, b, copied, repeated, other].map(\.claim.run.id)
        for device in [fixture.owner, fixture.peer] {
            let chat = try #require(snapshot.app.chats.first { $0.id == fixture.chat.id })
            let turns = snapshot.savedChatTurns(in: chat, device: device, through: snapshot.app.revision)
            #expect(turns.map(\.reply.id) == answers)
            var reduced = snapshot
            let index = try #require(reduced.app.chats.firstIndex { $0.id == fixture.chat.id })
            reduced.app.chats[index].messages.removeFirst(2)
            let saved = try reduced.currentChatDocument(chatID: chat.id, device: device)
            #expect(saved.entries.map(\.text) == Array(chat.messages.dropFirst(2)).map(\.text))
        }
    }
}
