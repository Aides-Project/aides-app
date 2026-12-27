import AidesCore
import Foundation
import Testing
@testable import AidesDesktop

struct ChatProjectEditDirectoryTests {
    private let target = "existing/reading/weekly"
    private let levels = ["existing/reading", "existing/reading/weekly"]

    private func item(_ status: ProjectEditStatus = .verified, paths: [String]? = nil,
                      kind: ProjectEditKind = .create, action: ProjectEditDirection = .apply,
                      undone: Bool = false, operation: UUID = UUID(), reason: String? = nil) -> ProjectEditFile {
        let allowed = status == .verified && reason == nil
        return .init(id: UUID(), operation: operation, order: 1, kind: kind, name: target,
                     destination: nil, status: status, reason: reason, added: paths == nil ? 4 : nil,
                     removed: paths == nil ? 3 : nil, undone: undone, canUndo: allowed && !undone,
                     canRedo: allowed && undone, expires: .distantFuture, action: action, directoryPaths: paths)
    }

    private func result(_ files: [ProjectEditFile], reviews: [ProjectEditReview] = []) -> ProjectEditResults {
        .init(run: UUID(), chat: UUID(), area: UUID(), project: UUID(), target: UUID(), binding: UUID(),
              revision: 1, files: files, reviews: reviews)
    }

    @Test func onlyACompleteChainOfMissingLevelsCanBeReviewed() throws {
        let folder = item(.pending, paths: levels)
        try result([folder]).validateDirectoryEdits()
        try result([item(.pending, paths: [target], kind: .delete, action: .undo)]).validateDirectoryEdits()
        for bad in [[], ["/tmp", target], ["existing", target], ["existing/READING", target],
                    [target, target], ["existing/reading"], ["existing/../reading", target]] {
            let malformed = result([item(.pending, paths: bad)])
            #expect(throws: (any Error).self) { try malformed.validateDirectoryEdits() }
        }
        for rows in [[item(.pending, paths: levels, kind: .delete)], [item(paths: levels, kind: .modify)],
                     [folder, item(.pending, operation: folder.operation)]] {
            let malformed = result(rows)
            #expect(throws: (any Error).self) { try malformed.validateDirectoryEdits() }
        }
    }

    @Test func countsVerifiedLevelsOnlyAndKeepsExistingFileStats() throws {
        let oldData = try JSONEncoder().encode(item())
        #expect(!String(decoding: oldData, as: UTF8.self).contains("directoryPaths"))
        let oldFile = try JSONDecoder().decode(ProjectEditFile.self, from: oldData)
        let folder = item(paths: levels)
        let mixed = result([oldFile, folder])
        try mixed.validateDirectoryEdits()
        let reading = EditReading(mixed.files)
        #expect(reading.hasDirectories && !reading.directoryOnly)
        #expect(reading.active == 1 && reading.createdFolders == 2)
        #expect(reading.totals == .init(added: 4, removed: 3))
        #expect(EditReading.status(folder) == nil)
        let only = EditReading([folder])
        #expect(only.directoryOnly && only.active == 0 && only.totals == nil)
        #expect(only.title == ccText("Created 2 folders", "已创建 2 个文件夹"))
        let undone = EditReading([item(paths: levels, undone: true)])
        #expect(undone.fullyUndone && undone.undone == 0 && undone.undoneFolders == 2)
        for status in [ProjectEditStatus.pending, .denied, .dispatched, .unknown, .failed, .conflict] {
            let incomplete = EditReading([item(status, paths: levels)])
            #expect(incomplete.createdFolders == 0 && incomplete.active == 0 && incomplete.incomplete == 1)
        }
    }

    @Test func decisionsAndUndoReferToOneOperationForAllLevels() throws {
        let folder = item(.pending, paths: levels)
        let review = ProjectEditReview(id: folder.operation, fingerprint: String(repeating: "a", count: 64),
                                       sequence: 1, expires: .distantFuture, selected: [folder.id], action: .apply)
        let pending = result([folder], reviews: [review])
        #expect(pending.editDecision(review, selection: [folder.id]) ==
                .decision(.init(revision: 1, id: review.id, fingerprint: review.fingerprint,
                                sequence: 1, selected: [folder.id])))
        #expect(pending.editDecision(review, selection: []) != nil)
        #expect(pending.editDecision(review, selection: [UUID()]) == nil)
        #expect(pending.reversal(.undo, items: [folder.id]) == nil)

        let created = item(paths: levels)
        let confirmed = result([created])
        #expect(confirmed.reversal(.undo, items: [created.id]) != nil)
        #expect(confirmed.reversal(.redo, items: [created.id]) == nil)
        let subject = confirmed.editSubject([created.id], focused: nil)
        #expect(subject == confirmed.editSubject([created.id], focused: created))
        #expect(subject == ccText("folder creation existing/reading, existing/reading/weekly",
                                  "创建文件夹 existing/reading，existing/reading/weekly"))
        let undone = item(paths: levels, undone: true)
        #expect(result([undone]).reversal(.redo, items: [undone.id]) != nil)
        let blocked = item(paths: levels, reason: "conflict")
        #expect(result([blocked]).reversal(.undo, items: [blocked.id]) == nil)
    }
}

#if DEBUG
import AppKit

extension ChatProjectEditActionTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_EDIT_ACTION_WINDOWS"] != nil),
          .timeLimit(.minutes(1)))
    func folderReviewShowsAllLevelsAndDecidesOnce() async throws {
        let path = try #require(ProcessInfo.processInfo.environment["AIDES_EDIT_ACTION_WINDOWS"])
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let fixture = EditActionFixture()
        let id = UUID()
        let levels = ["reading", "reading/weekly"]
        func folder(_ status: ProjectEditStatus, undone: Bool = false) -> ProjectEditFile {
            .init(id: id, operation: fixture.operation, order: 1, kind: .create, name: "reading/weekly",
                  destination: nil, status: status, reason: nil, added: nil, removed: nil, undone: undone,
                  canUndo: status == .verified && !undone, canRedo: undone, expires: fixture.deadline,
                  action: .apply, directoryPaths: levels)
        }
        let peer = EditActionPeer(initial: fixture.result([folder(.pending)]),
                                  updated: fixture.result([folder(.verified)], revision: 9))
        EditActionTransport.peer = peer
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [EditActionTransport.self]
        let transport = URLSession(configuration: config)
        let workspace = Workspace()
        workspace.testingAppleRegistry = { AppleServiceRegistry([], session: { .interactive }, permits: { _, _ in false }) }
        defer {
            try? workspace.authenticated().requests?.invalidate()
            workspace.files.stop()
            transport.invalidateAndCancel()
            EditActionTransport.peer = nil
        }
        let chat = try fixture.open(workspace, transport: transport)
        let host = ChatTimelineFixture(workspace: workspace, chat: chat, width: 540, height: 800)
        defer { host.window.close() }
        try await host.waitForElement { $0.accessibilityIdentifier?() == "edit-folder-levels" }
        try await host.press("edit-review-\(fixture.operation)")
        try await host.settle { host.window.attachedSheet != nil }
        #expect(peer.posts.isEmpty)
        try await pressSheet(host, id: "edit-confirm-review", capture: output.appending(path: "folder-review.png"))
        try await host.waitForElement { $0.accessibilityIdentifier?() == "edit-undo" }
        #expect(peer.posts.count == 1)
        guard case .decision(let request) = peer.posts.first else { throw ServerError.invalidResponse }
        #expect(request.selected == [id] && request.id == fixture.operation)
        try host.capture(to: output.appending(path: "folder-created.png"))
        peer.updated = fixture.result([folder(.verified, undone: true)], revision: 10)
        try await host.press("edit-undo")
        try await host.waitForElement { $0.accessibilityIdentifier?() == "edit-redo" }
        #expect(peer.posts.count == 2)
        guard case .reverse(let reversal) = peer.posts.last else { throw ServerError.invalidResponse }
        #expect(reversal.selected == [id] && reversal.action == .undo)
    }
}
#endif
