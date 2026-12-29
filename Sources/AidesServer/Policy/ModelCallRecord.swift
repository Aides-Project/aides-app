import AidesCore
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
    var receivedAt: Date?
    var allowsCombinedQuestion: Bool?
    var inputTokens: Int?
    var outputTokens: Int?
    var networkBytes: Int?
    var researchResultDigest: String?
    // Inline delivery only. A local review of the planner must never
    // double as the review of a later answer. No generated text is saved.
    var inlineReviewFor: ContextPurpose?
    var inlineResultDigest: String?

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
