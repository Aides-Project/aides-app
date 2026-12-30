import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditRelocationTests {
    private typealias Tool = ProjectEditToolGatewayTests.Tool
    private let fm = FileManager.default

    private func command(_ tool: Tool, from path: String, to destination: String? = nil) throws -> ProjectToolEdit {
        try ProjectToolEdit(input: .init(kind: destination == nil ? .delete : .move, name: path, destination: destination),
                            source: ProjectEditTarget.read(grant: tool.grant, path: path).target,
                            destination: destination.map { try ProjectEditTarget.vacant(grant: tool.grant, path: $0) })
    }

    private func approve(_ plan: ProjectEditPlan, count: Int) -> ProjectEditDecision {
        .init(id: plan.id, fingerprint: plan.fingerprint, sequence: plan.sequence,
              selected: plan.items.prefix(count).map(\.id))
    }

    private func verifyOriginal(_ original: ComponentFilePin, now pin: ComponentFilePin,
                                bytes: Data, recovery: Bool) throws {
        var result = Data()
        for start in stride(from: 0, to: pin.size, by: 256 << 10) {
            result += try pin.chunk(start..<min(pin.size, start + (256 << 10)), recovery: recovery)
        }
        #expect(result == bytes)
        try pin.withParent(recovery: recovery) { fd in
            let info = try FileSaveDisk.pinnedInfo(fd, pin)
            #expect(original.version?.hasPrefix(FileSaveDisk.stamp(info) + ":") == true)
            #expect(info.st_mode & 0o777 == 0o640)
        }
        let path = pin.root.appending(path: try #require(pin.name)).path
        var marker: UInt8 = 0
        let read = getxattr(path, "dev.aides.relocation", &marker, 1, 0, XATTR_NOFOLLOW)
        #expect(read == 1 && marker == 9)
    }

    @Test func pairedRequestRequiresApprovalAndRetainsBothOriginalObjects() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let source = f.folder.appending(path: "notes/day.md")
        let output = f.folder.appending(path: "archive/day.md")
        let obsolete = f.folder.appending(path: "old.md")
        let retained = f.folder.appending(path: "keep.md")
        for file in [source, output] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
        }
        let text = Data("\u{feff}阅读\r\n原有草稿".utf8)
        let large = Data(String(repeating: "one\r\n", count: 53_000).utf8)
        try text.write(to: source)
        try large.write(to: obsolete)
        try Data().write(to: retained)
        for file in [source, obsolete] {
            var marker: UInt8 = 9
            try #require(chmod(file.path, 0o640) == 0)
            try #require(setxattr(file.path, "dev.aides.relocation", &marker, 1, 0, XATTR_NOFOLLOW) == 0)
        }

        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .move, name: "notes/day.md", destination: "archive/day.md"), .init(kind: .delete, name: "old.md"), .init(kind: .delete, name: "keep.md")], requiresReview: true))
        let move = try command(tool, from: "notes/day.md", to: "archive/day.md")
        let delete = try command(tool, from: "old.md")
        let keep = try command(tool, from: "keep.md")
        await #expect(throws: ApprovalWait.self) { try await tool.execute([move, delete, keep]) }
        let pending = try await tool.batch()
        #expect(pending.receipts.isEmpty && pending.selected == nil)
        #expect(try Data(contentsOf: source) == text)
        #expect(try Data(contentsOf: obsolete) == large)
        #expect(!fm.fileExists(atPath: output.path))

        let decision = approve(pending.plan, count: 2)
        let approved = try await tool.batch(decision)
        #expect(approved.requester == f.peer && approved.approver == f.owner && !approved.automatic)
        #expect(approved.plan.items.map(\.status) == [.verified, .verified, .denied])
        let ids = approved.plan.items.map(\.id)
        let moved = try #require(approved.receipts[ids[0]])
        let deleted = try #require(approved.receipts[ids[1]])
        #expect(moved.order < deleted.order && moved.recovery == nil && deleted.pin == nil)
        #expect(approved.receipts[ids[2]] == nil)
        for record in [moved, deleted] {
            let start = try #require(record.verifiedAt)
            let end = try #require(record.expires)
            #expect(end.timeIntervalSince(start) >= 86_400)
        }
        try verifyOriginal(#require(move.source.local?.pin), now: #require(moved.pin), bytes: text, recovery: false)
        try verifyOriginal(#require(delete.source.local?.pin), now: #require(deleted.recovery), bytes: large, recovery: true)
        #expect(!fm.fileExists(atPath: source.path))
        #expect(!fm.fileExists(atPath: obsolete.path))
        #expect(try Data(contentsOf: output) == text)
        try keep.source.validate(grant: tool.grant)
        #expect(try await tool.batch() == approved)

        // Re-delivery must not move or remove files created after approval.
        try text.write(to: obsolete)
        try text.write(to: source)
        #expect(try await tool.batch(decision) == approved)
        #expect(try Data(contentsOf: obsolete) == text)
        #expect(try Data(contentsOf: source) == text)
    }

    @Test(arguments: ["occupied", "ancestor", "replacement", "link", "revoked"])
    func staleApprovalCannotMoveOrDelete(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let dir = f.folder.appending(path: "archive")
        let source = f.folder.appending(path: "note.md")
        let output = dir.appending(path: "note.md")
        let old = f.folder.appending(path: "old.md")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        try Data("before".utf8).write(to: source)
        try Data().write(to: old)
        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .move, name: "note.md", destination: "archive/note.md"), .init(kind: .delete, name: "old.md")], requiresReview: true))
        let commands = try [command(tool, from: "note.md", to: "archive/note.md"), command(tool, from: "old.md")]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let batch = try await tool.batch()
        let decision = approve(batch.plan, count: 2)
        let other = Data("other".utf8)
        switch change {
        case "occupied":
            try other.write(to: output)
        case "ancestor":
            try fm.moveItem(at: dir, to: f.folder.appending(path: "moved"))
            try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        case "replacement":
            try Data().write(to: old, options: .atomic)
        case "link":
            try fm.linkItem(at: source, to: f.folder.appending(path: "alias.md"))
        default:
            _ = try await f.service.store.update { state in
                try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                    previous: batch.grant.binding.revision, root: nil, access: nil, workspace: f.service.host.directory)
            }
        }
        await #expect(throws: (any Error).self) { try await tool.batch(decision) }
        #expect(try Data(contentsOf: source) == Data("before".utf8))
        #expect(try Data(contentsOf: old).isEmpty)
        if change == "occupied" { #expect(try Data(contentsOf: output) == other) }
        else { #expect(!fm.fileExists(atPath: output.path)) }
        #expect(try await tool.batch().receipts.isEmpty)
    }
}

extension ProjectEditRelocationTests {
    enum Interruption: CaseIterable { case clean, occupiedSource, replacedObject }

    /// Stop after the actual rename, without publishing a final receipt.
    /// A new journal lease must be able to infer both ends, never replay.
    @Test(arguments: [false, true], Interruption.allCases)
    func recoveryRequiresBothEnds(_ deletion: Bool, _ stop: Interruption) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = f.folder.appending(path: "from.md")
        let bytes = Data("pre-existing changes\r\n".utf8)
        try bytes.write(to: original)
        let tool = try await Tool(f, directive: deletion ? .files(.delete, ["from.md"]) : .init(changes: [.init(kind: .move, name: "from.md", destination: "to.md")], requiresReview: true))
        let proposed = try command(tool, from: "from.md", to: deletion ? nil : "to.md")
        await #expect(throws: ApprovalWait.self) { try await tool.execute([proposed]) }
        let state = await f.service.store.snapshot()
        let grant = tool.grant
        let workspace = f.service.host.directory
        let renamed = try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace,
                                                   create: false) { journal -> URL in
            var batch = try #require(try journal.batches().first)
            let decision = approve(batch.plan, count: 1)
            try state.requirePairedDevice(f.owner)
            try batch.authorize(decision, device: f.owner)
            try journal.saveBatch(&batch)
            let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: workspace)
            let dispatch = try witness.prepare(operation: batch.plan.id, order: journal.nextEditOrder())
            batch.setStatus(0, .dispatched, receipt: dispatch)
            try journal.saveBatch(&batch)
            try FileSaveDisk.commitLock.withLock {
                try dispatch.storage.withParent(recovery: true) { storage in
                    try ProjectEditRelocation.commit(item: witness.item, source: witness.source,
                        destination: witness.destination, grant: grant, storage: storage, slot: witness.slot) {
                        let run = try #require(state.runs.first { $0.id == batch.plan.run })
                        let request = try #require(state.context.requests[run.id])
                        let intent = try #require(request.editIntent)
                        let current = try intent.validate(request: request, run: run, state: state, workspace: workspace)
                        try #require(current == grant)
                        try witness.unchanged(dispatch)
                    }
                }
            }
            return deletion ? dispatch.storage.root.appending(path: witness.slot) : f.folder.appending(path: "to.md")
        }
        let path = try #require(renamed)
        if stop == .occupiedSource { try bytes.write(to: original) }
        if stop == .replacedObject { try bytes.write(to: path, options: .atomic) }
        let reconciled = try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace,
                                                       create: false) { journal in
            try tool.gateway.editBatches(project: grant.project, state: state, journal: journal)
        }
        let batch = try #require(reconciled?.first)
        let receipt = try #require(batch.receipts.values.first)
        #expect(receipt.status == (stop == .clean ? .verified : .unknown))
        #expect((receipt.expires != nil) == (stop == .clean))
        #expect((receipt.recovery != nil) == (stop == .clean && deletion))
        #expect((receipt.pin != nil) == (stop == .clean && !deletion))
        #expect(try Data(contentsOf: path) == bytes)
        #expect(fm.fileExists(atPath: original.path) == (stop == .occupiedSource))
        #expect(try await tool.batch() == batch)
    }
}
