import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditOverlapTests {
    enum Root: CaseIterable {
        case same, child, renamedChild, sibling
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
        let tool = try await ProjectEditToolGatewayTests.Tool(f, prompt: "Edit docs/report.md", mode: .ask)
        let command = try tool.edit("docs/report.md", "Report next draft")
        await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        let directory = f.service.host.directory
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
                try witness.source.withParent(grant: tool.grant) { parent, name in
                    try ProjectEditExchange.commit(from: storage, old: witness.slot, to: parent, new: name, swap: true)
                }
            }
        }
        let manual = Data("Report later draft".utf8)
        try manual.write(to: file, options: .atomic)
        let previous = try await f.service.store.editResult(tool.claim.run.id, device: f.owner).summary
        try #require(previous.files.first?.status == .unknown)
        _ = try await f.service.cancelTask(tool.claim.run.id, deviceID: f.owner)
        let folder: URL
        switch root {
        case .same: folder = f.folder
        case .child: folder = docs
        case .renamedChild:
            try fm.moveItem(at: docs, to: sibling)
            folder = sibling
        case .sibling:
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
                root: .choose(folder, directory: true), access: .init(mode: .direct, recursive: true), workspace: directory)
            state.revise()
            return try Policy().editGrant(project: second.id, device: f.owner, state: state, workspace: directory)
        }
        let input = NewMessage(text: "Edit " + name, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
            computerObservation: nil, attachments: nil, toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: chat.id, input: input, deviceID: f.owner)
        }
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let source = try ProjectEditTarget.read(grant: grant, path: name).target
        let next = ProjectToolEdit(input: .init(kind: .modify, name: name, text: "Report later draft two"),
                                   source: source, destination: nil)
        do {
            let result = try await tool.gateway.runProjectEdits(claim: claim, model: f.model, store: f.service.store,
                operation: ProjectToolEdit.operation(run: claim.run.id), commands: [next])
            #expect(root == .sibling)
            #expect(result?.items.first?.status == .verified)
        } catch ProjectIO.uncertain {
            #expect(root != .sibling)
            #expect(try ProjectEditTarget.read(grant: grant, path: name).target == source)
        }
        #expect(try Data(contentsOf: root == .renamedChild ? sibling.appending(path: name) : file) == manual)
        try ProjectEditJournal.access(directory: directory, workspace: tool.grant.workspace, create: false) { journal throws -> Void in
            #expect(try journal.batches(project: second.id).count == (root == .sibling ? 1 : 0))
            #expect(try journal.batches(project: f.project.id).first?.plan.items.first?.status == .unknown)
        }
    }
}
