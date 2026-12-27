import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditBatchJournalTests {
    private struct Fixture {
        let workspace = UUID()
        let root: URL
        let grant: ProjectEditGrant

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            let project = root.appending(path: "folder", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
            let target = UUID()
            let binding = ProjectEditBinding(revision: UUID(), target: target, folder: "folder",
                                             access: .init(mode: .direct, recursive: true))
            grant = try ProjectEditGrant(workspace: workspace, area: UUID(), project: UUID(), grantor: target,
                                         requester: UUID(), root: .choose(project, directory: true), binding: binding)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func journal<T>(_ body: (ProjectEditJournal) throws -> T) throws -> T {
            let result = try ProjectEditJournal.access(directory: root, workspace: workspace, create: true, body)
            return try #require(result)
        }

        func proposal(id: UUID = UUID(), item: UUID = UUID(), predecessor: UUID? = nil) throws -> ProjectEditBatch {
            let name = "private-edit.txt"
            let target = try ProjectEditTarget.vacant(grant: grant, path: name)
            let text = "private content · 你好\r\n"
            let input = ProjectEditItem(id: item, kind: .create, name: name, destination: nil, before: nil, after: text,
                                        beforeDigest: nil, afterDigest: LocalImport.digest(Data(text.utf8)),
                                        beforeBytes: 0, afterBytes: text.utf8.count, status: .pending)
            let plan = ProjectEditPlan(id: id, run: UUID(), project: grant.project, device: grant.grantor,
                                       undoOf: nil, expires: .now.addingTimeInterval(3600),
                                       recoveryExpires: .now, sequence: 1, fingerprint: "", items: [input])
            var incoming = [UUID: ComponentFilePin]()
            if predecessor != nil {
                let saved = root.appending(path: UUID().uuidString + ".txt")
                try Data(text.utf8).write(to: saved)
                incoming[item] = try .choose(saved, directory: false)
            }
            return try ProjectEditBatch(plan: plan, grant: grant, chat: UUID(), origin: UUID(),
                                        requester: grant.requester, policy: nil, intent: "proposal",
                                        targets: [item: target], action: predecessor == nil ? .apply : .redo,
                                        predecessors: predecessor.map { [item: $0] } ?? [:], incoming: incoming)
        }
    }

    @Test func durableOrderLeaseAndStaleWriters() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var first = try f.proposal(), second = try f.proposal()
        try f.journal { journal throws -> Void in
            #expect(throws: (any Error).self) { try f.journal { _ in } }
            try journal.saveBatch(&first)
            try journal.saveBatch(&second)
            #expect(first.revision < second.revision)
            #expect(try journal.nextEditOrder() == 1)
        }
        var stale = first
        try f.journal { journal throws -> Void in
            #expect(try journal.batches(project: UUID()).isEmpty)
            #expect(try journal.batches(project: f.grant.project) == [first, second])
            try first.authorize(nil, device: first.requester)
            try journal.saveBatch(&first)
            #expect(first.revision > second.revision)
            #expect(throws: (any Error).self) { try journal.saveBatch(&stale) }
            let order = try journal.nextEditOrder()
            #expect(order == 2)
            let receipt = ProjectEditReceipt(order: order, storage: f.grant.root, staged: nil)
            first.setStatus(0, .dispatched, receipt: receipt)
            try journal.saveBatch(&first)
            var duplicate = second
            try duplicate.authorize(nil, device: duplicate.requester)
            duplicate.setStatus(0, .dispatched, receipt: receipt)
            #expect(throws: (any Error).self) { try journal.saveBatch(&duplicate) }
        }
        try f.journal { journal throws -> Void in
            #expect(try journal.batches() == [second, first])
            #expect(try journal.nextEditOrder() == 3)
        }
    }

    @Test func cleanupDropsPrivateBytesButNeverPermitsReplay() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var batch = try f.proposal()
        var replay = batch
        try f.journal { journal throws -> Void in
            try journal.saveBatch(&batch)
            #expect(throws: (any Error).self) { try journal.saveBatch(&replay) }
            try journal.purgeBatches(now: batch.expires.addingTimeInterval(-1))
            #expect(try journal.batches() == [batch])
            try journal.purgeBatches(now: batch.expires)
        }
        try f.journal { journal throws -> Void in
            #expect(try journal.batches().isEmpty)
            #expect(throws: (any Error).self) { try journal.saveBatch(&replay) }
            var reused = try f.proposal(item: batch.plan.items[0].id)
            #expect(throws: (any Error).self) { try journal.saveBatch(&reused) }
            for name in try journal.dataNames() {
                let bytes = try #require(try journal.readData(name))
                #expect(bytes.range(of: Data("private".utf8)) == nil)
                #expect(bytes.range(of: Data(f.root.path.utf8)) == nil)
            }
            var fresh = try f.proposal()
            try journal.saveBatch(&fresh)
            #expect(fresh.revision > batch.revision)
        }
    }

    @Test func noChangesAreIdempotentWithoutAPhantomDispatch() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let plan = ProjectEditPlan(id: UUID(), run: UUID(), project: f.grant.project, device: f.grant.grantor,
                                   undoOf: nil, expires: .now.addingTimeInterval(3600), recoveryExpires: .now,
                                   sequence: 1, fingerprint: "", items: [])
        var empty = try ProjectEditBatch(plan: plan, grant: f.grant, chat: UUID(), origin: UUID(),
                                         requester: f.grant.requester, policy: nil, intent: "no changes", targets: [:])
        var replay = empty
        try f.journal { journal throws -> Void in
            try journal.saveBatch(&empty)
            #expect(throws: (any Error).self) { try journal.saveBatch(&replay) }
            #expect(try journal.batches() == [empty])
            #expect(try journal.unresolvedEditItems().isEmpty)
        }
    }

    @Test func interruptedPublicationKeepsOnlyTheCommittedVersion() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var batch = try f.proposal()
        let staged = UUID()
        let filename = staged.uuidString + ".batch"
        try f.journal { journal throws -> Void in
            try journal.saveBatch(&batch)
            let index = "edit-batches.index"
            let committed = try #require(try journal.readData(index))
            var proposal = batch
            try proposal.authorize(nil, device: proposal.requester)
            let bytes = try JSONEncoder().encode(proposal)
            // Simulate exit after staging the next version but before the
            // atomic publish. No authorization was durably granted.
            var metadata = try #require(try JSONSerialization.jsonObject(with: committed.dropLast(64)) as? [String: Any])
            metadata["discard"] = [["id": staged.uuidString, "digest": LocalImport.digest(bytes)]]
            var preparing = try JSONSerialization.data(withJSONObject: metadata)
            preparing.append(contentsOf: LocalImport.digest(preparing).utf8)
            try journal.saveData(preparing, name: index, inserting: false)
            try journal.saveData(bytes, name: filename, inserting: true)
        }
        try f.journal { journal throws -> Void in
            #expect(try journal.batches() == [batch])
            try journal.purgeBatches()
            #expect(try journal.readData(filename) == nil)
            #expect(try journal.batches() == [batch])
        }
    }

    @Test func unresolvedDispatchKeepsItsDependenciesUntilResolved() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var first = try f.proposal()
        var next = try f.proposal(predecessor: first.plan.items[0].id)
        try f.journal { journal throws -> Void in
            try journal.saveBatch(&first)
            try journal.saveBatch(&next)
            try next.authorize(nil, device: next.requester)
            let receipt = try ProjectEditReceipt(order: journal.nextEditOrder(), storage: f.grant.root, staged: nil)
            next.setStatus(0, .dispatched, receipt: receipt)
            try journal.saveBatch(&next)
            #expect(try journal.unresolvedEditItems() == [next.plan.items[0].id])
            try journal.purgeBatches(now: .distantFuture)
            #expect(try journal.batches() == [first, next])
            next.setStatus(0, .unknown)
            try journal.saveBatch(&next)
            #expect(try journal.unresolvedEditItems() == [next.plan.items[0].id])
            try journal.purgeBatches(now: .distantFuture)
            #expect(try journal.batches() == [first, next])
            next.setStatus(0, .failed)
            try journal.saveBatch(&next)
            #expect(try journal.unresolvedEditItems().isEmpty)
            try journal.purgeBatches(now: .distantFuture)
            #expect(try journal.batches().isEmpty)
        }
    }

    @Test func corruptedOrSubstitutedEvidenceIsNotDeletedOrReplaced() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var batch = try f.proposal()
        try f.journal { journal throws -> Void in
            try journal.saveBatch(&batch)
            let name = try #require(try journal.dataNames().first { $0.hasSuffix(".batch") })
            let foreign = Data("third party".utf8)
            try journal.saveData(foreign, name: name, inserting: false)
            #expect(throws: (any Error).self) { try journal.batches() }
            #expect(throws: (any Error).self) { try journal.purgeBatches(now: .distantFuture) }
            #expect(throws: (any Error).self) { try journal.saveBatch(&batch) }
            #expect(try journal.readData(name) == foreign)
        }
    }
}
