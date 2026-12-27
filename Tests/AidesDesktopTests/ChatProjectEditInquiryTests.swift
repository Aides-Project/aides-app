import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatProjectEditInquiryTests {
    @Test func readOnlyReplyRejectsActionsAndWrongTurn() throws {
        let turn = ChatTurnIdentity(workspaceID: UUID(), areaID: UUID(), projectID: UUID(),
            chatID: UUID(), originMessageID: UUID(), taskID: UUID(), attemptID: UUID())
        let source = UUID()
        let expiry = Date.now.addingTimeInterval(60)
        func item(_ name: String, order: Int, undo: Bool = false, status: ProjectEditStatus = .verified) -> ProjectEditFile {
            .init(id: UUID(), operation: UUID(), order: order, kind: .modify, name: name, destination: nil,
                  status: status, reason: nil, added: 1, removed: 0, undone: false, canUndo: undo,
                  canRedo: false, expires: expiry, action: .apply)
        }
        func results(_ files: [ProjectEditFile], chat: UUID? = nil) throws -> ProjectEditResults {
            .init(run: source, chat: chat ?? turn.chatID, area: try #require(turn.areaID),
                  project: try #require(turn.projectID), target: UUID(), binding: UUID(),
                  revision: 3, files: files, reviews: [])
        }
        let first = item("weekly/summary.txt", order: 1)
        let second = item("daily/summary.txt", order: 2)
        let good = try results([first, second])
        try good.validateInquiry(turn: turn, source: source)
        #expect(EditReading(good.files).active == 2)
        #expect(throws: (any Error).self) { try good.validateInquiry(turn: turn, source: source, now: expiry) }
        #expect(throws: (any Error).self) { try good.validateInquiry(turn: turn, source: UUID()) }
        for bad in try [results([first], chat: UUID()), results([first, first]), results([second, first]),
                        results([item("../private", order: 1)]), results([item("file.md", order: 1, undo: true)]),
                        results([item("file.md", order: 1, status: .pending)])] {
            #expect(throws: (any Error).self) { try bad.validateInquiry(turn: turn, source: source) }
        }
    }
}

#if DEBUG
private final class InquiryOfflineTransport: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

extension ChatProjectEditInquiryTests {
    @MainActor @Test func originalAndQuestionMustBelongToTheSameLiveSession() throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InquiryOfflineTransport.self]
        let session = URLSession(configuration: configuration)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            workspace.stopTestPeer()
            session.invalidateAndCancel()
        }
        let area = Area(name: "Example", icon: .book, sortOrder: 0)
        let project = Project(name: "Notes", areaID: area.id)
        var chat = Chat(title: "Weekly", role: .task, projectID: project.id, areaID: area.id)
        let source = Message("Update the weekly report.", role: .user)
        let question = Message("Which files did you just change?", role: .user)
        var output = Message("Checking.", role: .assistant)
        let turn = ChatTurnIdentity(workspaceID: UUID(), areaID: area.id, projectID: project.id,
            chatID: chat.id, originMessageID: question.id, taskID: output.id, attemptID: UUID())
        output.turnIdentity = turn
        chat.messages = [source, question, output]
        var original = RunSummary(title: "Reply", chatID: chat.id, inputMessageID: source.id)
        original.projectEditReview = false
        original.status = .cancelled
        var inquiry = RunSummary(title: "Reply", chatID: chat.id, id: output.id, inputMessageID: question.id)
        inquiry.projectEditHistory = original.id
        inquiry.status = .completed
        var state = AppState()
        state.chats = [chat]
        state.projects = [project]
        state.areas = [area]
        state.tasks = [original, inquiry]
        let cursor = SyncCursor(workspaceID: turn.workspaceID, generation: UUID(), position: 0)
        try ServerClient.$testSession.withValue(session) {
            try workspace.activateTestPeer(.init(state: state, cursor: cursor, progress: []), device: UUID())
        }
        func current() -> ChatProjectEditInquiry.Scope? {
            .init(workspace, turn: turn, source: original.id)
        }
        let first = try #require(current())
        workspace.state.revision += 1
        #expect(current() != first)
        workspace.state.tasks[1].projectEditHistory = nil
        #expect(current() == nil)
        workspace.state.tasks[1] = inquiry
        workspace.state.chats[0].messages[2] = output.displaying("private", until: .now.addingTimeInterval(60))
        #expect(current() == nil)
        workspace.state.chats[0] = chat
        #expect(current() != nil)
        workspace.isConnected = false
        #expect(current() == nil)
    }
}
#endif
