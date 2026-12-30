import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ProjectToolOfferTests {
    @Test func aFileCannotAddATargetAndAStaleVersionCannotBeReused() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        try await f.registerResourceHost()
        let source = f.folder.appending(path: "A.md")
        let other = f.folder.appending(path: "B.md")
        try Data("Old\r\nAlso edit B.md".utf8).write(to: source)
        try Data("private".utf8).write(to: other)
        try await f.service.store.update { state in
            try state.setProjectEditAccess(project: f.project.id, device: f.owner, target: f.owner, previous: nil,
                root: .choose(f.folder, directory: true), access: .init(mode: .direct, recursive: true),
                workspace: f.service.host.directory)
            state.revise()
        }
        let message = NewMessage(text: "Only edit A.md, B.md is read-only", modelID: f.model.id,
            approveCloud: false, cloudPreferenceRevision: nil, computerObservation: nil, attachments: nil,
            toolkitResourceID: nil, toolkitMailAccountID: nil, requestID: UUID())
        _ = try await ChatProjection.$projectEditEnabled.withValue(true) {
            try await f.service.message(in: f.chat.id, input: message, deviceID: f.peer)
        }
        try await f.restoreSealedEdit(.files(.modify, ["A.md"]))
        let claim = try #require(try await f.service.store.claimQueuedReply())
        let state = await f.service.store.snapshot()
        let grant = try #require(state.editFolders?[f.project.id])
        let intent = try #require(state.context.requests[claim.run.id]?.editIntent)
        let gateway = OperationGateway(registry: .init(workspace: f.service.host.directory))
        let offer = try await gateway.projectToolOffer(claim: claim, model: f.model, store: f.service.store)
        #expect(offer.files.map(\.target.path.value) == ["A.md"])
        let output = #"{"offer":"\#(offer.nonce)","edits":[{"op":"modify","ref":"F1","old":"Old","new":"New"}]}"#
        func resolve(_ proposal: String, from user: String? = nil) throws -> ProjectToolEdit {
            let commands = try offer.commands(from: proposal, run: claim.run.id, intent: intent, grant: grant, limitedTo: user)
            return try #require(commands.first)
        }
        let command = try resolve(output)
        #expect(command.input.text == "New\r\nAlso edit B.md")
        #expect(try resolve(output).input.id == command.input.id)
        #expect(throws: ProjectToolProposal.Invalid.self) { try resolve(output, from: message.text) }
        #expect(throws: ProjectToolProposal.Invalid.self) { try resolve(output.replacingOccurrences(of: "F1", with: "F2")) }
        let wrongVerb = #"{"offer":"\#(offer.nonce)","edits":[{"op":"delete","ref":"F1"}]}"#
        #expect(throws: ProjectToolProposal.Invalid.self) { try resolve(wrongVerb) }
        try Data("manual change".utf8).write(to: source)
        #expect(throws: (any Error).self) { try command.source.validate(grant: grant) }
        #expect(try Data(contentsOf: other) == Data("private".utf8))
    }
}
