import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct RunInputTests {
    @Test func untrustedErrorsAndOldTitlesStayOutsidePublicSummaries() throws {
        let user = Message("private-marker", role: .user)
        var run = Run(chatID: UUID(), input: user, modelID: UUID())
        run.status = .failed
        run.error = user.text
        var old = RunSummary(title: user.text, chatID: run.chatID, id: run.id)
        old.status = run.status
        old.error = run.error
        let event = TaskProgress(workspaceID: UUID(), taskID: run.id, chatID: run.chatID,
            originMessageID: user.id, attemptID: UUID(), sequence: 3, status: .failed, phase: .failed,
            verified: 0, missing: 0, date: .now)
        let projected = try #require(old.projected(for: event))
        for summary in [run.summary(), projected] {
            #expect(summary.inputMessageID == user.id && summary.error != nil)
            #expect(!String(decoding: try AppJSON.encoder().encode(summary), as: UTF8.self).contains(user.text))
        }
        #expect(run.error == user.text)
    }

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
