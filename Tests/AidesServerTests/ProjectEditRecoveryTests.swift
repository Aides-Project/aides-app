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
        try vault.preflight(root: f.project, sizes: [4096, 4096])
        #expect(throws: (any Error).self) { try vault.preflight(root: f.project, sizes: [4096, 4097]) }
        _ = try vault.reserve(operation: operation, item: first, root: f.project, bytes: 4096)
        #expect(throws: (any Error).self) { try vault.preflight(root: f.project, sizes: [1, 1]) }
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

    @Test func dependencySurvivesExpiryUntilTheLastDependentAndUncertainLeaseFinish() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let first = UUID(), second = UUID(), third = UUID()
        let folder = try f.vault.reserve(operation: UUID(), item: first, root: f.project, bytes: 1 << 20)
        let before = Data(repeating: 65, count: 1 << 20)
        let pin = try f.install(before, first, in: folder)
        let start = Date.now
        let end = try f.vault.verify(item: first, saved: pin, at: start)
        _ = try f.vault.reserve(operation: UUID(), item: second, root: f.project, bytes: 1, dependencies: [first])
        let later = try f.vault.verify(item: second, saved: nil, at: start.addingTimeInterval(3600))
        try f.vault.purgeExpired(now: end)
        #expect(try pin.chunk(0..<16, recovery: true) == before.prefix(16))
        _ = try f.vault.reserve(operation: UUID(), item: third, root: f.project, bytes: 1,
                                dependencies: [second], now: end)
        try f.vault.purgeExpired(now: later)
        #expect(try pin.chunk(0..<16, recovery: true) == before.prefix(16))
        try f.vault.abandon(item: third)
        try f.vault.purgeExpired(now: later)
        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
        #expect(try f.vault.deadline(item: first) == nil)
        #expect(try f.vault.deadline(item: second) == nil)
    }

    @Test func inverseSwapsTransferOwnershipWithoutRenewingThePredecessor() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let first = UUID(), inverse = UUID()
        let folder = try f.vault.reserve(operation: UUID(), item: first, root: f.project, bytes: 16)
        let pin = try f.install(Data("before".utf8), first, in: folder)
        let start = Date.now
        let firstEnd = try f.vault.verify(item: first, saved: pin, at: start)
        _ = try f.vault.reserve(operation: UUID(), item: inverse, root: f.project, bytes: 16,
                                dependencies: [first])
        let file = f.project.root.appending(path: "version.txt")
        try Data("after".utf8).write(to: file)
        let swapped = try folder.withParent(recovery: true) { fd in
            let name = try #require(pin.name)
            try #require(renameatx_np(fd, name, AT_FDCWD, file.path, UInt32(RENAME_SWAP)) == 0)
            return try folder.child(name, at: fd)
        }
        let secondEnd = try f.vault.verify(item: inverse, saved: swapped, at: start.addingTimeInterval(600))
        #expect(try f.vault.saved(item: first) == nil)
        #expect(try f.vault.saved(item: inverse) == swapped)
        #expect(try f.vault.deadline(item: first) == firstEnd)
        try f.vault.purgeExpired(now: firstEnd)
        #expect(try swapped.chunk(0..<5, recovery: true) == Data("after".utf8))
        try f.vault.purgeExpired(now: secondEnd)
        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
        #expect(try Data(contentsOf: file) == Data("before".utf8))
    }

    @Test func cleanupOnlyRemovesTheExactVerifiedVersion() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let changed = UUID(), intact = UUID(), pending = UUID(), operation = UUID()
        let data = Data("exact".utf8)
        let folder = try f.vault.reserve(operation: operation, item: changed, root: f.project, bytes: 5)
        _ = try f.vault.reserve(operation: operation, item: intact, root: f.project, bytes: 5)
        _ = try f.vault.reserve(operation: operation, item: pending, root: f.project, bytes: 5)
        let old = try f.install(data, changed, in: folder)
        let good = try f.install(data, intact, in: folder)
        let uncertain = try f.install(data, pending, in: folder)
        _ = try f.vault.verify(item: changed, saved: old, at: .now)
        let end = try f.vault.verify(item: intact, saved: good, at: .now)
        let replacement = folder.root.appending(path: try #require(old.name))
        try data.write(to: replacement, options: .atomic)
        #expect(throws: (any Error).self) { try f.vault.saved(item: changed) }
        try f.vault.purgeExpired(now: end)
        #expect(try Data(contentsOf: replacement) == data)
        #expect(try uncertain.chunk(0..<5, recovery: true) == data)
        #expect(try f.vault.deadline(item: changed) != nil)
        #expect(try f.vault.deadline(item: intact) == nil)
        let name = try #require(good.name)
        #expect(!FileManager.default.fileExists(atPath: folder.root.appending(path: name).path))
    }

    @Test func orphanCleanupRequiresBothAnExactStagedInodeAndAResolvedLedger() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let operation = UUID(), orphan = UUID(), uncertain = UUID(), replacement = UUID()
        let start = Date.now
        let folder = try f.vault.reserve(operation: operation, item: orphan, root: f.project, bytes: 5, now: start)
        for id in [uncertain, replacement] {
            _ = try f.vault.reserve(operation: operation, item: id, root: f.project, bytes: 5, now: start)
        }
        let data = Data("draft".utf8)
        for id in [orphan, uncertain, replacement] {
            let pin = try f.install(data, id, in: folder)
            try f.vault.stage(item: id, pin: pin)
        }
        func url(_ id: UUID) -> URL { folder.root.appending(path: id.uuidString + ".txt") }
        try data.write(to: url(replacement), options: .atomic)
        let end = start.addingTimeInterval(86_400)
        try f.vault.purgeExpired(now: end)
        #expect(try Data(contentsOf: url(orphan)) == data)
        try f.vault.purgeExpired(now: end, holding: [uncertain])
        #expect(!FileManager.default.fileExists(atPath: url(orphan).path))
        #expect(try Data(contentsOf: url(uncertain)) == data)
        #expect(try Data(contentsOf: url(replacement)) == data)
    }

    @Test func unresolvedReceiptBlocksExpiryEvenAfterLocalVerification() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let id = UUID()
        let folder = try f.vault.reserve(operation: UUID(), item: id, root: f.project, bytes: 0)
        let pin = try f.install(Data(), id, in: folder)
        let end = try f.vault.verify(item: id, saved: pin, at: .now)
        try f.vault.purgeExpired(now: end, holding: [id])
        #expect(try f.vault.deadline(item: id) == end)
        try f.vault.purgeExpired(now: end, holding: [])
        #expect(try f.vault.deadline(item: id) == nil)
        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
    }

    @Test func differentVolumeIsRejectedBeforeAnySlotIsCreated() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        // Use the read-only directory identity of macOS devfs as an actual
        // volume boundary. No device is opened and no directory is listed.
        let dev = try ComponentFilePin.choose(URL(fileURLWithPath: "/dev"), directory: true)
        try #require(dev.identity.split(separator: ":").first != f.project.identity.split(separator: ":").first)
        #expect(throws: (any Error).self) {
            try f.vault.reserve(operation: UUID(), item: UUID(), root: dev, bytes: 1)
        }
        let recovery = f.folder.appending(path: "Projects/.aides-edit-recovery")
        #expect(!FileManager.default.fileExists(atPath: recovery.path))
    }

    @Test func periodicJournalCleanupChecksIndexIntegrityBeforeDeleting() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let id = UUID(), origin = Date.now.addingTimeInterval(-90_000)
        let folder = try f.vault.reserve(operation: UUID(), item: id, root: f.project, bytes: 1, now: origin)
        let pin = try f.install(Data([65]), id, in: folder)
        _ = try f.vault.verify(item: id, saved: pin, at: origin)
        let gateway = OperationGateway(registry: .init(workspace: f.folder))
        try ProjectEditJournal.access(directory: f.folder, workspace: f.workspace, create: true) { journal in
            let name = "retention-v1.index"
            let original = try ProjectEditJournal.access(
                directory: f.folder, workspace: f.workspace, create: false, section: .recovery
            ) { index in
                let bytes = try #require(try index.readData(name))
                var corrupt = bytes
                corrupt[corrupt.count - 1] ^= 1
                try index.saveData(corrupt, name: name, inserting: false)
                return bytes
            }
            #expect(throws: (any Error).self) { try journal.purgeExpired(using: gateway) }
            #expect(try pin.chunk(0..<1, recovery: true) == Data([65]))
            try ProjectEditJournal.access(directory: f.folder, workspace: f.workspace,
                                          create: false, section: .recovery) { index in
                try index.saveData(try #require(original), name: name, inserting: false)
            }
            try journal.purgeExpired(using: gateway)
            #expect(!FileManager.default.fileExists(atPath: folder.root.path))
        }
    }

    @Test func restoringADeletionConsumesItsSlotAndRedoGetsAnIndependentLease() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let deletion = UUID(), undo = UUID(), redo = UUID()
        let original = try f.vault.reserve(operation: UUID(), item: deletion, root: f.project, bytes: 5)
        let bytes = Data("draft".utf8)
        let pin = try f.install(bytes, deletion, in: original)
        let start = Date.now
        let deadline = try f.vault.verify(item: deletion, saved: pin, at: start)
        _ = try f.vault.reserve(operation: UUID(), item: undo, root: f.project, bytes: 5,
                                dependencies: [deletion])
        let file = f.project.root.appending(path: "restored.txt")
        try original.withParent(recovery: true) { fd in
            let name = try #require(pin.name)
            try #require(renameatx_np(fd, name, AT_FDCWD, file.path, UInt32(RENAME_EXCL)) == 0)
        }
        _ = try f.vault.verify(item: undo, saved: nil, at: start.addingTimeInterval(10))
        #expect(try f.vault.saved(item: deletion) == nil)
        #expect(try Data(contentsOf: file) == bytes)
        let folder = try f.vault.reserve(operation: UUID(), item: redo, root: f.project, bytes: 5, dependencies: [undo])
        let redoPin = try folder.withParent(recovery: true) { fd in
            let name = redo.uuidString + ".txt"
            try #require(renameatx_np(AT_FDCWD, file.path, fd, name, UInt32(RENAME_EXCL)) == 0)
            return try folder.child(name, at: fd)
        }
        let end = try f.vault.verify(item: redo, saved: redoPin, at: start.addingTimeInterval(20))
        try f.vault.purgeExpired(now: deadline)
        #expect(try f.vault.saved(item: redo, now: deadline) == redoPin)
        #expect(try redoPin.chunk(0..<5, recovery: true) == bytes)
        try f.vault.purgeExpired(now: end)
        #expect(!FileManager.default.fileExists(atPath: folder.root.path))
    }
}
