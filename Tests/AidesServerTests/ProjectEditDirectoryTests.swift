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
