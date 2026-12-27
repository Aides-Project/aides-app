import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditDirectoryTests {
    private let fm = FileManager.default

    @Test func directoryVacancyPinsOnlyExistingAncestors() throws {
        let root = fm.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let device = UUID()
        let grant = ProjectEditGrant(workspace: UUID(), area: UUID(), project: UUID(), grantor: device,
            requester: UUID(), root: try .choose(root, directory: true),
            binding: .init(revision: UUID(), target: device, folder: "project",
                           access: .init(mode: .direct, recursive: true, exclusions: ["skip"])))
        let existing = root.appending(path: "existing")
        try fm.createDirectory(at: existing, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: root.appending(path: "link"), withDestinationURL: existing)
        for bad in ["skip/a", "existing", "EXISTING/a", "../a", "link/b", "existing/check.sh"] {
            #expect(throws: (any Error).self) { try ProjectEditTarget.directoryVacancy(grant: grant, path: bad) }
        }
        let vacancy = try ProjectEditTarget.directoryVacancy(grant: grant, path: "existing/a/b")
        #expect(vacancy.directoryPaths == ["existing/a", "existing/a/b"])
        try vacancy.validate(grant: grant)
        #expect(try fm.contentsOfDirectory(atPath: existing.path).isEmpty)
        #expect(throws: (any Error).self) { try vacancy.withParent(grant: grant) { _, _ in } }
        try fm.createDirectory(at: existing.appending(path: "a"), withIntermediateDirectories: false)
        #expect(throws: (any Error).self) { try vacancy.validate(grant: grant) }
    }
}

extension ProjectEditDirectoryTests {
    @Test func privateDirectoryStageNeverRemovesUnexpectedChildrenOrReplacements() throws {
        let root = fm.temporaryDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let leaf = root.appending(path: "a/b")
        let hidden = leaf.appending(path: ".other")
        let anchor = try ComponentFilePin.choose(root, directory: true)
        try anchor.withParent { fd in
            let staged = try ProjectEditDirectory.stage(["a", "b"], in: fd)
            #expect(staged.identities.count == 2)
            try Data("other".utf8).write(to: hidden)
            #expect(throws: (any Error).self) { try staged.removeEmpty(in: fd, check: {}) }
            #expect(try Data(contentsOf: hidden) == Data("other".utf8))
            try fm.moveItem(at: leaf, to: root.appending(path: "moved"))
            try fm.createDirectory(at: leaf, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) { try staged.removeEmpty(in: fd, check: {}) }
            #expect(fm.fileExists(atPath: leaf.path))
            let other = try ProjectEditDirectory.stage(["x", "y", "z"], in: fd)
            #expect(throws: (any Error).self) {
                try other.removeEmpty(in: fd) { throw CancellationError() }
            }
            try other.validate(in: fd)
            try other.removeEmpty(in: fd, check: {})
            #expect(!fm.fileExists(atPath: root.appending(path: "x").path))
        }
    }
}

extension ProjectEditDirectoryTests {
    @Test func directoryReadOnlyProjectionPreservesReviewedLevels() throws {
        let levels = ["a", "a/b"]
        let summary = ProjectEditFile(id: UUID(), operation: UUID(), order: 1, kind: .create, name: "a/b",
            destination: nil, status: .verified, reason: nil, added: nil, removed: nil, undone: false,
            canUndo: true, canRedo: false, expires: .now, action: .apply, directoryPaths: levels)
        let projected = ProjectEditProjection(file: summary, before: nil, after: nil).readOnly()
        #expect(!projected.file.canUndo)
        #expect(projected.file.directoryPaths == levels)
    }
}

extension ProjectEditDirectoryTests {
    @Test func onlyExplicitSingleFolderRequestsCanAddMissingAncestors() throws {
        for prompt in ["请新建目录 reading/weekly", "Create folder reading/weekly.", "Please make a directory reading/weekly"] {
            let intent = try #require(ProjectEditDirective.requestedDirectory(prompt))
            #expect(intent.directoryPath == "reading/weekly")
            #expect(intent.requiresReview)
            #expect(intent.changes.count == 1)
        }
        for prompt in ["Create weekly/report.md", "How to create folder weekly", "Please make a directory ../b",
                       "请新建目录 a/../b", "请创建目录 a 并创建 b.md", "新建文件 a/b.md", "Create folder a/check.sh"] {
            #expect(ProjectEditDirective.requestedDirectory(prompt) == nil)
        }
    }
}
