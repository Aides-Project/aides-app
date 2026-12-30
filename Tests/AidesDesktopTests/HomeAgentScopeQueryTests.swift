import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

/// Only the projected workspace and the actual desktop client participate.
@MainActor
private final class TaskListPeer {
    let home = HomeAgentClient(events: NotificationCenter())
    let thread = UUID()
    var state = HomeAgentSnapshot(workspaceID: UUID(), revision: 7)
    var app = AppState()
    var requests = [HomeAgentAction]()
    var reads = 0
    var hold = false
    var reply: CheckedContinuation<HomeAgentSnapshot, Error>?

    init() { state.scopeQueryVersion = 1 }

    func connect() async throws {
        let api = HomeAgentAPI(fetch: { self.reads += 1; return self.state }, action: { action in
            self.requests.append(action)
            if self.hold {
                guard self.reply == nil else { throw ServerError.invalidResponse }
                return try await withCheckedThrowingContinuation { self.reply = $0 }
            }
            let query = try #require(action.scopeQuery)
            self.append(query)
            return self.state
        }, claim: { _ in throw ServerError.invalidResponse },
           inputCurrent: { self.app.inputPolicyVersion == AppState.currentInputPolicy })
        home.connect(workspaceID: state.workspaceID, deviceID: UUID(), revision: state.revision,
                     api: api, notices: .disabled)
        try await wait { self.home.snapshot != nil }
    }

    func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    func append(_ query: HomeScopeQuery?) {
        var next = HomeAgentSnapshot(workspaceID: state.workspaceID, revision: state.revision + 1)
        next.scopeQueryVersion = 1
        var conversation = state.conversations.first ?? HomeAgentConversation(id: thread)
        // Same labels for all commands. They cannot authenticate a receipt.
        var turn = HomeAgentConversation.Turn(question: "List", answer: "Visible items")
        turn.scopeQuery = query
        conversation.turns.append(turn)
        next.conversations = [conversation]
        if conversation.turns.count < 3 { next.nextScopeTurns = [thread: conversation.turns.count - 1] }
        state = next
    }

    @discardableResult
    func submit(_ query: HomeScopeQuery, language: String = "en") async throws -> HomeAgentSnapshot {
        try await home.listTasks(query, conversationID: thread, workspaceID: state.workspaceID, language: language)
    }
}

@MainActor
struct HomeAgentScopeQueryTests {
    @Test(arguments: [0, 1, AppState.currentInputPolicy + 1])
    func olderInputSemanticsDoNotPreventExplicitTaskLists(_ version: Int) async throws {
        let peer = TaskListPeer()
        defer { peer.home.disconnect() }
        peer.app.inputPolicyVersion = AppState.currentInputPolicy
        try await peer.connect()
        let reading = HomeAgentReading()
        reading.draft = "List completed tasks"
        var ask = try #require(reading.question(in: peer.state))
        #expect(ask.inputPolicyVersion == AppState.currentInputPolicy)
        let other = version == 0 ? nil : version
        peer.app.inputPolicyVersion = other
        await #expect(throws: CancellationError.self) { try await peer.home.perform(ask) }
        try await peer.submit(.start(status: .completed, revision: 7))
        try await peer.submit(.more(turn: 0, revision: 8))
        peer.app.inputPolicyVersion = AppState.currentInputPolicy
        ask.inputPolicyVersion = other
        let decoded = try AppJSON.decoder().decode(HomeAgentAction.self, from: AppJSON.encoder().encode(ask))
        #expect(decoded.inputPolicyVersion == other)
        await #expect(throws: CancellationError.self) { try await peer.home.perform(decoded) }
        #expect(peer.requests.count == 2 && peer.requests.allSatisfy { $0.question == nil })
        #expect(reading.draft == ask.question)
    }

    @Test(arguments: [WorkStatus.queued, .completed, .failed], ["zh", "en"])
    func onlyTheSelectedCommandAndLiveCursorTravel(status: WorkStatus, language: String) async throws {
        let peer = TaskListPeer()
        defer { peer.home.disconnect() }
        try await peer.connect()
        let reading = HomeAgentReading()
        reading.draft = "List completed tasks. 下一页。"
        let ordinary = try #require(reading.question(in: peer.state))
        #expect(ordinary.scopeQuery == nil && ordinary.question == reading.draft)
        #expect(peer.requests.isEmpty && !peer.state.modelAvailable)
        #expect(peer.state.taskListChoices.map(\.value) == [.queued, .completed, .failed])
        let commands: [HomeScopeQuery] = [.start(status: status, revision: 7), .more(turn: 0, revision: 8),
                                         .more(turn: 1, revision: 9)]
        for (index, query) in commands.enumerated() {
            if index > 0 { #expect(peer.home.snapshot?.nextTaskPage(peer.thread) == query) }
            let current = try await peer.submit(query, language: language)
            let action = try #require(peer.requests.last)
            let bytes = try AppJSON.encoder().encode(action)
            let object = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            #expect(Set(object.keys) == ["workspaceID", "action", "conversationID", "scopeQuery", "language", "inputPolicyVersion"])
            #expect(action.inputPolicyVersion == AppState.currentInputPolicy)
            #expect(action.action == .ask && action.conversationID == peer.thread && action.language == language)
            #expect(action.scopeQuery == query && action.workspaceID == current.workspaceID)
            let thread = try #require(current.conversations.first)
            #expect(thread.turns.count == index + 1 && thread.turns.last?.scopeQuery == query)
            await #expect(throws: CancellationError.self) { try await peer.submit(query) }
            if index == 0 {
                reading.select(thread)
                reading.draft = "A private follow-up"
            }
        }
        #expect(peer.home.snapshot?.nextTaskPage(peer.thread) == nil)
        #expect(peer.requests.count == 3 && peer.reads == 1)
        #expect(reading.draft == "A private follow-up")
        reading.overview()
        #expect(reading.draft == ordinary.question)
    }

    @Test(arguments: ["old", "future", "disabled", "expired", "archived", "bound", "missing", "changed",
                      "oldTurn", "outOfBounds", "end"])
    func paginationIsNotInferredFromConversationText(_ reason: String) async throws {
        let peer = TaskListPeer()
        defer { peer.home.disconnect() }
        peer.append(.start(status: .queued, revision: 7))
        switch reason {
        case "old": peer.state.scopeQueryVersion = nil
        case "future": peer.state.scopeQueryVersion = 2
        case "disabled": peer.state.settings.enabled = false
        case "expired": peer.state.conversations[0].turns[0].itemVersions = ["expired"]
        case "archived": peer.state.conversations[0].archived = true
        case "bound":
            peer.state.items = [.init(id: "a", version: "v", kind: .waiting)]
            peer.state.conversations[0].itemID = "a"
            peer.state.conversations[0].itemVersion = "v"
        case "missing": peer.state.conversations = []
        case "changed": peer.state.conversations[0].turns[0].updatedTaskIDs = [UUID()]
        case "oldTurn": peer.state.conversations[0].turns.append(.init(question: "List", answer: "Visible items"))
        case "outOfBounds": peer.state.nextScopeTurns = [peer.thread: .max]
        default: peer.state.nextScopeTurns = nil
        }
        try await peer.connect()
        let current = try #require(peer.home.snapshot)
        #expect(current.nextTaskPage(peer.thread) == nil && current.nextScopeTurns?[peer.thread] == nil)
        await #expect(throws: CancellationError.self) { try await peer.submit(.more(turn: 0, revision: 8)) }
        if ["old", "future", "disabled"].contains(reason) {
            #expect(current.taskListChoices.isEmpty)
            await #expect(throws: CancellationError.self) { try await peer.submit(.start(status: .queued, revision: 8)) }
            if current.settings.enabled {
                let reading = HomeAgentReading()
                reading.draft = "Next page"
                let typed = try #require(reading.question(in: current))
                #expect(typed.question == "Next page" && typed.scopeQuery == nil)
            }
        }
        #expect(peer.requests.isEmpty)
    }

    @Test func staleWrongOrMixedActionsAreRejectedBeforeThePost() async throws {
        let peer = TaskListPeer()
        defer { peer.home.disconnect() }
        try await peer.connect()
        let current = HomeScopeQuery.start(status: .failed, revision: 7)
        await #expect(throws: CancellationError.self) {
            try await peer.home.listTasks(current, conversationID: peer.thread, workspaceID: UUID(), language: "en")
        }
        await #expect(throws: CancellationError.self) { try await peer.submit(current, language: "invalid") }
        await #expect(throws: CancellationError.self) { try await peer.submit(.start(status: .failed, revision: 6)) }
        await #expect(throws: CancellationError.self) { try await peer.submit(.start(status: .running, revision: 7)) }
        var forged = HomeAgentAction(workspaceID: peer.state.workspaceID, action: .ask)
        forged.conversationID = peer.thread
        forged.scopeQuery = current
        forged.question = "A different question"
        await #expect(throws: CancellationError.self) { try await peer.home.perform(forged) }
        #expect(peer.requests.isEmpty)
        try await peer.submit(current)
        await #expect(throws: CancellationError.self) { try await peer.submit(.start(status: .queued, revision: 8)) }
        await #expect(throws: CancellationError.self) { try await peer.submit(.more(turn: .max, revision: 8)) }
        await #expect(throws: CancellationError.self) { try await peer.submit(.more(turn: 0, revision: 7)) }
        #expect(peer.requests.count == 1)
    }

    @Test(arguments: ["current", "lost", "obsolete", "typed", "different", "revoked", "archived", "unconfirmed"])
    func latePageUsesOnlyTheExactCurrentReceipt(_ outcome: String) async throws {
        let peer = TaskListPeer()
        defer { peer.home.disconnect() }
        peer.append(.start(status: .completed, revision: 7))
        try await peer.connect()
        let query = HomeScopeQuery.more(turn: 0, revision: 8)
        peer.hold = true
        let pending = Task { try await peer.submit(query) }
        try await peer.wait { peer.reply != nil }
        await #expect(throws: CancellationError.self) { try await peer.submit(query) }
        if outcome == "unconfirmed" {
            peer.reply?.resume(throwing: URLError(.timedOut))
            await #expect(throws: URLError.self) { try await pending.value }
        } else {
            peer.append(query)
            let reply = peer.state
            if outcome == "lost" {
                peer.reply?.resume(throwing: URLError(.timedOut))
            } else {
                peer.append(nil)
                switch outcome {
                case "obsolete": peer.state.conversations[0].turns[1].scopeQuery = .more(turn: 0, revision: 7)
                case "typed": peer.state.conversations[0].turns[1].scopeQuery = nil
                case "different": peer.state.conversations[0].turns[1].scopeQuery = .start(status: .failed, revision: 8)
                case "revoked": peer.state.conversations = []
                case "archived": peer.state.conversations[0].archived = true
                default: break
                }
                peer.home.observe(peer.state.revision)
                #expect(peer.home.isRechecking && peer.home.snapshot?.taskListChoices.isEmpty == true)
                try await peer.wait { peer.home.snapshot?.revision == peer.state.revision }
                peer.reply?.resume(returning: reply)
            }
            if outcome == "current" || outcome == "lost" {
                let verified = try await pending.value
                #expect(verified == peer.state)
            } else {
                await #expect(throws: CancellationError.self) { try await pending.value }
            }
        }
        #expect(peer.requests.count == 1 && peer.reads == 2)
        #expect(peer.home.snapshot == peer.state)
    }

    @Test(arguments: [false, true])
    func aListWithTheSameCaptionCannotAcknowledgeAnOrdinaryDraft(_ structured: Bool) async throws {
        let peer = TaskListPeer()
        peer.app.inputPolicyVersion = AppState.currentInputPolicy
        defer { peer.home.disconnect() }
        peer.append(.start(status: .completed, revision: 7))
        try await peer.connect()
        let reading = HomeAgentReading()
        reading.select(try #require(peer.state.conversations.first))
        reading.draft = "List"
        let ordinary = try #require(reading.question(in: peer.state))
        peer.hold = true
        let pending = Task { try await peer.home.perform(ordinary) }
        try await peer.wait { peer.reply != nil }
        let late = peer.state
        peer.append(structured ? .more(turn: 0, revision: 8) : nil)
        peer.home.observe(peer.state.revision)
        try await peer.wait { peer.home.snapshot == peer.state }
        peer.reply?.resume(returning: late)
        if structured {
            await #expect(throws: CancellationError.self) { try await pending.value }
        } else {
            let verified = try await pending.value
            #expect(verified == peer.state)
        }
        #expect(peer.requests.count == 1 && peer.requests.first?.question == "List")
    }
}
