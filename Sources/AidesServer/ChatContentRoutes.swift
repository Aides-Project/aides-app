import AidesCore
import Foundation
import Vapor

/// The dispatcher owns the paired /chat namespace. Canvas and operation
/// handlers register here alongside read-only artifacts and native cards.
func registerChatContentRoutes(_ api: RoutesBuilder, service: AidesService) {
    let chat = api.grouped("chat")
    registerChatCardActionRoutes(api, service: service)
    registerChatCardViewRoutes(api, service: service)
    registerCanvasSessionRoutes(api, service: service)
    registerWeeklyReportRevisionRoutes(api, service: service)
    registerCanvasRevisionRoutes(api, service: service)
    registerProjectEditRoutes(api, service: service)
    chat.on(.POST, "artifacts", body: .collect(maxSize: "2kb")) { request in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled else { throw Abort(.forbidden) }
        guard let body = request.body.data, body.readableBytes <= 2048 else { throw Abort(.badRequest) }
        let data = Data(body.readableBytesView)
        guard let object = try? ComponentJSONDocument.decode(data, path: "artifact", maxDepth: 2,
                                                             unsignedNumberKeys: ["revision"]),
              let access = try? JSONDecoder().decode(ArtifactAccess.self, from: data),
              (try? ComponentJSON.encoding(access)) == object else { throw Abort(.badRequest) }
        guard access.purpose.allowsClientDownload else { throw Abort(.forbidden) }
        let download: ArtifactDownload
        do {
            download = try await service.authorizedArtifact(access, deviceID: device)
        } catch {
            _ = try await service.authenticatedDevice(request)
            // Do not expose whether an out-of-scope locator exists.
            throw Abort(.notFound, reason: "Artifact unavailable.")
        }
        var headers = HTTPHeaders()
        headers.replaceOrAdd(name: .contentType, value: "application/octet-stream")
        headers.replaceOrAdd(name: .cacheControl, value: "no-store")
        headers.replaceOrAdd(name: "X-Content-Type-Options", value: "nosniff")
        headers.replaceOrAdd(name: ArtifactDescriptor.header,
                             value: try JSONEncoder().encode(download.descriptor).base64EncodedString())
        let response = Response(status: .ok, headers: headers, body: .init(data: download.data))
        _ = try await service.authenticatedDevice(request)
        return response
    }
    chat.get(":task", "cards") { request in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, let task = request.parameters.get("task", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        let result = try await service.store.snapshot().temporaryChatCardIDs(task: task, device: device)
        _ = try await service.authenticatedDevice(request)
        return try json(result)
    }
    chat.get(":task", "cards", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, let task = request.parameters.get("task", as: UUID.self) else {
            throw Abort(.badRequest)
        }
        let result = try await service.visibleChatCard(task: task, id: id(request), device: device)
        _ = try await service.authenticatedDevice(request)
        return try json(result)
    }
}
