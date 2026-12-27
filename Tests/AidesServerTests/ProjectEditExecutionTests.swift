import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditExecutionTests {
    private func setup(_ f: OperationFixture) async throws -> (OperationGateway, ServerState, ProjectEditGrant) {
        try await f.registerResourceHost()
        let (gateway, initial, id) = try await f.editContext()
        var state = initial
        let index = try #require(state.runs.firstIndex { $0.id == id })
        state.runs[index].status = .running
        _ = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner, previous: nil,
                                            root: .choose(f.folder, directory: true),
                                            access: .init(mode: .direct, recursive: true),
                                            workspace: gateway.registry.workspace)
        let grant = try #require(state.editFolders?[f.project.id])
        return (gateway, state, grant)
    }

    private func proposal(grant: ProjectEditGrant, state: ServerState, contents: [(String, String)],
                          previous: ProjectEditBatch? = nil, action: ProjectEditAction = .apply) throws -> ProjectEditBatch {
        let run = try #require(state.runs.last)
        var sources = [UUID: ProjectEditTarget]()
        var predecessors = [UUID: UUID]()
        var incoming = [UUID: ComponentFilePin]()
        let items = try contents.map { path, after -> ProjectEditItem in
            let id = UUID()
            let read = try? ProjectEditTarget.read(grant: grant, path: path)
            let target = try read?.target ?? ProjectEditTarget.vacant(grant: grant, path: path)
            sources[id] = target
            if let previous {
                let first = try #require(previous.plan.items.first)
                predecessors[id] = first.id
                incoming[id] = previous.receipts[first.id]?.recovery
            }
            return ProjectEditItem(id: id, kind: read == nil ? .create : .modify, name: path,
                                   destination: nil, before: read?.text, after: after,
                                   beforeDigest: target.digest, afterDigest: LocalImport.digest(Data(after.utf8)),
                                   beforeBytes: target.pin?.size ?? 0, afterBytes: after.utf8.count, status: .pending)
        }
        let plan = ProjectEditPlan(id: UUID(), run: run.id, project: grant.project, device: grant.grantor,
                                   undoOf: previous?.plan.id, expires: .now.addingTimeInterval(120),
                                   recoveryExpires: .now.addingTimeInterval(120), sequence: 1, fingerprint: "", items: items)
        return try ProjectEditBatch(plan: plan, grant: grant, chat: run.chatID, origin: run.inputMessageID,
                                    requester: grant.requester, policy: nil, intent: "test", targets: sources,
                                    action: action, predecessors: predecessors, incoming: incoming)
    }

    @Test func verifyCreateModifyAndReverseWithPersistentEvidence() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, grant) = try await setup(f)
        let workspace = gateway.registry.workspace
        let path = "reading/report.md"
        let file = f.folder.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let before = "Original\r\nLast"
        let after = "Original\r\nLast line"
        try Data(before.utf8).write(to: file)
        try #require(chmod(file.path, 0o640) == 0)
        try #require(setxattr(file.path, "test.aides", "test", 4, 0, 0) == 0)
        var batch = try proposal(grant: grant, state: state, contents: [(path, after), ("blank.md", "")])
        let id = batch.plan.items[0].id
        try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: true) { journal in
            try journal.saveBatch(&batch)
            var stale = batch
            try gateway.executeBatch(&batch, decision: nil, device: grant.requester, state: state, journal: journal) {}
            #expect(batch.automatic && batch.approver == nil && batch.decision == nil)
            #expect(batch.plan.items.map(\.status) == [.verified, .verified])
            #expect(try Data(contentsOf: file) == Data(after.utf8))
            #expect(try Data(contentsOf: f.folder.appending(path: "blank.md")).isEmpty)
            var info = stat()
            #expect(lstat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o640)
            #expect(getxattr(file.path, "test.aides", nil, 0, 0, 0) == 4)
            let receipt = try #require(batch.receipts[id])
            let saved = try #require(receipt.recovery)
            #expect(try saved.chunk(0..<saved.size, recovery: true) == Data(before.utf8))
            let verified = try #require(receipt.verifiedAt)
            #expect(receipt.expires == verified.addingTimeInterval(86_400))
            #expect(throws: (any Error).self) {
                try gateway.executeBatch(&stale, decision: nil, device: grant.requester, state: state, journal: journal) {}
            }
        }
        try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: false) { journal in
            let history = try gateway.editBatches(project: grant.project, state: state, journal: journal)
            #expect(history == [batch])
            var previous = batch
            for (action, bytes) in [(ProjectEditAction.undo, before), (.redo, after), (.undo, before)] {
                var next = try proposal(grant: grant, state: state, contents: [(path, bytes)], previous: previous, action: action)
                try journal.saveBatch(&next)
                try gateway.executeBatch(&next, decision: nil, device: grant.requester, state: state, journal: journal) {}
                #expect(next.plan.items.first?.status == .verified)
                #expect(try Data(contentsOf: file) == Data(bytes.utf8))
                previous = next
            }
        }
    }

    enum Stop: CaseIterable, Sendable {
        case dispatched, renamed, verified, overwritten, originalLost
    }

    @Test(arguments: Stop.allCases)
    func reconcileOnlyFromTwoSidedEvidence(_ stop: Stop) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, grant) = try await setup(f)
        let file = f.folder.appending(path: "report.md")
        let workspace = gateway.registry.workspace
        try Data("one".utf8).write(to: file)
        var batch = try proposal(grant: grant, state: state, contents: [("report.md", "one two"), ("next.md", "later")])
        let id = batch.plan.items[0].id
        var deadline: Date?
        try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: true) { journal in
            try journal.saveBatch(&batch)
            try batch.authorize(nil, device: grant.requester)
            try journal.saveBatch(&batch)
            let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: workspace)
            let receipt = try witness.prepare(operation: batch.plan.id, order: journal.nextEditOrder())
            batch.setStatus(0, .dispatched, receipt: receipt)
            try journal.saveBatch(&batch)
            if stop == .dispatched { return }
            try receipt.storage.withParent(recovery: true) { storage in
                try witness.source.withParent(grant: grant) { parent, name in
                    try ProjectEditExchange.commit(from: storage, old: witness.slot, to: parent, new: name, swap: true)
                }
            }
            if stop == .verified { deadline = try witness.verified(receipt).expires }
            if stop == .overwritten { try Data("one two".utf8).write(to: file, options: .atomic) }
            if stop == .originalLost {
                try Data("one".utf8).write(to: receipt.storage.root.appending(path: witness.slot), options: .atomic)
            }
        }
        try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: false) { journal in
            let history = try gateway.editBatches(project: grant.project, state: state, journal: journal)
            let updated = try #require(history.first)
            let expected: ProjectEditStatus = switch stop {
            case .dispatched: .failed
            case .renamed, .verified: .verified
            case .overwritten, .originalLost: .unknown
            }
            #expect(updated.plan.items.map(\.status) == [expected, .skipped])
            if let deadline { #expect(updated.receipts[id]?.expires == deadline) }
            #expect(try gateway.editBatches(project: grant.project, state: state, journal: journal) == history)
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "next.md").path))
            #expect(try Data(contentsOf: file) == Data((stop == .dispatched ? "one" : "one two").utf8))
        }
    }

    @Test func reviewedLargeFilesUseExactSelectionAndStopOnConflict() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, grant) = try await setup(f)
        let large = String(repeating: "a", count: 300_000)
        let first = f.folder.appending(path: "large.txt")
        let second = f.folder.appending(path: "second.txt")
        try Data(large.utf8).write(to: first)
        var batch = try proposal(grant: grant, state: state, contents: [
            ("large.txt", large + "b"), ("skip.txt", "skip"), ("second.txt", "next"), ("third.txt", "third")
        ])
        let ids = batch.plan.items.map(\.id)
        let decision = ProjectEditDecision(id: batch.plan.id, fingerprint: batch.plan.fingerprint, sequence: 1,
                                           selected: [ids[0], ids[2], ids[3]])
        try ProjectEditJournal.access(directory: gateway.registry.workspace, workspace: grant.workspace,
                                      create: true) { journal in
            try journal.saveBatch(&batch)
            try gateway.executeBatch(&batch, decision: decision, device: grant.grantor, state: state, journal: journal) {
                if (try? Data(contentsOf: first))?.count == 300_001 &&
                    !FileManager.default.fileExists(atPath: second.path) {
                    try Data("mine".utf8).write(to: second)
                }
            }
            #expect(batch.approver == grant.grantor && batch.decision == decision && !batch.automatic)
            #expect(batch.plan.items.map(\.status) == [.verified, .denied, .conflict, .skipped])
            #expect(try Data(contentsOf: first) == Data((large + "b").utf8))
            #expect(try Data(contentsOf: second) == Data("mine".utf8))
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "skip.txt").path))
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "third.txt").path))
        }
    }

    @Test func cancellationAtFinalValidationCannotConsumeOrReplay() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, grant) = try await setup(f)
        let workspace = gateway.registry.workspace
        let file = f.folder.appending(path: "cancel.md")
        var batch = try proposal(grant: grant, state: state, contents: [("cancel.md", "text")])
        try ProjectEditJournal.access(directory: workspace, workspace: grant.workspace, create: true) { journal in
            try journal.saveBatch(&batch)
            try gateway.executeBatch(&batch, decision: nil, device: grant.requester, state: state, journal: journal) {
                if try journal.batches().first?.plan.items.first?.status == .dispatched {
                    throw CancellationError()
                }
            }
            #expect(batch.plan.items.first?.status == .failed)
            #expect(batch.plan.items.first?.reason == "cancelled")
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(throws: (any Error).self) {
                try gateway.executeBatch(&batch, decision: nil, device: grant.requester, state: state, journal: journal) {}
            }
            #expect(try gateway.editBatches(project: grant.project, state: state, journal: journal) == [batch])
        }
    }
}
