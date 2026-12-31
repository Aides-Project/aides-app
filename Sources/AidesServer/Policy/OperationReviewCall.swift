import AidesCore
import Foundation

/// A private receipt for one local operation review. Only identifiers, hashes
/// and versions survive. Neither the input JSON nor generated text is persisted.
struct OperationReviewCall: Codable, Sendable {
    let operationID: UUID
    let fingerprint: String
    let selectionID: UUID
    let modelVersion: String
    let ruleVersion: Int
    private let digest: String

    init(id: UUID, owner: AttemptToken, modelID: UUID, selection: OperationReviewerSelection,
         input: OperationReviewInput, modelVersion: String) throws {
        operationID = input.operationID
        fingerprint = input.fingerprint
        selectionID = selection.id
        self.modelVersion = modelVersion
        ruleVersion = OperationReviewRules.version
        digest = try TaskBasis.fingerprint([id.uuidString, owner.workspaceID.uuidString, owner.taskID.uuidString,
            owner.attemptID.uuidString, modelID.uuidString, selectionID.uuidString, operationID.uuidString,
            fingerprint, modelVersion, String(ruleVersion)])
    }

    func valid(id: UUID, workspace: UUID, call: ModelCallRecord) throws -> Bool {
        guard call.purpose == .review, call.dispatchedAt != nil, ruleVersion > 0,
              OperationReviewRules.validDigest(fingerprint), modelVersion.utf8.count <= 128 else { return false }
        let actual = try TaskBasis.fingerprint([id.uuidString, workspace.uuidString, call.taskID.uuidString,
            call.attemptID.uuidString, call.modelID.uuidString, selectionID.uuidString, operationID.uuidString,
            fingerprint, modelVersion, String(ruleVersion)])
        return digest == actual
    }
}

extension ServerState {
    func validateReviewCalls() throws {
        var operations: [UUID: Set<UUID>] = [:]
        var totals: [UUID: Int] = [:]
        for (id, call) in context.calls {
            if call.format == 1 && call.operationReview == nil { continue }
            guard call.format == 2, let workspaceID, let review = call.operationReview,
                  try review.valid(id: id, workspace: workspaceID, call: call),
                  operations[call.attemptID, default: []].insert(review.operationID).inserted,
                  context.requests[call.taskID]?.recordsContinuedPlanning == true ||
                  totals[call.taskID, default: 0] < OperationLimits.reviews else {
                throw StorageError("Invalid operation review receipt.")
            }
            totals[call.taskID, default: 0] += 1
        }
        guard Set(totals.keys).isSubset(of: context.requests.keys) else {
            throw StorageError("Missing operation review request.")
        }
    }

    mutating func reserveOperationReview(_ id: UUID, owner: ClaimedReply, model: UUID,
                                         binding: OperationReviewCall) throws {
        let spent = context.calls.values.lazy.filter { $0.taskID == owner.run.id && $0.operationReview != nil }
        guard context.requests[owner.run.id]?.permitsContinuedPlanning == true || spent.count < OperationLimits.reviews,
              !spent.contains(where: { $0.attemptID == owner.owner.attemptID &&
                  $0.operationReview?.operationID == binding.operationID }) else { throw OperationReviewError.quota }
        try reserveCall(id, for: owner, purpose: .review, modelID: model, operationReview: binding)
        context.calls[id]?.dispatchedAt = .now
    }
}
