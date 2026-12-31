import AidesCore
import Foundation
import Vapor

enum SubagentGrant {
    static let version = 1
    static let apiDocumentChecks = 1
    static let available = ProcessInfo.processInfo.environment["AIDES_DISABLE_AGENT_LOOP"] != "1" &&
        ProcessInfo.processInfo.environment["AIDES_DISABLE_SYNC"] != "1"
}

extension ContextRequest {
    /// No inferred consent on retry. Eligibility is frozen only at admission,
    /// after the ordinary source, scope, recipient and exclusion checks.
    mutating func freezeSubagents(message: Message) throws {
        if selection?.subagents != true && !SharedSubagentGrant.allowReplay { return }
        guard SubagentGrant.available, eligibleForSubagents,
              CloudBoundary.classify(message.text) == .ordinary else {
            if selection?.subagents == true {
                throw Abort(.conflict, reason: "Remove the read-only checks or review this message and its sources.")
            }
            return
        }
        if selection?.delivery == nil, selection?.sharedSubagentInput != nil || !SharedSubagentGrant.allowReplay {
            guard let selection else { throw Abort(.conflict, reason: SharedSubagentGrant.notice) }
            try SharedSubagentGrant.validate(selection, message: message.text, local: basis?.target.provider.isLocal == true)
        }
        basis?.subagentVersion = SubagentGrant.version
        if continuingTeam { teamCallCount = 0 }
        if reviewedAPIDocuments { basis?.apiDocumentChecksVersion = SubagentGrant.apiDocumentChecks }
    }

    // Do not derive a new capability on recovery from a previously approved
    // question. The receipt pins the channel and the entire ordered selection.
    private var reviewedAPIDocuments: Bool {
        guard continuingTeam, let basis, let selection, basis.approvedCloud,
              basis.target.provider == .openAI, basis.method == .openAIKey,
              !selection.documents.isEmpty, Set(selection.documents).count == selection.documents.count
        else { return false }
        return selection.documents.allSatisfy { selection.approved.contains($0) && basis.documents[$0.uuidString] != nil }
    }

    var hasAPIDocumentChecks: Bool {
        basis?.apiDocumentChecksVersion == SubagentGrant.apiDocumentChecks && reviewedAPIDocuments
    }

    /// Only original, ordinary turns may use the additional budget. A device
    /// role by itself is not a device operation. This check grants no access
    /// to files, workspace search, history, components or their results.
    private var eligibleForSubagents: Bool {
        guard let basis, basis.agentVersion == 1, basis.target.provider.supportsChat,
              basis.target.id == modelID, basis.target.connection == connectionID,
              permitsApprovedInputs(basis), basis.lookupScope != nil,
              basis.attachmentDigest == nil, basis.reference == nil,
              basis.displayWidgetStamp == nil, basis.namedFile == nil,
              sensitiveReply == nil, homeResearch == nil, handoffDigest == nil,
              projectWork == nil, editIntent == nil, editBlock == nil,
              deviceTurn?.target == nil, deviceTurn?.action == nil, deviceTurn?.clarify != true
        else { return false }
        let local = basis.target.provider.isLocal
        guard selection?.permitsSubagents(local: local) != false, selection?.subagents != false,
              selection?.subagents != true || selection?.lookup == true,
              selection?.executionTokenLimit == nil || basisVersion == SharedSubagentGrant.continuingVersion
        else { return false }
        if basisVersion == SharedSubagentGrant.continuingVersion {
            // The same reviewed target and approval must survive relaunch
            // even on local routes with no connection or credentials.
            guard let selection, selection.sharedSubagentInput?.continuing == true,
                  selection.subagents == true, selection.delivery == nil,
                  selection.revision == scope.revision, selection.preferenceRevision == preferenceRevision,
                  selection.modelID == modelID, selection.connectionID == connectionID,
                  selection.credentialRevision == credentialRevision,
                  basis.selectionPolicy == SharedSubagentGrant.continuingPolicy,
                  basis.ordinaryToolsVersion == nil, basis.hostToolOffer == nil,
                  basis.reviewer?.id == reviewModelID, basis.target.window == contextLength,
                  !local || credentialRevision == nil else { return false }
        }
        if local { return !basis.approvedCloud && basis.method == nil && connectionID == nil }
        guard let selection, selection.subagents == true, selection.lookup, basis.approvedCloud,
              basis.method?.kind == basis.target.provider, connectionID != nil, credentialRevision != nil,
              selection.revision == scope.revision, selection.preferenceRevision == preferenceRevision,
              selection.connectionID == connectionID, selection.credentialRevision == credentialRevision,
              selection.modelID == modelID else { return false }
        return true
    }

    /// Restoration checks only the immutable grant. A run may since have
    /// been cancelled, steered or revoked and still have usage to account for.
    func validateSubagentGrant() throws {
        let shared = basisVersion == 11 || basisVersion == SharedSubagentGrant.continuingVersion
        let comparison = basisVersion == 8 || basisVersion == 9
        guard shared == (selection?.sharedSubagentInput != nil),
              !shared || hasReviewedTeamInput,
              comparison == (selection?.delivery != nil),
              !(shared || comparison) || basisVersion == authorizationVersion,
              (basisVersion == 5 || comparison || shared) == (selection?.subagents == true),
              selection?.subagents != true || basis?.subagentVersion != nil,
              basis?.apiDocumentChecksVersion == nil || hasAPIDocumentChecks,
              basis?.subagentVersion == nil ||
                (basis?.subagentVersion == SubagentGrant.version && eligibleForSubagents)
        else { throw StorageError("The read-only task authorization is missing or changed.") }
    }

    /// DispatchPolicy also revalidates ownership, connection credentials,
    /// every fitted dependency and the exact outgoing material.
    var permitsSubagents: Bool {
        (hasReviewedTeamInput || SharedSubagentGrant.allowReplay) &&
            basis?.selectionPolicy == AppState.currentInputPolicy &&
            SubagentGrant.available && basis?.subagentVersion == SubagentGrant.version && basisVersion == authorizationVersion &&
            eligibleForSubagents && needsNewApproval != true && queuedAfter == nil &&
            editWaitID == nil && steering.sequence == 0 && pendingQuestion == nil
    }
}
