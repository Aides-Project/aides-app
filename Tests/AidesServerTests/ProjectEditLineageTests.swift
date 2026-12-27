import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditLineageTests {
    private func setup(_ f: OperationFixture) async throws -> (OperationGateway, ServerState, ProjectEditGrant) {
        try await f.registerResourceHost()
        let (gateway, initial, id) = try await f.editContext()
        var state = initial
        let index = try #require(state.runs.firstIndex { $0.id == id })
        state.runs[index].status = .running
        var other = Run(chatID: f.chat.id, input: Message("Edit the document", role: .user), modelID: f.model.id)
        other.status = .running
        state.runs.append(other)
        _ = try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner, previous: nil,
                                            root: .choose(f.folder, directory: true),
                                            access: .init(mode: .direct, recursive: true),
                                            workspace: gateway.registry.workspace)
        return try (gateway, state, #require(state.editFolders?[f.project.id]))
    }

    private struct Project {
        let gateway: OperationGateway
        let state: ServerState
        let grant: ProjectEditGrant
        let journal: ProjectEditJournal

        func chains(_ run: Run) throws -> [ProjectEditVersionChain] {
            // Intentionally opposite batch order to expose revision-based sorting.
            let history = try journal.batches()
            return try gateway.editChains(run: run.id, batches: history.reversed(), device: grant.grantor, state: state)
        }

        @discardableResult
        func write(_ run: Run, _ path: String, _ text: String?, to: String? = nil,
                   reversing prior: ProjectEditVersionChain? = nil) throws -> ProjectEditBatch {
            let before = try? ProjectEditTarget.read(grant: grant, path: path)
            let source = try before?.target ?? ProjectEditTarget.vacant(grant: grant, path: path)
            let target = try to.map { try ProjectEditTarget.vacant(grant: grant, path: $0) }
            let action: ProjectEditAction = prior.map { $0.file.undone ? .redo : .undo } ?? .apply
            let kind: ProjectEditKind = to != nil ? .move : before == nil ? .create : text == nil ? .delete : .modify
            let id = UUID()
            let item = ProjectEditItem(id: id, kind: kind, name: path, destination: to, before: before?.text,
                                       after: text, beforeDigest: source.digest,
                                       afterDigest: text.map { LocalImport.digest(Data($0.utf8)) },
                                       beforeBytes: source.pin?.size ?? 0, afterBytes: text?.utf8.count ?? 0,
                                       status: .pending)
            let plan = ProjectEditPlan(id: UUID(), run: run.id, project: grant.project, device: grant.grantor,
                                       undoOf: prior?.head.batch.plan.id, expires: .now.addingTimeInterval(120),
                                       recoveryExpires: .now, sequence: 1, fingerprint: "", items: [item])
            var batch = try ProjectEditBatch(plan: plan, grant: grant, chat: run.chatID, origin: run.inputMessageID,
                                             requester: grant.requester, policy: nil, intent: "lineage",
                                             targets: [id: source], destinations: target.map { [id: $0] } ?? [:],
                                             action: action, predecessors: prior.map { [id: $0.head.item.id] } ?? [:],
                                             incoming: prior?.head.receipt.recovery.map { [id: $0] } ?? [:])
            try journal.saveBatch(&batch)
            let decision = ProjectEditDecision(id: plan.id, fingerprint: batch.plan.fingerprint,
                                                sequence: 1, selected: [id])
            try gateway.executeBatch(&batch, decision: decision, device: grant.requester, state: state,
                                     journal: journal) {}
            try #require(batch.plan.items[0].status == .verified)
            return batch
        }
    }

    private func check(_ body: (Project, Run, Run) throws -> Void) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let (gateway, state, grant) = try await setup(f)
        let runs = state.runs.suffix(2)
        let first = try #require(runs.first), second = try #require(runs.last)
        try ProjectEditJournal.access(directory: gateway.registry.workspace, workspace: grant.workspace,
                                      create: true) { journal in
            try body(Project(gateway: gateway, state: state, grant: grant, journal: journal), first, second)
        }
    }

    @Test func createAndTwoEditsReportOnlyTheFinalBytesAndProtectExternalReplacements() async throws {
        try await check { project, run, _ in
            let path = "notes.md"
            let first = try project.write(run, path, "我\r\n")
            try project.write(run, path, "我\r\nsecond\r\nthird")
            let latest = try project.write(run, path, "final")
            let projected = try project.gateway.editFiles(run: run.id, batches: project.journal.batches(),
                                                         device: project.grant.requester, state: project.state)
            try #require(projected.count == 1)
            let summary = projected[0]
            #expect(summary.file.kind == .create && summary.file.added == 1 && summary.file.removed == 0)
            #expect(summary.file.id == first.plan.items[0].id)
            #expect(summary.before == nil && summary.after == "final")
            #expect(summary.file.canUndo)
            #expect(try project.chains(run)[0].steps.count == 3)
            var pending = latest
            pending.setStatus(0, .unknown)
            let uncertain = try project.gateway.editFiles(run: run.id, batches: [first, pending],
                                                         device: project.grant.requester, state: project.state)
            #expect(uncertain.first?.file.reason == "unknown")
            let url = project.grant.root.root.appending(path: path)
            try Data("final".utf8).write(to: url, options: .atomic)
            #expect(try project.chains(run)[0].file.reason == "conflict")
            try project.write(run, path, "changed")
            let split = try project.chains(run)
            try #require(split.count == 2)
            #expect(!split[0].file.canUndo && split[1].file.canUndo)
            #expect(split[1].steps.count == 1)
        }
    }

    @Test func onlyTheCurrentRoundCanReverseAndAChangedBranchCannotRedo() async throws {
        try await check { project, first, second in
            let path = "daily.md"
            let url = project.grant.root.root.appending(path: path)
            try Data("one".utf8).write(to: url)
            try project.write(first, path, "one two")
            try project.write(second, path, "one two three")
            #expect(try project.chains(first)[0].file.reason == "conflict")
            let late = try project.chains(second)[0]
            try #require(late.file.canUndo)
            try project.write(second, path, "one two", reversing: late)
            let early = try project.chains(first)[0]
            try #require(early.file.canUndo)
            #expect(early.source?.pin == (try ProjectEditTarget.read(grant: project.grant, path: path).target.pin))
            try project.write(first, path, "one", reversing: early)
            #expect(try project.chains(second)[0].file.canRedo == false)
            let redo = try project.chains(first)[0]
            try #require(redo.file.canRedo)
            try project.write(first, path, "one two", reversing: redo)
            let branch = try project.chains(second)[0]
            try #require(branch.file.canRedo)
            let history = try ProjectEditLineage(batches: project.journal.batches(), grant: project.grant, now: .now)
            let segment = try #require(history.history(run: second.id).first)
            let source = try #require(branch.source)
            #expect(history.isCurrentRedo(segment, source: source, destination: nil))
            try project.write(first, path, "one two four")
            let branchEdit = try project.chains(first).last
            try project.write(first, path, "one two", reversing: branchEdit)
            #expect(try project.chains(second)[0].file.canRedo == false)
            #expect(try Data(contentsOf: url) == Data("one two".utf8))
        }
    }

    @Test func moveClaimsBothLocationsAndNetZeroDoesNotPromiseAnUndo() async throws {
        try await check { project, first, second in
            let name = "alpha.txt", destination = "beta.txt"
            let url = project.grant.root.root.appending(path: name)
            try Data("test".utf8).write(to: url)
            try project.write(first, name, "test", to: destination)
            let move = try project.chains(first)[0]
            #expect(move.file.added == 0 && move.file.removed == 0)
            #expect(move.file.kind == .move && move.file.canUndo)
            #expect(move.source?.path.value == destination && move.destination?.path.value == name)
            try project.write(second, name, "new")
            #expect(try project.chains(first)[0].file.reason == "conflict")
            try project.write(second, name, nil)
            let zero = try project.chains(second)[0]
            #expect(zero.file.reason == "unchanged")
            #expect(!zero.file.canUndo && !zero.file.canRedo)
            #expect(zero.steps.count == 2)
            #expect(try project.chains(first)[0].file.canUndo)
        }
    }

    @Test func expiringEvidenceDoesNotDisableUnrelatedFiles() async throws {
        try await check { project, first, second in
            let path = "draft.txt"
            try Data("A".utf8).write(to: project.grant.root.root.appending(path: path))
            let initial = try project.write(first, path, "B")
            try project.write(second, path, "C")
            let latest = try project.chains(second)[0]
            try project.write(second, path, "B", reversing: latest)
            let early = try project.chains(first)[0]
            let undo = try project.write(first, path, "A", reversing: early)
            let other = try project.write(first, "sibling.txt", "created")
            let evidence = [initial, undo, other]
            let result = try project.gateway.editFiles(run: first.id, batches: evidence,
                                                       device: project.grant.requester, state: project.state)
            try #require(result.count == 2)
            #expect(result[0].file.undone)
            #expect(result[0].file.reason == "unavailable")
            #expect(!result[0].file.canRedo)
            #expect(result[1].file.canUndo)
            let deadline = try #require(early.head.receipt.expires)
            let history = try ProjectEditLineage(batches: [initial], grant: project.grant, now: deadline)
            let vault = ProjectEditRecovery(directory: project.gateway.registry.workspace, workspace: project.grant.workspace)
            let segment = try #require(history.history(run: first.id).first)
            let expired = history.project(segment, vault: vault, now: deadline)
            #expect(expired.file.reason == "expired")
            #expect(!expired.file.canUndo)
        }
    }

    @Test func laterWritesKeepTheirOwnRecoveryWindowWhenTheCombinedHeadExpires() async throws {
        try await check { project, run, _ in
            let path = "timeline.txt"
            let first = try project.write(run, path, "A")
            let deadline = try #require(first.receipts[first.plan.items[0].id]?.expires)
            let last = try project.write(run, path, "B")
            let later = try #require(last.receipts[last.plan.items[0].id]?.expires)
            try #require(later > deadline)
            let history = try ProjectEditLineage(batches: [first, last], grant: project.grant, now: deadline)
            let vault = ProjectEditRecovery(directory: project.gateway.registry.workspace, workspace: project.grant.workspace)
            let segments = history.history(run: run.id)
            try #require(segments.count == 2)
            let early = history.project(segments[0], vault: vault, now: deadline)
            let tail = history.project(segments[1], vault: vault, now: deadline)
            #expect(early.file.reason == "expired")
            #expect(tail.file.canUndo && tail.file.kind == .modify)
            #expect(tail.file.expires == later)
            let undo = try project.write(run, path, "A", reversing: tail)
            let replay = try ProjectEditLineage(batches: [first, last, undo], grant: project.grant, now: later)
            let rows = replay.history(run: run.id)
            try #require(rows.count == 2)
            #expect(rows[1].undone)
            #expect(try Data(contentsOf: project.grant.root.root.appending(path: path)) == Data("A".utf8))
        }
    }
}
