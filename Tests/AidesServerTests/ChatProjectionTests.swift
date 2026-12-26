import AidesCore
import Foundation
import Testing
import Vapor
@testable import AidesServer

struct ChatProjectionTests {
    @Test func eachRequestNegotiatesSeparatelyAndDropsDeniedLocators() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.path])
        let service = try await AidesService(host: host)
        let client = try await service.pair(code: host.createInvite(), name: "Synthetic")
        let locator = ArtifactRef(id: UUID(), revision: 1)
        let blocks = [
            MessageBlock(id: "b1", kind: "code", fallback: "Example", text: "let x = 42"),
            MessageBlock(id: "b2", kind: "file", fallback: "File unavailable",
                         text: "private label", payload: .string("private payload"), artifact: locator)
        ]
        let answer = Message("Summary", role: .assistant, presentation: .init(blocks: blocks))
        try await service.store.update { state in
            var chat = Chat(title: "Example", role: .task)
            chat.messages = [Message("Question", role: .user), answer]
            state.app.chats = [chat]
            state.revise()
        }
        let app = try await Application.make(.testing)
        do {
            configureRoutes(app, service: service)
            func read(_ path: String, versions: [String]) async throws -> Response {
                var headers = HTTPHeaders()
                headers.bearerAuthorization = .init(token: client.token)
                for value in versions { headers.add(name: ChatPresentationProtocol.header, value: value) }
                let request = Request(application: app, method: .GET, url: URI(string: "/api/v1/" + path),
                                      headers: headers, collectedBody: ByteBuffer(), on: app.eventLoopGroup.next())
                return try await app.responder.current.respond(to: request).get()
            }
            for path in ["state", "events", "sync/bootstrap"] {
                for versions in [["1"], [], ["1", "1"], ["2"], ["1"]] {
                    let enabled = versions == ["1"]
                    let response = try await read(path, versions: versions)
                    #expect(response.status == .ok)
                    #expect(response.headers[ChatPresentationProtocol.header] == (enabled ? ["1"] : []))
                    #expect(response.headers.first(name: .cacheControl) == "no-store")
                    let bytes = try #require(response.body.data)
                    let text = String(decoding: bytes, as: UTF8.self)
                    #expect(text.contains("Summary"))
                    #expect(text.contains("let x = 42") == enabled)
                    #expect(text.contains("File unavailable") == enabled)
                    #expect(!text.contains("private label") && !text.contains("private payload"))
                    #expect(!text.contains(locator.id.uuidString))
                }
            }
            // Filtering must not rewrite the canonical history.
            let original = await service.store.snapshot().app.chats.first?.messages.last
            #expect(original == answer)
        } catch {
            try? await app.asyncShutdown()
            throw error
        }
        try await app.asyncShutdown()
    }
}
