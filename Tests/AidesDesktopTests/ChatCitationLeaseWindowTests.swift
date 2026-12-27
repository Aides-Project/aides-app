#if DEBUG
import AidesCore
import AppKit
import Foundation
import Testing
@testable import AidesDesktop

/// The message snapshot deliberately stays stale throughout this interaction.
/// Later trace responses repeat the earlier grants to model in-flight reads.
@MainActor
struct ChatCitationLeaseWindowTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["AIDES_CHAT_TIMELINE_NATIVE"] == "1"))
    func panelNotFoundAndExpiredEvidenceCloseWithoutRemountingTheCachedPassage() async throws {
        try await withChatSheetRunLoop { try await runScenario() }
    }

    private func runScenario() async throws {
        let workspace = Workspace(preview: true)
        workspace.state = AppState()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CitationLeasePeer.self]
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let endpoint = try ServerEndpoint("http://127.0.0.1:53421")
        let client = ServerClient.$testSession.withValue(session) {
            ServerClient(endpoint: endpoint, credential: .init(token: "synthetic", deviceID: UUID()),
                         requests: ConnectionRequests(revoked: {}))
        }
        workspace.previewPeer(client, cursor: .init(workspaceID: UUID(), generation: UUID(), position: 0))
        var chat = Chat(title: "Sources", role: .task)
        let message = Message("Stale total", role: .assistant, presentation: .init(blocks: [
            .init(id: "src1:R1:pin:summary", kind: "markdown", fallback: "Stale total", text: "Stale total"),
            .init(id: "src1:R2:pin:excerpt", kind: "markdown", fallback: "Quotation", text: "> Quotation"),
            .init(id: "plain", kind: "markdown", fallback: "Still readable", text: "Still readable")
        ]))
        chat.messages = [.init("Report", role: .user), message]
        workspace.state.chats = [chat]
        let fixture = ChatTimelineFixture(workspace: workspace, chat: chat)
        defer { fixture.window.close() }
        func field(_ text: String) -> SelectionTextView? {
            fixture.find(SelectionTextView.self).first { $0.string == text }
        }
        try await fixture.settle { field("Stale total")?.citationBadge != nil && field("Quotation")?.citationBadge != nil }
        for denied in ["Stale total", "Quotation"] {
            let selection = try #require(field(denied))
            let button = try #require(selection.citationBadge)
            #expect(selection.canCopy())
            button.performClick(nil)
            try await fixture.settle { field(denied) == nil && fixture.window.attachedSheet == nil }
            #expect(!selection.canCopy())
            #expect(field("Still readable") != nil)
        }
        let reopened = ChatTimelineFixture(workspace: workspace, chat: chat)
        defer { reopened.window.close() }
        try await reopened.waitForElement { $0.accessibilityIdentifier?() == "chat-source-withheld" }
        try await reopened.settle()
        #expect(reopened.find(ChatCitationBadge.self).isEmpty)
        let strings = reopened.find(SelectionTextView.self).map(\.string)
        #expect(strings.contains("Still readable"))
        #expect(!strings.contains("Stale total") && !strings.contains("Quotation"))
        #expect(workspace.state.chats.first?.messages.last == message)
    }
}

private final class CitationLeasePeer: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    private static let first = ContextCitation(id: "R1", kind: .reference, location: .init(UUID()), label: "Week")
    private static let second = ContextCitation(id: "R2", kind: .reference, location: .init(UUID()), label: "Notes")

    override func startLoading() {
        guard let url = request.url, url.host == "127.0.0.1", url.port == 53421 else {
            client?.urlProtocol(self, didFailWithError: ServerError.invalidAddress)
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            let data: Data
            if url.path.hasPrefix("/api/v1/context/trace/") {
                var trace = ContextTrace()
                trace.sources = [Self.first, Self.second]
                let keys = ["src1:R1:pin:summary": "R1", "src1:R2:pin:excerpt": "R2"]
                if url.query == "display=citation" {
                    data = try encoder.encode(ChatCitationTrace(trace: trace, anchors: keys, displayPins: keys))
                } else {
                    data = try encoder.encode(trace)
                }
            } else if url.path.hasPrefix("/api/v1/context/source/"), url.lastPathComponent == "R2" {
                let expired = ChatSourceEvidence.Feed(domain: "example.invalid", articles: [], expires: .now.addingTimeInterval(-5))
                data = try encoder.encode(ChatSourceEvidence(text: "", feed: expired, source: Self.second))
            } else {
                data = Data()
            }
            let headers = [ChatPresentationProtocol.header: ChatPresentationProtocol.version,
                           ChatPresentationProtocol.turnHeader: ChatPresentationProtocol.turnVersion]
            guard let response = HTTPURLResponse(url: url, statusCode: data.isEmpty ? 404 : 200,
                                                 httpVersion: "HTTP/1.1", headerFields: headers) else {
                throw ServerError.invalidResponse
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
}
#endif
