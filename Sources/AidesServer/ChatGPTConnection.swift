import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Vapor

actor ChatGPTConnection {
    struct Provider: Sendable {
        var exchange: @Sendable (String, String, String, String) async throws -> ChatGPTPlan.Tokens = ChatGPTPlan.exchangeCode
        var identity: @Sendable (String?, String, String) async throws -> ChatGPTPlan.Identity = ChatGPTPlan.verifyIdentity
        var models: @Sendable (String) async throws -> [ChatGPTPlan.CatalogModel] = ChatGPTPlan.models
        var refresh: @Sendable (String, String) async throws -> ChatGPTPlan.Tokens = ChatGPTPlan.refresh
        var revoke: @Sendable (String, String) async throws -> Void = ChatGPTPlan.revoke
    }

    private struct Profile: Codable, Sendable {
        let id: UUID
        let clientID: String
        let subject: String
        let email: String?
        var tokens: ChatGPTPlan.Tokens?
        var expiresAt: Date
    }

    private struct Attempt {
        let state: String
        let nonce: String
        let verifier: String
        let deviceID: UUID
        let expiresAt: Date
        let previous: Profile?
    }

    private let host: Host
    private let store: StateStore<ServerState>
    private let provider: Provider
    private var attempt: Attempt?
    private var changing = false
    private var failures: [UUID: String] = [:]
    private var refreshTask: Task<Profile, Error>?

    private var redirect: String { "http://127.0.0.1:\(host.port)/auth/callback" }
    private var folder: URL { host.directory.appending(path: "chatgpt", directoryHint: .isDirectory) }
    private var profileURL: URL { folder.appending(path: "profile.json") }

    init(host: Host, store: StateStore<ServerState>, provider: Provider = Provider()) {
        self.host = host
        self.store = store
        self.provider = provider
    }

    func start(deviceID: UUID, replace: Bool?) async throws -> URL {
        guard host.bind == "127.0.0.1" else {
            throw Abort(.conflict, reason: "Set the Aides server to listen at 127.0.0.1 before signing in.")
        }
        guard !changing, refreshTask == nil else { throw busy() }
        let profile = try loadProfile()
        if let replace {
            let exists = await store.snapshot().app.cloudConnections?.contains { $0.method == .chatGPTSubscription } == true
            guard replace == exists else {
                throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
            }
        }
        let pending = Attempt(
            state: Host.token(), nonce: Host.token(), verifier: Host.token(), deviceID: deviceID,
            expiresAt: .now.addingTimeInterval(600), previous: profile
        )
        let address = try ChatGPTPlan.authorizeURL(
            hostID: try hostID(), clientID: profile?.clientID, redirect: redirect, state: pending.state,
            nonce: pending.nonce, verifier: pending.verifier
        )
        failures.removeValue(forKey: deviceID)
        attempt = pending
        return address
    }

    func finish(state: String?, code: String?, issuedClient: String?, denied: Bool) async throws {
        guard let pending = attempt, let state, state == pending.state, pending.expiresAt > .now,
              !changing, refreshTask == nil else {
            throw Abort(.badRequest)
        }
        attempt = nil
        var completed = false
        defer {
            if !completed { failures[pending.deviceID] = "ChatGPT could not connect. Start sign-in again." }
        }
        guard !denied, let code, (1...4_096).contains(code.utf8.count) else { throw Abort(.badRequest) }
        guard let client = pending.previous?.clientID ?? issuedClient, client != "dynamic_agent_client",
              (1...256).contains(client.utf8.count), issuedClient == nil || issuedClient == client else {
            throw Abort(.badRequest)
        }
        changing = true
        defer { changing = false }
        let tokens = try await provider.exchange(code, client, redirect, pending.verifier)
        let identity = try await provider.identity(tokens.idToken, client, pending.nonce)
        let connectedProfile = pending.previous.flatMap { $0.tokens == nil ? nil : $0 }
        guard connectedProfile == nil || connectedProfile?.subject == identity.subject else {
            throw ModelExecutionError.unauthorized
        }
        let catalog = try await provider.models(tokens.accessToken)
        guard !catalog.isEmpty else { throw ModelExecutionError.unavailable }
        let profile = Profile(
            id: connectedProfile?.id ?? UUID(), clientID: client, subject: identity.subject, email: identity.email,
            tokens: tokens, expiresAt: .now.addingTimeInterval(TimeInterval(tokens.expiresIn))
        )
        try await store.snapshot().requirePairedDevice(pending.deviceID)
        try save(profile)
        do {
            _ = try await publish(catalog, profile: profile, deviceID: pending.deviceID, credentialChanged: true)
            completed = true
        } catch {
            if let previous = pending.previous {
                try? save(previous)
            } else {
                try? FileManager.default.removeItem(at: profileURL)
            }
            throw error
        }
    }

    func cancelSignIns(deviceID: UUID) {
        if attempt?.deviceID == deviceID { attempt = nil }
        failures.removeValue(forKey: deviceID)
    }

    func migrationID() -> UUID? {
        guard let profile = try? loadProfile(), profile.tokens != nil else { return nil }
        return profile.id
    }

    func signInFailure(deviceID: UUID) -> String? {
        if attempt?.deviceID == deviceID, let expires = attempt?.expiresAt, expires <= .now {
            return "ChatGPT sign-in expired. Start sign-in again."
        }
        return failures[deviceID]
    }

    func validateConnection(_ id: UUID) async throws {
        let token = try await accessToken(for: id)
        let models = try await provider.models(token)
        guard !models.isEmpty else {
            throw Abort(.unprocessableEntity, reason: "No supported text models are available for this connection.")
        }
    }

    func accessToken(for id: UUID) async throws -> String {
        guard !changing else { throw ModelExecutionError.unavailable }
        return try await validToken(for: id)
    }

    func refreshCatalog(deviceID: UUID, expected: CloudExpectation? = nil) async throws -> AppState {
        let snapshot = await store.snapshot()
        try snapshot.requirePairedDevice(deviceID)
        try expected?.validate(snapshot.app.cloudConnections?.first { $0.method == .chatGPTSubscription })
        guard !changing, let profile = try loadProfile(), profile.tokens != nil else {
            throw Abort(.conflict, reason: "Sign in to ChatGPT before refreshing its models.")
        }
        changing = true
        defer { changing = false }
        let token = try await validToken(for: profile.id)
        let catalog = try await provider.models(token)
        return try await publish(catalog, profile: profile, deviceID: deviceID)
    }

    func disconnect(expectedID: UUID? = nil, deviceID: UUID, expected: CloudExpectation? = nil) async throws -> (state: AppState, revoked: Bool) {
        guard !changing, refreshTask == nil else { throw busy() }
        changing = true
        defer { changing = false }
        let stored = try loadProfile()
        let state = try await store.update { state in
            try state.requirePairedDevice(deviceID)
            try expected?.validate(state.app.cloudConnections?.first { $0.method == .chatGPTSubscription })
            if let expectedID, state.app.cloudConnections?.contains(where: {
                $0.id == expectedID && $0.method == .chatGPTSubscription
            }) != true { throw Abort(.notFound) }
            state.app.models.removeAll { $0.kind == .chatGPT }
            state.app.cloudConnections?.removeAll { $0.method == .chatGPTSubscription }
            state.app.chatGPTAccount = nil
            state.revise()
            return state.chatState
        }
        attempt = nil
        var revoked = true
        if var profile = stored, let tokens = profile.tokens {
            do {
                try await provider.revoke(tokens.refreshToken, profile.clientID)
            } catch {
                revoked = false
            }
            profile.tokens = nil
            profile.expiresAt = .distantPast
            try save(profile)
        }
        return (state, revoked)
    }

    private func validToken(for id: UUID) async throws -> String {
        guard let profile = try loadProfile(), profile.id == id, let tokens = profile.tokens else {
            throw ModelExecutionError.unauthorized
        }
        if profile.expiresAt > .now.addingTimeInterval(90) { return tokens.accessToken }
        if let refreshTask {
            guard let replacement = try await refreshTask.value.tokens else { throw ModelExecutionError.unauthorized }
            return replacement.accessToken
        }
        let task = Task { [self] in
            let replacement = try await provider.refresh(tokens.refreshToken, profile.clientID)
            var refreshed = profile
            refreshed.tokens = replacement
            refreshed.expiresAt = .now.addingTimeInterval(TimeInterval(replacement.expiresIn))
            try save(refreshed)
            return refreshed
        }
        refreshTask = task
        defer { refreshTask = nil }
        guard let replacement = try await task.value.tokens else { throw ModelExecutionError.unauthorized }
        return replacement.accessToken
    }

    private func publish(
        _ catalog: [ChatGPTPlan.CatalogModel], profile: Profile, deviceID: UUID, credentialChanged: Bool = false
    ) async throws -> AppState {
        try await store.update { state in
            try state.requirePairedDevice(deviceID)
            var seen: Set<String> = []
            state.app.models.removeAll { $0.kind == .chatGPT }
            for model in catalog where seen.insert(model.slug).inserted {
                state.app.models.append(ModelProfile(
                    id: Self.modelID(connection: profile.id, slug: model.slug), name: model.displayName,
                    kind: .chatGPT, endpoint: ChatGPTPlan.resource, model: model.slug,
                    hasCredential: true, connectionID: profile.id
                ))
            }
            let account = profile.email ?? "Connected"
            state.app.chatGPTAccount = account
            var connections = state.app.cloudConnections ?? []
            if let index = connections.firstIndex(where: { $0.method == .chatGPTSubscription }) {
                connections[index].account = account
                connections[index].modelCount = seen.count
                if credentialChanged {
                    connections[index].credentialRevision = (connections[index].credentialRevision ?? 0) + 1
                }
            } else {
                connections.append(CloudConnection(
                    id: profile.id, method: .chatGPTSubscription, modelCount: seen.count,
                    account: account, credentialRevision: 1
                ))
            }
            state.app.cloudConnections = connections
            state.revise()
            return state.chatState
        }
    }

    // Preserve selections and queued work even if a model temporarily leaves the account catalog.
    private static func modelID(connection: UUID, slug: String) -> UUID {
        var bytes = Array(SHA256.hash(data: Data((connection.uuidString + "/" + slug).utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x80
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func hostID() throws -> String {
        try prepareFolder()
        let file = folder.appending(path: "host-id")
        if FileManager.default.fileExists(atPath: file.path) { return try String(contentsOf: file, encoding: .utf8) }
        let value = "urn:uuid:" + UUID().uuidString.lowercased()
        try Data(value.utf8).write(to: file, options: .atomic)
        return value
    }

    private func prepareFolder() throws {
        try FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    private func loadProfile() throws -> Profile? {
        guard FileManager.default.fileExists(atPath: profileURL.path) else { return nil }
        return try AppJSON.decoder().decode(Profile.self, from: Data(contentsOf: profileURL))
    }

    private func save(_ profile: Profile) throws {
        try prepareFolder()
        try AppJSON.encoder().encode(profile).write(to: profileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
    }

    private func busy() -> Abort { Abort(.conflict, reason: "ChatGPT sign-in is already updating. Try again shortly.") }
}

func registerChatGPTRoutes(_ app: Application, api: any RoutesBuilder, service: AidesService) {
    api.post("models", "chatgpt", "sign-in") { request in
        let device = try await service.authenticatedDevice(request)
        let input = try decode(ChatGPTSignInIntent.self, request)
        let url = try await service.chatGPT.start(deviceID: device, replace: input.replace)
        return try json(ChatGPTSignIn(url: url))
    }
    api.get("models", "chatgpt", "sign-in") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(ChatGPTSignInStatus(error: service.chatGPT.signInFailure(deviceID: device)))
    }
    api.post("models", "chatgpt", "refresh") { request in
        let device = try await service.authenticatedDevice(request)
        return try await json(service.chatGPT.refreshCatalog(deviceID: device, expected: CloudExpectation(request)))
    }
    api.delete("models", "chatgpt") { request in
        let device = try await service.authenticatedDevice(request)
        let result = try await service.chatGPT.disconnect(deviceID: device, expected: CloudExpectation(request))
        return try json(ChatGPTSignOut(state: result.state, revoked: result.revoked))
    }
    app.get("auth", "callback") { request in
        // Return a static page without exposing code, state, or upstream error text.
        var status = HTTPResponseStatus.ok
        var message = "ChatGPT is connected. You can return to Aides."
        do {
            guard request.headers.first(name: .host) == "127.0.0.1:\(service.host.port)" else { throw Abort(.badRequest) }
            try await service.chatGPT.finish(
                state: request.query[String.self, at: "state"], code: request.query[String.self, at: "code"],
                issuedClient: request.query[String.self, at: "client_id"],
                denied: request.query[String.self, at: "error"] != nil
            )
        } catch {
            status = .badRequest
            message = "ChatGPT could not connect. Return to Aides and start sign-in again."
        }
        let headers: HTTPHeaders = [
            "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer"
        ]
        return Response(status: status, headers: headers, body: .init(string: message))
    }
}

private struct ChatGPTSignIn: Encodable { let url: URL }
private struct ChatGPTSignOut: Encodable { let state: AppState; let revoked: Bool }

private struct ChatGPTSignInStatus: Encodable { let error: String? }

private struct ChatGPTSignInIntent: Decodable { let replace: Bool? }
