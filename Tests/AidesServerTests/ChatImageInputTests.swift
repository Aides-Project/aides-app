import AidesCore
import Foundation
import Testing
@testable import AidesServer

struct ChatImageInputTests {
    @Test(arguments: [false, true])
    func galleryMarkerIsOnlySuggestedForPurePhotoReplies(_ mixed: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        try await service.store.update { $0.app.models[0].supportsVision = true }
        struct Cover: Decodable { let name: String; let png: Data }
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline/covers.json")
        let covers = try JSONDecoder().decode([Cover].self, from: Data(contentsOf: path))
        var files = try covers.enumerated().map { index, cover in
            let url = f.root.appending(path: cover.name)
            try cover.png.write(to: url)
            var photo = try ChatFileSnapshot.read(url)
            photo.keepSnapshot = true
            photo.showImageInReply = index > 0
            return photo
        }
        var request = NewMessage(text: "Compare these pictures", modelID: f.model.id, approveCloud: false,
                                 cloudPreferenceRevision: nil, computerObservation: nil, attachments: files,
                                 toolkitResourceID: nil, toolkitMailAccountID: nil)
        if mixed {
            var choice = TurnSelection(revision: await service.store.snapshot().contextRevision ?? 0)
            choice.modelID = f.model.id
            choice.lookup = true
            request.selection = choice
        }
        _ = try await ChatProjection.$enabled.withValue(true) {
            try await service.message(in: f.chat.id, input: request, deviceID: f.peer)
        }
        let claim = try #require(try await service.store.claimQueuedReply())
        let state = await service.store.snapshot()
        let model = try #require(state.app.models.first)
        let context = try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state)
        #expect(context.images == files.compactMap(\.image))
        #expect(Set(context.images).count == 3)
        let guidance = context.applicationInstructions
        #expect(guidance.contains("attachment:A2") == !mixed)
        #expect(!guidance.contains("attachment:A1") && !guidance.contains("attachment:A3"))
        let readable = try context.reviewableText()
        #expect(!readable.contains("showImageInReply") && !readable.contains("keepSnapshot"))
        for file in files {
            #expect(!readable.contains(file.id.uuidString))
        }
        // An alternate snapshot with identical labels but different display
        // permissions must not be able to change the approved image marker.
        files[0].showImageInReply = true
        var changed = state
        changed.pendingChatAttachments?[claim.run.id] = .init(deviceID: f.peer, files: files)
        #expect(throws: StorageError.self) {
            try ChatContextPreparation.prepare(work: claim.run, model: model, snapshot: state, attachmentState: changed)
        }
    }
}
