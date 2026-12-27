import AidesCore
import Foundation
import Vapor

extension StateStore where State == ServerState {
    /// Select the execution owner only from the current server-side grant.
    /// Loss of a resource session must never fall through to the host disk.
    func routedEditResult(_ run: UUID, device: UUID, page: (revision: Int, file: UUID, offset: Int)? = nil,
                          command: ProjectEditResultCommand? = nil) async throws -> ProjectEditResultResponse {
        let state = snapshot()
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        let scope = try ProjectEditResultScope(run: run, device: device, state: state, gateway: gateway)
        let grant = scope.grant
        guard grant.remoteSelection != nil else {
            return try await editResult(run, device: device, page: page, command: command)
        }
        let action: RemoteDiskHistory.Action
        if let command {
            guard scope.editable, page == nil else { throw Abort(.forbidden) }
            switch command {
            case .reverse(let request):
                action = .reverse(request)
            case .decide(let request):
                // A previous committed decision can be queried idempotently.
                // Without a live waiting intent a new apply is impossible.
                let operation = try state.waitingEditID(run)
                let intent = request.id == operation && scope.history.waiting
                    ? try gateway.validateRemoteReview(run: run, grant: grant, state: state) : nil
                action = .decide(request, intent)
            }
        } else if let page {
            action = .page(page.revision, page.file, page.offset)
        } else {
            action = .summary
        }
        let members = RemoteDiskHistory.members(state, run: run)
        func send(_ action: RemoteDiskHistory.Action,
                  review: ProjectEditReview? = nil) async throws -> RemoteHistoryReply {
            let job = RemoteDiskHistory(scope: scope.history, members: members, action: action)
            let data = try await gateway.sendRemoteEdit(grant: grant, device: device, store: self,
                payload: AppJSON.encoder().encode(RemoteDiskCommand.history(job))) { live, item, fingerprint in
                if let item {
                    guard let review, review.expires > .now, review.fingerprint == fingerprint,
                          review.selected.contains(item) else { throw ProjectIO.changed }
                }
                try job.validate(live, gateway: gateway, grant: grant, device: device,
                                 item: item, fingerprint: fingerprint)
            }
            try job.validate(snapshot(), gateway: gateway, grant: grant, device: device, item: nil, fingerprint: nil)
            let reply = try AppJSON.decoder().decode(RemoteHistoryReply.self, from: data)
            try job.check(reply, grant: grant)
            return reply
        }
        var reply: RemoteHistoryReply
        if case .decide(let request, let intent) = action {
            // A client-supplied item and digest alone cannot arm a permit.
            // Obtain the live proposal without granting any disk writes.
            let current = try await send(.summary).summary
            if let review = current.reviews.first(where: { $0.id == request.id }) {
                guard current.revision == request.revision, review.expires > .now,
                      review.fingerprint == request.fingerprint, review.sequence == request.sequence,
                      (review.action == .apply) == (intent != nil),
                      Set(request.selected).isSubset(of: review.selected) else { throw ProjectIO.changed }
                reply = try await send(action, review: review)
            } else {
                reply = try await send(.replay(request))
            }
        } else {
            reply = try await send(action)
        }
        if reply.automatic {
            // The first request fixed the ordered inverse and saved it.
            // A second authenticated call rechecks its exact predecessors,
            // budget and risk before dispatch. No retry ever lands here.
            guard case .reverse(let request) = action,
                  let review = reply.summary.reviews.first(where: { $0.id == request.id }),
                  review.action == request.action, review.selected.count == request.selected.count,
                  review.expires > .now else { throw ProjectIO.changed }
            let commit = ProjectEditReviewRequest(revision: reply.summary.revision, id: review.id,
                                                  fingerprint: review.fingerprint, sequence: review.sequence,
                                                  selected: review.selected)
            reply = try await send(.commit(commit), review: review)
        }
        try recordRemoteEdits(reply.summary, grant: grant, device: device)
        if scope.history.waiting && scope.editable {
            try resumeRemoteReview(reply.summary, grant: grant, settled: reply.settled)
        }
        return .init(summary: reply.summary, detail: reply.detail)
    }
}

extension RemoteDiskHistory {
    static func members(_ state: ServerState, run: UUID) -> Set<String> {
        Set(state.app.devices.map { member($0.id, run: run) })
    }

    func validate(_ state: ServerState, gateway: OperationGateway, grant: ProjectEditGrant,
                  device: UUID, item: UUID?, fingerprint: String?) throws {
        let live = try ProjectEditResultScope(run: scope.run, device: device, state: state, gateway: gateway)
        guard live.grant == grant, live.history == scope, Self.members(state, run: scope.run) == members else {
            throw ProjectIO.changed
        }
        let permit: ProjectEditReviewRequest?
        switch action {
        case .summary, .page, .reverse, .original, .replay:
            permit = nil
        case .commit(let request):
            permit = request
        case .decide(let request, let intent):
            if try ProjectToolEdit.step(run: scope.run, operation: request.id) != nil {
                if let intent {
                    guard request.id == (try state.waitingEditID(scope.run)),
                          try gateway.validateRemoteReview(run: scope.run, grant: grant, state: state) == intent
                    else { throw ProjectIO.changed }
                    permit = request
                } else {
                    permit = nil
                }
            } else {
                permit = request
            }
        }
        if item != nil || fingerprint != nil {
            guard let item, let permit, scope.editable, permit.selected.contains(item),
                  permit.fingerprint == fingerprint else { throw ProjectIO.changed }
        }
    }

    func check(_ reply: RemoteHistoryReply, grant: ProjectEditGrant) throws {
        let summary = reply.summary
        guard summary.run == scope.run, summary.chat == scope.chat, summary.area == grant.area,
              summary.project == grant.project, summary.target == grant.grantor,
              summary.binding == grant.binding.revision, summary.revision > 0,
              Set(summary.files.map(\.id)).count == summary.files.count,
              Set(summary.reviews.map(\.id)).count == summary.reviews.count,
              summary.files.allSatisfy({
                  grant.binding.access.coversRemoteResult($0) &&
                      (scope.editable || (!$0.canUndo && !$0.canRedo))
              }) else { throw ProjectIO.changed }
        for review in summary.reviews {
            let items = summary.files.filter {
                $0.operation == review.id && $0.action == review.action && $0.status == .pending
            }
            guard scope.editable, review.action != .apply || scope.waiting,
                  review.sequence == 1, review.fingerprint.utf8.count == 64,
                  review.fingerprint.allSatisfy(\.isHexDigit), !review.selected.isEmpty,
                  review.selected == items.map(\.id) else { throw ProjectIO.changed }
        }
        if reply.automatic {
            guard case .reverse = action else { throw ProjectIO.changed }
        }
        if case .page(let revision, let file, let offset) = action {
            guard let page = reply.detail, summary.revision == revision, page.revision == revision,
                  summary.files.contains(where: { $0.id == file }), page.file == file, page.offset == offset,
                  page.rows.count <= 512, Set(page.rows.map(\.id)).count == page.rows.count,
                  page.next.map({ $0 > offset }) ?? true else { throw ProjectIO.changed }
        } else if reply.detail != nil {
            throw ProjectIO.changed
        }
    }
}
