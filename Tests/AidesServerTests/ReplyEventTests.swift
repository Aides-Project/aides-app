import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ReplyEventTests {
    @Test func oldStreamsAttemptsAndWorkspacesCannotReplaceTheActiveDraft() throws {
        let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
        let stale = AttemptToken(workspaceID: owner.workspaceID, taskID: owner.taskID, attemptID: UUID())
        let remote = AttemptToken(workspaceID: UUID(), taskID: owner.taskID, attemptID: owner.attemptID)
        var events = ReplyEvents()
        events.begin(owner, chatID: UUID(), origin: UUID())
        let a = events.openStream(owner)
        let first = try #require(a)
        #expect(first == owner.attemptID)
        events.append("abc", owner: owner, stream: first)
        #expect(events.preview?.text == "abc")
        let b = events.openStream(owner)
        let second = try #require(b)
        #expect(second != first)
        #expect(events.preview == nil)
        events.append("def", owner: owner, stream: second)
        events.append("old stream", owner: owner, stream: first)
        for other in [stale, remote] {
            events.begin(other, chatID: UUID(), origin: UUID())
            let rejected = events.openStream(other)
            #expect(rejected == nil)
            events.append("late", owner: other, stream: second)
            events.end(other, status: .cancelled)
        }
        #expect(events.preview?.text == "def")
        #expect(events.preview?.attemptID == second)
        #expect(events.preview?.ownerAttemptID == owner.attemptID)
        #expect(events.preview?.streamGeneration == 2)
        events.end(owner, status: .waiting)
        events.append("late", owner: owner, stream: second)
        #expect(events.preview == nil)
    }
}
