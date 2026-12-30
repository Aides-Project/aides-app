import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditOverlapTests {
    enum Root: CaseIterable {
        case same, child, renamedChild, sibling, remoteChild, remoteSibling

        var remote: Bool { self == .remoteChild || self == .remoteSibling }
        var independent: Bool { self == .sibling || self == .remoteSibling }
    }

    /// Lose the reply after a real swap, then let somebody else replace the
    /// target. A second project with its own valid grant must not erase that
    /// third version, even if it reads it as its own fresh baseline.
    @Test(arguments: Root.allCases)
    func interruptedExchangeProtectsOtherProjects(_ root: Root) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let fm = FileManager.default
        let docs = f.folder.appending(path: "docs")
        let sibling = f.folder.appending(path: "docs-backup")
        try fm.createDirectory(at: docs, withIntermediateDirectories: false)
        let file = docs.appending(path: "report.md")
        try Data("Report first draft".utf8).write(to: file)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["docs/report.md"]), mode: .ask)
        let workspace = f.service.host.directory
        let directory = root.remote ? f.root.appending(path: tool.grant.workspace.uuidString)
            .appending(path: tool.grant.grantor.uuidString) : workspace
        if root.remote {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let state = await f.service.store.snapshot()
            let intent = try #require(state.context.requests[tool.claim.run.id]?.editIntent)
            try await remotePreparation(directory, grant: tool.grant, intent: intent,
                                        name: "docs/report.md", text: "Report next draft", blocked: false)
        } else {
            let command = try tool.edit("docs/report.md", "Report next draft")
            await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        }
        try ProjectEditJournal.access(directory: directory, workspace: tool.grant.workspace, create: false) { journal in
            var batch = try #require(try journal.batches().first)
            let decision = ProjectEditDecision(id: batch.plan.id, fingerprint: batch.plan.fingerprint,
                                               sequence: 1, selected: batch.plan.items.map(\.id))
            try batch.authorize(decision, device: f.owner)
            try journal.saveBatch(&batch)
            let witness = try ProjectEditWitness(batch: batch, index: 0, workspace: directory)
            let receipt = try witness.prepare(operation: batch.plan.id, order: journal.nextEditOrder())
            batch.setStatus(0, .dispatched, receipt: receipt)
            try journal.saveBatch(&batch)
            try receipt.storage.withParent(recovery: true) { storage in
                try witness.source.withParent(grant: batch.grant) { parent, name in
                    try ProjectEditExchange.commit(from: storage, old: witness.slot, to: parent, new: name, swap: true)
                }
            }
        }
        let manual = Data("Report later draft".utf8)
        try manual.write(to: file, options: .atomic)
        if !root.remote {
            let previous = try await f.service.store.editResult(tool.claim.run.id, device: f.owner).summary
            try #require(previous.files.first?.status == .unknown)
        }
        _ = try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
        let folder: URL
        switch root {
        case .same: folder = f.folder
        case .child, .remoteChild: folder = docs
        case .renamedChild:
            try fm.moveItem(at: docs, to: sibling)
            folder = sibling
        case .sibling, .remoteSibling:
            try fm.createDirectory(at: sibling, withIntermediateDirectories: false)
            try manual.write(to: sibling.appending(path: "report.md"))
            folder = sibling
        }
        let second = Project(name: "Second", areaID: tool.grant.area)
        let chat = Chat(title: "Second", role: .task, projectID: second.id, areaID: tool.grant.area)
        let name = root == .same ? "docs/report.md" : "report.md"
        let grant = try await f.service.store.update { state in
            state.app.projects.append(second)
            state.app.chats.append(chat)
            try state.setProjectEditAccess(project: second.id, device: f.peer, target: f.owner, previous: nil,
                root: .choose(folder, directory: true), access: .init(mode: .direct, recursive: true), workspace: workspace)
            state.revise()
            return try Policy().editGrant(project: second.id, device: f.owner, state: state, workspace: workspace)
        }
        let input = NewMessage(text: "Edit " + name, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: chat.id, input: input, deviceID: f.owner)
        }
        try await f.restoreSealedEdit(.files(.modify, [name]))
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let source = try ProjectEditTarget.read(grant: grant, path: name).target
        let next = ProjectToolEdit(input: .init(kind: .modify, name: name, text: "Report later draft two"),
                                   source: source, destination: nil)
        if root.remote {
            let state = await f.service.store.snapshot()
            let intent = try #require(state.context.requests[claim.run.id]?.editIntent)
            try await remotePreparation(directory, grant: grant, intent: intent, name: name,
                                        text: "Report later draft two", blocked: !root.independent)
        } else {
            do {
                let result = try await tool.gateway.runProjectEdits(claim: claim, model: f.model, store: f.service.store,
                    operation: ProjectToolEdit.operation(run: claim.run.id), commands: [next])
                #expect(root.independent)
                #expect(result?.items.first?.status == .verified)
            } catch ProjectIO.uncertain {
                #expect(!root.independent)
                #expect(try ProjectEditTarget.read(grant: grant, path: name).target == source)
            }
        }
        #expect(try Data(contentsOf: root == .renamedChild ? sibling.appending(path: name) : file) == manual)
        try ProjectEditJournal.access(directory: directory, workspace: tool.grant.workspace, create: false) { journal throws -> Void in
            #expect(try journal.batches(project: second.id).count == (root.independent ? 1 : 0))
            #expect(try journal.batches(project: f.project.id).first?.plan.items.first?.status == (root.remote ? .dispatched : .unknown))
        }
    }

    /// Only preparation crosses the pipe. The second selection must neither
    /// reconcile the first project's evidence nor request a one-use permit.
    private func remotePreparation(_ directory: URL, grant: ProjectEditGrant, intent: ProjectEditIntent,
                                   name: String, text: String, blocked: Bool) async throws {
        let selection = UUID()
        func query(_ command: RemoteDiskCommand) async throws -> Data {
            let job = RemoteEditJob(id: UUID(), workspace: grant.workspace, area: grant.area,
                                    project: grant.project, requester: intent.device, selection: selection,
                                    binding: grant.binding, payload: try AppJSON.encoder().encode(command))
            let request = RemoteEditDiskRequest(job: job, directory: directory, workspace: grant.workspace,
                area: grant.area, project: grant.project, target: grant.grantor, selection: selection,
                root: grant.root, access: grant.binding.access)
            return try await RemoteEditDiskProcess.exchange(request) { _, _, _ in
                Issue.record("Unexpected permission request during preparation")
                return .idle
            }
        }
        let bytes = try await query(.read(intent, name, false))
        let file = try AppJSON.decoder().decode(RemoteDiskFile.self, from: bytes)
        let edit = RemoteDiskEdit(input: .init(kind: .modify, name: name, text: text), source: file.seal, destination: nil)
        do {
            let response = try await query(.prepare(intent, [edit]))
            let plan = try AppJSON.decoder().decode(RemoteDiskPlan.self, from: response)
            #expect(plan.plan?.items.first?.name == name)
            #expect(!blocked)
        } catch ProjectIO.changed {
            #expect(blocked)
        }
    }
}

extension ProjectEditOverlapTests {
    /// Both plans are valid and waiting before either dispatch. Exercise the
    /// last journal gate in both directions, including a legacy move's empty
    /// destination and a decision that declines every conflicting item.
    @Test(arguments: [false, true])
    func approvalChecksForInterveningDispatchAcrossProtocols(legacyFirst: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let original = f.folder.appending(path: "before.md")
        let bytes = Data("Original draft".utf8)
        try bytes.write(to: original)
        let (gateway, state, run) = try await f.editContext()
        let input = ProjectEditInput(kind: .move, name: "before.md", destination: "report.md")
        var legacy = try f.editPlan([input], gateway: gateway, state: state, run: run)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.create, ["report.md"]), mode: .ask)
        let edit = try tool.edit("report.md", "New report", new: true)
        await #expect(throws: ApprovalWait.self) { try await tool.execute([edit]) }
        let directory = f.service.host.directory
        try ProjectEditJournal.access(directory: directory, workspace: tool.grant.workspace, create: false) { journal in
            var batch = try #require(try journal.batches().first)
            try journal.save(legacy, inserting: true)
            let undecided = legacy
            let old = ProjectEditDecision(id: legacy.plan.id, fingerprint: legacy.plan.fingerprint,
                                         sequence: 1, selected: [input.id])
            try gateway.decideEdits(old, record: &legacy, device: f.peer, state: state)
            let decision = ProjectEditDecision(id: batch.plan.id, fingerprint: batch.plan.fingerprint,
                                               sequence: 1, selected: batch.plan.items.map(\.id))
            var approved = batch
            try approved.authorize(decision, device: f.owner)
            if legacyFirst {
                try journal.save(legacy)
                _ = try gateway.dispatchEdit(input.id, record: &legacy, state: state)
                try journal.save(legacy)
                #expect(throws: ProjectIO.uncertain) { try journal.saveBatch(&approved) }
                #expect(try journal.batches().first == batch)
                try batch.authorize(.init(id: batch.plan.id, fingerprint: batch.plan.fingerprint,
                                          sequence: 1, selected: []), device: f.owner)
                try journal.saveBatch(&batch)
                #expect(batch.plan.items.first?.status == .denied)
            } else {
                try journal.saveBatch(&approved)
                let witness = try ProjectEditWitness(batch: approved, index: 0, workspace: directory)
                let receipt = try witness.prepare(operation: approved.plan.id, order: journal.nextEditOrder())
                approved.setStatus(0, .dispatched, receipt: receipt)
                try journal.saveBatch(&approved)
                #expect(throws: ProjectIO.uncertain) { try journal.save(legacy) }
                #expect(try journal.history(run).first == undecided)
                legacy = undecided
                try gateway.decideEdits(.init(id: legacy.plan.id, fingerprint: legacy.plan.fingerprint,
                                             sequence: 1, selected: []), record: &legacy, device: f.peer, state: state)
                try journal.save(legacy)
                #expect(legacy.plan.items.first?.status == .denied)
            }
        }
        #expect(try Data(contentsOf: original) == bytes)
        #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: "report.md").path))
    }
}

extension ProjectEditOverlapTests {
    @Test(arguments: [ProjectEditDirection.undo, .redo])
    func lostLegacyReceiptBlocksRestorationWithoutConsumingItsSlot(_ action: ProjectEditDirection) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "report.md")
        let original = "Original draft"
        let next = "Original draft two"
        try Data(original.utf8).write(to: file)
        let (gateway, legacyState, legacyRun) = try await f.editContext()
        let other = f.folder.appending(path: "other.md")
        try Data(original.utf8).write(to: other)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, ["report.md", "other.md"]))
        let edits = try [tool.edit("report.md", next), tool.edit("other.md", next)]
        let plan = try #require(try await tool.execute(edits))
        let store = f.service.store
        var result = try await store.editResult(plan.run, device: f.owner).summary
        if action == .redo {
            let undo = ProjectEditReverseRequest(id: UUID(), revision: result.revision, action: .undo,
                                                 selected: result.files.map(\.id))
            result = try await store.editResult(plan.run, device: f.owner, command: .reverse(undo)).summary
        }
        try #require(result.files.count == 2 && result.files.allSatisfy { action == .undo ? $0.canUndo : $0.canRedo })
        let reversal = ProjectEditReverseRequest(id: UUID(), revision: result.revision, action: action,
                                                selected: result.files.map(\.id))
        let input = ProjectEditInput(kind: .modify, name: "report.md", text: "Legacy")
        var legacy = try f.editPlan([input], gateway: gateway, state: legacyState, run: legacyRun)
        let directory = f.service.host.directory
        try ProjectEditJournal.access(directory: directory, workspace: tool.grant.workspace, create: false) { journal in
            try journal.save(legacy, inserting: true)
            let decision = ProjectEditDecision(id: legacy.plan.id, fingerprint: legacy.plan.fingerprint,
                                               sequence: 1, selected: [input.id])
            try gateway.decideEdits(decision, record: &legacy, device: f.peer, state: legacyState)
            _ = try gateway.dispatchEdit(input.id, record: &legacy, state: legacyState)
            try journal.save(legacy)
        }
        let pin = try ComponentFilePin.choose(file, directory: false)
        await #expect(throws: ProjectIO.uncertain) {
            try await store.editResult(plan.run, device: f.peer, command: .reverse(reversal))
        }
        #expect(try ComponentFilePin.choose(file, directory: false) == pin)
        #expect(try Data(contentsOf: file) == Data((action == .undo ? next : original).utf8))
        let current = try await store.editResult(plan.run, device: f.peer).summary
        #expect(current.revision == result.revision)
        let entry = try #require(current.files.first { $0.name == "report.md" })
        #expect(entry.status == .verified && entry.reason == "unavailable" && !entry.canUndo && !entry.canRedo)
        let safe = try #require(current.files.first { $0.name == "other.md" })
        #expect(action == .undo ? safe.canUndo : safe.canRedo)
        let partial = ProjectEditReverseRequest(id: UUID(), revision: result.revision, action: action, selected: [safe.id])
        _ = try await store.editResult(plan.run, device: f.peer, command: .reverse(partial))
        #expect(try ComponentFilePin.choose(file, directory: false) == pin)
        #expect(try Data(contentsOf: other) == Data((action == .undo ? original : next).utf8))
    }
}
