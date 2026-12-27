import AidesCore
import Foundation
import Vapor

enum ProjectEditResultCommand: Sendable {
    case decide(ProjectEditReviewRequest)
    case reverse(ProjectEditReverseRequest)

    func perform(_ scope: ProjectEditResultScope, batches: [ProjectEditBatch], device: UUID, state: ServerState,
                 journal: ProjectEditJournal, gateway: OperationGateway) throws {
        guard scope.editable else { throw Abort(.forbidden) }
        let run = scope.run.id
        let current = batches.filter(scope.contains)
        let revision = current.map(\.revision).max()
        switch self {
        case .decide(let request):
            guard var batch = current.first(where: { $0.plan.id == request.id }) else { throw Abort(.notFound) }
            let decision = ProjectEditDecision(id: request.id, fingerprint: request.fingerprint,
                                               sequence: request.sequence, selected: request.selected)
            if batch.selected != nil {
                // Lost response. An identical decision from the same device
                // may observe the current result, never a second dispatch.
                guard batch.decision == decision, batch.approver == device else { throw Abort(.conflict) }
                return
            }
            guard request.revision == revision, scope.permitsReview(batch, state: state),
                  request.sequence == batch.plan.sequence, request.fingerprint == batch.plan.fingerprint,
                  Set(request.selected).count == request.selected.count,
                  Set(request.selected).isSubset(of: batch.plan.items.map(\.id)) else { throw Abort(.conflict) }
            if batch.action == .apply {
                try gateway.decideRunEdits(&batch, decision: decision, device: device, state: state, journal: journal)
            } else {
                try gateway.decideReverseEdits(&batch, decision: decision, device: device, state: state, journal: journal)
            }
        case .reverse(let request):
            guard request.action != .apply, !request.selected.isEmpty,
                  Set(request.selected).count == request.selected.count else { throw Abort(.badRequest) }
            if !current.contains(where: { $0.plan.id == request.id }) {
                guard revision == request.revision else { throw Abort(.conflict) }
                let files = try gateway.editFiles(run: run, batches: batches, device: device, state: state)
                let actions = files.filter { request.action == .undo ? $0.file.canUndo : $0.file.canRedo }
                guard Set(request.selected).isSubset(of: actions.map(\.file.id)) else { throw Abort(.conflict) }
            }
            // The gateway checks the original requester and exact request
            // digest on a retry, even after its receipt revision advanced.
            try gateway.reverseEdits(run: run, request: request, batches: batches, device: device,
                                     state: state, journal: journal)
        }
    }
}
