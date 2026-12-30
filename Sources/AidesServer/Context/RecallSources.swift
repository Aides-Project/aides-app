import AidesCore
import Foundation

/// Kept for snapshots that separately pin each kind of source. A missing
/// permission on a prior snapshot is never recreated from the question.
struct RecallSources: Codable, Equatable, Sendable {
    let chat: Bool
    let facts: Bool
    let instructions: Bool
    let suggestions: Bool

    static let none = Self(chat: false, facts: false, instructions: false, suggestions: false)

    func permits(_ note: ContextNote) -> Bool {
        // A saved excerpt from chat cannot substitute for a withheld turn.
        guard chat || note.source == nil else { return false }
        return note.type == .instruction ? instructions : facts
    }
}

extension TaskBasis {
    var blocksEarlierChat: Bool {
        guard let sourceLimits else { return recall?.excludesHistory == true }
        return !sourceLimits.chat || isolated
    }
}


extension ContextRequest {
    func explicitLookup(local: Bool) -> Bool {
        basis?.defaultTools == true || selection?.lookup == true || (local && (selection?.skill != nil || basis?.selectedConnectors?.isEmpty == false))
    }

    /// Old stored answers remain readable. Do not re-plan a pending
    /// text-scoped operation under a different interpretation of its grant.
    func validateRecall(of _: String, state: ServerState) throws {
        let changed = StorageError("Review the message and its sources again before sending.")
        guard let basis, basis.selectionPolicy == AppState.currentInputPolicy, basis.adjacentReplyDigest == nil else { throw changed }
        if basis.ordinaryToolsVersion != nil || basis.hostToolOffer != nil {
            guard basis.defaultTools, permitsDefaultTools, basisVersion == 1, basis.lookupScope == .standard,
                  !basis.isolated, basis.recall == .standard else { throw changed }
        }
        if let range = selection?.reviewedInterval {
            guard basis.approvedCloud, range.chat == scope.chatID,
                  selection?.validIntervalPicks == true,
                  let picks = selection?.workspaceSources,
                  try MemoryWorkspaceAdapter().reviewedSources(range, device:deviceID, state:state) == picks,
                  basis.lookupScope == .noDiscovery, basis.recall == .excluded,
                  basis.sourceLimits == .some(.none), basis.reference == nil,
                  basis.notes.isEmpty, basis.bindings.isEmpty, basis.packages.isEmpty,
                  basis.attachmentDigest == nil, basis.documents.isEmpty, basis.operationGrants == nil,
                  let frozen = basis.workspaceRead,
                  try TaskBasis.fingerprint(frozen) == TaskBasis.fingerprint(WorkspaceReadBasis(
                      reviewedMessages:picks, revision:cutoff)) else { throw changed }
        }
    }
}
