import AidesCore
@testable import AidesExecution
import Foundation
import Testing
@testable import AidesServer

struct RemoteProjectEditChatTests {
    struct Change: Decodable, Sendable {
        let path, before, after: String
    }

    /// Synthetic model and local paired relay. The normal chat entry,
    /// admission, prompt isolation and resource helper run without shortcuts.
    @Test(.timeLimit(.minutes(1)), arguments: ["en", "zh"])
    func explicitChatChangesSevenRemoteFilesOnly(_ language: String) async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let store = f.service.store
        let existing = try #require(await store.snapshot().checkFolders?[f.project.id])
        _ = try await f.service.setFolder(f.project.id, change: .init(remove: existing.binding.id), device: f.owner)
        let library = try await ReviewTestLibrary(root: f.root, store: store).library
        let model = try #require(await store.snapshot().app.models.first { $0.kind == .mlx && $0.canRun })
        let samples = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/ReadingBaseline")
        let changes = try JSONDecoder().decode([Change].self, from: Data(contentsOf: samples.appending(path: "edits.json")))
        let prompts = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: samples.appending(path: "requests.json")))
        let folder = f.root.appending(path: "peer/Project")
        for change in changes {
            let file = folder.appending(path: change.path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(change.before.utf8).write(to: file)
        }
        let unrelated = folder.appending(path: "reading/other.md")
        try Data("NOT-A-TARGET".utf8).write(to: unrelated)
        let session = try await RemoteProjectEditRunTests.Session(f, mode: .direct,
            prompt: #require(prompts[language]), modelID: model.id, directive: .readingBaseline)
        try #require(session.intent.needsDiscovery)
        let target = try await RemoteProjectEditRelayRunTests.Device(f, session, folder: folder)
        let client = ModelClient(exchange: { _ in throw ModelExecutionError.unavailable },
            exchangeLines: { _, _ in throw ModelExecutionError.unavailable },
            localGenerate: { request, _, _ in
                let context = request.context
                let wire = try context.reviewableText()
                #expect(!wire.contains("NOT-A-TARGET") && !wire.contains(f.root.path))
                guard context.applicationInstructions.hasPrefix("AIDES-PROJECT-EDITS/1 ") else {
                    #expect(wire.contains("verified=7"))
                    return ModelOutput(text: "Review the file changes.", inputTokens: 14, outputTokens: 5)
                }
                let nonce = try #require(context.applicationInstructions.split(separator: "\n").first?.split(separator: " ").last)
                let block = try #require(context.blocks.first { $0.citation == "ProjectTargets" })
                let refs = try JSONDecoder().decode([[String:String]].self, from: Data(block.text.utf8))
                try #require(refs.count == 7)
                let items = try refs.map { row -> [String:String] in
                    let file = try #require(changes.first { $0.path == row["path"] })
                    #expect(row["original"] == file.before)
                    return ["ref": try #require(row["ref"]), "op":"modify", "old":file.before, "new":file.after]
                }
                let bytes = try JSONSerialization.data(withJSONObject: ["offer":String(nonce), "edits":items])
                return ModelOutput(text: String(decoding: bytes, as: UTF8.self), inputTokens: 100, outputTokens: 70)
            })
        let gateway = ModelGateway(host: f.service.host, store: store, chatGPT: f.service.chatGPT,
                                   localModels: library, client: client)
        let listener = Task { try await target.listen() }
        let status = await AgentRuntime(session.claim, gateway: gateway, notifications: ReplyNotifications(),
                                        registry: .init(workspace: f.service.host.directory), useLoop: true).run()
        listener.cancel()
        #expect(try await listener.value == 7)
        let state = await store.snapshot()
        try #require(status == .completed, "\(state.runs.first?.error ?? "nil")")
        #expect(state.consumedLookups(for: session.claim.run.id) == 1)
        #expect(try Data(contentsOf: unrelated) == Data("NOT-A-TARGET".utf8))
        for change in changes {
            #expect(try Data(contentsOf: folder.appending(path: change.path)) == Data(change.after.utf8))
            #expect(!FileManager.default.fileExists(atPath: f.folder.appending(path: change.path).path))
        }
    }
}
