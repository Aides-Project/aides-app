import AidesCore
import Foundation
import Testing

struct MessagePresentationTests {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private let intro = MessageBlock(id: "intro", kind: "markdown", fallback: "Welcome", text: "**Welcome**")
    private let summary = "练习时长增加了 10 分钟。"
    private var sample: MessagePresentation {
        MessagePresentation(revision: 2, blocks: [
            intro,
            MessageBlock(id: "chart.1", kind: "chart", fallback: summary,
                         payload: .object(["sample": .bool(true)]), artifact: ArtifactRef(id: UUID(), revision: 3)),
            MessageBlock(id: "file:1", kind: "file", fallback: "practice.csv", artifact: ArtifactRef(id: UUID(), revision: 1))
        ])
    }

    private func decoded(_ presentation: String) throws -> Message {
        let raw = """
        {"id":"F6BB0C1A-B990-417C-945C-CB4244386981","role":"assistant","createdAt":"2025-01-01T00:00:00Z",
         "text":"durable","presentation":\(presentation)}
        """
        return try AppJSON.decoder().decode(Message.self, from: Data(raw.utf8))
    }

    @Test func legacyAndRichRoundTrips() throws {
        struct Legacy: Codable, Equatable {
            let id: UUID
            let text: String
            let role: MessageRole
            let createdAt: Date
            let notificationKind: NotificationKind?
            let attachments: [ChatAttachmentLabel]?
        }
        let old = Legacy(id: UUID(), text: summary, role: .assistant, createdAt: date,
                         notificationKind: .sourceUpdate, attachments: [ChatFileAttachment(name: "a.txt", text: "a").label])
        var message = try AppJSON.decoder().decode(Message.self, from: AppJSON.encoder().encode(old))
        #expect(message.presentation == nil)
        message.presentation = sample
        let bytes = try AppJSON.encoder().encode(message)
        #expect(try AppJSON.decoder().decode(Legacy.self, from: bytes) == old)
        let rich = try AppJSON.decoder().decode(Message.self, from: bytes)
        #expect(rich == message)
        #expect(rich.presentation?.blocks.map(\.id) == ["intro", "chart.1", "file:1"])
        #expect(rich.presentation?.blocks[1].artifact?.revision == 3)
        message.presentation = nil
        #expect(!String(decoding: try AppJSON.encoder().encode(message), as: UTF8.self).contains("presentation"))
    }

    @Test func invalidEnvelopeDoesNotBreakMessage() throws {
        for bad in ["null", "42", "[]", "{}", #"{"version":1,"revision":1,"blocks":[{}]}"#,
                    #"{"version":2,"revision":1,"blocks":[{"id":"a","kind":"markdown","text":"hello"}]}"#,
                    #"{"version":1,"revision":0,"blocks":[{"id":"a","kind":"markdown","text":"hello"}]}"#,
                    #"{"version":1,"revision":1,"blocks":[{"id":"a","kind":"canvas","text":"raw code"}]}"#] {
            let message = try decoded(bad)
            #expect(message.presentation == nil)
            #expect(message.text == "durable")
        }
    }

    @Test func invalidBlocksAreInertAndKeepTheirPlace() throws {
        let message = try decoded("""
        {"version":1,"revision":1,"blocks":[
          {"id":"a","kind":"markdown","text":"begin"},
          {"id":"b","kind":"future","text":"hidden","fallback":"one","payload":{"key":"hidden"}},
          {"id":"c","kind":"file","artifact":{"id":"not-a-reference"},"fallback":"two"},
          {"id":"d","kind":"chart","text":false,"fallback":"three"},
          {"id":"e","kind":"markdown","text":"end"}
        ]}
        """)
        let blocks = try #require(message.presentation?.blocks)
        #expect(blocks.map(\.id) == ["a","b","c","d","e"])
        #expect(blocks.map(\.kind) == ["markdown","fallback","fallback","fallback","markdown"])
        #expect(blocks.map(\.fallback) == ["begin","one","two","three","end"])
        #expect(!String(decoding: try AppJSON.encoder().encode(message), as: UTF8.self).contains("hidden"))
        #expect(message.presentation?.validated == message.presentation)
    }

    @Test func privateProjectionHasNoBlockResidue() throws {
        var privateAnswer = Message("placeholder", role: .assistant, presentation: sample)
            .displaying("temporary", until: .now.addingTimeInterval(90))
        privateAnswer.presentation = sample
        let bytes = try AppJSON.encoder().encode(privateAnswer)
        #expect(!String(decoding: bytes, as: UTF8.self).contains("presentation"))
        var decoded = try AppJSON.decoder().decode(Message.self, from: bytes)
        #expect(decoded.text == "temporary")
        #expect(decoded.presentation == nil)
        decoded.discardPrivateReply()
        #expect(decoded.text == "placeholder")
        #expect(decoded.presentation == nil)
        #expect(Message(" ", role: .assistant, presentation: sample).presentation == nil)
        #expect(Message("manual", role: .user, presentation: sample).presentation == nil)
    }

    @Test func unnegotiatedHostOnlyProvidesDurableBody() throws {
        let message = Message("placeholder", role: .assistant, presentation: sample)
        let temporary = message.displaying("temporary", until: .now.addingTimeInterval(90))
        let decoder = AppJSON.decoder()
        decoder.userInfo[.legacyChatProjection] = true
        let bytes = try AppJSON.encoder().encode([message, temporary])
        let received = try decoder.decode([Message].self, from: bytes)
        #expect(received.map(\.text) == ["placeholder", "placeholder"])
        #expect(received.allSatisfy { $0.presentation == nil && $0.privateReplyExpiry == nil })
        let saved = String(decoding: try AppJSON.encoder().encode(received), as: UTF8.self)
        #expect(!saved.contains("temporary"))
        #expect(!saved.contains("practice.csv"))
    }

    @Test func countIdentityAndAlternativeLimits() throws {
        #expect(MessagePresentation(blocks: []).validated == nil)
        #expect(MessagePresentation(blocks: [intro, intro]).validated == nil)
        for id in ["", "a/b", " bad", "a\nb", String(repeating: "a", count: 129)] {
            #expect(MessagePresentation(blocks: [MessageBlock(id: id, kind: "table", fallback: "x")]).validated == nil)
        }
        #expect(MessagePresentation(blocks: [MessageBlock(id: "a", kind: "file", fallback: " \n")]).validated == nil)
        let many = (0..<64).map { MessageBlock(id: String($0), kind: "table", fallback: "table") }
        #expect(MessagePresentation(blocks: many).validated?.blocks.count == 64)
        let tooMany = MessagePresentation(blocks: many + [intro])
        #expect(tooMany.validated == nil)
        let json = String(decoding: try AppJSON.encoder().encode(tooMany), as: UTF8.self)
        #expect(try decoded(json).presentation == nil)
    }

    @Test func exactUTF8WireLimitIncludesStructureAndEscaping() throws {
        func make(_ count: Int) -> MessagePresentation {
            let value = "学\n/" + String(repeating: "a", count: count)
            return MessagePresentation(blocks: [MessageBlock(id: "a", kind: "markdown", fallback: "A", text: value)])
        }
        let count = 131_072 - (try AppJSON.encoder().encode(make(0)).count)
        #expect(make(count).validated != nil)
        #expect(make(count + 1).validated == nil)
        #expect(Message(summary, role: .assistant, presentation: make(count + 1)).presentation == nil)
    }

    @Test func sharedSubtreesAreBudgetedBeforeEncoding() {
        var value = ComponentJSON.string(String(repeating: "a", count: 1024))
        for _ in 0..<16 { value = .array([value, value]) }
        let large = MessageBlock(id: "x", kind: "table", fallback: "summary", payload: value)
        #expect(MessagePresentation(blocks: [intro, large]).validated == nil)
    }

    @Test func depthInvalidNumbersAndRevision() throws {
        var value = ComponentJSON.number(1)
        for _ in 0..<16 { value = .array([value]) }
        let blocks = [
            intro,
            MessageBlock(id: "a", kind: "table", fallback: "a", payload: value),
            MessageBlock(id: "b", kind: "table", fallback: "b", payload: .array([value])),
            MessageBlock(id: "c", kind: "chart", fallback: "c", payload: .number(.infinity)),
            MessageBlock(id: "d", kind: "chart", fallback: "d", payload: .number(.nan)),
            MessageBlock(id: "e", kind: "chart", fallback: "e", artifact: ArtifactRef(id: UUID(), revision: 0))
        ]
        let result = try #require(MessagePresentation(blocks: blocks).validated)
        #expect(result.blocks.map(\.kind) == ["markdown","table","fallback","fallback","fallback","fallback"])
        #expect(result.blocks.dropFirst(2).allSatisfy { $0.artifact == nil && $0.payload == nil })
    }
}
