import AidesCore
import AidesExecution
import Foundation

/// Optional display syntax for the already fitted, authorized material.
/// A question cannot select a format, grant data access or request an export.
struct PresentationSelection {
    let offer: PresentationOffer
    let guidance: String

    static func select(_ plan: ContextPlan, model: ModelProfile) -> Self? {
        let input = plan.input
        guard plan.purpose == .reply, model.kind.supportsChat, model.kind != .mock,
              input.currentMessage.role == .user, input.excerpts.isEmpty,
              input.attachments.isEmpty || (model.kind.isLocal && plan.includesOnlyReplyPhotos),
              !plan.dependencies.mail, !plan.dependencies.deviceOperation,
              plan.dependencies.canvasRevision == nil, plan.coverage.missing == 0,
              model.kind.isLocal || (!input.localOnly && input.currentMessage.localOnly != true
                && !input.history.contains { $0.localOnly == true }) else { return nil }
        let references = Dictionary(grouping: plan.trace.sources, by: \.id)
        var keys = Set<String>()
        var hasDocument = false
        for block in input.blocks where block.kind == .reference {
            let key = block.citation
            guard key.first == "R", (2...8).contains(key.utf8.count),
                  key.utf8.dropFirst().allSatisfy({ (48...57).contains($0) }),
                  let refs = references[key], refs.count == 1, let ref = refs.first, ref.kind == .reference,
                  let uses = plan.dependencies.blocks[key], uses.count == 1, let use = uses.first else { continue }
            switch use {
            case let .document(id, version, .full):
                guard plan.dependencies.mandatory.contains(use),
                      ref.location.id == id, ref.location.version == version else { continue }
                hasDocument = true
            case let .operation(target, _):
                guard ref.location.id == target.id, ref.location.version == target.version else { continue }
            default: continue
            }
            guard keys.insert(key).inserted else { return nil }
        }
        guard !keys.isEmpty else { return nil }
        // The language flag localizes only the host's fallback labels.
        let chinese = input.currentMessage.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        if let grant = plan.canvasInput {
            guard hasDocument, keys == [grant.key], CanvasInputGrant.isSchemaOnly(plan) else { return nil }
            let offer = PresentationOffer(kinds: ["markdown", "canvas"], sources: keys, chinese: chinese)
            return Self(offer: offer, guidance: CanvasAuthoringGuidance.creation(
                offer: offer, grant: grant, prefilling: model.kind == .mlx))
        }
        var kinds: Set<String> = ["markdown", "code", "mermaid", "math", "citation", "chart", "table"]
        if hasDocument { kinds.insert("file") }
        let offer = PresentationOffer(kinds: kinds, sources: keys, chinese: chinese)
        return Self(offer: offer, guidance: offer.instruction)
    }
}
