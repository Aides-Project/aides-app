import AidesCore
import Foundation

extension ContextPlan {
    /// The presentation offer can accompany local photos the owner has
    /// explicitly chosen to keep and show. Transient uploads and folders
    /// still use their original text-only generation path.
    var includesOnlyReplyPhotos: Bool {
        dependencies.local && canvasInput == nil && dependencies.canvasRevision == nil &&
            trace.restricted && !input.attachments.isEmpty &&
            trace.attachmentLabels?.count == input.attachments.count &&
            input.attachments.allSatisfy {
                $0.image != nil && $0.keepSnapshot == true && $0.showImageInReply == true
            }
    }
}

extension ServerState {
    func matchesReplyPhotos(_ claim: ClaimedReply, _ plan: ContextPlan) -> Bool {
        let pending = pendingChatAttachments?[claim.owner.taskID]
        if pending == nil {
            return plan.input.attachments.isEmpty && plan.trace.attachmentLabels?.isEmpty != false
        }
        guard let pending, plan.includesOnlyReplyPhotos, !claim.run.approvedCloud,
              let request = context.requests[claim.owner.taskID], request.deviceID == pending.deviceID,
              request.attemptID == claim.owner.attemptID, request.origin == claim.origin,
              let digest = request.basis?.attachmentDigest,
              digest == (try? TaskBasis.fingerprint(pending)) else { return false }
        return pending.files.map(\.id) == plan.input.attachments.map(\.id)
    }
}

enum ReplyComposition {
    /// Host-only additions do not depend on the model knowing attachment IDs
    /// or card handles. Preserve proposal order and keep source lists last.
    static func merge(_ body: [MessageBlock], photos: [MessageBlock], cards: [MessageBlock]) -> MessagePresentation? {
        guard !photos.isEmpty || !cards.isEmpty else { return MessagePresentation(blocks: body).validated }
        var blocks = body
        let end = body.lastIndex { $0.kind != "citation" }.map { $0 + 1 } ?? 0
        let cardIndex = body[..<end].firstIndex { ["table", "math", "code", "mermaid", "file"].contains($0.kind) } ?? end
        let photoIndex = body[..<cardIndex].firstIndex { $0.kind == "canvas" } ?? cardIndex
        // Insert complete card sets so card retention stays in sync with the
        // published IDs. Independently retain as many verified photos as fit.
        if !cards.isEmpty {
            var attempt = blocks
            attempt.insert(contentsOf: cards, at: cardIndex)
            if MessagePresentation(blocks: attempt).validated != nil { blocks = attempt }
        }
        var index = photoIndex
        for photo in photos where photo.kind == "gallery" && photo.artifact != nil {
            var attempt = blocks
            attempt.insert(photo, at: index)
            if MessagePresentation(blocks: attempt).validated != nil {
                blocks = attempt
                index += 1
            }
        }
        return MessagePresentation(blocks: blocks).validated
    }
}
