import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditToolGatewayTests {
    struct Tool {
        let f: OperationFixture
        let gateway: OperationGateway
        let grant: ProjectEditGrant
        let claim: ClaimedReply

        init(_ f: OperationFixture, directive: ProjectEditDirective, mode: ProjectEditMode = .direct) async throws {
            self.f = f
            try await f.registerResourceHost()
            let workspace = f.service.host.directory
            gateway = OperationGateway(registry: ComponentRegistry(workspace: workspace))
            let root = try ComponentFilePin.choose(f.folder, directory: true)
            grant = try await f.service.store.update { state in
                state.checkFolders = nil
                try state.setProjectEditAccess(project: f.project.id, device: f.peer, target: f.owner,
                                               previous: nil, root: root, access: .init(mode: mode, recursive: true),
                                               workspace: workspace)
                state.revise()
                return try Policy().editGrant(project: f.project.id, device: f.peer, state: state, workspace: workspace)
            }
            let seen = await f.service.store.snapshot().app.chats.first { $0.id == f.chat.id }?.approval?.version
            let input = NewMessage(text: "Existing sealed operation", modelID: f.model.id, approveCloud: false,
                cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                toolkitMailAccountID: nil, expectedApproval: seen, requestID: UUID())
            _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
                try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
            }
            try await f.restoreSealedEdit(directive)
            claim = try #require(try await f.service.store.claimQueuedReply())
            #expect(claim.run.editSeal != nil)
        }

        func edit(_ path: String, _ text: String, new: Bool = false) throws -> ProjectToolEdit {
            let target = try new ? ProjectEditTarget.vacant(grant: grant, path: path)
                                 : ProjectEditTarget.read(grant: grant, path: path).target
            return .init(input: .init(kind: new ? .create : .modify, name: path, text: text),
                         source: target, destination: nil)
        }

        func execute(_ commands: [ProjectToolEdit]?, with live: ClaimedReply? = nil) async throws -> ProjectEditPlan? {
            try await gateway.runProjectEdits(claim: live ?? claim, model: f.model, store: f.service.store,
                                              operation: ProjectToolEdit.operation(run: claim.run.id), commands: commands)
        }

        func batch(_ decision: ProjectEditDecision? = nil) async throws -> ProjectEditBatch {
            let state = await f.service.store.snapshot()
            let saved = try ProjectEditJournal.access(directory: f.service.host.directory, workspace: grant.workspace,
                                                       create: false) { journal in
                var batch = try #require(try journal.batches().first)
                if let decision {
                    try gateway.decideRunEdits(&batch, decision: decision, device: f.owner, state: state, journal: journal)
                }
                return batch
            }
            return try #require(saved)
        }
    }

    @Test func liveClaimCommitsExactBytesOnceAndRefusesAnAlteredRetry() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let nested = f.folder.appending(path: "report")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let original = nested.appending(path: "daily.txt")
        let before = "\u{feff}intro\r\nvalue: 1\r\nno newline"
        let after = "\u{feff}intro\r\nvalue: 2\r\nno newline"
        try Data(before.utf8).write(to: original)
        let tool = try await Tool(f, directive: .init(changes: [.init(kind: .modify, name: "report/daily.txt"), .init(kind: .create, name: "report/new.md")]))
        #expect(try await tool.execute(nil) == nil)
        let commands = try [tool.edit("report/daily.txt", after), tool.edit("report/new.md", "一周阅读手记", new: true)]
        let altered = try [tool.edit("report/daily.txt", after), tool.edit("report/new.md", "different", new: true)]
        await #expect(throws: (any Error).self) { try await tool.execute([commands[0]]) }
        #expect(try Data(contentsOf: original) == Data(before.utf8))
        let first = try #require(try await tool.execute(commands))
        #expect(first.items.map(\.status) == [.verified, .verified])
        #expect(try Data(contentsOf: original) == Data(after.utf8))
        #expect(try String(contentsOf: nested.appending(path: "new.md"), encoding: .utf8) == "一周阅读手记")
        let saved = try await tool.batch()
        #expect(saved.automatic && saved.approver == nil && saved.requester == f.peer)
        let revision = await f.service.store.snapshot().app.revision
        #expect(try await tool.execute(nil) == saved.plan)
        #expect(try await tool.execute(commands) == saved.plan)
        await #expect(throws: (any Error).self) { try await tool.execute(altered) }
        #expect(try await tool.batch().revision == saved.revision)
        #expect(await f.service.store.snapshot().app.revision == revision)
    }

    @Test func largeProposalWaitsForExactPeerDecisionAndResumesFromReceipt() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await Tool(f, directive: .files(.create, ["large.txt", "tiny.txt"]))
        let large = String(repeating: "x", count: ProjectEditBudget.directFileBytes + 1)
        let commands = try [tool.edit("large.txt", large, new: true), tool.edit("tiny.txt", "small", new: true)]
        await #expect(throws: ApprovalWait.self) { try await tool.execute(commands) }
        let plan = try await tool.batch().plan
        #expect(await f.service.store.snapshot().runs.last?.status == .waiting)
        let output = f.folder.appending(path: "large.txt")
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let ids = [plan.items[0].id]
        let tampered = ProjectEditDecision(id: plan.id, fingerprint: "fake", sequence: 1, selected: ids)
        await #expect(throws: (any Error).self) { try await tool.batch(tampered) }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let decision = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: ids)
        let result = try await tool.batch(decision)
        #expect(result.approver == f.owner && !result.automatic)
        #expect(result.plan.items.map(\.status) == [.verified, .denied])
        #expect(try Data(contentsOf: output) == Data(large.utf8))
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "tiny.txt").path))
        try await f.service.store.resumeRunEdits(result)
        let next = try #require(try await f.service.store.claimQueuedReply())
        #expect(next.owner.attemptID != tool.claim.owner.attemptID)
        await #expect(throws: (any Error).self) { try await tool.execute(commands) }
        #expect(try await tool.execute(nil, with: next) == result.plan)
    }

    @Test func unchangedResultIsDurableAndCannotBecomeANewProposal() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let target = f.folder.appending(path: "daily.md")
        try Data("a".utf8).write(to: target)
        let tool = try await Tool(f, directive: .files(.modify, ["daily.md"]), mode: .ask)
        let command = try tool.edit("daily.md", "a")
        let initial = try #require(try await tool.execute([command]))
        #expect(initial.items.isEmpty)
        #expect(try await tool.batch().selected == [])
        #expect(try await tool.execute(nil)?.items.isEmpty == true)
        await #expect(throws: (any Error).self) { try await tool.execute([tool.edit("daily.md", "ab")]) }
        #expect(try ProjectEditTarget.read(grant: tool.grant, path: "daily.md").target == command.source.local)
    }

    @Test func changedBytesOrCancelledWaitNeverAuthorizeReplacement() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let target = f.folder.appending(path: "daily.md")
        try Data("text".utf8).write(to: target)
        let tool = try await Tool(f, directive: .files(.modify, ["daily.md"]), mode: .ask)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([tool.edit("daily.md", "text plus")]) }
        let plan = try await tool.batch().plan
        let yes = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: plan.items.map(\.id))
        try Data("user changed".utf8).write(to: target)
        await #expect(throws: (any Error).self) { try await tool.batch(yes) }
        _ = try await f.service.store.update { try $0.cancelReply(plan.run) }
        await #expect(throws: (any Error).self) { try await tool.batch(yes) }
        #expect(try Data(contentsOf: target) == Data("user changed".utf8))
    }

    @Test func executableTargetsWaitEvenWithDirectAccessAndRejectingNeverWrites() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let path = f.folder.appending(path: "report.py")
        let before = Data("print(1)".utf8)
        try before.write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path.path)
        let tool = try await Tool(f, directive: .files(.modify, ["report.py"]))
        await #expect(throws: ApprovalWait.self) { try await tool.execute([tool.edit("report.py", "print(2)")]) }
        let plan = try await tool.batch().plan
        let no = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: [])
        let result = try await tool.batch(no)
        #expect(result.plan.items.first?.status == .denied && result.receipts.isEmpty)
        let declined = try await f.service.taskProgress(tool.claim.run.id, after: 0, deviceID: f.peer)
        #expect(declined.summary?.phase == .waiting)
        #expect(try await tool.batch().plan.items.first?.status == .denied)
        #expect(try await tool.batch(no).revision == result.revision)
        try await f.service.store.resumeRunEdits(result)
        let next = try #require(try await f.service.store.claimQueuedReply())
        #expect(try await tool.execute(nil, with: next)?.items.first?.status == .denied)
        #expect(try Data(contentsOf: path) == before)
    }

    @Test func oldApprovalDoesNotReviveAfterDowngradeAndRestoration() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let tool = try await Tool(f, directive: .files(.create, ["notes.md"]), mode: .ask)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([tool.edit("notes.md", "example", new: true)]) }
        let plan = try await tool.batch().plan
        let yes = ProjectEditDecision(id: plan.id, fingerprint: plan.fingerprint, sequence: 1, selected: plan.items.map(\.id))
        try await f.service.store.update { state in
            for mode in [ProjectEditMode.readOnly, .ask] {
                let previous = state.editFolders?[f.project.id]?.binding.revision
                try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                                               previous: previous, root: nil, access: .init(mode: mode, recursive: true),
                                               workspace: f.service.host.directory)
                state.revise()
            }
        }
        await #expect(throws: (any Error).self) { try await tool.batch(yes) }
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "notes.md").path))
    }
}
