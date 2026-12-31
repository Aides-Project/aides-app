import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Vapor

private extension ServerState {
    // HTTP authority and forwarding headers cannot establish which paired Mac received the host callback.
    func requireLegacyChatGPTHost(_ deviceID: UUID) throws {
        guard devices?.host == deviceID,
              devices?.profiles.contains(where: { $0.id == deviceID && $0.verifiedHost == true }) == true else {
            throw Abort(.forbidden, reason: "Update Aides on this device to sign in to ChatGPT.")
        }
    }
}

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
        var revision: Int?
    }

    private struct Attempt: Sendable {
        let id = UUID()
        let state = Host.token()
        let nonce = Host.token()
        let verifier = Host.token()
        let deviceID: UUID
        let workspace: UUID
        let expiresAt: Date
        let redirect: String
        let legacy: Bool
        let connection: UUID?
        let revision: Int?
        let clientID: String?
        let subject: String?
        var exchanging = false
        var expiryTask: Task<Void, Never>?

        func check(_ state: ServerState) throws {
            try state.requirePairedDevice(deviceID)
            if legacy { try state.requireLegacyChatGPTHost(deviceID) }
            let current = state.app.cloudConnections?.first { $0.method == .chatGPTSubscription }
            guard workspace == state.workspaceID, connection == current?.id, revision == current?.credentialRevision,
                  expiresAt > .now else {
                throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
            }
        }
    }

    private struct Receipt {
        let device: UUID
        let status: ChatGPTFlowStatus
        let date = Date.now
    }

    private let host: Host
    private let store: StateStore<ServerState>
    private let provider: Provider
    private let lifetime: TimeInterval
    private var attempts: [UUID: Attempt] = [:]
    private var receipts: [UUID: Receipt] = [:]
    private var failures: [UUID: String] = [:]
    private var publishing: UUID?
    private var changing = false
    private var generation = UUID()
    private var refreshTask: Task<Profile, Error>?

    private var folder: URL { host.directory.appending(path: "chatgpt", directoryHint: .isDirectory) }
    private var profileURL: URL { folder.appending(path: "profile.json") }
    private var stagedURL: URL { folder.appending(path: "pending-profile.json") }

    init(host: Host, store: StateStore<ServerState>, provider: Provider = Provider(), lifetime: TimeInterval = 600) {
        self.host = host
        self.store = store
        self.provider = provider
        self.lifetime = lifetime
        // Reconcile only after migration has established the authoritative connection list.
        Task { [weak self] in await self?.recoverProfile() }
    }

    private func recoverProfile() async {
        guard let connections = try? await stableSnapshot().app.cloudConnections else { return }
        _ = try? currentProfile(connections.first { $0.method == .chatGPTSubscription })
    }

    // Original local sign-in is kept separate. Its unauthenticated callback cannot redeem a paired flow.
    func start(deviceID: UUID, replace: Bool?) async throws -> URL {
        try await begin(deviceID: deviceID, port: host.port, replace: replace, legacy: true).url
    }

    func begin(deviceID: UUID, port: Int, replace: Bool?, expected: CloudExpectation? = nil,
               legacy: Bool = false) async throws -> ChatGPTFlow {
        guard (1024...65535).contains(port) else { throw Abort(.badRequest) }
        let snapshot = try await stableSnapshot()
        try snapshot.requirePairedDevice(deviceID)
        if legacy { try snapshot.requireLegacyChatGPTHost(deviceID) }
        guard let workspace = snapshot.workspaceID else { throw Abort(.conflict) }
        let connection = snapshot.app.cloudConnections?.first { $0.method == .chatGPTSubscription }
        try expected?.validate(connection)
        if let replace, replace != (connection != nil) {
            throw Abort(.conflict, reason: "The connection changed. Refresh the list and try again.")
        }
        expire()
        guard attempts.count < 64, attempts.values.filter({ $0.deviceID == deviceID }).count < 8 else {
            throw Abort(.tooManyRequests)
        }
        let profile = try currentProfile(connection)
        guard connection == nil || profile?.tokens != nil else { throw Abort(.conflict) }
        let pending = Attempt(deviceID: deviceID, workspace: workspace, expiresAt: .now.addingTimeInterval(lifetime),
                              redirect: "http://127.0.0.1:\(port)/auth/callback", legacy: legacy,
                              connection: connection?.id, revision: connection?.credentialRevision,
                              clientID: profile?.clientID, subject: profile?.tokens == nil ? nil : profile?.subject)
        let address = try ChatGPTPlan.authorizeURL(
            hostID: try hostID(), clientID: pending.clientID, redirect: pending.redirect, state: pending.state,
            nonce: pending.nonce, verifier: pending.verifier
        )
        if legacy { failures.removeValue(forKey: deviceID) }
        attempts[pending.id] = pending
        attempts[pending.id]?.expiryTask = Task { [weak self, lifetime] in
            do { try await Task.sleep(for: .seconds(lifetime)) } catch { return }
            await self?.expire()
        }
        return ChatGPTFlow(id: pending.id, url: address, expiresAt: pending.expiresAt)
    }

    private func expire() {
        for attempt in attempts.values where attempt.expiresAt <= .now && publishing != attempt.id {
            conclude(attempt, .expired)
        }
        receipts = receipts.filter { $0.value.date > .now.addingTimeInterval(-600) }
    }

    private func conclude(_ attempt: Attempt, _ status: ChatGPTFlowStatus) {
        guard let stored = attempts.removeValue(forKey: attempt.id) else { return }
        stored.expiryTask?.cancel()
        if attempt.legacy {
            failures[attempt.deviceID] = switch status {
            case .connected: nil
            case .expired: "ChatGPT sign-in expired. Start sign-in again."
            default: "ChatGPT could not connect. Start sign-in again."
            }
        } else {
            if receipts.count >= 256, let oldest = receipts.min(by: { $0.value.date < $1.value.date }) {
                receipts.removeValue(forKey: oldest.key)
            }
            receipts[attempt.id] = Receipt(device: attempt.deviceID, status: status)
        }
    }

    func status(_ id: UUID, deviceID: UUID, cancel: Bool = false) async throws -> ChatGPTFlowStatus {
        let snapshot = await store.snapshot()
        try snapshot.requirePairedDevice(deviceID)
        expire()
        if let receipt = receipts[id], receipt.device == deviceID { return receipt.status }
        guard let attempt = attempts[id], !attempt.legacy, attempt.deviceID == deviceID else { throw Abort(.notFound) }
        if publishing != id && (cancel || (try? attempt.check(snapshot)) == nil) {
            conclude(attempt, .cancelled)
            return .cancelled
        }
        return attempt.exchanging ? .exchanging : .pending
    }

    func cancelSignIns(deviceID: UUID) {
        for attempt in attempts.values where attempt.deviceID == deviceID && publishing != attempt.id {
            conclude(attempt, .cancelled)
        }
        failures.removeValue(forKey: deviceID)
        receipts = receipts.filter { $0.value.device != deviceID }
    }

    func finish(state: String?, code: String?, issuedClient: String?, denied: Bool) async throws {
        guard let pending = attempts.values.first(where: { $0.legacy && $0.state == state }) else {
            throw Abort(.badRequest)
        }
        let response = ChatGPTResponse(state: pending.state, code: code, clientID: issuedClient, issuer: nil, denied: denied)
        _ = try await redeem(pending, response: response)
    }

    func finish(_ id: UUID, deviceID: UUID, response: ChatGPTResponse) async throws -> AppState {
        guard let pending = attempts[id], !pending.legacy, pending.deviceID == deviceID else { throw Abort(.notFound) }
        return try await redeem(pending, response: response)
    }

    private func revalidate(_ pending: Attempt) async throws {
        let snapshot = await store.snapshot()
        guard attempts[pending.id]?.exchanging == true else { throw Abort(.conflict) }
        try pending.check(snapshot)
    }

    private func redeem(_ pending: Attempt, response: ChatGPTResponse) async throws -> AppState {
        try response.validate()
        guard pending.state == response.state, attempts[pending.id]?.exchanging == false else { throw Abort(.badRequest) }
        // Claim before the first suspension. A lost response can only be queried, never exchanged twice.
        attempts[pending.id]?.exchanging = true
        defer { conclude(pending, .failed) }
        guard !response.denied, let code = response.code,
              let client = pending.clientID ?? response.clientID,
              response.clientID == nil || response.clientID == client else { throw Abort(.badRequest) }
        try await revalidate(pending)
        let tokens = try await provider.exchange(code, client, pending.redirect, pending.verifier)
        do {
            try await revalidate(pending)
            let identity = try await provider.identity(tokens.idToken, client, pending.nonce)
            guard pending.subject == nil || pending.subject == identity.subject else { throw ModelExecutionError.unauthorized }
            try await revalidate(pending)
            let catalog = try await provider.models(tokens.accessToken)
            guard !catalog.isEmpty else { throw ModelExecutionError.unavailable }
            try await revalidate(pending)
            let profile = Profile(
                id: pending.connection ?? UUID(), clientID: client, subject: identity.subject, email: identity.email,
                tokens: tokens, expiresAt: .now.addingTimeInterval(TimeInterval(tokens.expiresIn)),
                revision: (pending.revision ?? 0) + 1
            )
            return try await commit(catalog, profile: profile, pending: pending)
        } catch {
            conclude(pending, .failed)
            // Avoid revoking a refresh token reused by a provider for the still-live grant.
            if (try? loadProfile()?.tokens?.refreshToken) != tokens.refreshToken {
                try? await provider.revoke(tokens.refreshToken, client)
            }
            throw error
        }
    }

    private func commit(_ catalog: [ChatGPTPlan.CatalogModel], profile: Profile, pending: Attempt) async throws -> AppState {
        guard !changing, refreshTask == nil else { throw busy() }
        changing = true
        publishing = pending.id
        defer { changing = false; publishing = nil }
        do {
            try save(profile, at: stagedURL)
            let result = try await publish(catalog, profile: profile, deviceID: pending.deviceID, pending: pending)
            generation = UUID()
            for stale in attempts.values where stale.id != pending.id && stale.connection == pending.connection &&
                stale.revision == pending.revision {
                conclude(stale, .cancelled)
            }
            // The committed connection ID and revision select the staged profile even after an interrupted rename.
            try? promote()
            conclude(pending, .connected)
            return result
        } catch {
            _ = unlink(stagedURL.path)
            throw error
        }
    }

    func migrationID() -> UUID? {
        guard let profile = try? loadProfile(), profile.tokens != nil else { return nil }
        return profile.id
    }

    func signInFailure(deviceID: UUID) -> String? {
        expire()
        return failures[deviceID]
    }

    func validateConnection(_ id: UUID) async throws -> [ModelProfile] {
        let token = try await accessToken(for: id)
        let models = try await provider.models(token)
        guard !models.isEmpty else {
            throw Abort(.unprocessableEntity, reason: "No supported text models are available for this connection.")
        }
        return Self.profiles(models, connection: id)
    }

    private func stableSnapshot() async throws -> ServerState {
        let before = generation
        let state = await store.snapshot()
        guard before == generation, !changing else { throw busy() }
        return state
    }

    func accessToken(for id: UUID) async throws -> String {
        let snapshot = try await stableSnapshot()
        guard let connection = snapshot.app.cloudConnections?.first(where: { $0.method == .chatGPTSubscription }),
              connection.id == id, let profile = try currentProfile(connection), let tokens = profile.tokens else {
            throw ModelExecutionError.unauthorized
        }
        if profile.expiresAt > .now.addingTimeInterval(90) { return tokens.accessToken }
        let before = generation
        if refreshTask == nil {
            refreshTask = Task { [self] in
                defer { if before == generation { refreshTask = nil } }
                let replacement = try await provider.refresh(tokens.refreshToken, profile.clientID)
                do {
                    let snapshot = try await stableSnapshot()
                    guard before == generation,
                          snapshot.app.cloudConnections?.contains(where: {
                              $0.id == id && $0.method == .chatGPTSubscription &&
                              $0.credentialRevision == connection.credentialRevision
                          }) == true else { throw ModelExecutionError.unauthorized }
                    var refreshed = profile
                    refreshed.tokens = replacement
                    refreshed.expiresAt = .now.addingTimeInterval(TimeInterval(replacement.expiresIn))
                    try save(refreshed)
                    return refreshed
                } catch {
                    try? await provider.revoke(replacement.refreshToken, profile.clientID)
                    throw error
                }
            }
        }
        guard let refreshed = try await refreshTask?.value.tokens, before == generation, !changing else {
            throw ModelExecutionError.unauthorized
        }
        return refreshed.accessToken
    }

    func refreshCatalog(deviceID: UUID, expected: CloudExpectation? = nil) async throws -> AppState {
        let snapshot = try await stableSnapshot()
        try snapshot.requirePairedDevice(deviceID)
        let connection = snapshot.app.cloudConnections?.first { $0.method == .chatGPTSubscription }
        try expected?.validate(connection)
        guard let connection, let profile = try currentProfile(connection), profile.tokens != nil else {
            throw Abort(.conflict, reason: "Sign in to ChatGPT before refreshing its models.")
        }
        let token = try await accessToken(for: profile.id)
        let version = try CloudExpectation(id: connection.id, revision: connection.credentialRevision ?? 0)
        let current = try await stableSnapshot()
        try current.requirePairedDevice(deviceID)
        try version.validate(current.app.cloudConnections?.first { $0.method == .chatGPTSubscription })
        let catalog = try await provider.models(token)
        guard !catalog.isEmpty else { throw ModelExecutionError.unavailable }
        return try await publish(catalog, profile: profile, deviceID: deviceID, expected: version)
    }

    func disconnect(expectedID: UUID? = nil, deviceID: UUID, expected: CloudExpectation? = nil) async throws -> (state: AppState, revoked: Bool) {
        let snapshot = try await stableSnapshot()
        try snapshot.requirePairedDevice(deviceID)
        let connection = snapshot.app.cloudConnections?.first { $0.method == .chatGPTSubscription }
        try expected?.validate(connection)
        if let expectedID, connection?.id != expectedID { throw Abort(.notFound) }
        let stored = try? currentProfile(connection)
        changing = true
        defer { changing = false }
        let state = try await store.update { state in
            try state.requirePairedDevice(deviceID)
            let current = state.app.cloudConnections?.first { $0.method == .chatGPTSubscription }
            guard connection?.id == current?.id, connection?.credentialRevision == current?.credentialRevision else {
                throw Abort(.conflict)
            }
            state.app.models.removeAll { $0.kind == .chatGPT }
            state.app.cloudConnections?.removeAll { $0.method == .chatGPTSubscription }
            state.app.chatGPTAccount = nil
            state.revise()
            return state.chatState(for: deviceID)
        }
        generation = UUID()
        refreshTask = nil
        for attempt in attempts.values { conclude(attempt, .cancelled) }
        // Keep the host registration, remove usable credentials before any external request.
        _ = unlink(stagedURL.path)
        guard var profile = stored, let tokens = profile.tokens else {
            if connection != nil { _ = unlink(profileURL.path) }
            return (state, connection == nil)
        }
        profile.tokens = nil
        profile.expiresAt = .distantPast
        do { try save(profile) } catch { _ = unlink(profileURL.path) }
        do {
            try await provider.revoke(tokens.refreshToken, profile.clientID)
            return (state, true)
        } catch {
            return (state, false)
        }
    }

    private func publish(
        _ catalog: [ChatGPTPlan.CatalogModel], profile: Profile, deviceID: UUID,
        pending: Attempt? = nil, expected: CloudExpectation? = nil
    ) async throws -> AppState {
        try await store.update { state in
            try state.requirePairedDevice(deviceID)
            try pending?.check(state)
            try expected?.validate(state.app.cloudConnections?.first { $0.method == .chatGPTSubscription })
            let models = Self.profiles(catalog, connection: profile.id)
            state.app.models.removeAll { $0.kind == .chatGPT }
            state.app.models += models
            let account = profile.email ?? "Connected"
            state.app.chatGPTAccount = account
            var connections = state.app.cloudConnections ?? []
            if let index = connections.firstIndex(where: { $0.method == .chatGPTSubscription }) {
                connections[index].account = account
                connections[index].modelCount = models.count
                if pending != nil {
                    connections[index].credentialRevision = (connections[index].credentialRevision ?? 0) + 1
                }
            } else {
                connections.append(CloudConnection(
                    id: profile.id, method: .chatGPTSubscription, modelCount: models.count,
                    account: account, credentialRevision: 1
                ))
            }
            state.app.cloudConnections = connections
            state.revise()
            return state.chatState(for: deviceID)
        }
    }

    private static func profiles(_ catalog: [ChatGPTPlan.CatalogModel], connection: UUID) -> [ModelProfile] {
        var indices = [String: Int]()
        var result = [ModelProfile]()
        for row in catalog {
            if let index = indices[row.slug] {
                // Conflicting duplicates cannot grant a larger window.
                let prior = result[index].contextLength
                if prior != row.contextLength {
                    result[index].contextLength = min(32_768, prior ?? 32_768, row.contextLength ?? 32_768)
                }
                continue
            }
            indices[row.slug] = result.count
            result.append(ModelProfile(id: modelID(connection: connection, slug: row.slug), name: row.displayName,
                kind: .chatGPT, endpoint: ChatGPTPlan.resource, model: row.slug,
                hasCredential: true, connectionID: connection, contextLength: row.contextLength))
        }
        return result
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

    private func promote() throws {
        if rename(stagedURL.path, profileURL.path) != 0 {
            throw StorageError("The ChatGPT connection could not be saved.")
        }
    }

    private func currentProfile(_ connection: CloudConnection?) throws -> Profile? {
        if FileManager.default.fileExists(atPath: stagedURL.path) {
            // The database commit is the boundary between a discarded and a published sign-in.
            if let staged = try? AppJSON.decoder().decode(Profile.self, from: Data(contentsOf: stagedURL)),
               connection?.id == staged.id, connection?.credentialRevision == staged.revision {
                try promote()
            } else {
                guard unlink(stagedURL.path) == 0 else { throw StorageError("The ChatGPT connection could not be saved.") }
            }
        }
        guard var profile = try loadProfile() else { return nil }
        if let connection {
            guard profile.id == connection.id, profile.revision == nil || profile.revision == connection.credentialRevision
            else { throw Abort(.conflict) }
        } else if profile.tokens != nil {
            profile.tokens = nil
            profile.expiresAt = .distantPast
            try save(profile)
        }
        return profile
    }

    private func save(_ profile: Profile, at url: URL? = nil) throws {
        let target = url ?? profileURL
        try prepareFolder()
        try AppJSON.encoder().encode(profile).write(to: target, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    private func busy() -> Abort { Abort(.conflict, reason: "ChatGPT sign-in is already updating. Try again shortly.") }
}

func registerChatGPTRoutes(_ app: Application, api: any RoutesBuilder, service: AidesService) {
    registerChatGPTFlows(api, service: service)
    api.post("models", "chatgpt", "sign-in") { request in
        let device = try await service.authenticatedDevice(request)
        try requireLegacyChatGPTClient(request, host: service.host)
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
        var result = BrowserCallbackCopy.Result.connected
        do {
            try requireLegacyChatGPTClient(request, host: service.host)
            let reply = try ChatGPTResponse.parse(request.url.string)
            try await service.chatGPT.finish(state: reply.state, code: reply.code,
                                             issuedClient: reply.clientID, denied: reply.denied)
        } catch {
            status = .badRequest
            result = .retry
        }
        let copy = await BrowserCallbackCopy.installed.value
        let message = copy.text(result, acceptLanguage: request.headers.first(name: "Accept-Language"))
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
