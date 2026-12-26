import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatSubmissionAttemptTests {
    @Test func uncertainLegacyReadbackNeverConfirmsADifferentSend() throws {
        var chat = Chat(title: "Fixture", role: .task)
        chat.messages.append(Message("Hello", role: .user))
        let device = UUID()
        let workspace = UUID()
        let attempt = try ChatSubmissionAttempt(workspace: workspace, device: device, chat: chat, body: "Hello")
        var state = AppState()
        state.chats = [chat]
        #expect(attempt.readback(in: state, text: "Hello", labels: []) == .missing)
        state.chats[0].messages.append(Message("Hello", role: .user))
        #expect(attempt.readback(in: state, text: "Hello", labels: []) == .uncertain)
        let id = ChatSubmission.messageID(device: device, chat: chat.id, request: attempt.requestID)
        state.chats[0].messages.append(Message("Hello", role: .user, id: id))
        #expect(attempt.readback(in: state, text: "Hello", labels: []) == .accepted)
        #expect(try attempt.matches(ChatSubmissionAttempt(workspace: workspace, device: device, chat: chat, body: "Hello")))
        #expect(try !attempt.matches(ChatSubmissionAttempt(workspace: UUID(), device: device, chat: chat, body: "Hello")))
        #expect(try !attempt.matches(ChatSubmissionAttempt(workspace: workspace, device: UUID(), chat: chat, body: "Hello")))
        #expect(try !attempt.matches(ChatSubmissionAttempt(workspace: workspace, device: device, chat: chat, body: "Changed")))
    }
}
