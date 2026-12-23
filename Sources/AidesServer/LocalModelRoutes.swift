import AidesCore
import AidesExecution
import Vapor

func registerLocalModelRoutes(_ api: RoutesBuilder, service: AidesService) {
    let routes = api.grouped("local-models")
    routes.get("catalog") { request in
        _ = try await service.authenticatedDevice(request)
        let query = request.query[String.self, at: "q"] ?? ""
        let page = request.query[Int.self, at: "page"] ?? 1
        guard query.count <= 128, page > 0 else { throw Abort(.badRequest, reason: "Invalid model catalog search.") }
        return try json(LocalModelCatalog.page(query: query, page: page))
    }
    routes.get { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(localModelInventory(service, deviceID: device))
    }
    routes.post("download") { request in
        let device = try await service.authenticatedDevice(request)
        let body = try decode(LocalModelDownloadRequest.self, request)
        try await service.localModels.startDownload(body.variantID, deviceID: device)
        return try await json(localModelInventory(service, deviceID: device))
    }
    let byID = routes.grouped(":id")
    byID.post("cancel") { request in
        let device = try await service.authenticatedDevice(request)
        guard let id = request.parameters.get("id") else { throw Abort(.notFound) }
        try await service.localModels.cancel(id, deviceID: device)
        return try await json(localModelInventory(service, deviceID: device))
    }
    byID.delete { request in
        let device = try await service.authenticatedDevice(request)
        guard let id = request.parameters.get("id") else { throw Abort(.notFound) }
        try await service.localModels.delete(id, deviceID: device) { modelID in
            try await MLXRuntime.shared.unload(modelID: modelID)
        }
        return try await json(localModelInventory(service, deviceID: device))
    }
}

private func localModelInventory(_ service: AidesService, deviceID: UUID) async throws -> [LocalModelInstallation] {
    var inventory = await service.localModels.inventory()
    for index in inventory.indices where inventory[index].status == .downloaded {
        inventory[index].loaded = await MLXRuntime.shared.hasLoaded(modelID: inventory[index].id)
    }
    try await service.store.snapshot().requirePairedDevice(deviceID)
    return inventory
}
