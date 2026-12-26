import AidesCore
import Foundation
import Vapor

func registerCanvasRevisionRoutes(_ api: RoutesBuilder, service: AidesService) {
    let group = api.grouped("chat", "canvas")
    group.on(.POST, "origin", body: .collect(maxSize: "4kb")) { request async throws -> Response in
        let peer = try await canvasRevisionPeer(request, service: service)
        guard let bytes = request.body.data,
              let access: ArtifactAccess = try? canvasInput(Data(bytes.readableBytesView)) else {
            throw Abort(.badRequest)
        }
        let state = await service.store.snapshot()
        guard (try? state.editableCanvas(access, chatID: access.chatID, device: peer.device)) != nil else {
            throw Abort(.notFound)
        }
        let response = try json(CanvasRevisionOrigin(parent: state.canvasParent(access, peer: peer)))
        _ = try await service.authenticatedDevice(request)
        return response
    }
    group.on(.POST, "revise", body: .collect(maxSize: "6mb")) { request async throws -> Response in
        let peer = try await canvasRevisionPeer(request, service: service)
        guard let bytes = request.body.data,
              let change = try? canvasRevisionRequest(Data(bytes.readableBytesView)) else {
            throw Abort(.badRequest, reason: "Invalid canvas request.")
        }
        do {
            let result = try await service.reviseCanvas(change, peer: peer)
            let state = await service.store.snapshot()
            _ = try state.requireArtifact(result, deviceID: peer.device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        } catch {
            _ = try await service.authenticatedDevice(request)
            if case ArtifactFileError.conflict = error {
                throw Abort(.conflict, reason: "The canvas changed. Use the latest version or save a copy.")
            }
            if error is CanvasRunnerError || error is CanvasValidationError {
                throw Abort(.unprocessableEntity, reason: "The canvas failed validation or could not run safely.")
            }
            throw Abort(.notFound, reason: "Canvas unavailable.")
        }
    }
}

private func canvasRevisionPeer(_ request: Request, service: AidesService) async throws -> CanvasPeer {
    let device = try await service.authenticatedDevice(request)
    guard ChatProjection.enabled, let token = request.headers.bearerAuthorization?.token
    else { throw Abort(.forbidden) }
    return CanvasPeer(device: device, credentialHash: Host.digest(token))
}

func canvasRevisionRequest(_ data: Data) throws -> CanvasRevisionRequest {
    guard data.count <= 6 << 20 else { throw ArtifactFileError.invalid }
    let object = try ComponentJSONDocument.decode(data, path: "revision", maxDepth: 5)
    let request = try JSONDecoder().decode(CanvasRevisionRequest.self, from: data)
    guard request.parameters.count <= CanvasLimits.controlCount,
          request.imported != nil || data.count <= 64 << 10,
          try ComponentJSON.encoding(request) == object else { throw ArtifactFileError.invalid }
    return request
}
