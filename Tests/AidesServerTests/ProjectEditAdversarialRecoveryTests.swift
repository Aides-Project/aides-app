import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditAdversarialRecoveryTests {
    enum Boundary: CaseIterable, Sendable {
        case dispatched, swapped, verifiedInVault, published
    }

    /// Simulate loss of the executor between durable effects of an undo.
    /// Reconstruct state from the SQLite and private journal files only.
    @Test(arguments: Boundary.allCases)
    func interruptedUndoReopensWithoutReplaying(_ stop: Boundary) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let path = f.folder.appending(path: "report.md")
        let original = "\u{feff}Heading 1\r\nUnrelated local draft"
        let revised = "\u{feff}Heading 2\r\nUnrelated local draft"
        try Data(original.utf8).write(to: path)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["report.md"]))
        let plan = try #require(try await tool.execute([tool.edit("report.md", revised)]))
        let first = try await tool.batch()
        let directory = f.service.host.directory
        let run = plan.run
        let state = await f.service.store.snapshot()
        let scope = try ProjectEditResultScope(run: run, device: f.owner, state: state, gateway: tool.gateway)
        let undo = ProjectEditReverseRequest(id: UUID(), revision: first.revision, action: .undo,
                                             selected: plan.items.map(\.id))
        try ProjectEditJournal.access(directory: directory, workspace: first.grant.workspace, create: false) { journal in
            let prepared = try #require(try tool.gateway.prepareReversal(scope: scope.history, grant: first.grant,
                request: undo, batches: [first], device: f.owner, journal: journal))
            try #require(prepared.rule == .routine)
            var batch = prepared.batch
            try batch.authorize(nil, device: f.owner)
            try journal.saveBatch(&batch)
            let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: directory)
            let receipt = try witness.prepare(operation: undo.id, order: journal.nextEditOrder())
            batch.setStatus(0, .dispatched, receipt: receipt)
            try journal.saveBatch(&batch)
            if stop == .dispatched { return }
            try receipt.storage.withParent(recovery: true) { storage in
                try witness.source.withParent(grant: first.grant) { parent, name in
                    try prepared.proposal.check()
                    try witness.unchanged(receipt)
                    try ProjectEditExchange.commit(from: storage, old: witness.slot, to: parent, new: name, swap: true)
                }
            }
            if stop == .swapped { return }
            let verified = try witness.verified(receipt)
            if stop == .verifiedInVault { return }
            batch.setStatus(0, .verified, receipt: verified)
            try journal.saveBatch(&batch)
        }

        let reopened = try #require(try StateStore<ServerState>.readExisting(directory: directory))
        let gateway = OperationGateway(registry: .init(workspace: directory))
        let afterStop = try ComponentFilePin.choose(path, directory: false)
        let expected = stop == .dispatched ? revised : original
        #expect(try Data(contentsOf: path) == Data(expected.utf8))
        let found = try ProjectEditJournal.access(directory: directory, workspace: first.grant.workspace,
                                                   create: false) { journal in
            let history = try gateway.editBatches(project: first.grant.project, state: reopened, journal: journal)
            try #require(history.count == 2)
            try gateway.reverseEdits(run: run, request: undo, batches: history, device: f.owner,
                                     state: reopened, journal: journal)
            #expect(try gateway.editBatches(project: first.grant.project, state: reopened, journal: journal) == history)
            let last = history[1]
            #expect(last.plan.id == undo.id && last.action == .undo)
            let finished = stop != .dispatched
            #expect(last.plan.items.first?.status == (finished ? .verified : .failed))
            let active = finished ? last : first
            let item = try #require(active.plan.items.first?.id)
            let receipt = try #require(active.receipts[item])
            let verifiedAt = try #require(receipt.verifiedAt)
            let expires = try #require(receipt.expires)
            #expect(expires.timeIntervalSince(verifiedAt) >= 86_400)
            let vault = ProjectEditRecovery(directory: directory, workspace: first.grant.workspace)
            if finished {
                // Expire the forward operation. Its consumed slot now holds
                // a different version, with an independent retention deadline.
                try #require(first.expires < expires)
                try journal.purgeBatches(now: first.expires)
                try vault.purgeExpired(now: first.expires, holding: journal.unresolvedEditItems())
                #expect(try journal.batches() == history)
            }
            let saved = try #require(try vault.saved(item: item, now: expires.addingTimeInterval(-0.001)))
            #expect(try saved.chunk(0..<saved.size, recovery: true) == Data((finished ? revised : original).utf8))
            #expect(try vault.saved(item: item, now: expires) == nil)
            #expect(try vault.deadline(item: item) == expires)
            let rows = try gateway.editFiles(run: run, batches: history, device: f.peer, state: reopened)
            let row = try #require(rows.first?.file)
            #expect(row.canRedo == finished && row.canUndo != finished)
            return true
        }
        #expect(found == true)
        #expect(try ComponentFilePin.choose(path, directory: false) == afterStop)
        #expect(try Data(contentsOf: path) == Data(expected.utf8))
    }
}
