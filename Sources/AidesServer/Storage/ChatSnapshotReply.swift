import AidesCore
import Foundation

extension ServerState {
    /// A user can explicitly place the selected image in this answer. The
    /// response cannot choose another file, supply bytes or guess a locator.
    func snapshotReply(_ claim: ClaimedReply, text: String) -> MessagePresentation? {
        let task = claim.run.id
        guard let pending = pendingChatAttachments?[task], let request = context.requests[task],
              request.deviceID == pending.deviceID, request.origin == claim.origin, !claim.run.approvedCloud,
              let index = pending.files.firstIndex(where: { $0.showImageInReply == true }),
              let data = pending.files[index].image, pending.files[index].keepSnapshot == true,
              let chat = app.chats.first(where: { $0.id == claim.chatID }),
              let origin = chat.messages.first(where: claim.run.matches),
              let block = origin.presentation?.blocks.first(where: { $0.id == pending.files[index].id.uuidString }),
              let reference = block.artifact, block.kind == "gallery" else { return nil }
        let access = ArtifactAccess(workspaceID: request.scope.workspaceID, areaID: request.scope.areaID,
                                    chatID: chat.id, messageID: origin.id, reference: reference, purpose: .display)
        guard let record = try? requireArtifact(access, deviceID: pending.deviceID),
              record.source == .snapshot(attachmentID: pending.files[index].id, replyID: task),
              record.sha256 == ArtifactFormat.digest(data) else { return nil }

        let chinese = origin.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        let image = MessageBlock(id: "snapshot", kind: "gallery",
                                 fallback: chinese ? "你选择的图片快照" : "Your selected image snapshot",
                                 artifact: reference)
        return Self.placingSnapshot(image, in: text, position: index + 1)
    }

    /// Place only an unambiguous, standalone attachment marker in ordinary
    /// prose. Fenced examples and external URLs stay inert. If the model
    /// didn't specify a position the explicit selection still appears below.
    static func placingSnapshot(_ image: MessageBlock, in text: String, position: Int) -> MessagePresentation? {
        guard text.utf8.count <= MessagePresentationLimits.maxBytes else { return nil }
        var blocks = [MessageBlock]()
        func prose(_ string: String) {
            guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            blocks.append(.init(id: "body-\(blocks.count)", kind: "markdown", fallback: string, text: string))
        }
        let marker = #"(?m)^!\[[^\[\]\r\n]{0,256}\]\(attachment:A\#(position)\)[ \t]*$"#
        if !text.contains("`"), !text.contains("~~~"), let range = text.range(of: marker, options: .regularExpression) {
            prose(String(text[..<range.lowerBound]))
            blocks.append(image)
            prose(String(text[range.upperBound...]))
        } else {
            prose(text)
            blocks.append(image)
        }
        return MessagePresentation(blocks: blocks).validated
    }
}
