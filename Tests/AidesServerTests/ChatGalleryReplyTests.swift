import AidesCore
import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct ChatGalleryReplyTests {
    @Test func oneAdjacentGroupUsesOnlyExplicitPositionsAndNeverMovesPhotos() throws {
        let images = [2, 3, 5].map { index in
            (index, MessageBlock(id: "snapshot-\(index)", kind: "gallery", fallback: "Image",
                                 artifact: .init(id: UUID(), revision: 1)))
        }
        let body = """
        Before
        ![skip](attachment:A1)
        ![first](attachment:A5)
        ![again](attachment:A5)
        ![next](attachment:A2)
        After
        ![link](https://example.invalid/image)
        """
        let group = try #require(ServerState.placingSnapshots(images, in: body))
        #expect(group.blocks.map(\.kind) == ["markdown", "gallery", "gallery", "gallery", "markdown"])
        #expect(group.blocks.compactMap(\.artifact) == images.compactMap { $0.1.artifact })
        #expect(group.blocks.first?.text == "Before\n![skip](attachment:A1)\n")
        #expect(group.blocks.last?.text?.hasSuffix("After\n![link](https://example.invalid/image)") == true)
        #expect(group.blocks.last?.text?.contains("attachment:") == false)

        for text in ["\n> ![skip](attachment:A3)", "~~~\n![skip](attachment:A2)\n~~~",
                     "![skip](attachment:A20)", "![a](file:///example)"] {
            let plain = try #require(ServerState.placingSnapshots(images, in: text))
            #expect(plain.blocks.first?.text == text)
            #expect(plain.blocks.dropFirst().map(\.id) == images.map { $0.1.id })
        }
        #expect(ServerState.placingSnapshots([], in: body) == nil)
        #expect(ServerState.placingSnapshots(images, in: String(repeating: "a", count: 131073)) == nil)
    }

    @Test func selectedPhotosRemainIndependentFromRequestThroughProjection() async throws {
        let fixture = try await OperationFixture()
        defer { fixture.cleanup() }
        let service = fixture.service
        try await service.store.update { state in state.app.models[0].supportsVision = true }
        let photos = try loadCovers(in: fixture.root)
        try #require(photos.count == 3 && photos[0].name == photos[1].name)
        #expect(Set(photos.compactMap(\.image)).count == 3)
        let input = NewMessage(text: "请给我展示这些图片。", modelID: fixture.model.id, approveCloud: false,
                               cloudPreferenceRevision: nil, computerObservation: nil, attachments: photos,
                               toolkitResourceID: nil, toolkitMailAccountID: nil)
        let accepted = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: fixture.chat.id, input: input, deviceID: fixture.peer)
        }
        let origin = try #require(accepted.chats.first?.messages.first?.presentation)
        let refs = origin.blocks.compactMap(\.artifact)
        try #require(refs.count == 3 && Set(refs.map(\.id)).count == 3)
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let model = try #require(state.app.models.first)
        let body = "Before\n![photo](attachment:A1)\nAfter"
        let task = claim.run.id
        let middle = try #require(state.artifacts.values.first { $0.ref == refs[1] })
        var missing = state
        missing.artifacts[middle.blobID] = nil
        #expect(missing.snapshotReply(claim, text: body)?.blocks.compactMap(\.artifact) == [refs[0], refs[2]])
        missing.context.requests[task]?.attemptID = UUID()
        #expect(missing.snapshotReply(claim, text: body) == nil)

        let result = CallResult(id: UUID(), output: .init(text: body, inputTokens: 3, outputTokens: 2))
        try await service.store.update { current in
            try current.reserveCall(result.id, for: claim, purpose: .reply, modelID: model.id)
            current.context.calls[result.id]?.dispatchedAt = .now
            try current.completeReply(claim, model: model, result: result, trace: .init())
        }
        let saved = await service.store.snapshot()
        let reply = try #require(saved.app.chats.first?.messages.last)
        #expect(reply.presentation?.blocks.map(\.kind) == ["markdown", "gallery", "gallery", "gallery", "markdown"])
        #expect(reply.presentation?.blocks.compactMap(\.artifact) == refs)
        #expect(saved.pendingChatAttachments?[task] == nil)
        let workspace = try #require(saved.workspaceID)
        func access(_ ref: ArtifactRef, _ purpose: ArtifactPurpose) -> ArtifactAccess {
            .init(workspaceID: workspace, areaID: fixture.chat.areaID, chatID: fixture.chat.id,
                  messageID: task, reference: ref, purpose: purpose)
        }
        for (index, ref) in refs.enumerated() {
            let read = try await service.authorizedArtifact(access(ref, .display), deviceID: fixture.owner)
            #expect(read.data == photos[index].image)
            #expect(throws: ArtifactFileError.unavailable) {
                try saved.requireArtifact(access(ref, .model), deviceID: fixture.peer)
            }
        }

        var expired = saved
        expired.artifacts[middle.blobID] = ArtifactRecord(
            blobID: middle.blobID, ref: middle.ref, workspaceID: middle.workspaceID, chatID: middle.chatID,
            messageID: middle.messageID, areaID: middle.areaID, projectID: middle.projectID, format: middle.format,
            byteCount: middle.byteCount, sha256: middle.sha256, createdAt: middle.createdAt, source: middle.source,
            expiresAt: .distantPast)
        let projected = ChatProjection.$enabled.withValue(true) {
            expired.projectedMessage(reply, chatID: fixture.chat.id, deviceID: fixture.peer)
        }
        #expect(projected.presentation?.blocks.compactMap(\.artifact) == [refs[0], refs[2]])
        for purpose in [ArtifactPurpose.display, .saveAs, .copy, .export] {
            #expect(throws: ArtifactFileError.expired) {
                try expired.requireArtifact(access(refs[1], purpose), deviceID: fixture.owner)
            }
        }
        #expect(try expired.requireArtifact(access(refs[2], .display), deviceID: fixture.peer).ref == refs[2])
    }

    private func loadCovers(in root: URL) throws -> [ChatFileAttachment] {
        struct Cover: Decodable { let name: String; let png: Data }
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/covers.json")
        let covers = try JSONDecoder().decode([Cover].self, from: Data(contentsOf: path))
        return try covers.enumerated().map { index, cover in
            let folder = root.appending(path: "source-\(index)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let url = folder.appending(path: cover.name)
            try cover.png.write(to: url)
            var photo = try ChatFileSnapshot.read(url)
            photo.keepSnapshot = true
            photo.showImageInReply = true
            return photo
        }
    }
}
