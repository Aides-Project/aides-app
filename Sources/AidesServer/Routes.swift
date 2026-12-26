import AidesCore
import Foundation
import Vapor

/// Clients discard the whole pairing on 401. A membership check deep in
/// an operation may have failed for its origin, executor or approver instead.
private struct PairingFailureMiddleware: AsyncMiddleware {
    let service: AidesService

    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        do {
            return try await ChatProjection.withRequest(request) { try await next.respond(to: request) }
        } catch let error as Abort where error.status == .unauthorized {
            // Check the actual bearer against the latest state, including
            // revocations committed while this request was in flight.
            _ = try await service.authenticatedDevice(request)
            throw Abort(.conflict, reason: "A participating device was revoked.")
        }
    }
}

func configureRoutes(_ app: Application, service: AidesService) {
    configurePrivateHTTP(app)
    let v1 = app.grouped("api", "v1")
    v1.get("health") { _ in try json(HealthResult()) }
    v1.post("pair") { request in
        let input = try decode(PairingRequest.self, request)
        return try await json(service.pair(code: input.code, name: input.name))
    }

    let api = v1.grouped(PairingFailureMiddleware(service: service))
    if ProcessInfo.processInfo.environment["AIDES_DISABLE_SYNC"] != "1" {
        api.get("sync", "bootstrap") { request in
            let device = try await service.authenticatedDevice(request)
            let result = try await service.bootstrap(deviceID: device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        }
        api.get("sync", "changes") { request in
            let device = try await service.authenticatedDevice(request)
            let cursor = SyncCursor(token: request.query[String.self, at: "after"] ?? "")
            let result = try await service.changes(after: cursor, deviceID: device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        }
        api.get("tasks", ":id", "progress") { request in
            let device = try await service.authenticatedDevice(request)
            let result = try await service.taskProgress(id(request), after: request.query[Int.self, at: "after"] ?? 0,
                                                        deviceID: device)
            _ = try await service.authenticatedDevice(request)
            return try json(result)
        }
    }
    api.get("state") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.state(deviceID: device))
    }
    api.get("events") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.state(after: request.query[Int.self, at: "after"], deviceID: device))
    }
    api.get("reply-preview") { request in
        _ = try await service.authenticatedDevice(request)
        let update = try await service.jobs.notifications.preview(
            after: request.query[UUID.self, at: "after"],
            byteCount: request.query[Int.self, at: "bytes"] ?? 0
        )
        _ = try await service.authenticatedDevice(request)
        return try json(update)
    }
    api.post("pair", "invites") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.createInvite(deviceID: device))
    }
    api.delete("devices", ":id") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.revoke(id(request), deviceID: device))
    }
    registerChatRoutes(api.grouped("chats"), service: service)
    // Older desktop clients still use the original endpoint names.
    registerChatRoutes(api.grouped("threads"), service: service)
    registerChatContentRoutes(api, service: service)
    registerComponentRoutes(api, service: service)
    registerTurnRoutes(api, service: service)
    registerMemoryRoutes(api, service: service)
    registerAreaRoutes(api, service: service)
    registerProjectOperations(api, service: service)
    registerFileLocationRoutes(api, service: service)
    registerServiceApprovals(api, service: service)
    registerAppleBridgeRoutes(api, service: service)
    api.post("device-files") { req in
        let device = try await service.authenticatedDevice(req)
        let response = try await service.deviceCall(decode(DeviceCall.self,req),device:device)
        _ = try await service.authenticatedDevice(req)
        return try json(response)
    }
    api.post("settings") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.updateSettings(decode(SettingsChange.self, request), deviceID: device))
    }
    api.post("models") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.addModel(decode(NewModel.self, request), deviceID: device))
    }
    registerChatGPTRoutes(app, api: api, service: service)
    registerCloudConnectionRoutes(api, service: service)
    registerOperationReviewerRoutes(api, service: service)
    registerLocalModelRoutes(api, service: service)
    api.post("local-models", "profile") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.configureLocalModel(decode(LocalModelProfileChange.self, request), deviceID: device))
    }
    api.post("tasks", ":id", "cancel") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.cancelTask(id(request), deviceID: device))
    }
    api.post("tasks", ":id", "resume") { request in
        let device = try await service.authenticatedDevice(request)
        let raw = request.query[String.self, at: "after"]
        let sequence = raw.flatMap(Int.init)
        guard raw == nil || sequence != nil else { throw Abort(.badRequest) }
        return try await json(service.resumeTask(id(request), after: sequence, deviceID: device))
    }
    api.post("tasks", ":id", "model") { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ChatModelSelection.self, request)
        return try await json(service.rebindTaskModel(id(request), to: input.modelID, deviceID: device))
    }
}

private func registerChatRoutes(_ api: RoutesBuilder, service: AidesService) {
    api.post { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.createChat(decode(NewChat.self, request), deviceID: device))
    }
    api.post(":id", "model") { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ChatModelSelection.self, request)
        return try await json(service.selectChatModel(input.modelID, in: id(request), deviceID: device,
                                                      expecting: input.expectedRoute, previous: input.previousModelID))
    }
    api.on(.POST, ":id", "messages", body: .collect(maxSize: "768kb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(NewMessage.self, request)
        guard input.attachments?.isEmpty != false else {
            throw Abort(.badRequest, reason: "Use the attachment endpoint to send images or files.")
        }
        return try await json(service.message(in: id(request), input: input, deviceID: device))
    }
    api.on(.POST, ":id", "attachment-messages", body: .collect(maxSize: "2mb")) { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(NewMessage.self, request)
        guard input.attachments?.isEmpty == false else {
            throw Abort(.badRequest, reason: "Attach at least one item.")
        }
        return try await json(service.message(in: id(request), input: input, deviceID: device))
    }
    api.post(":id", "archive") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.archive(id: id(request), report: decode(ArchiveChat.self, request).report, deviceID: device))
    }
}

func id(_ request: Request) throws -> UUID {
    guard let value = request.parameters.get("id"), let id = UUID(uuidString: value) else {
        throw Abort(.badRequest, reason: "Invalid identifier.")
    }
    return id
}

func decode<Value: Decodable>(_ type: Value.Type, _ request: Request) throws -> Value {
    guard let body = request.body.data else { throw Abort(.badRequest, reason: "Missing request body.") }
    do {
        return try AppJSON.decoder().decode(type, from: Data(body.readableBytesView))
    } catch {
        throw Abort(.badRequest, reason: "The request does not match the expected data format.")
    }
}

func json(_ value: some Encodable) throws -> Response {
    var headers = HTTPHeaders()
    headers.replaceOrAdd(name: .contentType, value: "application/json; charset=utf-8")
    headers.replaceOrAdd(name: .cacheControl, value: "no-store")
    return Response(status: .ok, headers: headers, body: .init(data: try AppJSON.encoder().encode(value)))
}
