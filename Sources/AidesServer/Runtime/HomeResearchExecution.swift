import AidesCore
import AidesExecution
import Foundation

extension ServerState {
    // No ordinary turn planner runs for this question. The only source is
    // the accepted message, checked again by DispatchPolicy at handoff.
    static let homeResearchInstructions = """
    Analyze only the question below. Give a plain text report in the user's language.
    Distinguish what the question establishes from assumptions and missing evidence.
    If it refers to unavailable material, name what is missing and ask for the relevant
    details instead of guessing or treating the analysis as complete.
    You have no tools, browsing, other messages or workspace access. Do not delegate,
    perform actions or claim to have executed or verified an external action.
    """

    func homeResearchPlan(_ claim: ClaimedReply, model: ModelProfile) throws -> ContextPlan {
        try claim.validate(in: self, model: model)
        guard claim.isHomeResearch, let pin = context.requests[claim.run.id],
              let chat = app.chats.first(where: { $0.id == claim.chatID }),
              let message = chat.messages.first(where: claim.run.matches) else { throw ObsoleteAttempt() }
        let input = ModelContext(applicationInstructions: Self.homeResearchInstructions,
            currentMessage: .init(role: .user, text: message.text, sourceMessageID: message.id))
        guard ContextBudget(model: model, purpose: .reply).accommodates(input) else {
            throw ModelExecutionError.inputLimit
        }
        var trace = ContextTrace()
        trace.approved = true
        trace.restricted = true
        trace.calls = 1
        trace.estimatedBytes = try input.inputBytes()
        let dependencies = PlanDependencies(local: false, scopeRevision: pin.scope.revision,
                                            taskID: pin.taskID, attemptID: pin.attemptID)
        return ContextPlan(purpose: .reply, input: input, trace: trace, dependencies: dependencies)
    }

    // The same transaction records the handoff. Any earlier reservation,
    // including an interrupted or rejected request, consumes that permission.
    func checkHomeResearchCall(_ claim: ClaimedReply, purpose: ContextPurpose,
                               modelID: UUID, reviewing: ContextPurpose?) throws {
        let prior = context.calls.values.filter { $0.taskID == claim.run.id }
        switch purpose {
        case .review:
            guard reviewing == .reply, modelID == claim.reviewModelID, prior.isEmpty else {
                throw ObsoleteAttempt()
            }
        case .reply:
            guard reviewing == nil, modelID == claim.run.modelID else { throw ObsoleteAttempt() }
            if let reviewer = claim.reviewModelID {
                guard prior.count == 1, let review = prior.first, review.purpose == .review,
                      review.attemptID == claim.owner.attemptID, review.modelID == reviewer,
                      review.receivedAt != nil else { throw ObsoleteAttempt() }
            } else if !prior.isEmpty { throw ObsoleteAttempt() }
        default:
            throw ObsoleteAttempt()
        }
    }
}

extension DispatchPolicy {
    /// checkPurpose verifies the original message bytes and the existing
    /// message-only restriction. Also seal the host instructions and forbid
    /// auxiliary calls, prepared attachments and operation dependencies.
    func validateHomeResearchPlan() throws {
        guard plan.purpose == .reply, plan.sideQuestionID == nil, refinement == nil,
              plan.input.applicationInstructions == ServerState.homeResearchInstructions,
              plan.trace.restricted, plan.trace.approved, plan.trace.sources.isEmpty,
              plan.presentationOffer == nil, plan.canvasInput == nil,
              plan.dependencies.uses.isEmpty, !plan.dependencies.mail,
              !plan.dependencies.deviceOperation, plan.dependencies.projectTool == nil,
              plan.dependencies.serviceReceipt == nil, plan.dependencies.canvasRevision == nil else {
            throw StorageError("Only the reviewed research question can be sent.")
        }
    }
}
