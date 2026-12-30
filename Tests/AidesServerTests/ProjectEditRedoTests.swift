import AidesCore
import AidesExecution
import Darwin
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditRedoTests {
    private typealias Tool = ProjectEditToolGatewayTests.Tool

    /// Keep one binding and one real chat across consecutive accepted requests.
    /// Exercise the receipt chain across explicitly reconstructed edit authorizations.
    private func apply(_ tool: Tool, _ text: String, first: Bool, new: Bool = false) async throws -> UUID {
        let f = tool.f
        let claim: ClaimedReply
        if first {
            claim = tool.claim
        } else {
            let input = NewMessage(text: new ? "Create report.md" : "Edit report.md", modelID: f.model.id,
                approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil,
                attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
            try await f.restoreSealedEdit(.files(new ? .create : .modify, ["report.md"]))
            claim = try #require(try await f.service.store.claimQueuedReply())
        }
        let command = try tool.edit("report.md", text, new: new)
        let plan = try await tool.gateway.runProjectEdits(claim: claim, model: f.model, store: f.service.store,
            operation: ProjectToolEdit.operation(run: claim.run.id), commands: [command])
        try #require(plan?.items.map(\.status) == [.verified])
        let answer = CallResult(id: UUID(), output: .init(text: "Done.", inputTokens: 1, outputTokens: 1))
        try await f.service.store.update { state in
            try state.reserveCall(answer.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[answer.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: answer, trace: .init())
        }
        return claim.run.id
    }

    private func request(_ f: OperationFixture, _ run: UUID, _ action: ProjectEditDirection) async throws
        -> ProjectEditReverseRequest {
        let result = try await f.service.store.editResult(run, device: f.owner).summary
        return .init(id: UUID(), revision: result.revision, action: action, selected: result.files.map(\.id))
    }

    @discardableResult
    private func reverse(_ f: OperationFixture, _ run: UUID, _ action: ProjectEditDirection) async throws
        -> ProjectEditResults {
        let intent = try await request(f, run, action)
        let device = action == .undo ? f.peer : f.owner
        let result = try await f.service.store.editResult(run, device: device, command: .reverse(intent)).summary
        try #require(result.reviews.isEmpty && result.files.count == 1)
        #expect(result.revision > intent.revision)
        #expect(result.files[0].id == intent.selected.first)
        #expect(action == .undo ? result.files[0].canRedo : result.files[0].canUndo)
        let retry = try await f.service.store.editResult(run, device: device, command: .reverse(intent)).summary
        #expect(retry == result)
        return result
    }

    private func inode(_ file: URL) throws -> ino_t {
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        return info.st_ino
    }

    @Test func twoRoundsRedoInOrderAndUndoAgainUsingOriginalObjects() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "report.md")
        let versions = ["A", "B", "C"].map { "\u{feff}Title\r\nRevision \($0)\r\nNo trailing line" }
        try Data(versions[0].utf8).write(to: file)
        var objects = [try inode(file)]
        let tool = try await Tool(f, directive: .files(.modify, ["report.md"]))
        let one = try await apply(tool, versions[1], first: true)
        objects.append(try inode(file))
        let two = try await apply(tool, versions[2], first: false)
        objects.append(try inode(file))
        #expect(Set(objects).count == 3)
        for (run, action, version) in [(two, ProjectEditDirection.undo, 1), (one, .undo, 0),
                                        (one, .redo, 1), (two, .redo, 2), (two, .undo, 1)] {
            try await reverse(f, run, action)
            if version == 0 {
                // Once the earlier edit is undone the later one has no valid baseline.
                let early = try await request(f, two, .redo)
                await #expect(throws: (any Error).self) {
                    try await f.service.store.editResult(two, device: f.peer, command: .reverse(early))
                }
            }
            #expect(try Data(contentsOf: file) == Data(versions[version].utf8))
            #expect(try inode(file) == objects[version])
        }
        let reopened = try await AidesService(host: f.service.host)
        let recovered = try await reopened.store.editResult(two, device: f.peer).summary
        #expect(recovered.files.first?.canRedo == true)
        let batches = try #require(try ProjectEditJournal.access(directory: f.service.host.directory,
            workspace: tool.grant.workspace, create: false) { try $0.batches(project: f.project.id) })
        #expect(batches.count == 7)
        for batch in batches where batch.action != .apply {
            let item = try #require(batch.plan.items.first)
            let previous = try #require(batch.predecessors[item.id])
            let predecessor = try #require(batches.first { $0.receipts[previous] != nil })
            #expect(predecessor.plan.run == batch.plan.run && previous != item.id)
            #expect(batch.incoming[item.id] == predecessor.receipts[previous]?.recovery)
            let receipt = try #require(batch.receipts[item.id])
            let verified = try #require(receipt.verifiedAt)
            #expect(receipt.expires == verified.addingTimeInterval(86_400))
        }
    }

    @Test func newBranchNeverResurrectsEvenWithTheSameVacantSlot() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "report.md")
        let tool = try await Tool(f, directive: .files(.create, ["report.md"]))
        let old = try await apply(tool, "identical", first: true, new: true)
        try await reverse(f, old, .undo)
        let stale = try await request(f, old, .redo)
        let replacement = try await apply(tool, "identical", first: false, new: true)
        let inodeToRestore = try inode(file)
        try await reverse(f, replacement, .undo)
        let prior = try await f.service.store.editResult(old, device: f.peer).summary
        #expect(prior.files.first?.canRedo == false && prior.files.first?.reason == "conflict")
        await #expect(throws: (any Error).self) {
            try await f.service.store.editResult(old, device: f.owner, command: .reverse(stale))
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        try await reverse(f, replacement, .redo)
        #expect(try inode(file) == inodeToRestore)
        #expect(try Data(contentsOf: file) == Data("identical".utf8))
    }

    @Test func externalEqualBytesAndReusedIDsCannotRedeemUndo() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "report.md")
        let original = Data("Report revision 1".utf8)
        try original.write(to: file)
        let tool = try await Tool(f, directive: .files(.modify, ["report.md"]))
        let run = try await apply(tool, "Report revision 2", first: true)
        try await reverse(f, run, .undo)
        let stale = try await request(f, run, .redo)
        let history = try #require(try ProjectEditJournal.access(directory: f.service.host.directory,
            workspace: tool.grant.workspace, create: false) { try $0.batches(project: f.project.id) })
        let state = await f.service.store.snapshot()
        let chains = try tool.gateway.editChains(run: run, batches: history, device: f.owner, state: state)
        let chain = try #require(chains.first)
        #expect(throws: (any Error).self) { try chain.redoItem(id: chain.head.item.id, history: history) }
        try original.write(to: file, options: .atomic)
        let changed = try inode(file)
        #expect(throws: (any Error).self) { try chain.redoItem(id: UUID(), history: history) }
        await #expect(throws: (any Error).self) {
            try await f.service.store.editResult(run, device: f.owner, command: .reverse(stale))
        }
        #expect(try inode(file) == changed)
        #expect(try Data(contentsOf: file) == original)
    }
}

extension ProjectEditRedoTests {
    @Test(arguments: [false, true])
    func reviewedMoveAndDeletionNeedFreshDecisionsForRedo(occupied: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let a = f.folder.appending(path: "a.txt")
        let b = f.folder.appending(path: "b.txt")
        let old = f.folder.appending(path: "old.md")
        try Data("contents".utf8).write(to: a)
        try Data().write(to: old)
        let initial = try [inode(a), inode(old)]
        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .move, name: "a.txt", destination: "b.txt"), .init(kind: .delete, name: "old.md")], requiresReview: true))
        let move = try ProjectToolEdit(input: .init(kind: .move, name: "a.txt", destination: "b.txt"),
            source: ProjectEditTarget.read(grant: tool.grant, path: "a.txt").target,
            destination: ProjectEditTarget.vacant(grant: tool.grant, path: "b.txt"))
        let delete = try ProjectToolEdit(input: .init(kind: .delete, name: "old.md"),
            source: ProjectEditTarget.read(grant: tool.grant, path: "old.md").target, destination: nil)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([move, delete]) }
        let run = tool.claim.run.id
        let store = f.service.store
        func decision(_ result: ProjectEditResults, _ action: ProjectEditDirection) throws -> ProjectEditReviewRequest {
            let review = try #require(result.reviews.first)
            try #require(review.action == action && review.selected.count == 2)
            return .init(revision: result.revision, id: review.id, fingerprint: review.fingerprint,
                         sequence: review.sequence, selected: review.selected)
        }
        let waiting = try await store.editResult(run, device: f.owner).summary
        let original = try decision(waiting, .apply)
        _ = try await store.editResult(run, device: f.owner, command: .decide(original))
        var previous = original
        for direction in [ProjectEditDirection.undo, .redo, .undo] {
            let intent = try await request(f, run, direction)
            let review = try await store.editResult(run, device: f.peer, command: .reverse(intent)).summary
            let fresh = try decision(review, direction)
            #expect(fresh.id != previous.id && fresh.fingerprint != previous.fingerprint)
            #expect(Set(fresh.selected).isDisjoint(with: previous.selected))
            if direction == .redo {
                // Replaying approval of the original deletion cannot approve the new one.
                let replay = try await store.editResult(run, device: f.owner, command: .decide(original)).summary
                #expect(replay == review)
                #expect(try [inode(a), inode(old)] == initial)
                if occupied {
                    try Data("later draft".utf8).write(to: b)
                    await #expect(throws: (any Error).self) {
                        try await store.editResult(run, device: f.owner, command: .decide(fresh))
                    }
                    #expect(try [inode(a), inode(old)] == initial)
                    #expect(try Data(contentsOf: b) == Data("later draft".utf8))
                    return
                }
            }
            let verified = try await store.editResult(run, device: f.owner, command: .decide(fresh)).summary
            try #require(verified.reviews.isEmpty && verified.files.count == 2)
            if direction == .undo {
                #expect(try [inode(a), inode(old)] == initial)
                #expect(!FileManager.default.fileExists(atPath: b.path))
            } else {
                #expect(try inode(b) == initial[0])
                #expect(!FileManager.default.fileExists(atPath: old.path))
                #expect(!FileManager.default.fileExists(atPath: a.path))
            }
            previous = fresh
        }
    }
}
