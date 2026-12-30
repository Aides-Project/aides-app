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
        let tool = try await Tool(f, directive: .files(.modify, names))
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
        let tool = try await Tool(f, directive: .files(.create, ["a.md", "b.md"]))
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
        let tool = try await Tool(f, directive: .files(.create, ["a.md", "b.md"]), mode: .ask)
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

extension ProjectEditReverseTests {
    @Test func undoReviewedMoveAndDeletionRequiresFreshDecisionAndRestoresBothObjects() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let source = f.folder.appending(path: "note.md")
        let moved = f.folder.appending(path: "archive/note.md")
        let deleted = f.folder.appending(path: "old.md")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: false)
        try Data("draft".utf8).write(to: source)
        try Data("old\r\n".utf8).write(to: deleted)
        var a = stat(), b = stat()
        try #require(lstat(source.path, &a) == 0 && lstat(deleted.path, &b) == 0)
        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .move, name: "note.md", destination: "archive/note.md"), .init(kind: .delete, name: "old.md")], requiresReview: true))
        let move = ProjectToolEdit(input: .init(kind: .move, name: "note.md", destination: "archive/note.md"),
                                   source: try ProjectEditTarget.read(grant: tool.grant, path: "note.md").target,
                                   destination: try ProjectEditTarget.vacant(grant: tool.grant, path: "archive/note.md"))
        let delete = ProjectToolEdit(input: .init(kind: .delete, name: "old.md"),
                                     source: try ProjectEditTarget.read(grant: tool.grant, path: "old.md").target,
                                     destination: nil)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([move, delete]) }
        let run = tool.claim.run.id
        func decide(_ summary: ProjectEditResults, device: UUID) async throws -> ProjectEditResults {
            let review = try #require(summary.reviews.first)
            let decision = ProjectEditReviewRequest(revision: summary.revision, id: review.id,
                                                     fingerprint: review.fingerprint, sequence: review.sequence,
                                                     selected: review.selected)
            return try await f.service.store.editResult(run, device: device, command: .decide(decision)).summary
        }
        func reverse(_ summary: ProjectEditResults, action: ProjectEditDirection) async throws -> ProjectEditResults {
            let request = ProjectEditReverseRequest(id: UUID(), revision: summary.revision,
                                                     action: action, selected: summary.files.map(\.id))
            return try await f.service.store.editResult(run, device: f.owner, command: .reverse(request)).summary
        }
        let initial = try await f.service.store.editResult(run, device: f.owner).summary
        let applied = try await decide(initial, device: f.owner)
        try #require(applied.files.count == 2 && applied.files.allSatisfy(\.canUndo))
        let pending = try await reverse(applied, action: .undo)
        #expect(pending.reviews.first?.action == .undo && pending.reviews.first?.id != initial.reviews.first?.id)
        #expect(try Data(contentsOf: moved) == Data("draft".utf8))
        #expect(!FileManager.default.fileExists(atPath: deleted.path))
        let restored = try await decide(pending, device: f.peer)
        #expect(restored.files.count == 2 && restored.files.allSatisfy(\.canRedo))
        var current = stat()
        #expect(lstat(source.path, &current) == 0 && current.st_ino == a.st_ino)
        #expect(lstat(deleted.path, &current) == 0 && current.st_ino == b.st_ino)
        #expect(try Data(contentsOf: deleted) == Data("old\r\n".utf8))
        #expect(!FileManager.default.fileExists(atPath: moved.path))
        let redo = try await reverse(restored, action: .redo)
        #expect(redo.reviews.first?.action == .redo && redo.reviews.first?.id != pending.reviews.first?.id)
        try Data("foreign".utf8).write(to: moved)
        await #expect(throws: (any Error).self) { try await decide(redo, device: f.peer) }
        #expect(try Data(contentsOf: moved) == Data("foreign".utf8))
        #expect(try Data(contentsOf: source) == Data("draft".utf8))
        #expect(try Data(contentsOf: deleted) == Data("old\r\n".utf8))
    }
}

extension ProjectEditReverseTests {
    @Test func restoringLargeOrdinaryInsertionsPreservesOriginalObjectsAndRequiresNoReview() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let initial = ["", "Initial\r\n", "\u{feff}原文\r\n"]
        let paths = ["empty.md", "small.md", "bom.md"]
        let additions = String(repeating: "added\r\n", count: 30)
        var inodes = [ino_t]()
        for (path, text) in zip(paths, initial) {
            let url = f.folder.appending(path: path)
            try Data(text.utf8).write(to: url)
            var info = stat()
            try #require(lstat(url.path, &info) == 0)
            inodes.append(info.st_ino)
        }
        let tool = try await Tool(f, directive: .files(.modify, ["empty.md", "small.md", "bom.md"]))
        let edits = try zip(paths, initial).map { try tool.edit($0.0, $0.1 + additions) }
        let plan = try #require(try await tool.execute(edits))
        let store = f.service.store
        var result = try await store.routedEditResult(plan.run, device: f.peer).summary
        try #require(result.files.count == 3 && result.files.allSatisfy(\.canUndo))
        for action in [ProjectEditDirection.undo, .redo, .undo] {
            let command = ProjectEditReverseRequest(id: UUID(), revision: result.revision,
                                                     action: action, selected: result.files.map(\.id))
            result = try await store.routedEditResult(plan.run, device: action == .undo ? f.owner : f.peer,
                                                       command: .reverse(command)).summary
            try #require(result.reviews.isEmpty && result.files.allSatisfy { $0.undone == (action == .undo) })
            for i in paths.indices {
                let url = f.folder.appending(path: paths[i])
                let expected = action == .undo ? initial[i] : initial[i] + additions
                #expect(try Data(contentsOf: url) == Data(expected.utf8))
                if action == .undo {
                    var info = stat()
                    #expect(lstat(url.path, &info) == 0 && info.st_ino == inodes[i])
                }
            }
        }
    }

    @Test(arguments: ["clear", "replace", "sensitive", "ask"])
    func newDestructiveWritesAndReviewedRestorationsStillRequireApproval(_ scenario: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let name = scenario == "sensitive" ? "AGENTS.md" : "note.md"
        let path = f.folder.appending(path: name)
        let initial = scenario == "clear" || scenario == "replace" ? "Original" : ""
        let updated = scenario == "clear" ? "" : "New text"
        try Data(initial.utf8).write(to: path)
        let tool = try await Tool(f, directive: .files(.modify, [name]), mode: scenario == "ask" ? .ask : .direct)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([tool.edit(name, updated)]) }
        #expect(try Data(contentsOf: path) == Data(initial.utf8))
        if scenario == "clear" { return }
        let store = f.service.store
        let run = tool.claim.run.id
        let pending = try await store.routedEditResult(run, device: f.owner).summary
        let review = try #require(pending.reviews.first)
        let approval = ProjectEditReviewRequest(revision: pending.revision, id: review.id,
                                                fingerprint: review.fingerprint, sequence: review.sequence,
                                                selected: review.selected)
        let applied = try await store.routedEditResult(run, device: f.owner, command: .decide(approval)).summary
        try #require(applied.files.first?.canUndo == true)
        let command = ProjectEditReverseRequest(id: UUID(), revision: applied.revision,
                                                 action: .undo, selected: applied.files.map(\.id))
        let undo = try await store.routedEditResult(run, device: f.peer, command: .reverse(command)).summary
        #expect(undo.reviews.first?.action == .undo && undo.reviews.first?.id != review.id)
        #expect(try Data(contentsOf: path) == Data(updated.utf8))
    }
}
