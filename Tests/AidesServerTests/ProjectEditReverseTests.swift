import AidesCore
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditReverseTests {
    private typealias Tool = ProjectEditToolGatewayTests.Tool

    @Test(arguments: [false, true])
    func undoSevenFilesInReverseOrderIncludingOneEditedThreeTimes(conflict: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let names = ["a.md", "b.md", "c.md", "d.md", "e.md", "f.md", "g.md"]
        let paths = names.map { f.folder.appending(path: $0) }
        let originals = names.map { "\u{feff}草稿 \($0)\r\n未提交的原文" }
        var inodes = [ino_t]()
        for (url, original) in zip(paths, originals) {
            try Data(original.utf8).write(to: url)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            inodes.append(info.st_ino)
        }
        let tool = try await Tool(f, prompt: "Edit " + names.joined(separator: " and "))
        let gateway = tool.gateway
        let run = tool.claim.run
        func revision(_ index: Int) throws -> [ProjectToolEdit] {
            try names.indices.map { i in try tool.edit(names[i], originals[i] + " \(i == 0 ? index : 1)") }
        }
        let first = try #require(try await tool.execute(revision(1)))
        #expect(first.items.count == 7)
        let state = await f.service.store.snapshot()
        let intent = try #require(state.context.requests[run.id]?.editIntent)
        let scope = ProjectEditToolPlan(grant: tool.grant, intent: intent, run: run)
        try ProjectEditJournal.access(directory: gateway.registry.workspace, workspace: tool.grant.workspace,
                                      create: false) { journal in
            // Two subsequent host tool batches for the same accepted request.
            // Files b through g have no additional changes.
            for i in 2...3 {
                var (batch, rule) = try scope.prepare(revision(i), operation: UUID(), history: journal.batches())
                try #require(rule == .routine && batch.plan.items.count == 1)
                try journal.saveBatch(&batch)
                try gateway.executeBatch(&batch, decision: nil, device: f.peer, state: state, journal: journal) {}
                try #require(batch.plan.items.first?.status == .verified)
            }
            if conflict { try Data("keep me".utf8).write(to: paths[6], options: .atomic) }
            let batches = try journal.batches()
            let chains = try gateway.editChains(run: run.id, batches: batches, device: f.owner, state: state)
            try #require(chains.count == 7 && chains[0].steps.count == 3)
            let current = try #require(batches.last?.revision)
            func request(_ ids: [UUID]) -> ProjectEditReverseRequest {
                .init(id: UUID(), revision: current, action: .undo, selected: ids)
            }
            func undo(_ value: ProjectEditReverseRequest) throws {
                try gateway.reverseEdits(run: run.id, request: value, batches: journal.batches(),
                                         device: f.owner, state: state, journal: journal)
            }
            if conflict {
                #expect(chains[6].file.reason == "conflict")
                #expect(throws: (any Error).self) { try undo(request(chains.map(\.file.id))) }
                #expect(try journal.batches() == batches)
            }
            let available = chains.filter(\.file.canUndo).map(\.file.id)
            #expect(available.count == (conflict ? 6 : 7))
            let value = request(available)
            try undo(value)
            let latest = try journal.batches()
            let reversal = try #require(latest.last)
            #expect(reversal.automatic && reversal.requester == f.owner && reversal.action == .undo)
            let expected = [names[0]] + names[1..<(conflict ? 6 : 7)].reversed()
            #expect(reversal.plan.items.map(\.name) == expected)
            #expect(reversal.plan.items.allSatisfy { $0.status == .verified })
            #expect(Set(reversal.predecessors.values) == Set(available))
            for i in names.indices {
                if i == 6 && conflict {
                    #expect(try Data(contentsOf: paths[i]) == Data("keep me".utf8))
                    continue
                }
                #expect(try Data(contentsOf: paths[i]) == Data(originals[i].utf8))
                var info = stat()
                #expect(lstat(paths[i].path, &info) == 0 && info.st_ino == inodes[i])
            }
            // An unchanged replay is read-only. The same nonce with altered
            // arguments and a competing request on the old revision both fail.
            try undo(value)
            let changed = ProjectEditReverseRequest(id: value.id, revision: current, action: .undo,
                                                     selected: Array(available.dropFirst()))
            #expect(throws: (any Error).self) { try undo(changed) }
            #expect(throws: (any Error).self) { try undo(request(available)) }
            #expect(try journal.batches() == latest)
            let after = try gateway.editChains(run: run.id, batches: latest, device: f.peer, state: state)
            #expect(after.filter(\.file.canRedo).map(\.file.id) == available)
        }
    }

    @Test func recallOnlyTheSelectedCreationAndProtectAnIdenticalReplacement() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await Tool(f, prompt: "Create a.md and b.md")
        let gateway = tool.gateway
        let commands = try ["a.md", "b.md"].map { try tool.edit($0, "hello", new: true) }
        let first = try #require(try await tool.execute(commands))
        let state = await f.service.store.snapshot()
        let a = f.folder.appending(path: "a.md")
        let b = f.folder.appending(path: "b.md")
        try ProjectEditJournal.access(directory: gateway.registry.workspace, workspace: tool.grant.workspace,
                                      create: false) { journal in
            func undo(_ id: UUID, state: ServerState) throws {
                let history = try journal.batches()
                let revision = try #require(history.last?.revision)
                let request = ProjectEditReverseRequest(id: UUID(), revision: revision, action: .undo, selected: [id])
                try gateway.reverseEdits(run: first.run, request: request, batches: history,
                                         device: f.owner, state: state, journal: journal)
            }
            var revoked = state
            revoked.editFolders = nil
            #expect(throws: (any Error).self) { try undo(first.items[0].id, state: revoked) }
            #expect(try Data(contentsOf: a) == Data("hello".utf8))
            try undo(first.items[0].id, state: state)
            #expect(!FileManager.default.fileExists(atPath: a.path))
            let batch = try #require(try journal.batches().last)
            #expect(batch.automatic && batch.plan.items.count == 1 && batch.plan.items[0].kind == .delete)
            let saved = try #require(batch.receipts[batch.plan.items[0].id]?.recovery)
            #expect(try saved.chunk(0..<saved.size, recovery: true) == Data("hello".utf8))
            #expect(try Data(contentsOf: b) == Data("hello".utf8))
            try Data("hello".utf8).write(to: b, options: .atomic)
            #expect(throws: (any Error).self) { try undo(first.items[1].id, state: state) }
            #expect(try Data(contentsOf: b) == Data("hello".utf8))
        }
    }

    @Test func revalidateReviewedReversalAndApplyOnlyTheStillSelectedFile() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await Tool(f, prompt: "Create a.md and b.md", mode: .ask)
        let gateway = tool.gateway
        let commands = try ["a.md", "b.md"].map { try tool.edit($0, "content", new: true) }
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let plan = try await tool.batch().plan
        let applied = try await tool.batch(.init(id: plan.id, fingerprint: plan.fingerprint,
                                                sequence: 1, selected: plan.items.map(\.id)))
        let state = await f.service.store.snapshot()
        let a = f.folder.appending(path: "a.md")
        let b = f.folder.appending(path: "b.md")
        try ProjectEditJournal.access(directory: gateway.registry.workspace, workspace: tool.grant.workspace,
                                      create: false) { journal in
            let request = ProjectEditReverseRequest(id: UUID(), revision: applied.revision, action: .undo,
                                                     selected: plan.items.map(\.id))
            try gateway.reverseEdits(run: plan.run, request: request, batches: journal.batches(),
                                     device: f.owner, state: state, journal: journal)
            var review = try #require(try journal.batches().last)
            let proposal = review.plan
            try #require(review.action == .undo && review.selected == nil && proposal.items.count == 2)
            #expect(try Data(contentsOf: a) == Data("content".utf8))
            #expect(try Data(contentsOf: b) == Data("content".utf8))
            func decide(_ selected: [UUID]) throws {
                let choice = ProjectEditDecision(id: proposal.id, fingerprint: proposal.fingerprint, sequence: 1,
                                                  selected: selected)
                try gateway.decideReverseEdits(&review, decision: choice, device: f.peer, state: state, journal: journal)
            }
            try Data("mine".utf8).write(to: a)
            #expect(throws: (any Error).self) { try decide(proposal.items.map(\.id)) }
            #expect(throws: (any Error).self) { try decide(plan.items.map(\.id)) }
            let selected = try #require(proposal.items.first(where: { $0.name == "b.md" }))
            try decide([selected.id])
            #expect(review.approver == f.peer && review.requester == f.owner && !review.automatic)
            #expect(review.plan.items.map(\.status) == [.verified, .denied])
            #expect(try Data(contentsOf: a) == Data("mine".utf8))
            #expect(!FileManager.default.fileExists(atPath: b.path))
            try decide([selected.id])
            #expect(throws: (any Error).self) { try decide([]) }
        }
    }
}
