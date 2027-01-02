import AidesCore
import AidesExecution
import Foundation

/// The private row key is the call ID. Never store prompts, credential values or output text.
struct ModelCallRecord: Codable, Sendable {
    private(set) var format: Int
    private(set) var operationReview: OperationReviewCall?
    private(set) var subagent: SubagentDispatch?
    private(set) var subagentSeal: String?
    let taskID: UUID
    let attemptID: UUID
    let purpose: ContextPurpose
    let modelID: UUID
    let reservedAt: Date
    var dispatchedAt: Date?
    var documentFrame: DocumentFrame?
    var receivedAt: Date?
    var allowsCombinedQuestion: Bool?
    var inputTokens: Int?
    var outputTokens: Int?
    var networkBytes: Int?
    var providerUsage: ProviderUsageDetails?
    // The complete model window reserved at admission to this handoff. The
    // original reservation remains auditable even once usage is known.
    var executionTokenReservation: Int?
    var researchResultDigest: String?
    // A continuing child report can only bind to this exact received object.
    var teamResultDigest: String?
    // Inline delivery only. A local review of the planner must never
    // double as the review of a later answer. No generated text is saved.
    var inlineReviewFor: ContextPurpose?
    var inlineResultDigest: String?
    // A private host decision on the actual handoff, never a planner
    // response or an extra permission in the approved delivery.
    var inlineCapacitySeal: String?

    func capacitySeal(id: UUID, pin: ContextRequest) throws -> String {
        guard let basis = pin.basis, pin.selection?.delivery?.separateChecks == false,
              (inlineReviewFor ?? purpose) == .reply, subagent == nil else { throw ObsoleteAttempt() }
        return try TaskBasis.fingerprint([
            "inline-capacity/1", id.uuidString, taskID.uuidString, attemptID.uuidString,
            modelID.uuidString, purpose.rawValue, basis.originDigest, basis.selectionDigest,
            TaskBasis.fingerprint(basis.target), TaskBasis.fingerprint(basis.reviewer),
            TaskBasis.fingerprint(pin.credentialRevision)
        ])
    }

    init(owner: AttemptToken, purpose: ContextPurpose, modelID: UUID) {
        format = 1
        taskID = owner.taskID
        attemptID = owner.attemptID
        self.purpose = purpose
        self.modelID = modelID
        reservedAt = .now
    }

    mutating func bindReview(_ review: OperationReviewCall) {
        format = 2
        operationReview = review
    }

    mutating func bindSubagent(_ dispatch: SubagentDispatch, id: UUID, pin: ContextRequest) throws {
        subagent = dispatch
        subagentSeal = try dispatch.seal(id: id, record: self, pin: pin)
    }
}
