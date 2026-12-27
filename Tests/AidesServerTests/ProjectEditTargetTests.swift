import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditTargetTests {
    private let fm = FileManager.default
    private typealias Target = ProjectEditTarget

    private func project(_ body: (URL, ProjectEditGrant) throws -> Void) throws {
        let temporary = fm.temporaryDirectory.appending(component: "edit-\(UUID())", directoryHint: .isDirectory)
        try fm.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temporary) }
        let root = temporary.appending(component: "project", directoryHint: .isDirectory)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let device = UUID()
        let binding = ProjectEditBinding(revision: UUID(), target: device, folder: "project",
                                         access: .init(mode: .direct, recursive: true, exclusions: ["skip"]))
        let grant = ProjectEditGrant(workspace: UUID(), area: UUID(), project: UUID(), grantor: device,
                                     requester: UUID(), root: try .choose(root, directory: true), binding: binding)
        try body(root, grant)
    }

    @Test func distinctBranchesRoundTripVersionsAndExactText() throws {
        try project { root, grant in
            var targets = [Target]()
            for (name, value) in [
                ("reading/templates", "\u{feff}本地\r\n周报"), ("reading/tests", ""), ("reading", "abc\r\n")
            ] {
                let path = name + "/report.md"
                try fm.createDirectory(at: root.appending(path: name), withIntermediateDirectories: true)
                let data = Data(value.utf8)
                try data.write(to: root.appending(path: path))
                let (target, text) = try Target.read(grant: grant, path: path)
                #expect(target.path.value == path)
                #expect(target.digest == LocalImport.digest(data))
                #expect(Data(text.utf8) == data)
                #expect(target.parents.count == target.path.components.count)
                let restored = try JSONDecoder().decode(Target.self, from: JSONEncoder().encode(target))
                try restored.validate(grant: grant)
                try target.withParent(grant: grant) { fd, leaf in
                    #expect(leaf == "report.md")
                    let identity = try ComponentFilePin.directoryID(fd)
                    #expect(identity == target.parents.last)
                }
                targets.append(target)
            }
            #expect(Set(targets.map(\.parents)).count == 3)
            #expect(try Target.list(grant: grant) == ["reading/"])
            #expect(try Target.list(grant: grant, directory: "reading") ==
                    ["reading/report.md", "reading/templates/", "reading/tests/"])
        }
    }

    @Test func refusesChangedVersionsEvenAtSameSizeOrWithIdenticalBytes() throws {
        try project { root, grant in
            let file = root.appending(path: "report.md")
            try Data("old".utf8).write(to: file)
            let first = try Target.read(grant: grant, path: "report.md").target
            try Data("new".utf8).write(to: file)
            #expect(throws: (any Error).self) { try first.validate(grant: grant) }
            let second = try Target.read(grant: grant, path: "report.md").target
            try Data("new".utf8).write(to: file, options: .atomic)
            #expect(throws: (any Error).self) { try second.validate(grant: grant) }
            #expect(try Data(contentsOf: file) == Data("new".utf8))
        }
    }

    @Test func parentReplacementCannotRetargetVacancyEvenWithBorrowedDescriptor() throws {
        try project { root, grant in
            let directory = root.appending(path: "src")
            let moved = root.deletingLastPathComponent().appending(path: "external")
            try fm.createDirectory(at: directory, withIntermediateDirectories: false)
            let target = try Target.vacant(grant: grant, path: "src/file.txt")
            try target.withParent(grant: grant) { _, _ in
                try fm.moveItem(at: directory, to: moved)
                try fm.createDirectory(at: directory, withIntermediateDirectories: false)
                #expect(throws: (any Error).self) { try target.validate(grant: grant) }
                #expect(throws: (any Error).self) { try target.withParent(grant: grant) { _, _ in } }
            }
            for path in [directory, moved] {
                #expect(try fm.contentsOfDirectory(atPath: path.path).isEmpty)
            }
            let top = try Target.vacant(grant: grant, path: "empty.txt")
            try fm.moveItem(at: root, to: root.deletingLastPathComponent().appending(path: "old"))
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            #expect(throws: (any Error).self) { try top.validate(grant: grant) }
            #expect(throws: (any Error).self) { try Target.list(grant: grant) }
        }
    }

    @Test func unchangedLeafAndParentDoNotMaskAReplacedAncestor() throws {
        try project { root, grant in
            let original = root.appending(path: "a")
            let previous = root.appending(path: "old")
            let folder = original.appending(path: "b")
            let file = folder.appending(path: "note.md")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("same".utf8).write(to: file)
            let target = try Target.read(grant: grant, path: "a/b/note.md").target
            try fm.moveItem(at: original, to: previous)
            try fm.createDirectory(at: original, withIntermediateDirectories: false)
            try fm.moveItem(at: previous.appending(path: "b"), to: folder)
            let replacement = try Target.read(grant: grant, path: target.path.value).target
            #expect(target.pin == replacement.pin)
            #expect(target.parents != replacement.parents)
            #expect(throws: (any Error).self) { try target.validate(grant: grant) }
            #expect(throws: (any Error).self) { try target.withParent(grant: grant) { _, _ in } }
        }
    }

    @Test func vacancyNeverCreatesAncestorsOrOverwritesEquivalentNames() throws {
        try project { root, grant in
            #expect(throws: (any Error).self) { try Target.vacant(grant: grant, path: "new/a.txt") }
            #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
            let vacancy = try Target.vacant(grant: grant, path: "café.md")
            try vacancy.validate(grant: grant)
            let file = root.appending(path: "CAFÉ.md")
            try Data([65]).write(to: file)
            #expect(throws: (any Error).self) { try vacancy.validate(grant: grant) }
            let exact = try #require(Target.list(grant: grant).first)
            let equivalent = exact.utf8.elementsEqual("CAFÉ.md".utf8) ? "CAFE\u{301}.md" : "CAFÉ.md"
            #expect(try Target.read(grant: grant, path: exact).text == "A")
            for alias in ["café.md", equivalent] {
                #expect(throws: (any Error).self) { try Target.read(grant: grant, path: alias) }
                #expect(throws: (any Error).self) { try Target.vacant(grant: grant, path: alias) }
            }
            #expect(try Data(contentsOf: file) == Data([65]))
        }
    }

    @Test func listingAndReadsAreBoundToScopeAndRevision() throws {
        try project { root, grant in
            for name in ["skip", "src"] {
                try fm.createDirectory(at: root.appending(path: name), withIntermediateDirectories: false)
                try Data().write(to: root.appending(path: name + "/file.md"))
            }
            try Data().write(to: root.appending(path: "check.sh"))
            #expect(try Target.list(grant: grant) == ["src/"])
            #expect(throws: (any Error).self) { try Target.list(grant: grant, directory: "skip") }
            #expect(throws: (any Error).self) { try Target.read(grant: grant, path: "skip/file.md") }
            #expect(throws: (any Error).self) { try Target.vacant(grant: grant, path: "skip/a.md") }
            let restricted = ProjectEditGrant(workspace: grant.workspace, area: grant.area, project: grant.project,
                grantor: grant.grantor, requester: grant.requester, root: grant.root,
                binding: .init(revision: UUID(), target: grant.grantor, folder: "project",
                               access: .init(mode: .readOnly, recursive: false)))
            let slot = try Target.vacant(grant: grant, path: "new.md")
            #expect(throws: (any Error).self) { try slot.validate(grant: restricted) }
            #expect(try Target.list(grant: restricted).isEmpty)
            #expect(throws: (any Error).self) { try Target.list(grant: restricted, directory: "src") }
            #expect(throws: (any Error).self) { try Target.read(grant: restricted, path: "src/file.md") }
        }
    }

    @Test func linksAndSpecialObjectsAreNeverReadOrProposedAsVacant() throws {
        try project { root, grant in
            let outside = root.deletingLastPathComponent().appending(path: "outside")
            try Data("private".utf8).write(to: outside)
            try fm.createSymbolicLink(at: root.appending(path: "symlink"), withDestinationURL: outside)
            try fm.createSymbolicLink(at: root.appending(path: "dir"), withDestinationURL: outside.deletingLastPathComponent())
            try fm.linkItem(at: outside, to: root.appending(path: "hardlink"))
            try #require(mkfifo(root.appending(path: "pipe").path, 0o600) == 0)
            #expect(try Target.list(grant: grant).isEmpty)
            for path in ["dir/outside", "pipe", "symlink", "hardlink"] {
                #expect(throws: (any Error).self) { try Target.read(grant: grant, path: path) }
                #expect(throws: (any Error).self) { try Target.vacant(grant: grant, path: path) }
            }
            #expect(throws: (any Error).self) { try Target.list(grant: grant, directory: "dir") }
            #expect(try Data(contentsOf: outside) == Data("private".utf8))
        }
    }

    @Test func completeReadAtHardLimitRejectsLargerOrBinaryFiles() throws {
        try project { root, grant in
            let file = root.appending(path: "text")
            let data = Data(repeating: 65, count: ProjectEditBudget.hardFileBytes)
            try data.write(to: file)
            let (target, text) = try Target.read(grant: grant, path: "text")
            #expect(target.digest == LocalImport.digest(data))
            #expect(Data(text.utf8) == data)
            for bytes in [data + Data([65]), Data([0xFF]), Data([65, 0]), Data([1, 2, 3])] {
                try bytes.write(to: file)
                #expect(throws: (any Error).self) { try Target.read(grant: grant, path: "text") }
            }
        }
    }
}
