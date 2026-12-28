import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Vapor

struct CloudKeyRequest: Decodable {
    let apiKey: String
    let replace: Bool?
    var expectedID: UUID? = nil
    var expectedRevision: Int? = nil
}

/// A change to an unrelated preference must not invalidate a credential form.
/// Existing clients do not send the pair, and still get commit-time validation.
struct CloudExpectation: Sendable {
    let id: UUID?
    let revision: Int?

    init(id: UUID? = nil, revision: Int? = nil) throws {
        guard (id == nil && revision == nil) || (id != nil && (revision ?? -1) >= 0) else {
            throw Abort(.badRequest)
        }
        self.id = id
        self.revision = revision
    }

    init(_ request: Request) throws {
        let items = URLComponents(string: request.url.string)?.queryItems ?? []
        let ids = items.filter { $0.name == "expectedID" }
        let revisions = items.filter { $0.name == "expectedRevision" }
        if ids.isEmpty && revisions.isEmpty {
            try self.init()
        } else {
            guard ids.count == 1, revisions.count == 1,
                  let id = ids[0].value.flatMap(UUID.init(uuidString:)),
                  let revision = revisions[0].value.flatMap(Int.init) else { throw Abort(.badRequest) }
            try self.init(id: id, revision: revision)
        }
    }

    func validate(_ connection: CloudConnection?) throws {
        guard let id else { return }
        guard let connection, connection.id == id, (connection.credentialRevision ?? 0) == revision else {
            throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
        }
    }
}

extension AidesService {
    func saveCloudKey(_ input: CloudKeyRequest, method: CloudConnectionMethod, deviceID: UUID) async throws -> AppState {
        guard method != .chatGPTSubscription else {
            throw Abort(.badRequest, reason: "Use ChatGPT sign-in for this connection.")
        }
        let key = input.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...1024).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw Abort(.badRequest, reason: "Enter the provider’s API key.")
        }
        let before = await store.snapshot()
        try before.requirePairedDevice(deviceID)
        let existing = before.app.cloudConnections?.first { $0.method == method }
        try CloudExpectation(id: input.expectedID, revision: input.expectedRevision).validate(existing)
        guard (existing != nil) == (input.replace == true) else {
            throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
        }
        let catalog = try await discover(method, key: key)
        let id = existing?.id ?? UUID()
        let credentialID = UUID()
        do {
            try host.saveAPIKey(key, for: credentialID)
            let (app, retired) = try await store.update { state in
                try state.requirePairedDevice(deviceID)
                var connections = state.app.cloudConnections ?? []
                let index = connections.firstIndex { $0.method == method }
                let current = index.map { connections[$0] }
                guard current?.id == existing?.id, current?.credentialRevision == existing?.credentialRevision else {
                    throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
                }
                let retired = current.map { state.keyFiles(for: $0).all } ?? []
                var updated = current ?? CloudConnection(id: id, method: method)
                state.app.replaceCatalog(catalog, connection: updated)
                updated.modelCount = catalog.count
                updated.credentialRevision = (updated.credentialRevision ?? 0) + 1
                if let index { connections[index] = updated } else { connections.append(updated) }
                state.app.cloudConnections = connections
                if state.cloudCredentialIDs == nil { state.cloudCredentialIDs = [:] }
                state.cloudCredentialIDs?[id] = credentialID
                state.revise()
                return (state.chatState(for: deviceID), retired)
            }
            for old in retired { try? host.deleteAPIKey(for: old) }
            return app
        } catch {
            try? host.deleteAPIKey(for: credentialID)
            throw error
        }
    }

    func enableCloudConnection(_ id: UUID, deviceID: UUID, expected: CloudExpectation? = nil) async throws -> AppState {
        let before = await store.snapshot()
        try before.requirePairedDevice(deviceID)
        guard let connection = before.app.cloudConnections?.first(where: { $0.id == id }) else { throw Abort(.notFound) }
        try expected?.validate(connection)
        let method = connection.method
        let keys = before.keyFiles(for: connection)
        let refreshed: [CloudModel]?
        let subscription = method == .chatGPTSubscription ? try await chatGPT.validateConnection(id) : nil
        if subscription != nil {
            refreshed = nil
        } else if let keyID = keys.shared {
            refreshed = try await discover(method, key: host.apiKey(for: keyID))
        } else {
            // Complete validation of retained per-model credentials without
            // discarding legacy selections or consolidating separate keys.
            let legacy = keys.legacy.filter(\.hasCredential)
            guard !legacy.isEmpty else { throw Abort(.conflict, reason: "Replace the missing key before enabling this connection.") }
            for model in legacy {
                let models = try await discover(method, key: host.apiKey(for: keys.id(for: model)))
                guard models.contains(where: { $0.id == model.model }) else {
                    throw Abort(.conflict, reason: "Replace the key to refresh this connection’s available models.")
                }
            }
            refreshed = nil
        }
        return try await store.update { state in
            try state.requirePairedDevice(deviceID)
            guard let index = state.app.cloudConnections?.firstIndex(where: { $0.id == id }),
                  let current = state.app.cloudConnections?[index],
                  current.credentialRevision == connection.credentialRevision else {
                throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
            }
            if let subscription {
                state.app.models.removeAll { $0.connectionID == id }
                state.app.models += subscription
                state.app.cloudConnections?[index].modelCount = subscription.count
            } else if let refreshed {
                state.app.replaceCatalog(refreshed, connection: current)
                state.app.cloudConnections?[index].modelCount = refreshed.count
            }
            guard state.app.enableCloudConnection(id) else { throw Abort(.notFound) }
            state.revise()
            return state.chatState(for: deviceID)
        }
    }

    func removeCloudConnection(_ id: UUID, deviceID: UUID, expected: CloudExpectation? = nil) async throws -> AppState {
        let before = await store.snapshot()
        try before.requirePairedDevice(deviceID)
        guard let existing = before.app.cloudConnections?.first(where: { $0.id == id }) else { throw Abort(.notFound) }
        try expected?.validate(existing)
        if existing.method == .chatGPTSubscription {
            let version = try CloudExpectation(id: id, revision: existing.credentialRevision ?? 0)
            return try await chatGPT.disconnect(expectedID: id, deviceID: deviceID, expected: version).state
        }
        let (app, retired) = try await store.update { state in
            try state.requirePairedDevice(deviceID)
            guard let connection = state.app.cloudConnections?.first(where: { $0.id == id }) else { throw Abort(.notFound) }
            guard existing.credentialRevision == connection.credentialRevision else { throw Abort(.conflict) }
            let retired = state.keyFiles(for: connection).all
            state.app.cloudConnections?.removeAll { $0.id == id }
            state.app.models.removeAll { $0.connectionID == id }
            state.cloudCredentialIDs?.removeValue(forKey: id)
            state.revise()
            return (state.chatState(for: deviceID), retired)
        }
        for keyID in retired { try? host.deleteAPIKey(for: keyID) }
        return app
    }

    private func discover(_ method: CloudConnectionMethod, key: String) async throws -> [CloudModel] {
        let models: [CloudModel]
        do {
            models = try await cloudCatalog(method, key)
        } catch let error as ModelExecutionError {
            let status: HTTPResponseStatus = switch error {
            case .unauthorized: .unprocessableEntity
            case .rateLimited: .tooManyRequests
            default: .badGateway
            }
            throw Abort(status, reason: error.localizedDescription)
        } catch {
            throw Abort(.badGateway, reason: "The provider could not be reached. Try again.")
        }
        guard !models.isEmpty else { throw Abort(.unprocessableEntity, reason: "No supported text models are available for this connection.") }
        return models
    }
}

extension AppState {
    fileprivate mutating func replaceCatalog(_ catalog: [CloudModel], connection: CloudConnection) {
        let previous = models.filter { $0.connectionID == connection.id }
        models.removeAll { $0.connectionID == connection.id }
        for model in catalog {
            let id = previous.first { $0.model == model.id }?.id ?? Self.cloudModelID(connection.id, slug: model.id)
            models.append(ModelProfile(
                id: id, name: model.name, kind: connection.method.kind, endpoint: connection.method.endpoint,
                model: model.id, hasCredential: true, connectionID: connection.id
            ))
        }
    }

    private static func cloudModelID(_ connection: UUID, slug: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((connection.uuidString + "/" + slug).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}

extension ServerState {
    func keyFiles(for connection: CloudConnection) -> CloudKeyFiles {
        CloudKeyFiles(connection, ids: cloudCredentialIDs, models: app.models)
    }
}

func registerCloudConnectionRoutes(_ api: any RoutesBuilder, service: AidesService) {
    let connection = api.grouped("models", "cloud", ":connection")
    connection.post("key") { request in
        let device = try await service.authenticatedDevice(request)
        guard let raw = request.parameters.get("connection"), let method = CloudConnectionMethod(rawValue: raw) else { throw Abort(.notFound) }
        return try await json(service.saveCloudKey(decode(CloudKeyRequest.self, request), method: method, deviceID: device))
    }
    connection.post("enable") { request in
        let device = try await service.authenticatedDevice(request)
        guard let id = request.parameters.get("connection", as: UUID.self) else { throw Abort(.badRequest) }
        return try await json(service.enableCloudConnection(id, deviceID: device, expected: CloudExpectation(request)))
    }
    connection.delete { request in
        let device = try await service.authenticatedDevice(request)
        guard let id = request.parameters.get("connection", as: UUID.self) else { throw Abort(.badRequest) }
        return try await json(service.removeCloudConnection(id, deviceID: device, expected: CloudExpectation(request)))
    }
}
