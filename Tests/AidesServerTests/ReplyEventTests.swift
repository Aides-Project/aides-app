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

extension ReplyEventTests {
    @Test func structuredAndPrivateStreamsNeverExposeProviderChunks() throws {
        let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
        var events = ReplyEvents()
        events.begin(owner, chatID: UUID(), origin: UUID())
        let streamID = events.openStream(owner, previewsText: false)
        let stream = try #require(streamID)
        for fragment in ["Private text", "{", "\"summary\":", "```swift", "print(1)", "data:image/png;base64,"] {
            let shown = events.append(fragment, owner: owner, stream: stream)
            #expect(!shown)
            #expect(events.cursor == nil)
        }
        let nextID = events.openStream(owner)
        let next = try #require(nextID)
        // An uninvited envelope must not leak through a text-only adapter.
        for fragment in ["AI", "DES-PRESENTATION/", "1 ", UUID().uuidString, "\n{\"blocks\":[", "private"] {
            events.append(fragment, owner: owner, stream: next)
            #expect(events.cursor == nil)
        }
        let plainID = events.openStream(owner)
        let plain = try #require(plainID)
        events.append("你", owner: owner, stream: plain)
        #expect(events.preview?.text == "你")
        events.append("好", owner: owner, stream: plain)
        #expect(events.preview?.text == "你好")
        #expect(events.preview?.streamGeneration == 3)
    }

    @Test func anInterruptedPrefixAndLateFragmentsCannotContaminateAnotherAttempt() throws {
        for status: WorkStatus in [.waiting, .failed, .cancelled, .completed] {
            var events = ReplyEvents()
            let first = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
            let next = AttemptToken(workspaceID: first.workspaceID, taskID: first.taskID, attemptID: UUID())
            let chat = UUID(), origin = UUID()
            events.begin(first, chatID: chat, origin: origin)
            let oldID = events.openStream(first)
            let old = try #require(oldID)
            events.append("AIDES-PRES", owner: first, stream: old)
            #expect(events.preview == nil)
            events.end(first, status: status)
            events.begin(next, chatID: chat, origin: origin)
            let currentID = events.openStream(next)
            let current = try #require(currentID)
            events.append("ENTATION/1 ", owner: first, stream: old)
            events.append("New draft", owner: next, stream: current)
            events.end(first, status: status)
            #expect(events.preview?.text == "New draft")
            #expect(events.preview?.streamGeneration == 1)
            #expect(events.preview?.ownerAttemptID == next.attemptID)
            events.end(next, status: status)
            events.append("late", owner: next, stream: current)
            #expect(events.cursor == nil)
        }
    }

    @Test func retryClearsThePreviousDraftEvenBeforeAnotherTokenArrives() async throws {
        let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
        let notifications = ReplyNotifications()
        await notifications.begin(owner, chatID: UUID(), origin: UUID())
        let old = try await notifications.openStream(owner)
        await notifications.append("old", owner: owner, stream: old)
        let visible = try await notifications.preview(after: nil, byteCount: 0)
        #expect(visible.preview?.text == "old")
        let next = try await notifications.openStream(owner, previewsText: false)
        await notifications.append("late", owner: owner, stream: old)
        await notifications.append("hidden", owner: owner, stream: next)
        let cleared = try await notifications.preview(after: old, byteCount: 3)
        #expect(cleared.preview?.attemptID == next)
        #expect(cleared.preview?.ownerAttemptID == owner.attemptID)
        #expect(cleared.preview?.streamGeneration == 2)
        #expect(cleared.preview?.text == "")
        await notifications.end(owner, status: .cancelled)
        let stopped = try await notifications.preview(after: next, byteCount: 0)
        #expect(stopped.preview == nil)
    }

    @Test func previewCeilingCountsUTF8AndCannotSkipAnOversizedChunk() throws {
        let owner = AttemptToken(workspaceID: UUID(), taskID: UUID(), attemptID: UUID())
        var events = ReplyEvents()
        events.begin(owner, chatID: UUID(), origin: UUID())
        let streamID = events.openStream(owner)
        let stream = try #require(streamID)
        let initial = String(repeating: "x", count: MessagePresentationLimits.maxBytes - 2)
        events.append(initial, owner: owner, stream: stream)
        events.append("界", owner: owner, stream: stream)
        events.append("!", owner: owner, stream: stream)
        #expect(events.preview?.text == initial)
        let retryID = events.openStream(owner)
        let retry = try #require(retryID)
        events.append("recovered", owner: owner, stream: retry)
        #expect(events.preview?.text == "recovered")
    }
}
