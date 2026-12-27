import AidesCore
import AidesExecution
import Foundation

/// An explicitly separate question does not revise the plan. It is answered
/// on the same local task using a reply slot, with no history or tools.
struct SideQuestionPending: Error {}

extension RunFollowUp {
    /// Bind the delivered answer to the exact user text, request, run,
    /// sequence and call receipt. Live progress is a separate projection.
    func verifiedSideDigest() throws -> String {
        var sealed = self
        sealed.sideReplyDigest = nil
        sealed.display.progress = nil
        return try TaskBasis.fingerprint(sealed)
    }

    /// A mixed request, quoted prompt or a change of scope stays on the
    /// normal ordered steering path. Never split an arbitrary trailing clause.
    var questionText: String? {
        let text = display.text
        guard display.mode == .steer, cloudModel == nil, text.utf8.count <= 1024,
              let marker = text.range(of: #"^\s*(?:插问(?:一下|一句)?|顺便问(?:一下|一句)?|(?:a )?(?:side|quick|separate) question\b)\s*[:：,，-]?\s*"#,
                                      options: [.regularExpression, .caseInsensitive]),
              let end = text[marker.upperBound...].firstIndex(where: { "？?".contains($0) }),
              !SteeringSnapshot([RunFollowUp(deviceID: deviceID, requestID: requestID, digest: digest,
                                              display: display)]).readOnly else { return nil }
        let question = String(text[marker.upperBound...end])
        let tail = text[text.index(after: end)...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard question.count > 1, !question.contains("\n"),
              tail.isEmpty || tail.range(
                of: #"^(?:(?:请)?(?:先(?:回答|答复)(?:我|这[个一]问)?[，, ]*)?(?:再|然后)?(?:继续|接着)(?:刚才的?|原来?的?)?[\p{Han}]{0,8}|(?:please )?(?:answer (?:this )?first[, ]+)?(?:(?:and )?then )?(?:continue|resume)(?: (?:with )?(?:the |your )?(?:original )?[a-z -]{1,28})?)[。.!！ ]*$"#,
                options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return question
    }
}

extension ContextRequest {
    var pendingQuestion: RunFollowUp? {
        followUps?.first { $0.independentQuestion == true && $0.display.status == .received && $0.sideReplyID == nil }
    }
    var hasQuestion: Bool { followUps?.contains { $0.independentQuestion == true } == true }
}

private enum SideAnswer {
    static let guidance = """
    Answer this separate question briefly in the user's language. Give only the answer. \
    The original task continues separately. No tools, earlier context or documents are available here. \
    If the answer depends on them, say what is missing.
    """

    static func display(_ result: CallResult) -> String? {
        let text = result.output.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let proposal = PresentationProposal.parse(text, offer: nil)
        guard !text.isEmpty, text.utf8.count <= 4096, CloudBoundary.classify(text) == .ordinary,
              text.range(of: #"</?(?:think|analysis|reasoning)>|<\||AIDES-PRESENTATION/|\[[RA]\d+\]"#,
                         options: [.regularExpression, .caseInsensitive]) == nil,
              proposal.isPlainAnswer, proposal.text == text else { return nil }
        return text
    }
}

extension DispatchPolicy {
    /// The signed origin still belongs to this claim. Only the exact accepted
    /// question may take its place in this isolated auxiliary reply.
    func validateSideQuestion(in state: ServerState) throws {
        let input = plan.input
        guard let id = plan.sideQuestionID, model.kind.isLocal, plan.purpose == .reply,
              let pin = state.context.requests[claim.run.id], let item = pin.pendingQuestion,
              item.display.id == id, item.display.taskID == claim.run.id, item.display.chatID == claim.chatID,
              item.display.originMessageID == claim.origin, item.cloudModel == nil,
              pin.sensitiveReply == nil, state.context.mail[claim.run.id] == nil,
              plan.trace.restricted, plan.presentationOffer == nil,
              input.applicationInstructions == SideAnswer.guidance,
              input.currentMessage.role == .user, input.currentMessage.sourceMessageID == id,
              input.currentMessage.text == item.questionText, input.localOnly,
              input.userUpdates.isEmpty, input.history.isEmpty, input.blocks.isEmpty,
              input.excerpts.isEmpty, input.attachments.isEmpty, input.preference == nil,
              ContextBudget(model: model, purpose: .reply).accommodates(input) else { throw ObsoleteAttempt() }
        try state.requirePairedDevice(item.deviceID)
        try state.validateRequest(claim.run, model: model)
    }
}

extension ModelGateway {
    /// Called by the serial worker only. If generation fails, explicitly
    /// leave the separate question unapplied and keep the main result.
    func answerQuestion(_ item: RunFollowUp, claim: ClaimedReply, model: ModelProfile,
                        registry: ComponentRegistry) async throws {
        guard let question = item.questionText else { throw ObsoleteAttempt() }
        let input = ModelContext(applicationInstructions: SideAnswer.guidance,
            currentMessage: .init(role: .user, text: question, localOnly: true, sourceMessageID: item.display.id))
            .including([], localOnly: true, removalOrder: [])
        var plan = ContextPlan(purpose: .reply, input: input, trace: .init())
        plan.trace.restricted = true
        plan.sideQuestionID = item.display.id
        let policy = DispatchPolicy(claim: claim, model: model, plan: plan, registry: registry)
        let result: CallResult?
        // After a restart, an uncertain handoff has already spent its slot.
        // Never replay it at the expense of the original task.
        do { result = item.sideDispatchID == nil ? try await invoke(policy) : nil }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch is ApprovalExpired { throw ApprovalExpired(StorageError("The question's approval changed.")) }
        catch {
            try Task.checkCancellation()
            result = nil
        }
        let answer = result.flatMap(SideAnswer.display).flatMap { $0 == question ? nil : $0 }
        do {
            try await store.update { state in
                try policy.validate(state, verifyFiles: false)
                let id = claim.run.id
                guard let index = state.context.requests[id]?.followUps?.firstIndex(where: {
                    $0.display.id == item.display.id
                }) else { throw ObsoleteAttempt() }
                if let result {
                    guard state.context.requests[id]?.followUps?[index].sideDispatchID == result.id,
                          state.context.calls[result.id]?.purpose == .reply,
                          state.context.calls[result.id]?.modelID == model.id,
                          state.receive(result, for: claim.owner) else { throw ObsoleteAttempt() }
                    state.context.requests[id]?.followUps?[index].sideReplyID = result.id
                }
                guard var receipt = state.context.requests[id]?.followUps?[index] else { throw ObsoleteAttempt() }
                receipt.display.answer = answer
                receipt.display.status = answer == nil ? .unapplied : .applied
                receipt.display.continued = true
                if answer != nil { receipt.sideReplyDigest = try receipt.verifiedSideDigest() }
                state.context.requests[id]?.followUps?[index] = receipt
                state.context.followUpRevision = state.app.revision + 1
                state.revise()
            }
        } catch {
            if let result { try? await account(result, owner: claim.owner) }
            throw error
        }
    }
}
