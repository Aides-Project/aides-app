import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectEditAdversarialTargetTests {
    @Test(arguments: ["Directory.Build.targets", "Directory.Build.props", "CMakePresets.json",
                      "composer.json", "build.xml", "BUILD.bazel", "AGENTS.override.md"])
    func buildOrInstructionFileNeverAppliesAsAnOrdinaryLocalEdit(_ name: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let file = f.folder.appending(path: name)
        let initial = Data("Sample configuration, version 1".utf8)
        try initial.write(to: file)
        let tool = try await ProjectEditToolGatewayTests.Tool(f, directive: .files(.modify, [name]))
        let command = try tool.edit(name, "Sample configuration, version 2")
        await #expect(throws: ApprovalWait.self) { try await tool.execute([command]) }
        let pending = try await tool.batch()
        #expect(pending.selected == nil && pending.receipts.isEmpty)
        let unchanged = try Data(contentsOf: file) == initial
        #expect(unchanged)
    }

    @Test func credentialFilenameBlocksOfferAndPlanEvenWithOrdinaryContents() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let name = "client-secrets.json"
        let file = f.folder.appending(path: name)
        let initial = Data(#"{"sample":1}"#.utf8)
        try initial.write(to: file)
        try await f.registerResourceHost()
        let directory = f.service.host.directory
        let grant = try await f.service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner,
                previous: nil, root: .choose(f.folder, directory: true),
                access: .init(mode: .direct, recursive: true), workspace: directory)
            state.revise()
            return try Policy().editGrant(project: f.project.id, device: f.peer, state: state, workspace: directory)
        }
        #expect(throws: (any Error).self) { try ProjectEditTarget.read(grant: grant, path: name) }
        let input = NewMessage(text: "Edit " + name, modelID: f.model.id, approveCloud: false,
            cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil, toolkitResourceID: nil,
            toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: input, deviceID: f.peer)
        }
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let request = try #require(await f.service.store.snapshot().context.requests[claim.run.id])
        #expect(request.editBlock == nil && request.editIntent == nil)
        let gateway = OperationGateway(registry: .init(workspace: directory))
        let denied = (try? await gateway.projectToolOffer(claim: claim, model: f.model, store: f.service.store)) == nil
        #expect(denied)
        let recorded = try ProjectEditJournal.access(directory: directory, workspace: grant.workspace,
                                                       create: false) { try !$0.batches().isEmpty }
        #expect(recorded != true)
        let unchanged = try Data(contentsOf: file) == initial
        #expect(unchanged)
    }
}
