import AidesCore
import AidesExecution
import Foundation

/// Optional display syntax for the already fitted, authorized material.
/// A question cannot select a format, grant data access or request an export.
struct PresentationSelection {
    let offer: PresentationOffer
    let guidance: String

    static func select(_ plan: ContextPlan, model: ModelProfile,
                       reportCanvas: CanvasSummarySelection? = nil) -> Self? {
        let input = plan.input
        guard plan.purpose == .reply, model.kind.supportsChat, model.kind != .mock,
              input.currentMessage.role == .user, input.excerpts.isEmpty,
              input.attachments.isEmpty || (model.kind.isLocal && plan.includesOnlyReplyPhotos),
              !plan.dependencies.mail,
              !plan.dependencies.deviceOperation || (model.kind.isLocal && reportCanvas != nil),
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
                guard !plan.dependencies.deviceOperation ||
                        (reportCanvas?.documentID == id && reportCanvas?.version == version),
                      plan.dependencies.mandatory.contains(use),
                      ref.location.id == id, ref.location.version == version else { continue }
                hasDocument = true
            case let .operation(target, revision):
                guard !plan.dependencies.deviceOperation, let revision, revision >= 0, ref.location.id == target.id,
                      ref.location.version == target.version,
                      ref.location.position.hasPrefix("operation/\(target.position)/\(revision)/") else { continue }
            default: continue
            }
            guard keys.insert(key).inserted else { return nil }
        }
        // The language flag localizes only the host's fallback labels.
        let chinese = input.currentMessage.text.range(of: #"\p{Han}"#, options: .regularExpression) != nil
        if keys.isEmpty {
            // No source-free fallback for an incomplete or unapproved projection.
            guard !plan.dependencies.deviceOperation, !plan.trace.restricted, plan.canvasInput == nil, input.attachments.isEmpty,
                  plan.trace.sources.allSatisfy({ $0.kind == .history }),
                  input.blocks.allSatisfy({ $0.kind == .history || $0.kind == .progress }),
                  plan.sideQuestionID == nil, plan.inlineComparison == nil, plan.queuedClarification == nil,
                  plan.dependencies.projectTool == nil else { return nil }
            let offer = PresentationOffer(kinds: ["markdown", "code", "math", "mermaid", "table", "chart", "canvas"],
                                          chinese: chinese, projectDrafts: ProjectEditCandidates.allowsDrafts(for: plan))
            return Self(offer: offer, guidance: offer.instruction)
        }
        if let grant = plan.canvasInput {
            guard hasDocument, keys == [grant.key], CanvasInputGrant.isSchemaOnly(plan) else { return nil }
            let offer = PresentationOffer(kinds: ["markdown", "canvas"], sources: keys, chinese: chinese)
            return Self(offer: offer, guidance: CanvasAuthoringGuidance.creation(
                offer: offer, grant: grant, prefilling: model.kind == .mlx))
        }
        var kinds: Set<String> = ["markdown", "code", "mermaid", "math", "citation", "chart", "table"]
        if hasDocument { kinds.formUnion(["file", "sum", "weeklyReport"]) }
        let offer = PresentationOffer(kinds: kinds, sources: keys, chinese: chinese)
        return Self(offer: offer, guidance: offer.instruction)
    }
}
