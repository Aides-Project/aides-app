import AidesCore
import Foundation
import Vapor

/// Older turns retain their original format for history and metering.
/// A boolean in an old selection cannot authorize any new handoff.
enum SharedSubagentGrant {
    static let notice = "Review who can see this message before using subtasks. Update the app if needed."

    static let pairNotice = "Review both originals and choose who may receive each requirement before using subtasks."

    #if DEBUG
    /// Task-scoped access for synthetic compatibility tests only.
    @TaskLocal static var allowReplay = false
    #else
    static let allowReplay = false
    #endif

    // Earlier projections remain readable, but only their original client
    // saw the withheld copies. The host cannot upgrade that review itself.
    static func permitsComparison(_ delivery: ComparisonDelivery) -> Bool {
        delivery.isKnownFormat && (delivery.hasCopyReview || allowReplay)
    }

    static func validate(_ choice: TurnSelection, message: String, local: Bool) throws {
        guard choice.subagents == true, choice.lookup, choice.delivery == nil,
              choice.sharedSubagentInput?.matches(message) == true else { throw Abort(.conflict, reason: notice) }
        guard !ModelInputAudience.isRestricted(message) else {
            throw Abort(.badRequest, reason: TurnOmission.audienceNotice)
        }
        guard local || !CloudDeliveryRestriction.applies(to: message) else {
            throw Abort(.badRequest, reason: TurnOmission.localProcessingNotice)
        }
        guard ComparisonDraft.inline(message) == nil else { throw Abort(.conflict, reason: pairNotice) }
    }
}

extension ContextRequest {
    var hasReviewedTeamInput: Bool {
        guard let selection, selection.subagents == true else { return false }
        if let delivery = selection.delivery {
            return (basisVersion == 8 || basisVersion == 9) && SharedSubagentGrant.permitsComparison(delivery)
        }
        return basisVersion == 11 && selection.sharedSubagentInput != nil
    }

    func checkTeamInput(_ message: String, local: Bool) throws {
        if let selection, selection.sharedSubagentInput != nil {
            guard hasReviewedTeamInput, basisVersion == 11 else { throw StorageError(SharedSubagentGrant.notice) }
            try SharedSubagentGrant.validate(selection, message: message, local: local)
        } else if !SharedSubagentGrant.allowReplay, !hasReviewedTeamInput {
            throw StorageError(SharedSubagentGrant.notice)
        }
    }
}
