import AidesCore
import Foundation
import Vapor

func registerWeeklyReportRevisionRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.on(.POST, "chat", "reports", "revise", body: .collect(maxSize: "4kb")) { request async throws -> Response in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, let token = request.headers.bearerAuthorization?.token else {
            throw Abort(.forbidden)
        }
        guard request.url.query == nil, let body = request.body.data, body.readableBytes <= 4096 else {
            throw Abort(.badRequest)
        }
        let data = Data(body.readableBytesView)
        guard let object = try? ComponentJSONDocument.decode(data, path: "report", maxDepth: 4,
                                                             unsignedIntegersOnly: true),
              let change = try? JSONDecoder().decode(WeeklyReportRevisionRequest.self, from: data),
              (try? ComponentJSON.encoding(change)) == object, change.valid else { throw Abort(.badRequest) }
        do {
            let issued = try await service.reviseWeeklyReport(change, device: device, credentialHash: Host.digest(token))
            _ = try await service.store.snapshot().requireArtifact(issued, deviceID: device)
            guard try await service.authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
            let response = try json(issued)
            response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
            return response
        } catch {
            _ = try await service.authenticatedDevice(request)
            if case ArtifactFileError.conflict = error { throw Abort(.conflict) }
            throw Abort(.notFound, reason: "Report unavailable.")
        }
    }

    api.on(.POST, "chat", "reports", "project", body: .collect(maxSize: "4kb")) { request async throws -> Response in
        let device = try await service.authenticatedDevice(request)
        guard ChatProjection.enabled, ChatProjection.turnEnabled, ChatProjection.projectEditEnabled,
              let token = request.headers.bearerAuthorization?.token else { throw Abort(.forbidden) }
        guard request.url.query == nil, let body = request.body.data, body.readableBytes <= 4096 else {
            throw Abort(.badRequest)
        }
        let data = Data(body.readableBytesView)
        guard let object = try? ComponentJSONDocument.decode(data, path: "report", maxDepth: 4,
                                                             unsignedIntegersOnly: true),
              let save = try? JSONDecoder().decode(WeeklyReportProjectRequest.self, from: data),
              (try? ComponentJSON.encoding(save)) == object, save.valid else { throw Abort(.badRequest) }
        do {
            let results = try await service.saveWeeklyReport(save, device: device, credentialHash: Host.digest(token))
            guard try await service.authenticatedDevice(request) == device else { throw Abort(.unauthorized) }
            let response = try json(results)
            response.headers.replaceOrAdd(name: .cacheControl, value: "no-store")
            return response
        } catch {
            _ = try await service.authenticatedDevice(request)
            if error is ArtifactFileError { throw Abort(.notFound, reason: "Report unavailable.") }
            throw Abort(.conflict, reason: "Check the project folder, permissions and file result.")
        }
    }
}
