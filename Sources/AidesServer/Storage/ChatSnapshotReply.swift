import AidesCore
import Foundation

extension ServerState {
    /// The host chooses the group and its order from the accepted turn. A
    /// model may suggest a position but cannot select or reorder the files.
    func snapshotReply(_ claim: ClaimedReply, text: String) -> MessagePresentation? {
        let task = claim.run.id
        guard let pending = pendingChatAttachments?[task], let request = context.requests[task],
              request.deviceID == pending.deviceID, request.origin == claim.origin, !claim.run.approvedCloud,
              request.taskID == task, request.attemptID == claim.owner.attemptID,
              request.sensitiveReply == nil, context.mail[task] == nil,
              (try? claim.index(in: self)) != nil, request.basis?.target.provider.isLocal == true,
              let digest = request.basis?.attachmentDigest, digest == (try? TaskBasis.fingerprint(pending)),
              let chat = app.chats.first(where: { $0.id == claim.chatID && $0.archivedAt == nil }),
              let scope = try? resolve(chat), request.accepts(scope),
              let origin = chat.messages.first(where: claim.run.matches),
              origin.attachments == pending.files.map(\.label),
              let blocks = origin.presentation?.blocks else { return nil }
        let chinese = origin.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        var photos = [(Int, MessageBlock)]()
        for (index, file) in pending.files.enumerated() {
            guard file.showImageInReply == true, file.keepSnapshot == true, let data = file.image,
                  let block = blocks.first(where: { $0.id == file.id.uuidString }),
                  block.kind == "gallery", let reference = block.artifact else { continue }
            let access = ArtifactAccess(workspaceID: scope.workspaceID, areaID: scope.areaID,
                                        chatID: chat.id, messageID: origin.id, reference: reference, purpose: .display)
            guard let record = try? requireArtifact(access, deviceID: pending.deviceID),
                  record.source == .snapshot(attachmentID: file.id, replyID: task),
                  record.messageID == origin.id, record.format == .jpeg,
                  record.byteCount == data.count, record.sha256 == ArtifactFormat.digest(data) else { continue }
            let number = index + 1
            let fallback = chinese ? "你选择的图片快照" : "Your selected image snapshot"
            let suffix = pending.files.count > 1 ? " \(number)" : ""
            let image = MessageBlock(id: index == 0 ? "snapshot" : "snapshot-\(number)", kind: "gallery",
                                     fallback: fallback + suffix, artifact: reference)
            photos.append((number, image))
        }
        return Self.placingSnapshots(photos, in: text)
    }

    static func placingSnapshot(_ image: MessageBlock, in text: String, position: Int) -> MessagePresentation? {
        placingSnapshots([(position, image)], in: text)
    }

    /// Insert the whole gallery once, at the first approved standalone
    /// marker. Other URLs, quoted examples and fenced code remain inert.
    static func placingSnapshots(_ photos: [(Int, MessageBlock)], in text: String) -> MessagePresentation? {
        guard !photos.isEmpty, text.utf8.count <= MessagePresentationLimits.maxBytes else { return nil }
        var blocks = [MessageBlock]()
        func prose(_ string: String) {
            guard !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            blocks.append(.init(id: "body-\(blocks.count)", kind: "markdown", fallback: string, text: string))
        }
        let positions = photos.map { String($0.0) }.joined(separator: "|")
        let marker = #"(?m)^!\[[^\[\]\r\n]{0,256}\]\(attachment:A(?:\#(positions))\)[ \t]*$"#
        let images = photos.map(\.1)
        if !text.contains("`"), !text.contains("~~~"), let range = text.range(of: marker, options: .regularExpression) {
            prose(String(text[..<range.lowerBound]))
            blocks += images
            prose(String(text[range.upperBound...]).replacingOccurrences(of: marker, with: "", options: .regularExpression))
        } else {
            prose(text)
            blocks += images
        }
        return MessagePresentation(blocks: blocks).validated
    }
}
