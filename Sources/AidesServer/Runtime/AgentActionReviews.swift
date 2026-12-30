import AidesCore
import Foundation
import Vapor

/// An action lives only in its owning, running attempt. No request transports
/// a command to execute. The decision is consumed once, including on denial.
actor AgentActionReviews {
    static let shared = AgentActionReviews()
    private struct Pending {
        let owner: AttemptToken
        let prompt: AgentActionPrompt
        var decision: Bool?
    }
    private var requests = [UUID: Pending]()

    func ask(_ prompt: AgentActionPrompt, owner: AttemptToken,
             stillActive: @Sendable () async throws -> Void) async throws -> Bool {
        guard prompt.task == owner.taskID, prompt.offer.workspace == owner.workspaceID,
              requests[prompt.task] == nil else { throw ObsoleteAttempt() }
        try Task.checkCancellation()
        requests[prompt.task] = Pending(owner: owner, prompt: prompt)
        defer { requests.removeValue(forKey: prompt.task) }
        let deadline = ContinuousClock.now + .seconds(120)
        while ContinuousClock.now < deadline {
            try await stillActive()
            if let decision = requests[prompt.task]?.decision { return decision }
            try await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    func respond(task: UUID, attempt: UUID, offer: AgentToolOffer, decision: Decision?) throws -> AgentActionReviewState {
        guard let request = requests[task], request.owner.attemptID == attempt,
              request.prompt.offer == offer, request.decision == nil else {
            if decision != nil { throw Abort(.conflict) }
            return .init(pending: nil)
        }
        if let decision {
            guard decision.id == request.prompt.id else { throw Abort(.conflict) }
            requests[task]?.decision = decision.allow
            return .init(pending: nil)
        }
        return .init(pending: request.prompt)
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
        guard let pin = state.context.requests[task], let grant = pin.selection?.agentTools,
              grant.web, grant.terminal, let attempt = pin.attemptID, pin.deviceID == device,
              grant.offer == state.agentToolOffer(for: device),
              let run = state.runs.first(where: { $0.id == task && $0.status == .running }),
              let model = state.replyProfile(for: run) else { throw Abort(.forbidden) }
        try state.validateRequest(run, model: model)
        if let decision {
            guard host.consumeDesktopProof(decision.proof, workspace: grant.offer.workspace, device: device)
            else { throw Abort(.forbidden) }
        }
        return try await AgentActionReviews.shared.respond(task: task, attempt: attempt, offer: grant.offer, decision: decision)
    }
}
