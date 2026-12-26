import AidesCore
import AidesExecution
import Foundation

extension CloudBoundary {
    /// Check the exact immutable model input, including provider-visible labels
    /// and unescaped fields. A reviewed user message never approves references.
    static func validate(_ input: ModelContext, local: Bool, approvedMessage: Bool = false) throws {
        guard local || (!input.localOnly && input.currentMessage.localOnly != true &&
                        !input.history.contains(where: { $0.localOnly == true }) && input.attachments.isEmpty) else {
            throw StorageError("Sensitive material was withheld. Remove the details or select a local model.")
        }
        try checkFiles(input.attachments)
        if approvedMessage {
            guard !local, classify(input.currentMessage.text) == .sensitive,
                  input.preference == nil, input.history.isEmpty, input.excerpts.isEmpty,
                  input.blocks.allSatisfy({ $0.citation == DeviceTurn.citation && $0.kind == .progress }) else {
                throw StorageError("Review this message and the receiving model again.")
            }
            try validate(input.applicationInstructions)
            for block in input.blocks { try validate(block.label + "\n" + block.text) }
        } else {
            try validate(input.reviewableText(), local: local)
        }
    }
}

extension DispatchPolicy {
    /// The route, original message, selected sources and purpose are verified
    /// again after credential refresh. Only the final reservation checks for a
    /// spent consent, atomically with recording the dispatch (also on retries).
    func validateMaterial(_ state: ServerState, reserving: Bool = false) throws {
        let pin = state.context.requests[claim.owner.taskID]
        let local = plan.purpose == .extraction || model.kind.isLocal
        do {
            if let consent = pin?.sensitiveReply {
                guard plan.purpose == .reply, let pin, pin.selection == nil, pin.basis?.approvedCloud == true,
                      pin.connectionID == consent.route.connectionID, pin.credentialRevision == consent.route.credentialRevision,
                      let route = ChatModelRoute(model, in: state.app), route.available(in: state.app),
                      consent.matches(text: plan.input.currentMessage.text, chatID: claim.chatID, route: route),
                      !reserving || (consent.current() && !state.context.calls.values.contains(where: {
                          $0.taskID == claim.owner.taskID && $0.purpose == .reply && $0.dispatchedAt != nil
                      })) else {
                    throw StorageError("Review this message and the receiving model again.")
                }
            }
            try CloudBoundary.validate(plan.input, local: local, approvedMessage: pin?.sensitiveReply != nil)
        } catch { throw ApprovalExpired(error) }
    }
}
