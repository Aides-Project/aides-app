import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RunInputTests {
    @Test func inputIsResolvedAtTheOriginalBoundary() throws {
        let user = Message("question-only-marker", role: .user)
        var chat = Chat(title: "Fixture", role: .task)
        chat.messages = [Message("earlier", role: .user), user, Message("later", role: .user)]
        let run = Run(chatID: chat.id, input: user, modelID: UUID())
        let accepted = try run.acceptedInput(in: chat, request: nil)
        #expect(accepted.message.id == user.id && accepted.index == 1)
        let stored = String(decoding: try AppJSON.encoder().encode(run), as: UTF8.self)
        #expect(!stored.contains(user.text) && !stored.contains("instruction") && !stored.contains("result"))
        let frozen = Run(chatID: chat.id, input: user, modelID: run.modelID, authority: .frozen(cutoff: 1))
        #expect(throws: StorageError.self) { try frozen.acceptedInput(in: chat, request: nil) }
        for changed in [Message("edited", role: .user, id: user.id), Message(user.text, role: .assistant, id: user.id),
                        Message(user.text, role: .user)] {
            chat.messages[1] = changed
            #expect(throws: StorageError.self) { try run.acceptedInput(in: chat, request: nil) }
        }
        chat.messages = [user, user]
        #expect(throws: StorageError.self) { try run.acceptedInput(in: chat, request: nil) }
        var other = Chat(title: "Other", role: .task)
        other.messages = [user]
        #expect(throws: StorageError.self) { try run.acceptedInput(in: other, request: nil) }
    }
}
