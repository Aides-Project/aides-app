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
