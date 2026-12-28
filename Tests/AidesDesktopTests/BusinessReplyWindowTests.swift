#if DEBUG
import AidesCore
import AppKit
import Testing
@testable import AidesDesktop

/// Same synthetic message for all three response headers. The legacy case
/// deliberately supplies the extra wire fields to exercise the client guard.
private final class BusinessReplyPeer: URLProtocol, @unchecked Sendable {
    static let workspace = UUID(), replyID = UUID(), origin = UUID(), attempt = UUID(), chat = UUID()
    static let sources = [
        ContextCitation(id: "R5", kind: .reference, location: .init(UUID()), label: "Dispatch.csv"),
        ContextCitation(id: "R2", kind: .reference, location: .init(UUID()), label: "Zones.md")
    ]
    static let pins = [("src1:R5:pin:source-1", "R5"), ("src1:R2:pin:source-2", "R2")]
    static func summary(_ zh: Bool) -> String { zh ? "查到两笔记录。" : "Two records found." }
    static func markdown(_ zh: Bool) -> String {
        let zone = zh ? "西区" : "West"
        return "**TR-918** · \(zone) · -31.40 EUR\n\n**AA-024** · \(zone) · +840.05 EUR"
    }

    private func state(_ zh: Bool) -> AppState {
        let body = Self.markdown(zh)
        let citations = Self.pins.map { pin, key in
            MessageBlock(id: pin, kind: "citation", fallback: zh ? "查看来源" : "View source",
                         payload: .object(["key": .string(key)]))
        }
        let paragraph = MessageBlock(id: "rows", kind: "markdown", fallback: body, text: body)
        var reply = Message(Self.summary(zh), role: .assistant, id: Self.replyID,
                            presentation: .init(blocks: [paragraph] + citations))
        reply.turnIdentity = .init(workspaceID: Self.workspace, areaID: nil, projectID: nil, chatID: Self.chat,
                                   originMessageID: Self.origin, taskID: Self.replyID, attemptID: Self.attempt)
        let model = ModelProfile(name: "Test model", kind: .mock, endpoint: "", model: "context-fixture")
        var chat = Chat(title: zh ? "调拨" : "Transfers", role: .task, id: Self.chat)
        chat.modelID = model.id
        chat.messages = [Message(zh ? "按原顺序列出单号、分区和金额。" :
                                    "Show the IDs, zones and amounts in source order.", role: .user, id: Self.origin), reply]
        var result = AppState()
        result.models = [model]
        result.chats = [chat]
        return result
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        do {
            guard let url = request.url, url.host == "127.0.0.1", url.port == 53492, request.httpMethod == "GET",
                  let token = request.value(forHTTPHeaderField: "Authorization") else { throw ServerError.invalidAddress }
            var headers = [String: String]()
            if !token.hasSuffix("-legacy") { headers[ChatPresentationProtocol.header] = ChatPresentationProtocol.version }
            if token.hasSuffix("-modern") { headers[ChatPresentationProtocol.turnHeader] = ChatPresentationProtocol.turnVersion }
            let data: Data
            if url.path == "/api/v1/state" {
                data = try AppJSON.encoder().encode(state(token.hasPrefix("Bearer zh-")))
            } else if url.path == "/api/v1/context/trace/\(Self.replyID.uuidString)", url.query == "display=citation" {
                var trace = ContextTrace()
                trace.sources = Self.sources
                let pins = Dictionary(uniqueKeysWithValues: Self.pins)
                data = try AppJSON.encoder().encode(ChatCitationTrace(trace: trace, anchors: [:], displayPins: pins))
            } else { throw ServerError.invalidResponse }
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)
            else { throw ServerError.invalidResponse }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["AIDES_BUSINESS_REPLY_NATIVE"] == "1"))
@MainActor
struct BusinessReplyWindowTests {
    @Test(arguments: [false, true], ["modern", "legacy", "v1"])
    func orderedRecordsWithTwoSourcesAndTextOnlyFallback(zh: Bool, mode: String) async throws {
        try #require(ChatPresentationMode.enabled && ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_LIVE"] != "1")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [BusinessReplyPeer.self]
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        try await ReadingBaselineWindowTests.withLanguage(zh ? .simplifiedChinese : .english) {
            try await exercise(zh: zh, mode: mode, session: session)
        }
    }

    private func exercise(zh: Bool, mode: String, session: URLSession) async throws {
        let name = (zh ? "zh-" : "en-") + mode
        let peer = try ServerClient.$testSession.withValue(session) {
            ServerClient(endpoint: try ServerEndpoint("http://127.0.0.1:53492"),
                         credential: .init(token: name, deviceID: UUID()), requests: ConnectionRequests(revoked: {}))
        }
        let workspace = Workspace(preview: true)
        try #require(workspace.isPreview)
        workspace.previewPeer(peer, cursor: .init(workspaceID: BusinessReplyPeer.workspace, generation: UUID(), position: 0))
        workspace.state = try await peer.get(["state"])
        let chat = try #require(workspace.state.chats.first)
        let reply = try #require(chat.messages.last)
        #expect(reply.id == BusinessReplyPeer.replyID)
        #expect((reply.turnIdentity?.attemptID == BusinessReplyPeer.attempt) == (mode == "modern"))
        let view = ChatTimelineFixture(workspace: workspace, chat: chat, width: zh ? 864 : 460,
                                       dark: !zh, type: .init(ui: 15, content: 18))
        defer { view.window.close() }
        let summary = BusinessReplyPeer.summary(zh)
        func fields() -> [SelectionTextView] { view.find(SelectionTextView.self) }
        if mode == "legacy" {
            #expect(reply.presentation == nil)
            try await view.settle { fields().contains { !$0.visibleRect.isEmpty && $0.string == summary } }
            #expect(ChatReplyCopy.text(for: reply) == summary)
            #expect(!fields().contains { $0.string.contains("EUR") || $0.string.contains("TR-918") || $0.string.contains("AA-024") })
        } else {
            let blocks = try #require(reply.presentation?.blocks)
            #expect(blocks.map(\.kind) == ["markdown", "citation", "citation"])
            #expect(blocks.compactMap { ChatCitation($0)?.key } == ["R5", "R2"])
            try await view.press("chat-source-list")
            for item in ["1 Dispatch.csv", "2 Zones.md"] {
                try await view.waitForElement { node in
                    let value = (node as? NSAccessibilityProtocol)?.accessibilityValue() as? String
                    return [node.accessibilityLabel?(), node.accessibilityTitle?(), value].contains {
                        $0?.split(whereSeparator: \.isWhitespace).joined(separator: " ") == item
                    }
                }
            }
            let first = zh ? "TR-918 · 西区 · -31.40 EUR" : "TR-918 · West · -31.40 EUR"
            let last = zh ? "AA-024 · 西区 · +840.05 EUR" : "AA-024 · West · +840.05 EUR"
            try await view.settle {
                fields().filter { !$0.visibleRect.isEmpty && ($0.string == first || $0.string == last) }.count == 2
            }
            let start = try #require(fields().first { $0.string == first })
            let end = try #require(fields().first { $0.string == last })
            #expect(fields().filter { $0.string.contains("EUR") }.count == 2)
            #expect(!fields().contains { $0.string == summary })
            #expect(start.convert(start.bounds, to: nil).maxY > end.convert(end.bounds, to: nil).maxY)
            // Check both copy paths immediately before the system pasteboard write.
            let group = try #require(start.paragraphs)
            group.select(from: start, offset: 0, through: end, end: last.utf16.count)
            #expect(group.text(in: view.window) == first + "\n\n" + last)
            group.clear()
            #expect(ChatReplyCopy.text(for: reply) == BusinessReplyPeer.markdown(zh))
        }
        try await view.waitForElement {
            ($0.accessibilityLabel?() == L10n.text("Copy reply") || $0.accessibilityTitle?() == L10n.text("Copy reply"))
                && $0.isAccessibilityEnabled?() == true
        }
        if let path = ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_EVIDENCE"] {
            try await Task.sleep(for: .milliseconds(400))
            try await view.settle()
            try view.capture(to: URL(fileURLWithPath: path).appending(path: "business-\(name).png"))
        }
    }
}
#endif
