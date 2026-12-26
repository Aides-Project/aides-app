import AidesCore
import AidesExecution
import Foundation

extension ContextPurpose {
    var outputLimit: Int {
        switch self {
        case .reply: 2048
        case .lookup: 512
        case .title: 64
        case .review: 256
        case .extraction, .summary: 300
        }
    }
}

struct ApprovalExpired: LocalizedError {
    let errorDescription: String?
    init(_ error: any Error) {
        errorDescription = (error as? StorageError)?.errorDescription ??
            "The approved sources or connection changed. Review your selection and send a new message."
    }
}

/// The plan is immutable from review through handoff. The local reviewer
/// inherits the proposed operation's checks, never its destination or quota.
struct DispatchPolicy: Sendable {
    let claim: ClaimedReply
    let model: ModelProfile
    let plan: ContextPlan
    let registry: ComponentRegistry
    var refinement: LocalRefinement?
    var lookupDeadline: ContinuousClock.Instant?
    var clock = LookupClock()

    func checkDeadline() throws {
        if let lookupDeadline, clock.now() >= lookupDeadline { throw LookupTimedOut() }
    }

    var status: WorkStatus {
        plan.purpose == .title || plan.purpose == .extraction ? .completed : .running
    }

    func validate(_ state: ServerState, verifyFiles: Bool = true) throws {
        try Task.checkCancellation()
        do {
            // Retirement cancels the run and purges its private turn in
            // one transaction. Report the expired grant before the stale
            // attempt, even if a model handoff was already queued.
            if plan.dependencies.mail && state.context.mail[claim.owner.taskID] == nil {
                throw StorageError("Private access expired. Select the source again.")
            }
            try claim.validate(in: state, model: model, status: status)
            try checkPurpose(state)
            if let pin = state.context.requests[claim.owner.taskID] {
                try plan.dependencies.validate(pin, state: state, registry: registry, verifyFiles: verifyFiles)
            }
        } catch is CancellationError { throw CancellationError() }
        catch is ObsoleteAttempt { throw ObsoleteAttempt() }
        catch { throw ApprovalExpired(error) }
    }

    private func checkPurpose(_ state: ServerState) throws {
        let input = plan.input
        let pin = state.context.requests[claim.owner.taskID]
        let invalid = StorageError("The model input does not match the approved task. Send a new message.")
        guard input.currentMessage.role == .user,
              input.blocks.allSatisfy({ plan.purpose.allowed.contains($0.kind) }) else { throw invalid }
        if plan.purpose != .reply {
            guard input.history.isEmpty, input.preference == nil, input.attachments.isEmpty, input.excerpts.isEmpty,
                  plan.purpose == .lookup || input.blocks.isEmpty else { throw invalid }
        }
        if let work = pin?.projectWork, plan.purpose == .reply {
            guard model.kind.isLocal, input.localOnly, plan.trace.restricted, !work.operations.isEmpty,
                  input.blocks.contains(where: { $0.kind == .progress && $0.label == "Verified project operations" })
            else { throw invalid }
        }
        switch plan.purpose {
        case .reply, .lookup:
            guard input.currentMessage.sourceMessageID == claim.origin,
                  LocalImport.digest(Data(input.currentMessage.text.utf8)) == claim.run.inputDigest,
                  model.kind.isLocal || (input.attachments.isEmpty && !input.localOnly),
                  pin == nil || (plan.dependencies.taskID == claim.run.id &&
                      plan.dependencies.attemptID == claim.owner.attemptID &&
                      plan.dependencies.local == model.kind.isLocal) else { throw invalid }
            if pin?.selection?.canvasRevision != nil || plan.dependencies.canvasRevision != nil {
                guard let pin, let grant = plan.dependencies.canvasRevision else { throw invalid }
                try grant.check(pin, plan: plan, state: state)
            }
            if let pin, pin.selection?.canvasSummary != nil {
                guard plan.purpose == .reply, state.hasCanvasInput(pin),
                      CanvasInputGrant.isSchemaOnly(plan) else { throw invalid }
            }
            if let pin, let turn = pin.deviceTurn, pin.basis?.deviceDigest != nil {
                let blocks = input.blocks.filter { $0.citation == DeviceTurn.citation }
                let available = model.kind.isLocal && turn.hasFileAccess(in: state, scope: pin.scope)
                guard blocks.count == 1, let text = blocks.first?.text,
                      text == turn.modelFacts(available: false) || (available && text == turn.modelFacts(available: true))
                else { throw invalid }
            }
            if plan.purpose == .lookup {
                guard let pin, model.kind.isLocal || pin.selection?.lookup == true else { throw invalid }
            }
        case .title:
            guard let chat = state.app.chats.first(where: { $0.id == claim.chatID }),
                  chat.awaitsAutomaticTitle == true, let first = chat.messages.first(where: { $0.role == .user }),
                  first.id == claim.origin, pin?.sensitiveReply == nil,
                  input.currentMessage.text == String(first.text.prefix(2000)) else { throw invalid }
            try CloudBoundary.validate(first.text, local: model.kind.isLocal)
        case .extraction:
            guard let pass = refinement, let current = LocalRefinement(claim.run.id, state: state),
                  current.pin.attemptID == claim.owner.attemptID, current.turn.revision == pass.turn.revision,
                  TaskBasis.Model(current.profile) == TaskBasis.Model(pass.profile),
                  current.text == pass.text, input.currentMessage.text == pass.text else { throw invalid }
        case .review, .summary:
            // Review can only be derived from a validated cloud plan below.
            throw invalid
        }
    }
}
