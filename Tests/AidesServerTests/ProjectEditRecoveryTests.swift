import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditRecoveryTests {
    private struct Fixture {
        let workspace = UUID()
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project: ComponentFilePin

        init() throws {
            let root = folder.appending(path: "project")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            project = try .choose(root, directory: true)
        }

        var vault: ProjectEditRecovery { ProjectEditRecovery(directory: folder, workspace: workspace) }
        func cleanup() { try? FileManager.default.removeItem(at: folder) }

        func install(_ bytes: Data, _ item: UUID, in recovery: ComponentFilePin) throws -> ComponentFilePin {
            let name = item.uuidString + ".txt"
            try bytes.write(to: recovery.root.appending(path: name), options: .withoutOverwriting)
            return try recovery.withParent(recovery: true) { try recovery.child(name, at: $0) }
        }
    }

    @Test func eachLeaseStartsAtVerificationAndReplayCannotRenewIt() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let start = Date(timeIntervalSinceReferenceDate: 500_000)
        let operation = UUID(), first = UUID(), second = UUID()
        for id in [first, second] {
            _ = try f.vault.reserve(operation: operation, item: id, root: f.project, bytes: 6, now: start)
            #expect(try f.vault.deadline(item: id) == nil)
        }
        let dayLater = start.addingTimeInterval(86_400)
        let later = dayLater.addingTimeInterval(120)
        let a = try f.vault.verify(item: first, saved: nil, at: dayLater)
        let b = try f.vault.verify(item: second, saved: nil, at: later)
        #expect(a == dayLater.addingTimeInterval(86_400))
        #expect(b == later.addingTimeInterval(86_400))
        #expect(try f.vault.verify(item: first, saved: nil, at: later) == a)
        #expect(throws: (any Error).self) { try f.vault.abandon(item: first) }
        #expect(throws: (any Error).self) {
            try f.vault.reserve(operation: operation, item: UUID(), root: f.project, bytes: 6,
                                dependencies: [first], now: a)
        }
    }

    @Test func quotaCountsPendingAndCommittedAndRejectsBeforeTouchingTheProject() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let vault = ProjectEditRecovery(directory: f.folder, workspace: f.workspace, quota: 8_192)
        let operation = UUID(), first = UUID(), second = UUID()
        _ = try vault.reserve(operation: operation, item: first, root: f.project, bytes: 4096)
        _ = try vault.reserve(operation: operation, item: second, root: f.project, bytes: 4096)
        _ = try vault.verify(item: first, saved: nil, at: .now)
        #expect(throws: (any Error).self) {
            try vault.reserve(operation: operation, item: UUID(), root: f.project, bytes: 1)
        }
        try vault.abandon(item: second)
        _ = try vault.reserve(operation: operation, item: UUID(), root: f.project, bytes: 4096)
        let full = ProjectEditRecovery(directory: f.folder, workspace: f.workspace, headroom: UInt64.max)
        #expect(throws: (any Error).self) {
            try full.reserve(operation: operation, item: UUID(), root: f.project, bytes: 0)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.project.root.path).isEmpty)
    }

    @Test func rejectAdoptingAnotherItemsSlotOrAbandoningAnUncertainOriginal() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let first = UUID(), second = UUID(), operation = UUID()
        let folder = try f.vault.reserve(operation: operation, item: first, root: f.project, bytes: 4)
        _ = try f.vault.reserve(operation: operation, item: second, root: f.project, bytes: 4)
        let pin = try f.install(Data("line".utf8), first, in: folder)
        #expect(throws: (any Error).self) { try f.vault.verify(item: second, saved: pin, at: .now) }
        #expect(throws: (any Error).self) { try f.vault.verify(item: first, saved: nil, at: .now) }
        #expect(throws: (any Error).self) { try f.vault.abandon(item: first) }
        #expect(throws: (any Error).self) { try ComponentFilePin.choose(folder.root, directory: true) }
        #expect(try pin.chunk(0..<4, recovery: true) == Data("line".utf8))
        let deadline = try f.vault.verify(item: first, saved: pin, at: .now)
        #expect(try f.vault.saved(item: first) == pin)
        #expect(try f.vault.saved(item: first, now: deadline) == nil)
    }
}
