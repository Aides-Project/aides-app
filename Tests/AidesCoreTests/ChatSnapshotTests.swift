import AidesCore
import Foundation
import Testing

struct ChatSnapshotTests {
    @Test func consentDefaultsOffAndDoesNotAttachToLabelsOrFolders() throws {
        var item = ChatFileAttachment(name: "text.md", text: "synthetic")
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let old = try encoder.encode(item)
        #expect(!String(decoding: old, as: UTF8.self).contains("keepSnapshot"))
        #expect(try decoder.decode(ChatFileAttachment.self, from: old).keepSnapshot == nil)
        let label = item.label
        item.keepSnapshot = true
        try ChatFileAttachment.validate([item])
        #expect(try decoder.decode(ChatFileAttachment.self, from: encoder.encode(item)).keepSnapshot == true)
        #expect(label == item.label)
        item.showImageInReply = true
        #expect(throws: ChatAttachmentError.self) { try ChatFileAttachment.validate([item]) }
        var folder = ChatFileAttachment(name: "folder", entries: ["text.md"], truncated: false)
        folder.keepSnapshot = true
        #expect(throws: ChatAttachmentError.self) { try ChatFileAttachment.validate([folder]) }
        var empty = ChatFileAttachment(name: "empty", text: "")
        empty.keepSnapshot = true
        #expect(throws: ChatAttachmentError.self) { try ChatFileAttachment.validate([empty]) }
    }

    @Test func onlyBoundSnapshotBlocksSurviveUserMessageCoding() throws {
        let item = ChatFileAttachment(name: "text.md", text: "hidden fixture")
        let ref = ArtifactRef(id: UUID(), revision: 1)
        func message(_ block: MessageBlock) -> Message {
            Message("hello", role: .user, attachments: [item.label], presentation: .init(blocks: [block]))
        }
        let id = item.id.uuidString
        let valid = MessageBlock(id: id, kind: "file", fallback: item.name, artifact: ref)
        let value = message(valid)
        let data = try JSONEncoder().encode(value)
        #expect(!String(decoding: data, as: UTF8.self).contains("hidden fixture"))
        #expect(try JSONDecoder().decode(Message.self, from: data).presentation?.blocks == [valid])
        let legacy = JSONDecoder()
        legacy.userInfo[.legacyChatProjection] = true
        #expect(try legacy.decode(Message.self, from: data).presentation == nil)
        let forged: [MessageBlock] = [
            .init(id: id, kind: "gallery", fallback: item.name, artifact: ref),
            .init(id: id, kind: "canvas", fallback: item.name, artifact: ref),
            .init(id: "other", kind: "file", fallback: item.name, artifact: ref),
            .init(id: id, kind: "file", fallback: "other", artifact: ref),
            .init(id: id, kind: "file", fallback: item.name),
            .init(id: id, kind: "file", fallback: item.name, text: "body", artifact: ref),
            .init(id: id, kind: "file", fallback: item.name, payload: .string("body"), artifact: ref)
        ]
        for block in forged { #expect(message(block).presentation == nil) }
        #expect(Message("hello", role: .user, presentation: .init(blocks: [valid])).presentation == nil)
    }
}
