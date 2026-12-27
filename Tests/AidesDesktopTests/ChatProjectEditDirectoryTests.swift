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
}
