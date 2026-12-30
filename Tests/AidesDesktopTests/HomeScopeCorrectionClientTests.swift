import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

@MainActor
private final class CorrectionPeer {
    let home = HomeAgentClient(events: NotificationCenter())
    let thread = UUID(), origin = UUID(), target = UUID()
    var state = HomeAgentSnapshot(workspaceID: UUID(), revision: 5)
    var requests = [HomeAgentAction]()
    var reads = 0
    var waitForReply = false
    var reply: CheckedContinuation<HomeAgentSnapshot, Error>?

    init() {
        var conversation = HomeAgentConversation(id: thread)
        conversation.turns = [
            .init(question: "List queued Evidence Plan tasks from Cedar.", answer: "Choose a device."),
            .init(question: "From Cedar.", answer: "I still need a device.")
        ]
        state.conversations = [conversation]
        state.items = [.init(id: "unrelated", version: "1", kind: .waiting)]
        offer(originName: "Juniper", version: "v1")
    }

    func offer(originName: String, version: String) {
        var initial = HomeScopeCorrection.Edit(revision: state.revision, turn: 1, origin: .pending, target: .unrestricted)
        initial.devicesVersion = version
        state.scopeCorrections = [thread: .init(title: "Evidence Plan", statuses: [.queued],
            devices: [.init(id: origin, name: originName), .init(id: target, name: "Lantern")], initial: initial)]
    }

    var edit: HomeScopeCorrection.Edit {
        var edit = HomeScopeCorrection.Edit(revision: 5, turn: 1, origin: .device(origin), target: .device(target))
        edit.devicesVersion = "v1"
        return edit
    }

    func start() async throws {
        let api = HomeAgentAPI(fetch: { self.reads += 1; return self.state }, action: { request in
            self.requests.append(request)
            guard self.waitForReply, self.reply == nil else { throw ServerError.invalidResponse }
            return try await withCheckedThrowingContinuation { self.reply = $0 }
        }, claim: { _ in throw CancellationError() })
        home.connect(workspaceID: state.workspaceID, deviceID: UUID(), revision: state.revision,
                     api: api, notices: .disabled)
        try await waitFor { self.home.snapshot != nil }
    }

    func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<300 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }

    func result(revision: Int, question: String) -> HomeAgentSnapshot {
        var next = HomeAgentSnapshot(workspaceID: state.workspaceID, revision: revision)
        next.items = state.items
        next.conversations = state.conversations
        next.conversations[0].turns.append(.init(question: question, answer: "Reply at revision \(revision)"))
        return next
    }

    func submit(_ value: HomeScopeCorrection.Edit, language: String = "en") async throws -> HomeAgentSnapshot {
        try await home.requery(value, conversationID: thread, workspaceID: state.workspaceID, language: language)
    }
}

@MainActor
struct HomeScopeCorrectionClientTests {
    @Test(arguments: ["zh", "en"])
    func onlyAnExplicitCompleteEditCanSendAndItDoesNotIncludeDraftText(language: String) async throws {
        let peer = CorrectionPeer()
        defer { peer.home.disconnect() }
        try await peer.start()
        var edit = peer.edit
        if language == "zh" { edit.origin = .unrestricted; edit.target = .unrestricted }
        let id = peer.state.workspaceID
        #expect(peer.home.canRequery(edit, conversationID: peer.thread, workspaceID: id))
        #expect(peer.requests.isEmpty)
        let expected = try #require(peer.state.scopeCorrections?[peer.thread]?.question(for: edit, chinese: language == "zh"))
        peer.waitForReply = true
        let query = Task { try await peer.submit(edit, language: language) }
        try await peer.waitFor { peer.reply != nil }
        #expect(!peer.home.canRequery(edit, conversationID: peer.thread, workspaceID: id))
        await #expect(throws: CancellationError.self) { try await peer.submit(edit, language: language) }
        let request = try #require(peer.requests.first)
        let payload = try JSONSerialization.jsonObject(with: AppJSON.encoder().encode(request))
        let keys = try #require(payload as? [String: Any]).keys
        #expect(Set(keys) == ["action", "workspaceID", "conversationID", "language", "scopeEdit", "inputPolicyVersion"])
        #expect(request.inputPolicyVersion == AppState.currentInputPolicy)
        #expect(request.action == .ask && request.conversationID == peer.thread && request.workspaceID == id)
        #expect(request.scopeEdit == edit && request.language == language)
        peer.reply?.resume(returning: peer.result(revision: 6, question: expected))
        let response = try await query.value
        #expect(response.conversations.first?.turns.count == 3 && response.items.first?.isRead == false)
        #expect(peer.requests.count == 1 && peer.reads == 1)
        #expect(!peer.home.canRequery(edit, conversationID: peer.thread, workspaceID: id))
    }

    @Test func incompleteUnknownOrInjectedChoicesCannotBypassTheCurrentOffer() async throws {
        let peer = CorrectionPeer()
        defer { peer.home.disconnect() }
        try await peer.start()
        let id = peer.state.workspaceID
        var pending = peer.edit, unknown = peer.edit
        pending.target = .pending
        unknown.origin = .device(UUID())
        let initial = try #require(peer.state.scopeCorrections?[peer.thread]?.initial)
        var stale = HomeScopeCorrection.Edit(revision: 4, turn: 1, origin: .unrestricted, target: .unrestricted)
        var older = HomeScopeCorrection.Edit(revision: 5, turn: 0, origin: .unrestricted, target: .unrestricted)
        stale.devicesVersion = initial.devicesVersion
        older.devicesVersion = initial.devicesVersion
        var missingVersion = peer.edit
        missingVersion.devicesVersion = nil
        for edit in [initial, pending, unknown, stale, older, missingVersion] {
            #expect(!peer.home.canRequery(edit, conversationID: peer.thread, workspaceID: id))
            await #expect(throws: CancellationError.self) { try await peer.submit(edit) }
        }
        #expect(!peer.home.canRequery(peer.edit, conversationID: UUID(), workspaceID: id))
        #expect(!peer.home.canRequery(peer.edit, conversationID: peer.thread, workspaceID: UUID()))
        var forged = HomeAgentAction(workspaceID: id, action: .ask, item: peer.state.items[0])
        forged.conversationID = peer.thread
        forged.question = "My new draft"
        forged.scopeEdit = peer.edit
        await #expect(throws: CancellationError.self) { try await peer.home.perform(forged) }
        #expect(peer.requests.isEmpty)
    }

    @Test(arguments: ["archived", "bound", "expired", "newTurn", "updated", "disabled", "removed"])
    func obsoleteChoicesDisappearWithTheirAnswer(reason: String) async throws {
        let peer = CorrectionPeer()
        defer { peer.home.disconnect() }
        switch reason {
        case "archived": peer.state.conversations[0].archived = true
        case "bound":
            peer.state.conversations[0].itemID = "unrelated"
            peer.state.conversations[0].itemVersion = "1"
        case "expired":
            peer.state.conversations[0].turns[0].itemVersions = ["1"]
            peer.state.items[0].expiresAt = .distantPast
        case "newTurn": peer.state.conversations[0].turns.append(.init(question: "Later", answer: "A new answer"))
        case "updated": peer.state.conversations[0].turns[1].updatedTaskIDs = [UUID()]
        case "disabled": peer.state.settings.enabled = false
        default: peer.state.conversations = []
        }
        try await peer.start()
        #expect(peer.home.snapshot?.scopeCorrections?[peer.thread] == nil)
        await #expect(throws: CancellationError.self) { try await peer.submit(peer.edit) }
        #expect(peer.requests.isEmpty)
    }

    @Test(arguments: [409, 429])
    func aRejectionNeverRetriesAndOnlyCurrentDeviceChoicesRemainAvailable(status: Int) async throws {
        let peer = CorrectionPeer()
        defer { peer.home.disconnect() }
        try await peer.start()
        peer.waitForReply = true
        let old = peer.edit
        let pending = Task { try await peer.submit(old) }
        try await peer.waitFor { peer.reply != nil }
        if status == 409 { peer.offer(originName: "Maple", version: "v2") }
        peer.reply?.resume(throwing: ServerError.response(status: status, message: ""))
        let id = peer.state.workspaceID
        if status == 409 {
            await #expect(throws: CancellationError.self) { try await pending.value }
            #expect(!peer.home.canRequery(old, conversationID: peer.thread, workspaceID: id))
            await #expect(throws: CancellationError.self) { try await peer.submit(old) }
            var current = old
            current.devicesVersion = "v2"
            #expect(peer.home.canRequery(current, conversationID: peer.thread, workspaceID: id))
            #expect(peer.reads == 2)
        } else {
            await #expect(throws: ServerError.self) { try await pending.value }
            #expect(peer.home.canRequery(old, conversationID: peer.thread, workspaceID: id))
            #expect(peer.reads == 1)
        }
        #expect(peer.requests.count == 1 && peer.home.snapshot == peer.state)
    }

    @Test(arguments: ["superseded", "timeout", "wrongQuestion", "revoked", "lateFailure"])
    func delayedEditNeedsTheExactNewTurnInTheAuthorizedProjection(outcome: String) async throws {
        let peer = CorrectionPeer()
        defer { peer.home.disconnect() }
        try await peer.start()
        let edit = peer.edit
        let expected = try #require(peer.state.scopeCorrections?[peer.thread]?.question(for: edit, chinese: false))
        let old = peer.result(revision: 6, question: expected)
        peer.waitForReply = true
        let pending = Task { try await peer.submit(edit) }
        try await peer.waitFor { peer.reply != nil }
        peer.state = peer.result(revision: 7, question: outcome == "wrongQuestion" ? "Other" : expected)
        if outcome == "revoked" || outcome == "lateFailure" { peer.state.conversations = [] }
        if outcome != "timeout" {
            peer.home.observe(7)
            #expect(peer.home.isRechecking && peer.home.snapshot?.scopeCorrections == nil)
            #expect(!peer.home.canRequery(edit, conversationID: peer.thread, workspaceID: peer.state.workspaceID))
            try await peer.waitFor { peer.home.snapshot?.revision == 7 }
        }
        if outcome == "timeout" || outcome == "lateFailure" {
            peer.reply?.resume(throwing: URLError(.timedOut))
        } else {
            peer.reply?.resume(returning: old)
        }
        if outcome == "superseded" || outcome == "timeout" {
            let current = try await pending.value
            #expect(current == peer.state)
        } else {
            await #expect(throws: CancellationError.self) { try await pending.value }
        }
        #expect(peer.home.snapshot == peer.state && peer.requests.count == 1 && peer.reads == 2)
    }
}
