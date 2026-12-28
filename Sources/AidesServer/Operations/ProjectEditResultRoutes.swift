import AidesCore
import Foundation
import Vapor

func registerProjectEditResults(_ api: RoutesBuilder, service: AidesService) {
    let results = api.grouped("tasks", ":id", "edit-results")
    results.get { request in
        try await service.editResultResponse(request) { run, device in
            try await service.store.routedEditResult(run, device: device).summary
        }
    }
    results.get("history") { request in
        try await service.editResultResponse(request) { inquiry, device in
            try await service.store.editHistory(inquiry, device: device)
        }
    }
    results.post("original") { request in
        try await service.editResultResponse(request) { run, device in
            let input = try decode(ProjectEditOriginalRequest.self, request)
            return try await service.store.editOriginal(run, device: device, request: input)
        }
    }
    results.post("decision") { request in
        try await service.editResultResponse(request) { run, device in
            let decision = try decode(ProjectEditReviewRequest.self, request)
            return try await service.store.routedEditResult(run, device: device, command: .decide(decision)).summary
        }
    }
    results.post("reverse") { request in
        try await service.editResultResponse(request) { run, device in
            let reverse = try decode(ProjectEditReverseRequest.self, request)
            return try await service.store.routedEditResult(run, device: device, command: .reverse(reverse)).summary
        }
    }
    results.get(":revision", ":file", ":offset") { request in
        try await service.editResultResponse(request) { run, device in
            guard let revision = request.parameters.get("revision", as: Int.self), revision > 0,
                  let file = request.parameters.get("file", as: UUID.self),
                  let offset = request.parameters.get("offset", as: Int.self), offset >= 0 else { throw Abort(.badRequest) }
            let page = try await service.store.routedEditResult(run, device: device, page: (revision, file, offset))
            guard let detail = page.detail else { throw Abort(.notFound) }
            return detail
        }
    }
}

private extension AidesService {
    func editResultResponse<T: Encodable & Sendable>(
        _ request: Request, _ perform: (UUID, UUID) async throws -> T
    ) async throws -> Response {
        let device = try await authenticatedDevice(request)
        guard ChatProjection.projectEditEnabled else { throw Abort(.upgradeRequired) }
        guard request.url.query == nil else { throw Abort(.badRequest) }
        if let data = request.body.data, data.readableBytes > 0 {
            guard request.method == .POST, data.readableBytes <= 8192,
                  (try? ComponentJSONDocument.decode(Data(data.readableBytesView), path: "edit-results",
                                                     maxDepth: 2, unsignedIntegersOnly: true)) != nil
            else { throw Abort(.badRequest) }
        }
        do {
            let response = try await perform(id(request), device)
            guard try await authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
            return try json(response)
        } catch let error as Abort {
            throw error
        } catch {
            // Do not copy private file, recovery or journal errors into the response.
            throw Abort(.conflict, reason: "Refresh the file changes and check project access.")
        }
    }
}

struct ProjectEditResultResponse: Sendable {
    let summary: ProjectEditResults
    let detail: ProjectEditPage?
}

private extension ProjectEditResultScope {
    // A different edit may have held the lease when a correction arrived.
    // Replan only a still-valid, never-authorized request with a pending change.
    func supersededProposal(_ batch: ProjectEditBatch, in state: ServerState) throws -> Int? {
        guard history.permitsReview(batch), let pin = state.context.requests[run.id],
              pin.needsNewApproval != true, pin.deviceID == batch.requester,
              let model = state.app.models.first(where: { $0.id == pin.modelID }) else { return nil }
        let updates = pin.steering
        guard let change = updates.entries.last,
              pin.followUps?.contains(where: { $0.display.id == change.id && $0.display.status == .received }) == true,
              try updates.editStamp() != batch.steeringStamp else { return nil }
        try state.validateRequest(run, model: model)
        try updates.validateDevices(in: state)
        return state.runs.firstIndex { $0.id == run.id }
    }
}

extension StateStore where State == ServerState {
    /// Keep the decision and its receipts under one journal lease. Recheck
    /// scope after contention and before projecting results to a caller.
    func editResult(_ run: UUID, device: UUID, page: (revision: Int, file: UUID, offset: Int)? = nil,
                    command: ProjectEditResultCommand? = nil) async throws -> ProjectEditResultResponse {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        let grant = try ProjectEditResultScope(run: run, device: device, state: snapshot(), gateway: gateway).grant
        guard grant.remoteSelection == nil else { throw Abort(.forbidden) }
        let result = try await ProjectEditJournal.withHostLease(directory: storageDirectory, workspace: grant.workspace,
                                                               create: false) { journal -> ProjectEditResultResponse in
            var state = snapshot()
            var scope = try ProjectEditResultScope(run: run, device: device, state: state, gateway: gateway)
            guard scope.grant == grant else { throw Abort(.forbidden) }
            var batches = try journal.batches(project: grant.project).filter { $0.grant == grant }
            guard batches.contains(where: scope.contains),
                  batches.allSatisfy({ $0.plan.run != run || scope.contains($0) }) else { throw Abort(.notFound) }
            let previous = batches.map(\.revision)
            for index in batches.indices {
                try gateway.reconcileBatch(&batches[index], state: state, journal: journal)
            }
            batches.sort { $0.revision < $1.revision }
            if let command {
                try await command.perform(scope, batches: batches, device: device, store: self,
                                          journal: journal, gateway: gateway)
                state = snapshot()
                scope = try ProjectEditResultScope(run: run, device: device, state: state, gateway: gateway)
                guard scope.grant == grant else { throw Abort(.forbidden) }
                batches = try journal.batches(project: grant.project).filter { $0.grant == grant }
                guard batches.allSatisfy({ $0.plan.run != run || scope.contains($0) }) else { throw Abort(.conflict) }
            }
            // Recover a committed decision whose response and queue transition
            // were lost. No attempt to run a pending or dispatched item here.
            let waiting = batches.first {
                scope.history.waiting && scope.editable && scope.contains($0) && $0.action == .apply &&
                    $0.plan.id == (try? state.waitingEditID(run))
            }
            if let waiting, waiting.selected != nil,
               scope.run.weeklySave != nil || !waiting.plan.items.contains(where: ProjectEditFootprint.unresolved) {
                try resumeRunEdits(waiting)
            } else if command == nil, page == nil, let waiting,
                      let index = try scope.supersededProposal(waiting, in: state) {
                try update { live in
                    live.requeueForSteering(at: index)
                    live.revise()
                }
            } else if previous != batches.map(\.revision) {
                // Wake other clients through the usual revision journal. No
                // file names or file bodies belong in the sync transaction.
                try update { $0.revise() }
            }
            let verified = try gateway.editFiles(run: run, batches: batches, device: device, state: state)
            let available = journal.availableEdits(verified, batches: batches)
            let records = try scope.results(batches, verified: available, state: state)
            guard let page else { return .init(summary: records.summary, detail: nil) }
            guard page.revision == records.summary.revision else { throw Abort(.conflict) }
            guard let entry = records.details.first(where: { $0.file.id == page.file })
            else { throw Abort(.notFound) }
            let detail = try ProjectLineDiff.page(before: entry.before, after: entry.after, file: page.file,
                                                  revision: page.revision, offset: page.offset)
            return .init(summary: records.summary, detail: detail)
        }
        guard let result else { throw Abort(.notFound) }
        return result
    }
}
