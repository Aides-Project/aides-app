#if DEBUG
import AidesCore
import AppKit
import SwiftUI
import Testing
@testable import AidesDesktop

private final class ProposalEntryOfflineTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

@MainActor
struct ChatProjectEditProposalEntryTests {
    @Test func onlyActionableManualProposalsOccupyTheReplyToolbar() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ProposalEntryOfflineTransport.self]
        let session = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
        }
        let area = Area(name: "Reading", icon: .book, sortOrder: 0)
        var project = Project(name: "Notes", areaID: area.id)
        project.checkBinding = CheckBinding(id: UUID(), platform: .trustedMac, canReport: true)
        var chat = Chat(title: "Review", role: .task, projectID: project.id, areaID: area.id)
        let question = Message("Suggest file changes: Update a report.", role: .user)
        var reply = Message("Proposed text", role: .assistant)
        chat.messages = [question, reply]
        var legacy = RunSummary(title: "Reply", chatID: chat.id, id: reply.id, inputMessageID: question.id)
        legacy.status = .completed
        var state = AppState()
        state.areas = [area]
        state.projects = [project]
        state.chats = [chat]
        state.tasks = [legacy]
        let cursor = SyncCursor(workspaceID: UUID(), generation: UUID(), position: 0)
        try ServerClient.$testSession.withValue(session) {
            try workspace.activateTestPeer(.init(state: state, cursor: cursor, progress: []), device: UUID())
        }

        // Measure the actual view. A disabled button still occupies the row.
        func visible() -> Bool {
            let button = ChatProjectEditButton(workspace: workspace, chat: chat, message: reply)
            return NSHostingView(rootView: button.fixedSize()).fittingSize.height >= 28
        }
        #expect(visible()) // Older replies lack turn identity.
        reply.turnIdentity = .init(workspaceID: cursor.workspaceID, areaID: area.id, projectID: project.id,
                                   chatID: chat.id, originMessageID: question.id, taskID: reply.id, attemptID: UUID())
        #expect(!visible()) // Stale rendering from a different turn.
        chat.messages[1] = reply
        workspace.state.chats[0] = chat
        workspace.state.tasks[0].hasOperations = true
        #expect(visible()) // A separate project check does not own the edit UI.
        workspace.state.tasks[0].projectEditReview = false
        #expect(!visible())
        workspace.state.tasks[0].projectEditReview = true
        #expect(!visible())
        workspace.state.tasks = [legacy]
        workspace.state.tasks[0].projectEditHistory = UUID()
        #expect(!visible())
        workspace.state.tasks = [legacy]
        workspace.state.tasks[0].projectEditAccessNeeded = true
        #expect(!visible())
        workspace.state.tasks = [legacy]
        workspace.state.tasks[0].status = .waiting
        #expect(!visible())
        workspace.state.tasks = []
        #expect(!visible())
        workspace.state.tasks = [legacy]
        workspace.state.chats[0].messages[1] = reply.displaying("private", until: .distantFuture)
        #expect(!visible())
        workspace.state.chats[0] = chat
        workspace.state.chats[0].messages[1].turnIdentity = .init(
            workspaceID: UUID(), areaID: area.id, projectID: project.id, chatID: chat.id,
            originMessageID: question.id, taskID: reply.id, attemptID: UUID())
        #expect(!visible())
        workspace.state.chats[0] = chat
        workspace.state.chats[0].messages.removeFirst()
        #expect(!visible())
        workspace.state.chats[0] = chat
        workspace.state.chats[0].archivedAt = .now
        #expect(!visible())
        workspace.state.chats[0] = chat
        workspace.state.projects[0].checkBinding = nil
        #expect(!visible())
        workspace.state.projects[0] = project
        #expect(visible())
        workspace.isConnected = false
        #expect(!visible())
    }
}
#endif
