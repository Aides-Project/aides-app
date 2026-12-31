import AidesCore
import Foundation
import Vapor

/// Older turns retain their original format for history and metering.
/// A boolean in an old selection cannot authorize any new handoff.
enum SharedSubagentGrant {
    static let continuingVersion = 14
    // A stored v14 ticket is specific to the policy that created it. It
    // must still be possible to validate its receipts after a policy bump.
    static let continuingPolicy = 4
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
        guard ComparisonLayout.permitsWholeReview(message) else { throw Abort(.conflict, reason: pairNotice) }
        if !local { try CloudBoundary.validate(message) }
    }
}

extension ContextRequest {
    /// Ticket format only. Live use additionally checks permitsSubagents,
    /// the active attempt, device, credentials and each source at handoff.
    var continuingTeam: Bool {
        guard basisVersion == SharedSubagentGrant.continuingVersion,
              basis?.selectionPolicy == SharedSubagentGrant.continuingPolicy,
              basis?.subagentVersion == SubagentGrant.version,
              let selection, selection.subagents == true, selection.lookup, selection.delivery == nil,
              let input = selection.sharedSubagentInput, input.isKnownFormat, input.continuing
        else { return false }
        return true
    }

    /// One-shot grants cannot pay for another delivery after interruption.
    var requiresFreshTeamReview: Bool {
        hasReviewedTeamInput && !continuingTeam
    }

    var hasReviewedTeamInput: Bool {
        guard let selection, selection.subagents == true else { return false }
        if let delivery = selection.delivery {
            return (basisVersion == 8 || basisVersion == 9) && SharedSubagentGrant.permitsComparison(delivery)
        }
        guard let input = selection.sharedSubagentInput, input.isKnownFormat else { return false }
        return input.continuing ? continuingTeam : basisVersion == 11
    }

    func checkTeamInput(_ message: String, local: Bool) throws {
        if let selection, selection.sharedSubagentInput != nil {
            guard hasReviewedTeamInput, needsNewApproval != true,
                  selection.delivery == nil, basisVersion == authorizationVersion,
                  basis?.target.provider.isLocal == local else { throw StorageError(SharedSubagentGrant.notice) }
            try SharedSubagentGrant.validate(selection, message: message, local: local)
        } else if !SharedSubagentGrant.allowReplay, !hasReviewedTeamInput {
            throw StorageError(SharedSubagentGrant.notice)
        }
    }
}
