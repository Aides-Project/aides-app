import AidesCore
import AidesExecution
import Foundation
import Testing
import Vapor
@testable import AidesServer

/// Run in separate processes with and without AIDES_DISABLE_PRESENTATION=1.
/// Neither test changes the environment of concurrent server suites.
struct ServerPresentationModeTests {
    private let disabled = ProcessInfo.processInfo.environment["AIDES_DISABLE_PRESENTATION"] == "1"

    @Test func historicalReplyKeepsTextAndOwnershipAcrossServerRollback() async throws {
        let f = try await OperationFixture()
        defer { f.cleanup() }
        let service = f.service
        let paired = try await service.pair(code: service.host.createInvite(), name: "Synthetic client")
        let approval = ChangeApproval(mode: .full, previous: nil, confirmed: true)
        _ = try await service.setApproval(f.chat.id, change: approval, device: f.owner)
        let file = ChatFileAttachment(name: "temporary.txt", text: "one-turn-input")
        let question = NewMessage(text: "Read this text", modelID: f.model.id, approveCloud: false,
                                  cloudPreferenceRevision: nil, computerObservation: nil, attachments: [file],
                                  toolkitResourceID: nil, toolkitMailAccountID: nil)
        _ = try await service.message(in: f.chat.id, input: question, deviceID: f.peer)
        let claim = try #require(try await service.store.claimQueuedReply())
        let cursor = try await service.bootstrap(deviceID: paired.deviceID).cursor
        let task = claim.run.id
        let files = ArtifactFiles(directory: service.host.directory)
        let bytes = Data("retained-file-body".utf8)
        let object = try files.prepare(data: bytes, format: .text, workspaceID: cursor.workspaceID,
            chatID: f.chat.id, messageID: task, areaID: f.chat.areaID, projectID: f.chat.projectID, source: .generated)
        let ref = object.record.ref
        let display = MessagePresentation(blocks: [
            .init(id: "code", kind: "code", fallback: "Example", text: "historical-code"),
            .init(id: "doc", kind: "file", fallback: "File", artifact: ref)
        ])
        let result = CallResult(id: UUID(), output: .init(text: "Safe answer", inputTokens: 3, outputTokens: 2))
        try await service.store.update { state in
            try state.reserveCall(result.id, for: claim, purpose: .reply, modelID: f.model.id)
            state.context.calls[result.id]?.dispatchedAt = .now
            try state.completeReply(claim, model: f.model, result: result, trace: .init())
            // Simulate a previous host's successful rich commit, including
            // the journal entry consumed by a client with an earlier cursor.
            let index = try #require(state.app.chats[0].messages.firstIndex { $0.id == task })
            state.app.chats[0].messages[index].presentation = display
            try object.insert(into: &state.artifacts)
        }
        let reopened = try await AidesService(host: service.host)
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: reopened)
            func request(_ path: String, post: Data? = nil) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: paired.token)
                headers.add(name: ChatPresentationProtocol.header, value: ChatPresentationProtocol.version)
                let request = Request(application: app, method: post == nil ? .GET : .POST,
                    url: URI(string: "/api/v1/" + path), headers: headers,
                    collectedBody: ByteBuffer(bytes: post ?? Data()), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            for route in ["state", "events", "sync/bootstrap", "sync/changes?after=" + cursor.token] {
                let response = try await request(route)
                #expect(response.status == .ok)
                #expect(response.headers[ChatPresentationProtocol.header] == (disabled ? [] : [ChatPresentationProtocol.version]))
                let text = String(decoding: try #require(response.body.data), as: UTF8.self)
                #expect(text.contains("Safe answer"))
                #expect(text.contains("historical-code") == !disabled)
                #expect(text.contains(ref.id.uuidString) == !disabled)
                #expect(!text.contains("one-turn-input") && !text.contains("retained-file-body"))
            }
            let read = ArtifactAccess(workspaceID: cursor.workspaceID, areaID: f.chat.areaID, chatID: f.chat.id,
                                      messageID: task, reference: ref, purpose: .display)
            let response = try await request("chat/artifacts", post: JSONEncoder().encode(read))
            #expect(response.status == (disabled ? .forbidden : .ok))
            #expect((response.body.data == bytes) == !disabled)
            let cards = "chat/\(task)/cards"
            #expect(try await request(cards).status == (disabled ? .badRequest : .ok))
            if disabled {
                for action in ["start", "event", "origin", "revise"] {
                    #expect(try await request("chat/canvas/" + action, post: Data("{}".utf8)).status == .forbidden)
                }
                #expect(try await request(cards + "/\(UUID())/action", post: Data("{}".utf8)).status == .badRequest)
                await #expect(throws: ArtifactFileError.unavailable) {
                    try await reopened.authorizedArtifact(read, deviceID: paired.deviceID)
                }
            }
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
        let state = await reopened.store.snapshot()
        #expect(state.app.chats[0].messages.last?.presentation == display)
        #expect(state.app.chats[0].approval?.mode == .full)
        #expect(state.chatState.projects.first?.checkBinding != nil)
        #expect(state.pendingChatAttachments?[task] == nil)
        #expect(state.runs.first { $0.id == task }?.status == .completed)
        #expect(state.app.metrics.requests == 1)
        // The persisted creation timestamp has second precision.
        let saved = try #require(state.artifacts[object.record.blobID])
        #expect(saved.ref == ref && saved.messageID == task && saved.workspaceID == cursor.workspaceID)
        #expect(saved.source == .generated && saved.expiresAt == nil)
        #expect(saved.sha256 == object.record.sha256)
        #expect(try files.read(saved) == bytes)
    }
}
