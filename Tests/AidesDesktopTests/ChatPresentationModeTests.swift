#if DEBUG
import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

/// Run in a separate process. Never toggle the production flag mid-session.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["AIDES_DISABLE_PRESENTATION"] == "1"))
@MainActor
struct ChatPresentationModeTests {
    @Test func existingMessagesUseOnlyDurableTextAndLabelsWithoutMutatingHistory() {
        let attachment = ChatFileAttachment(name: "kept.txt", text: "Attachment body")
        let ref = ArtifactRef(id: UUID(), revision: 1)
        let snap = MessageBlock(id: attachment.id.uuidString, kind: "file", fallback: attachment.name, artifact: ref)
        let question = Message("Prompt", role: .user, attachments: [attachment.label], presentation: .init(blocks: [snap]))
        let rows = ChatAttachmentRows(message: question, streaming: false)
        #expect(rows.snapshots == nil)
        #expect(rows.labels == [attachment.label])
        #expect(question.presentation?.blocks == [snap])
        let block = MessageBlock(id: "w", kind: "canvas", fallback: "Canvas", artifact: ref)
        let reply = Message("Summary", role: .assistant, presentation: .init(blocks: [block]))
        let secret = reply.displaying("Private", until: .distantFuture)
        for message in [reply, secret] {
            #expect(ChatReplyBody(message, streaming: false) == .literal("Summary"))
            #expect(ChatReplyCopy.text(for: message) == "Summary")
        }
        #expect(reply.presentation?.blocks == [block])
        #expect(secret.text == "Private")
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Rollback", role: .task)
        chat.messages = [question, reply]
        workspace.state.chats = [chat]
        let context = ChatBlockContext(workspace: workspace, chat: chat, message: reply, block: block,
                                       scope: .init(workspace, chat, reply, block), lifetime: ChatBlockLifetime())
        #expect(!context.isCurrent)
        #expect(!context.expanded.isCurrent)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_NATIVE"] == "1"))
    func visibleHistoryDoesNotMountAnInteractiveTable() async throws {
        let workspace = Workspace(preview: true)
        var chat = Chat(title: "Rollback", role: .task)
        let body: ComponentJSON = .object([
            "columns": .array([.string("Column")]),
            "rows": .array([.array([.string("Hidden")])])
        ])
        chat.messages = [Message("Prompt", role: .user), Message("Readable summary", role: .assistant,
            presentation: .init(blocks: [.init(id: "a", kind: "table", fallback: "Table", payload: body)]))]
        workspace.state.chats = [chat]
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat)
        defer { fixture.window.close() }
        try await fixture.waitForElement {
            $0.accessibilityIdentifier?() == "chat-durable-text"
                && ($0.accessibilityValue?() as String?) == "Readable summary"
        }
        #expect(fixture.find(NSTableView.self).isEmpty)
        if let path = ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_EVIDENCE"] {
            try fixture.capture(to: URL(fileURLWithPath: path).appending(path: "rollback-text.png"))
        }
    }

    @Test func textOnlyTransportStillAuthenticatesAndIgnoresUnsolicitedDisplayFields() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TextOnlyPeer.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = ServerClient(endpoint: try ServerEndpoint("https://text-only.example.invalid"),
                                  credential: .init(token: "synthetic", deviceID: UUID()),
                                  requests: ConnectionRequests(revoked: {}))
        try await ServerClient.$testSession.withValue(session) {
            let messages: [Message] = try await client.get(["state"])
            #expect(messages.map(\.text) == ["Summary", "Private placeholder"])
            #expect(messages.allSatisfy { $0.privateReplyExpiry == nil && $0.presentation == nil })
            let task = UUID()
            for path in [["chat", task.uuidString, "cards"], ["chat", "canvas", "origin"],
                         ["chat", "canvas", "revise"], ["chat", "artifacts"]] {
                do {
                    let _: [Message] = try await client.get(path)
                    Issue.record("Unexpected display request")
                } catch is CancellationError {}
            }
            let access = ArtifactAccess(workspaceID: UUID(), areaID: nil, chatID: UUID(), messageID: task,
                                        reference: ArtifactRef(id: UUID(), revision: 1), purpose: .display)
            do {
                _ = try await client.artifact(access)
                Issue.record("Unexpected artifact download")
            } catch is CancellationError {}
            #expect(ChatPresentationMode.allows(["chat", "canvas", "stop"]))
            #expect(ChatPresentationMode.allows(["tasks", task.uuidString, "progress"]))
            #expect(ChatPresentationMode.allows(["chats", task.uuidString, "approval"]))
        }
    }
}

private final class TextOnlyPeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, url.path == "/api/v1/state",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic",
              request.value(forHTTPHeaderField: ChatPresentationProtocol.header) == nil else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        let reply = Message("Summary", role: .assistant, presentation: .init(blocks: [
            .init(id: "b", kind: "code", fallback: "Code", text: "let x = 1")
        ]))
        let secret = Message("Private placeholder", role: .assistant)
            .displaying("Temporary content", until: Date.now.addingTimeInterval(60))
        let headers = [ChatPresentationProtocol.header: ChatPresentationProtocol.version]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers),
              let data = try? AppJSON.encoder().encode([reply, secret]) else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidResponse)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
#endif
