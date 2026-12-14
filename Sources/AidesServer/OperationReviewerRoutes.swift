import AidesCore
import Foundation
import Vapor

func registerOperationReviewerRoutes(_ api: RoutesBuilder, service: AidesService) {
    let routes = api.grouped("local-models", "operation-reviewer")
    routes.get { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.reviewerStatus(device: device))
    }
    routes.post { request in
        let device = try await service.authenticatedDevice(request)
        let change = try decode(OperationReviewerChange.self, request)
        return try await json(service.configureReviewer(change, device: device))
    }
}

extension AidesService {
    func reviewerStatus(device: UUID) async throws -> OperationReviewerStatus {
        let snapshot = await store.snapshot()
        try snapshot.requirePairedDevice(device)
        let selection = snapshot.operationReviewer
        let status = await localModels.reviewer.state(for: selection)
        try await store.snapshot().requirePairedDevice(device)
        let variants = OperationReviewerModel.allCases.compactMap { LocalModelCatalog.artifacts[$0.rawValue]?.variant }
        return OperationReviewerStatus(selection: selection, state: status, variants: variants)
    }

    func configureReviewer(_ change: OperationReviewerChange, device: UUID) async throws -> OperationReviewerStatus {
        try await store.snapshot().requirePairedDevice(device)
        let choice: OperationReviewerSelection?
        switch (change.action, change.model) {
        case (.disable, nil): choice = nil
        case (.enable, let model?):
            guard await localModels.isAvailable(model.rawValue) else {
                throw Abort(.conflict, reason: "Download this model on the server before using it.")
            }
            choice = OperationReviewerSelection(model: model)
        default: throw Abort(.badRequest)
        }
        let revision = try await store.update { state in
            try state.requirePairedDevice(device)
            guard change.expectedID == state.operationReviewer?.id else { throw Abort(.conflict) }
            if let choice {
                guard state.app.models.contains(where: { $0.supportsLocalFiles && $0.model == choice.model.rawValue })
                else { throw Abort(.conflict, reason: "The MLX model is unavailable.") }
            }
            state.operationReviewer = choice
            state.revise()
            return state.app.revision
        }
        await localModels.reviewer.apply(choice, at: revision, library: localModels)
        return try await reviewerStatus(device: device)
    }
}
