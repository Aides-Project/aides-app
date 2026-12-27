import AidesCore
import Foundation
import Vapor

func registerProjectEditRoutes(_ api: RoutesBuilder, service: AidesService) {
    registerProjectEditResults(api, service: service)
    let edits = api.grouped("tasks", ":id", "edits")
    edits.post { req in
        try await service.editResponse(req) { run, device in
            try await service.prepareProjectEdits(run, request: decode(ProjectEditRequest.self, req), device: device)
        }
    }
    edits.on(.POST, "proposal", body: .collect(maxSize: "2mb")) { req in
        try await service.editResponse(req, submission: true) { run, device in
            try await service.store.submitProjectEdits(run, submission: decode(ProjectEditSubmission.self, req),
                                                       device: device)
        }
    }
    edits.get { req in
        try await service.editResponse(req) { run, device in
            try await service.projectEditHistory(run, device: device)
        }
    }
    edits.post("decision") { req in
        try await service.editResponse(req) { run, device in
            try await service.decideProjectEdits(run, decision: decode(ProjectEditDecision.self, req), device: device)
        }
    }
    edits.post(":operation", "undo") { req in
        try await service.editResponse(req) { run, device in
            guard let operation = req.parameters.get("operation", as: UUID.self) else { throw Abort(.badRequest) }
            if let data = req.body.data, data.readableBytes > 0 {
                guard try decode([String: String].self, req).isEmpty else { throw Abort(.badRequest) }
            }
            return try await service.undoProjectEdits(run, operation: operation, device: device)
        }
    }
}

extension AidesService {
    fileprivate func editResponse<T: Encodable & Sendable>(
        _ request: Request, submission: Bool = false, _ body: (UUID, UUID) async throws -> T
    ) async throws -> Response {
        let device = try await authenticatedDevice(request)
        guard ChatProjection.enabled else { throw Abort(.forbidden) }
        if let data = request.body.data, data.readableBytes > 0 {
            // Submissions contain Boolean "model" flags and no numeric
            // fields. The legacy unsigned-integer scanner also rejects the
            // letter e in true/false, so keep it for decisions only.
            guard data.readableBytes <= (submission ? ProjectEditChoice.ticketLimit : 2048),
                  (try? ComponentJSONDocument.decode(Data(data.readableBytesView), path: "edits",
                                                     maxDepth: submission ? 3 : 2,
                                                     unsignedIntegersOnly: !submission)) != nil
            else { throw Abort(.badRequest) }
        }
        do {
            let value = try await body(id(request), device)
            _ = try await authenticatedDevice(request)
            return try json(value)
        } catch let error as Abort {
            throw error
        } catch {
            // Do not surface a file error, selected path or edit data to logs.
            throw Abort(.conflict, reason: "Refresh this project review and check file access.")
        }
    }

    func prepareProjectEdits(_ run: UUID, request: ProjectEditRequest, device: UUID) async throws -> ProjectEditPlan {
        try await store.editProject(run, device: device) { gateway, state, journal, history in
            // Reserve room for inverse previews, even on a busy turn.
            guard history.count < 16, history.filter({ $0.plan.undoOf == nil }).count < 8 else {
                throw Abort(.conflict, reason: "Start a new turn to propose more file changes.")
            }
            let record = try gateway.prepareEdits(run: run, request: request, device: device, state: state)
            try journal.save(record, inserting: true)
            return record.plan
        }
    }

    func projectEditHistory(_ run: UUID, device: UUID) async throws -> ProjectEditHistory {
        let history = try await store.editProject(run, device: device, create: false) { gateway, state, _, records in
            // Losing a prior binding must not expose the earlier reviews, or
            // block the owner from reviewing a new plan for a fresh binding.
            ProjectEditHistory.verified(records.filter {
                (try? gateway.reviewEdits($0, device: device, state: state)) != nil
            })
        }
        return history ?? .init(plans: [])
    }

    func decideProjectEdits(_ run: UUID, decision: ProjectEditDecision, device: UUID) async throws -> ProjectEditPlan {
        try await store.editProject(run, device: device) { gateway, state, journal, history in
            guard var record = history.first(where: { $0.plan.id == decision.id }) else { throw Abort(.notFound) }
            try gateway.decideEdits(decision, record: &record, device: device, state: state)
            try journal.save(record)
            while let item = record.plan.items.first(where: { $0.status == .pending }) {
                let permit: ProjectEditPermit
                do {
                    permit = try gateway.dispatchEdit(item.id, record: &record, state: state)
                } catch {
                    try gateway.finishEdit(item.id, result: .init(status: .conflict, reason: "conflict"), record: &record)
                    try journal.save(record)
                    break
                }
                // Once dispatch is durable, even loss of the final receipt
                // cannot cause this write to run again on recovery.
                try journal.save(record)
                let result: ProjectEditResult
                do { result = try gateway.applyEdit(permit, state: state) }
                catch { result = .init(status: .unknown, reason: "unknown") }
                try gateway.finishEdit(item.id, result: result, record: &record)
                try journal.save(record)
                if result.status != .verified { break }
            }
            return record.plan
        }
    }

    func undoProjectEdits(_ run: UUID, operation: UUID, device: UUID) async throws -> ProjectEditPlan {
        try await store.editProject(run, device: device) { gateway, state, journal, history in
            guard let original = history.first(where: { $0.plan.id == operation }) else { throw Abort(.notFound) }
            let previous = history.filter { $0.plan.undoOf == operation }
            if let current = previous.first(where: { $0.decision == nil && $0.plan.expires > .now }) {
                return try gateway.reviewEdits(current, device: device, state: state)
            }
            let consumed = Set(previous.flatMap { $0.plan.items }.filter {
                [.verified, .unknown, .dispatched].contains($0.status)
            }.map(\.id))
            guard history.count < 24, original.plan.items.contains(where: {
                $0.status == .verified && !consumed.contains($0.id)
            }) else { throw Abort(.conflict) }
            let inverse = try gateway.prepareEditUndo(original, device: device, state: state, excluding: consumed)
            try journal.save(inverse, inserting: true)
            return inverse.plan
        }
    }

    func monitorProjectEditRemovals() async {
        while !Task.isCancelled {
            try? await store.pruneProjectEdits()
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
        }
    }
}

extension StateStore where State == ServerState {
    /// No suspension between checking the ticket, consuming it and
    /// journaling the preview. A journal failure cannot revive the ticket.
    func submitProjectEdits(_ run: UUID, submission: ProjectEditSubmission, device: UUID) throws -> ProjectEditPlan {
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        let record = try update { state in
            try gateway.prepareSubmittedEdits(run: run, submission: submission, device: device, state: &state)
        }
        return try editProject(run, device: device) { gateway, state, journal, history in
            guard history.count < 16, history.filter({ $0.plan.undoOf == nil }).count < 8 else {
                throw Abort(.conflict, reason: "Start a new turn to propose more file changes.")
            }
            let plan = try gateway.reviewEdits(record, device: device, state: state)
            try journal.save(record, inserting: true)
            return plan
        }
    }

    func pruneProjectEdits() throws {
        guard let workspace = snapshot().workspaceID else { return }
        try? ProjectEditChoice.prune(in: storageDirectory)
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        try ProjectEditJournal.access(directory: storageDirectory, workspace: workspace, create: false) {
            try $0.purgeExpired(using: gateway)
        }
    }

    /// State, permissions, decisions and disk order are observed in one store
    /// actor turn. Never suspend between minting a permit and using it.
    fileprivate func editProject<T: Sendable>(
        _ run: UUID, device: UUID, create: Bool,
        _ body: @Sendable (OperationGateway, ServerState, ProjectEditJournal, [ProjectEditRecord]) throws -> T
    ) throws -> T? {
        let state = snapshot()
        try state.requirePairedDevice(device)
        guard let workspace = state.workspaceID else { throw Abort(.conflict) }
        let gateway = OperationGateway(registry: ComponentRegistry(workspace: storageDirectory))
        return try ProjectEditJournal.access(directory: storageDirectory, workspace: workspace, create: create) { journal in
            var history = try journal.history(run)
            for i in history.indices where history[i].decision != nil {
                var record = history[i]
                if let active = record.plan.items.first(where: { $0.status == .dispatched }) {
                    try gateway.finishEdit(active.id, result: .init(status: .unknown, reason: "unknown"), record: &record)
                }
                for index in record.plan.items.indices where record.plan.items[index].status == .pending {
                    record.plan.items[index].status = .skipped
                }
                if record != history[i] {
                    try journal.save(record)
                    history[i] = record
                }
            }
            return try body(gateway, state, journal, history)
        }
    }

    fileprivate func editProject<T: Sendable>(
        _ run: UUID, device: UUID,
        _ body: @Sendable (OperationGateway, ServerState, ProjectEditJournal, [ProjectEditRecord]) throws -> T
    ) throws -> T {
        guard let result = try editProject(run, device: device, create: true, body) else { throw Abort(.conflict) }
        return result
    }
}
