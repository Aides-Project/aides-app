import AidesCore
import Foundation
import Vapor

/// Commands only live in the active attempt. Each authenticated client
/// can inspect the proposal, but only one decision can win across all clients.
actor AgentActionReviews {
    static let shared = AgentActionReviews()
#if DEBUG
    @TaskLocal static var elapsed: (@Sendable () -> Int)?
#endif
    static var now: ContinuousClock.Instant {
#if DEBUG
        if let elapsed { return .now + .seconds(elapsed()) }
#endif
        return .now
    }
    static var wallNow: Date {
#if DEBUG
        if let elapsed { return Date.now.addingTimeInterval(Double(elapsed())) }
#endif
        return .now
    }
    private struct Ticket {
        let session: WorkspaceSession
        let proof = Host.token()
        let expires = AgentActionReviews.now + .seconds(60)
    }
    private struct Pending {
        let owner: AttemptToken
        let prompt: AgentActionPrompt
        // The model call and its durable action stay fixed, but a window
        // showing a previous review cannot spend a fresh session ticket.
        let presentation: AgentActionPrompt
        let deadline = AgentActionReviews.now + .seconds(120)
        var tickets = [UUID: Ticket]()
        var deciding = false
        var decision: Bool?
    }
    private var requests = [UUID: Pending]()

    func ask(_ prompt: AgentActionPrompt, owner: AttemptToken,
             stillActive: @Sendable () async throws -> Void) async throws -> Bool {
        guard prompt.task == owner.taskID, prompt.offer.workspace == owner.workspaceID,
              prompt.attempt == owner.attemptID, requests[prompt.task] == nil else { throw ObsoleteAttempt() }
        try Task.checkCancellation()
        defer { requests.removeValue(forKey: prompt.task) }
        let runner = prompt.requester == nil ? nil : JobRunner.current
        var presentation = prompt
        while true {
            let pending = Pending(owner: owner, prompt: prompt, presentation: presentation)
            requests[prompt.task] = pending
            try await runner?.parkForReview(owner)
            do {
                while Self.now < pending.deadline || requests[prompt.task]?.deciding == true {
                    try await stillActive()
                    if requests[prompt.task]?.decision != nil { break }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch is SteeringChanged {
                try await runner?.resumeAfterReview(owner)
                throw SteeringChanged()
            }
            try await runner?.resumeAfterReview(owner)
            try await stillActive()
            guard requests[prompt.task]?.decision == true else { return false }
            let elapsed = Self.now >= pending.deadline
            guard let runner else { return !elapsed }
            guard try await runner.renewExpiredApproval(prompt, owner: owner, elapsed: elapsed) else { return true }
            try await stillActive()
            presentation = AgentActionPrompt(task: prompt.task, action: prompt.action, value: prompt.value,
                offset: prompt.offset, session: prompt.session, offer: prompt.offer, modelID: prompt.modelID,
                requester: prompt.requester, attempt: prompt.attempt)
        }
    }

    func respond(owner: AttemptToken, offer: AgentToolOffer, session: WorkspaceSession?,
                 decision: Decision?, validate: @Sendable (AgentActionPrompt) async throws -> Void,
                 record: @Sendable (AgentActionPrompt) async throws -> Void) async throws
                 -> AgentActionReviewState {
        let task = owner.taskID
        guard let request = requests[task], request.owner == owner,
              request.prompt.offer == offer, request.decision == nil, !request.deciding,
              (request.prompt.requester != nil) == (session != nil), Self.now < request.deadline else {
            if decision != nil { throw Abort(.conflict) }
            return .init(pending: nil)
        }
        if let decision {
            guard decision.id == request.presentation.id else { throw Abort(.conflict) }
            if let session {
                guard let ticket = request.tickets[session.device], ticket.session == session,
                      Self.now < ticket.expires, ticket.proof == decision.proof else { throw Abort(.forbidden) }
            }
            requests[task]?.deciding = true
            do {
                try await record(request.prompt)
            } catch {
                if requests[task]?.presentation.id == decision.id { requests[task]?.deciding = false }
                throw error
            }
            guard requests[task]?.presentation.id == decision.id else { throw Abort(.conflict) }
            requests[task]?.deciding = false
            requests[task]?.decision = decision.allow
            requests[task]?.tickets.removeAll()
            return .init(pending: nil)
        }
        guard let session else { return .init(pending: request.prompt) }
        try await validate(request.prompt)
        guard let live = requests[task], live.presentation.id == request.presentation.id,
              !live.deciding, live.decision == nil, Self.now < live.deadline else { return .init(pending: nil) }
        if let ticket = live.tickets[session.device], ticket.session == session, Self.now < ticket.expires {
            return .init(pending: live.presentation, proof: ticket.proof)
        }
        let ticket = Ticket(session: session)
        requests[task]?.tickets[session.device] = ticket
        return .init(pending: live.presentation, proof: ticket.proof)
    }

    struct Decision: Decodable {
        let id: UUID
        let allow: Bool
        let proof: String
    }
}

extension AidesService {
    func reviewToolAction(task: UUID, device: UUID, decision: AgentActionReviews.Decision?) async throws -> AgentActionReviewState {
        let state = await store.snapshot()
        guard let pin = state.context.requests[task], let offer = pin.actionReviewOffer,
              let attempt = pin.attemptID, offer == state.agentToolOffer(for: pin.deviceID),
              let run = state.runs.first(where: { $0.id == task && $0.status == .running }),
              let model = state.replyProfile(for: run) else { throw Abort(.forbidden) }
        try state.validateRequest(run, model: model)
        let owner = AttemptToken(workspaceID: offer.workspace, taskID: task, attemptID: attempt)
        let session: WorkspaceSession?
        if pin.ordinaryHostOffer != nil {
            guard let current = WorkspaceSession.current, current.device == device else { throw Abort(.forbidden) }
            try current.validate(in: state)
            session = current
        } else {
            // Dedicated explicit submissions keep their original local proof.
            guard pin.deviceID == device, offer.host == device else { throw Abort(.forbidden) }
            if let decision {
                guard host.consumeDesktopProof(decision.proof, workspace: offer.workspace, device: device)
                else { throw Abort(.forbidden) }
            }
            session = nil
        }
        return try await AgentActionReviews.shared.respond(owner: owner, offer: offer, session: session,
                                                            decision: decision, validate: { prompt in
            guard let session else { throw Abort(.forbidden) }
            let live = await store.snapshot()
            try session.validate(in: live)
            _ = try live.checkedHostReview(prompt, owner: owner)
        }) { prompt in
            if let session, let decision {
                try await store.update { live in
                    try live.recordHostDecision(prompt, owner: owner, reviewer: session, allow: decision.allow)
                }
            }
        }
    }
}
