import AidesCore
import Foundation
import Vapor

enum ProjectEditResultCommand: Sendable {
    case decide(ProjectEditReviewRequest)
    case reverse(ProjectEditReverseRequest)

    func perform(_ scope: ProjectEditResultScope, batches: [ProjectEditBatch], device: UUID,
                 store: isolated StateStore<ServerState>, journal: ProjectEditJournal,
                 gateway: OperationGateway) async throws {
        guard scope.editable, scope.grant.remoteSelection == nil else { throw Abort(.forbidden) }
        let state = store.snapshot()
        let run = scope.run.id
        func recheck(_ live: ServerState) throws {
            let fresh = try ProjectEditResultScope(run: run, device: device, state: live, gateway: gateway)
            guard fresh.grant == scope.grant, fresh.history == scope.history else { throw Abort(.conflict) }
        }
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
                guard let validate = try gateway.prepareRunDecision(batch, decision: decision, device: device,
                                                                     state: state, journal: journal) else { return }
                try await store.executeHostBatch(&batch, decision: decision, device: device,
                                                 gateway: gateway, journal: journal) { live in
                    try recheck(live)
                    try validate(live)
                }
            } else {
                let proposed = decision.selected.isEmpty ? nil : try gateway.recheckReversal(
                    batch, selected: decision.selected, setting: scope.history.setting, automatic: false, journal: journal)
                try await store.executeHostBatch(&batch, decision: decision, device: device,
                                                 gateway: gateway, journal: journal) { live in
                    try recheck(live)
                    try proposed?.check()
                }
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
            if var prepared = try gateway.prepareReversal(scope: scope.history, grant: scope.grant, request: request,
                                                           batches: batches, device: device, journal: journal),
               prepared.rule == .routine {
                let proposed = prepared.proposal
                try await store.executeHostBatch(&prepared.batch, decision: nil, device: device,
                                                 gateway: gateway, journal: journal) { live in
                    try recheck(live)
                    try proposed.check()
                }
            }
        }
    }
}
