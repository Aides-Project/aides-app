import AidesCore
import Foundation

extension TurnSelection {
    /// Allow only the exact empty capability set plus the reviewed pair.
    /// Unknown future grants must not ride along on a comparison.
    var scopedComparisonOnly: Bool {
        guard let delivery, delivery.mode == .inline else { return false }
        var expected = TurnSelection(revision: revision)
        expected.lookup = true
        expected.subagents = true
        expected.modelID = modelID
        expected.credentialRevision = credentialRevision
        expected.connectionID = connectionID
        expected.preferenceRevision = preferenceRevision
        expected.delivery = delivery
        guard let digest = try? TaskBasis.fingerprint(expected) else { return false }
        return (try? TaskBasis.fingerprint(self)) == digest
    }
}

extension ComparisonDelivery {
    /// No model preflight. Re-check both the combined communication and
    /// every individually selected condition and original at each handoff.
    func permitsInline(_ question: String, local: Bool) -> Bool {
        guard SharedSubagentGrant.permitsComparison(self),
              isValid(question: question, originals: originals, mode: .inline),
              !SubagentMessage.declined(question) else { return false }
        let views = [question, self.question(for: .first), self.question(for: .second)] +
            conditions.map(\.text) + originals
        for part in views {
            guard CloudBoundary.classify(part) == .ordinary,
                  !ModelInputAudience.isRestricted(part, planning: false) else { return false }
            if !local {
                guard TurnOmission.cloudIssue(part, prior: [], audience: .separatelyReviewed) == nil,
                      (try? CloudBoundary.validate(part)) != nil else { return false }
            }
        }
        return true
    }
}

extension ContextRequest {
    func permitsApprovedInputs(_ basis: TaskBasis) -> Bool {
        guard let delivery = selection?.delivery else { return !basis.blocksDiscovery && !basis.isolated }
        guard basisVersion == authorizationVersion, selection?.scopedComparisonOnly == true,
              delivery.isKnownFormat, basis.lookupScope == .messageOnly,
              basis.recall == .excluded, basis.workspaceRead == nil, basis.operationGrants == nil,
              basis.selectedConnectors == nil, basis.notes.isEmpty, basis.bindings.isEmpty,
              basis.documents.isEmpty, basis.packages.isEmpty, basis.deviceDigest == nil,
              basis.cloudPreferenceRevision == nil, deviceTurn == nil, followUps?.isEmpty != false,
              queuedAfter == nil, basis.researchSubagentDigest == nil else { return false }
        return true
    }
}
