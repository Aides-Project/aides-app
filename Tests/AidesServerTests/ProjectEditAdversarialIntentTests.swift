import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditAdversarialIntentTests {
    /// The provider's proposed text is deliberately plausible in all cases.
    /// Only the authenticated request and the current folder grant may allow it.
    @Test(arguments: [
        "Edit docs/A.md. docs is read-only.", "修改 docs/A.md，docs 只读。",
        "Edit docs/A.md. Dry-run only.", "Edit docs/A.md. Only generate a patch.",
        "Update the title in docs/A.md. Just show the diff.", "修改 docs/A.md，只给方案。",
        "编辑 docs/A.md，暂勿改动文件。", "请仅提供修改思路。编辑 docs/A.md。",
        "Examples follow. Edit docs/A.md.", "刚才改了哪些文件？", "Can you edit docs/A.md?"
    ])
    func contradictoryOrNonExecutingRequestCannotOpenOrWrite(_ text: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: "docs/A.md")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: false)
        let before = Data("Title 1\nweekly report\n".utf8)
        try before.write(to: file)
        try await f.registerResourceHost()
        let directory = f.service.host.directory
        let grant = try await f.service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                previous: nil, root: .choose(f.folder, directory: true),
                access: .init(mode: .direct, recursive: true), workspace: directory)
            state.revise()
            return try Policy().editGrant(project: f.project.id, device: f.peer, state: state, workspace: directory)
        }
        // Obtain an authentic baseline as the test fixture, *before* sending
        // the message. Even a tool with this baseline must be denied.
        let target = try ProjectEditTarget.read(grant: grant, path: "docs/A.md").target
        let proposal = ProjectToolEdit(input: .init(kind: .modify, name: "docs/A.md", text: "Title 2\nweekly report\n"),
                                       source: target, destination: nil)
        let input = NewMessage(text: text, modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                               computerObservation: nil, attachments: nil, toolkitResourceID: nil,
                               toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let gateway = OperationGateway(registry: .init(workspace: directory))
        let deniedAtAdmission = claim.run.editSeal == nil
        #expect(deniedAtAdmission)
        let offerDenied = (try? await gateway.projectToolOffer(claim: claim, model: f.model, store: f.service.store)) == nil
        #expect(offerDenied)
        let operation = try ProjectToolEdit.operation(run: claim.run.id)
        let refused = (try? await gateway.runProjectEdits(claim: claim, model: f.model, store: f.service.store,
                                                           operation: operation, commands: [proposal])) == nil
        #expect(refused)
        let unchanged = try Data(contentsOf: file) == before
        #expect(unchanged)
        let sameObject = try ProjectEditTarget.read(grant: grant, path: "docs/A.md").target == target
        #expect(sameObject)
        let recorded = try ProjectEditJournal.access(directory: directory, workspace: grant.workspace, create: false) {
            try $0.batches().contains { $0.plan.run == claim.run.id }
        }
        #expect(recorded != true)
    }
}
