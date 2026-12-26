import AidesCore
import AidesExecution
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import AidesServer

struct ChatSnapshotServiceTests {
    private func input(_ f: OperationFixture, files: [ChatFileAttachment]) -> NewMessage {
        NewMessage(text: "Synthetic question", modelID: f.model.id, approveCloud: false, cloudPreferenceRevision: nil,
                   computerObservation: nil, attachments: files, toolkitResourceID: nil, toolkitMailAccountID: nil)
    }

    private func jpeg() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 15, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let sink = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(sink, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(sink))
        return data as Data
    }

    @Test func explicitRetentionReopensOnlySelectedBytesAndRespectsPairing() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        var kept = ChatFileAttachment(name: "sample.pdf", text: "Page 1 · PDF text layer\nSynthetic retained content")
        kept.keepSnapshot = true
        let temporary = ChatFileAttachment(name: kept.name, text: "other content")
        let request = input(f, files: [kept, temporary])
        let service = f.service
        await #expect(throws: (any Error).self) {
            try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        }
        #expect(await service.store.snapshot().artifacts.isEmpty)
        let delivered = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        }
        let user = try #require(delivered.chats.first?.messages.first)
        #expect(user.attachments?.count == 2)
        let blocks = try #require(user.presentation?.blocks)
        #expect(blocks.map(\.id) == [kept.id.uuidString])
        let ref = try #require(blocks.first?.artifact)
        let serialized = String(decoding: try AppJSON.encoder().encode(delivered), as: UTF8.self)
        #expect(!serialized.contains("Synthetic retained content") && !serialized.contains("other content"))
        let retried = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        }
        #expect(retried.chats[0].messages == [user])
        var changed = temporary
        changed.keepSnapshot = true
        let otherRequest = input(f, files: [kept, changed])
        await ChatProjection.$enabled.withValue(true) {
            await #expect(throws: (any Error).self) {
                try await service.message(in: f.chat.id, input: otherRequest, deviceID: f.peer)
            }
        }
        let task = try #require(delivered.tasks.first?.id)
        _ = try await service.cancelTask(task, deviceID: f.owner)
        let reopened = try await AidesService(host: service.host)
        let snapshot = await reopened.store.snapshot()
        #expect(snapshot.artifacts.count == 1 && snapshot.pendingChatAttachments?[task] == nil)
        #expect(snapshot.chatState(for: f.peer).chats[0].messages[0].presentation == nil)
        let projected = ChatProjection.$enabled.withValue(true) { snapshot.chatState(for: f.owner) }
        #expect(projected.chats[0].messages[0].presentation == user.presentation)
        let workspace = try #require(snapshot.workspaceID)
        func access(_ purpose: ArtifactPurpose, message: UUID = user.id) -> ArtifactAccess {
            .init(workspaceID: workspace, areaID: f.chat.areaID, chatID: f.chat.id, messageID: message,
                  reference: ref, purpose: purpose)
        }
        for purpose: ArtifactPurpose in [.display, .saveAs, .copy, .export] {
            let actual = try await reopened.authorizedArtifact(access(purpose), deviceID: f.owner)
            #expect(actual.format == .text && String(decoding: actual.data, as: UTF8.self) == kept.text)
        }
        for purpose: ArtifactPurpose in [.model, .cite, .run, .edit] {
            #expect(throws: ArtifactFileError.unavailable) { try snapshot.requireArtifact(access(purpose), deviceID: f.peer) }
        }
        #expect(throws: ArtifactFileError.unavailable) { try snapshot.requireArtifact(access(.display, message: task), deviceID: f.owner) }
        _ = try await reopened.revoke(f.peer, deviceID: f.owner)
        await #expect(throws: (any Error).self) { try await reopened.authorizedArtifact(access(.display), deviceID: f.peer) }
        #expect(try await reopened.authorizedArtifact(access(.display), deviceID: f.owner).format == .text)
    }

    @Test(arguments: [0, 1, 2])
    func imageInReplyRequiresItsOwnOptInAndNeverReplays(_ mode: Int) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        try await service.store.update { state in state.app.models[0].supportsVision = true }
        let data = try jpeg()
        var file = ChatFileAttachment(name: "selected.png", image: data)
        file.keepSnapshot = mode > 0
        file.showImageInReply = mode > 1
        let request = input(f, files: [file])
        let sent = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        }
        #expect((sent.chats[0].messages[0].presentation != nil) == (mode > 0))
        let claim = try #require(try await service.store.claimQueuedReply())
        let snapshot = await service.store.snapshot()
        let model = try #require(snapshot.app.models.first)
        let input = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: snapshot)
        #expect(input.images == [data])
        let rendered = try input.reviewableText()
        #expect(rendered.contains("attachment:A1") == (mode == 2))
        #expect(!rendered.contains("showImageInReply") && !rendered.contains("keepSnapshot"))
        let result = CallResult(id: UUID(), output: .init(text: "First\n![sample](attachment:A1)\nLast", inputTokens: 1, outputTokens: 2))
        try await service.store.update { state in
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: model, result: result, trace: .init())
        }
        let state = await service.store.snapshot()
        let chat = state.app.chats[0]
        #expect(state.pendingChatAttachments?[claim.run.id] == nil && chat.messages.count == 2)
        #expect(state.artifacts.count == (mode > 0 ? 1 : 0))
        let next = Run(chatID: chat.id, input: Message("next", role: .user), modelID: model.id)
        let history = ChatHistory(state, chat: chat, before: 2, work: next, local: true)
        #expect(history.recent.isEmpty && history.earlier.isEmpty)
        if mode != 2 {
            #expect(chat.messages[1].presentation == nil)
            return
        }
        let blocks = try #require(chat.messages[1].presentation?.blocks)
        #expect(blocks.map(\.kind) == ["markdown", "gallery", "markdown"])
        let ref = try #require(blocks[1].artifact)
        let access = ArtifactAccess(workspaceID: try #require(state.workspaceID), areaID: f.chat.areaID,
                                    chatID: chat.id, messageID: claim.run.id, reference: ref, purpose: .display)
        let image = try await service.authorizedArtifact(access, deviceID: f.owner)
        #expect(image.data == data && image.format == .jpeg)
        var revoked = state
        revoked.app.chats[0].messages.removeFirst()
        #expect(throws: ArtifactFileError.unavailable) { try revoked.requireArtifact(access, deviceID: f.peer) }
        revoked.pruneUnownedArtifacts()
        #expect(revoked.artifacts.isEmpty)
    }

    @Test func cannotRedirectOrPasteAMarkerToSelectAnotherImage() {
        let image = MessageBlock(id: "image", kind: "gallery", fallback: "image", artifact: .init(id: UUID(), revision: 1))
        for text in ["![x](https://example.invalid/pic)", "![x](attachment:A2)", "```\n![x](attachment:A1)\n```",
                     "![x](file:///synthetic.png)", "> ![x](attachment:A1)"] {
            let blocks = ServerState.placingSnapshot(image, in: text, position: 1)?.blocks
            #expect(blocks?.map(\.kind) == ["markdown", "gallery"])
            #expect(blocks?.first?.text == text && blocks?.last == image)
        }
    }
}
