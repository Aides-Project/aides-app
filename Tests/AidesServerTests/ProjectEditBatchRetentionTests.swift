import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditBatchRetentionTests {
    private struct Project {
        let folder: URL
        let workspace: URL
        let grant: ProjectEditGrant
        let chat = UUID()
        var vault: ProjectEditRecovery { .init(directory: workspace, workspace: grant.workspace) }

        init() throws {
            folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            let root = folder.appending(path: "files", directoryHint: .isDirectory)
            workspace = folder.appending(path: "workspace", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
            let target = UUID()
            grant = try ProjectEditGrant(workspace: UUID(), area: UUID(), project: UUID(), grantor: target,
                                         requester: UUID(), root: .choose(root, directory: true),
                                         binding: .init(revision: UUID(), target: target, folder: "files",
                                                        access: .init(mode: .direct, recursive: true)))
            for path in ["draft.txt", "other.txt"] {
                try Data("A".utf8).write(to: root.appending(path: path))
            }
        }

        func access<T>(_ body: (ProjectEditJournal) throws -> T) throws -> T {
            let value = try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: true, body)
            return try #require(value)
        }

        @discardableResult
        func change(_ run: UUID, _ text: String, path: String = "draft.txt",
                    reversing previous: ProjectEditBatch? = nil) throws -> ProjectEditBatch {
            let (source, before) = try ProjectEditTarget.read(grant: grant, path: path)
            let id = UUID()
            let item = ProjectEditItem(id: id, kind: .modify, name: path, destination: nil, before: before,
                                       after: text, beforeDigest: source.digest, afterDigest: LocalImport.digest(Data(text.utf8)),
                                       beforeBytes: before.utf8.count, afterBytes: text.utf8.count, status: .pending)
            let plan = ProjectEditPlan(id: UUID(), run: run, project: grant.project, device: grant.grantor,
                                       undoOf: previous?.plan.id, expires: .now.addingTimeInterval(600),
                                       recoveryExpires: .now, sequence: 1, fingerprint: "", items: [item])
            let predecessor = previous?.plan.items[0].id
            let incoming = predecessor.flatMap { previous?.receipts[$0]?.recovery }
            var batch = try ProjectEditBatch(plan: plan, grant: grant, chat: chat, origin: run,
                                             requester: grant.requester, policy: nil, intent: "modify",
                                             targets: [id: source], action: previous.map { $0.action == .undo ? .redo : .undo } ?? .apply,
                                             predecessors: predecessor.map { [id: $0] } ?? [:],
                                             incoming: incoming.map { [id: $0] } ?? [:])
            return try access { journal in
                try journal.saveBatch(&batch)
                try batch.authorize(nil, device: grant.requester)
                try journal.saveBatch(&batch)
                let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: workspace)
                let dispatch = try witness.prepare(operation: plan.id, order: journal.nextEditOrder())
                batch.setStatus(0, .dispatched, receipt: dispatch)
                try journal.saveBatch(&batch)
                let verified = try FileSaveDisk.commitLock.withLock {
                    try dispatch.storage.withParent(recovery: true) { storage in
                        try source.withParent(grant: grant) { parent, leaf in
                            try witness.unchanged(dispatch)
                            try ProjectEditExchange.commit(from: storage, old: witness.slot, to: parent, new: leaf, swap: true)
                        }
                    }
                    return try witness.verified(dispatch)
                }
                batch.setStatus(0, .verified, receipt: verified)
                try journal.saveBatch(&batch)
                return batch
            }
        }

        func purge(_ now: Date) throws -> [ProjectEditBatch] {
            try access { journal in
                try vault.purgeExpired(now: now, holding: journal.unresolvedEditItems())
                try journal.purgeBatches(now: now)
            }
            return try access { try $0.batches() }
        }
    }

    @Test func retainingTheRoundDoesNotRenewItsExpiredFirstItem() throws {
        let p = try Project()
        defer { try? FileManager.default.removeItem(at: p.folder) }
        let run = UUID()
        let early = try p.change(run, "B")
        let later = try p.change(run, "C")
        try #require(early.expires < later.expires)
        let retained = try p.purge(early.expires)
        #expect(retained == [early, later])
        let lineage = try ProjectEditLineage(batches: retained, grant: p.grant, now: early.expires)
        let rows = lineage.history(run: run).map { lineage.project($0, vault: p.vault, now: early.expires) }
        try #require(rows.count == 2)
        #expect(rows[0].file.reason == "expired")
        #expect(!rows[0].file.canUndo)
        #expect(try p.vault.deadline(item: early.plan.items[0].id) == nil)
        try #require(rows[1].file.canUndo)
        let undo = try p.change(run, "B", reversing: rows[1].head.batch)
        #expect(try Data(contentsOf: p.grant.root.root.appending(path: "draft.txt")) == Data("B".utf8))
        #expect(try p.purge(undo.expires).isEmpty)
    }

    @Test(arguments: [false, true])
    func reversalKeepsInterveningEvidenceAcrossExpiry(separateRun: Bool) throws {
        let p = try Project()
        defer { try? FileManager.default.removeItem(at: p.folder) }
        let run = UUID(), other = separateRun ? UUID() : run
        let first = try p.change(run, "B")
        try p.change(UUID(), "different", path: "other.txt")
        let middle = try p.change(other, "C")
        let latest = try separateRun ? p.change(other, "B", reversing: middle) : p.change(run, "D")
        let undo = try p.change(run, "A", reversing: first)
        let deadline = latest.expires
        try #require(deadline < undo.expires)
        let retained = try p.purge(deadline)
        #expect(retained.map(\.plan.id) == [first, middle, latest, undo].map(\.plan.id))
        let history = try ProjectEditLineage(batches: retained, grant: p.grant, now: deadline)
        let segment = try #require(history.history(run: run).first)
        let chain = history.project(segment, vault: p.vault, now: deadline)
        try #require(chain.file.canRedo)
        #expect(chain.file.expires == undo.expires)
        #expect(chain.steps.count == (separateRun ? 1 : 3))
        let expected = separateRun ? "B" : "D"
        let redo = try p.change(run, expected, reversing: chain.head.batch)
        let actual = try Data(contentsOf: p.grant.root.root.appending(path: "draft.txt"))
        #expect(actual == Data(expected.utf8))
        let after = try p.purge(undo.expires)
        #expect(after.count == 5)
        let again = try ProjectEditLineage(batches: after, grant: p.grant, now: undo.expires)
        let redone = try #require(again.history(run: run).first)
        #expect(again.project(redone, vault: p.vault, now: undo.expires).file.canUndo)
        #expect(try p.purge(redo.expires).isEmpty)
    }
}
