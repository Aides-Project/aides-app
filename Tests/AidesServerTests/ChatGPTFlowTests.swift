import AidesCore
import AidesExecution
import CryptoKit
import Foundation
import Testing
import Vapor
@testable import AidesServer

@Suite struct ChatGPTFlowTests {
    private actor OAuth {
        var exchanges = 0
        var rotations = 0
        var revoked: [String] = []
        var waiting = false
        var challenge: String?
        var nonce: String?
        var redirect: String?
        var blockRefresh = false

        private func wait() async throws {
            waiting = true
            while waiting { try await Task.sleep(for: .milliseconds(5)) }
        }

        func release() { waiting = false }
        func pauseRefresh() { blockRefresh = true }
        func waitUntilBusy() async throws {
            for _ in 0..<1000 {
                if waiting { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            throw Abort(.requestTimeout)
        }

        private func tokens(_ label: String) throws -> ChatGPTPlan.Tokens {
            let data = try JSONSerialization.data(withJSONObject: [
                "access_token": "access-" + label, "refresh_token": "refresh-" + label, "id_token": label,
                "expires_in": label == "short" ? 1 : 3600, "scope": "test", "token_type": "Bearer"
            ])
            return try JSONDecoder().decode(ChatGPTPlan.Tokens.self, from: data)
        }

        private func exchange(_ code: String, _ client: String, _ redirect: String, _ verifier: String) async throws -> ChatGPTPlan.Tokens {
            exchanges += 1
            #expect(client == "client")
            self.redirect = redirect
            challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
                .replacingOccurrences(of: "=", with: "").replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
            if code == "wait" { try await wait() }
            return try tokens(code)
        }

        private func identity(_ token: String?, _ client: String, _ nonce: String) throws -> ChatGPTPlan.Identity {
            self.nonce = nonce
            let data = try JSONSerialization.data(withJSONObject: [
                "sub": token == "other" ? "other" : "person", "email": "example@example.test",
                "iss": "test", "aud": client, "exp": 4102411234, "nonce": nonce
            ])
            return try JSONDecoder().decode(ChatGPTPlan.Identity.self, from: data)
        }

        private func refresh() async throws -> ChatGPTPlan.Tokens {
            rotations += 1
            if blockRefresh { try await wait() }
            return try tokens("rotated")
        }

        private func revoke(_ token: String) throws {
            revoked.append(token)
            if token == "refresh-offline" { throw URLError(.notConnectedToInternet) }
        }

        nonisolated var provider: ChatGPTConnection.Provider {
            .init(
                exchange: { try await self.exchange($0, $1, $2, $3) },
                identity: { try await self.identity($0, $1, $2) },
                models: { _ in
                    try JSONDecoder().decode([ChatGPTPlan.CatalogModel].self, from: Data(
                        #"[{"slug":"model","display_name":"Model","visibility":"list"}]"#.utf8
                    ))
                },
                refresh: { _, _ in try await self.refresh() },
                revoke: { token, _ in try await self.revoke(token) }
            )
        }
    }

    private func fixture(_ run: (AidesService, OAuth, PairingResult, PairingResult) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = try Host(environment: ["AIDES_DATA_DIR": root.appending(path: "server").path, "AIDES_HOST": "::1"])
        let oauth = OAuth()
        let service = try await AidesService(host: host, chatGPTProvider: oauth.provider)
        let first = try await service.pair(code: host.createInvite(), name: "Laptop")
        let second = try await service.pair(code: host.createInvite(), name: "Desktop")
        try await run(service, oauth, first, second)
    }

    private func query(_ url: URL, _ key: String) throws -> String {
        try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == key }?.value)
    }

    private func response(_ flow: ChatGPTFlow, _ code: String = "success") throws -> ChatGPTResponse {
        .init(state: try query(flow.url, "state"), code: code, clientID: "client", issuer: nil, denied: false)
    }

    @Test func authenticatedRoutesBindTheBrowserToTheInitiatorAndKeepTokensOnTheHost() async throws {
        try await fixture { service, oauth, first, second in
            let app = try await Application.make(.testing)
            do {
                configureRoutes(app, service: service)
                func route(_ path: String, _ method: HTTPMethod, _ token: String, _ input: [String: Any] = [:]) async throws -> Response {
                    let data = try JSONSerialization.data(withJSONObject: input)
                    var headers = HTTPHeaders()
                    headers.bearerAuthorization = .init(token: token)
                    let request = Request(application: app, method: method, url: URI(string: "/api/v1/models/chatgpt/" + path),
                                          headers: headers, collectedBody: ByteBuffer(bytes: data), on: app.eventLoopGroup.next())
                    return try await app.responder.current.respond(to: request).get()
                }
                let start: [String: Any] = ["port": 52341, "replace": false]
                #expect(try await route("flows", .POST, Host.token(), start).status == .unauthorized)
                var unsafe = start
                unsafe["redirect_uri"] = "https://example.invalid/"
                #expect(try await route("flows", .POST, first.token, unsafe).status == .badRequest)
                let reply = try await route("flows", .POST, first.token, start)
                #expect(reply.headers.first(name: .cacheControl) == "no-store")
                let body = try #require(reply.body.data)
                struct Started: Decodable { let id: UUID; let url: URL; let expiresAt: Date }
                let flow = try AppJSON.decoder().decode(Started.self, from: body)
                #expect(flow.expiresAt > .now)
                #expect(!String(decoding: body, as: UTF8.self).contains("verifier"))
                let redirect = try query(flow.url, "redirect_uri")
                #expect(redirect == "http://127.0.0.1:52341/auth/callback")
                let state = try query(flow.url, "state")
                let path = "flows/" + flow.id.uuidString
                let target = "/auth/callback?code=success&client_id=client&state=" + state
                var finish: [String: Any] = ["state": state, "code": "success", "clientID": "client",
                                             "denied": false, "callbackTarget": target]
                #expect(try await route(path, .GET, second.token).status == .notFound)
                #expect(try await route(path, .DELETE, second.token).status == .notFound)
                #expect(try await route(path + "/finish", .POST, second.token, finish).status == .notFound)
                for invalid in [target + "&iss=other", target + "&%63ode=extra", target + "&error=denied",
                                "/else?" + target, target + "&access_token=unwanted", target + "&state=again"] {
                    finish["callbackTarget"] = invalid
                    #expect(try await route(path + "/finish", .POST, first.token, finish).status == .badRequest)
                }
                #expect(await oauth.exchanges == 0)
                finish["callbackTarget"] = target
                let result = try await route(path + "/finish", .POST, first.token, finish)
                #expect(result.status == .ok)
                let payload = try #require(result.body.data)
                let text = String(decoding: payload, as: UTF8.self)
                #expect(!text.contains("refresh-success") && !text.contains("access-success") && !text.contains(state))
                let saved = try AppJSON.decoder().decode(AppState.self, from: payload)
                let connection = try #require(saved.cloudConnections?.first)
                #expect(!connection.isEnabled)
                #expect(try await route(path + "/finish", .POST, first.token, finish).status == .notFound)
                #expect(await oauth.exchanges == 1)
                #expect(try await oauth.challenge == query(flow.url, "code_challenge"))
                #expect(try await oauth.nonce == query(flow.url, "nonce"))
                #expect(await oauth.redirect == redirect)
                let status = try await route(path, .GET, first.token)
                let resultStatus = try AppJSON.decoder().decode([String: String].self, from: #require(status.body.data))
                #expect(resultStatus["status"] == "connected")
                let enabled = try await service.enableCloudConnection(connection.id, deviceID: second.deviceID)
                #expect(enabled.chatModels.count == 1)
                let stale = "?expectedID=" + connection.id.uuidString + "&expectedRevision=0"
                #expect(try await route(stale, .DELETE, second.token).status == .conflict)
                #expect(try await route("?expectedRevision=1", .DELETE, second.token).status == .badRequest)
                #expect(try await route("", .DELETE, second.token).status == .ok)
                #expect(await oauth.revoked == ["refresh-success"])
            } catch {
                try? await app.asyncShutdown()
                throw error
            }
            try await app.asyncShutdown()
        }
    }

    @Test func legacySignInRequiresVerifiedCurrentHostAtStartAndExchange() async throws {
        try await fixture { service, oauth, first, second in
            let chat = service.chatGPT
            let workspace = try #require(await service.store.snapshot().workspaceID)
            func register(_ device: UUID, prove: Bool) async throws {
                var registration = DeviceCall(.register, workspace: workspace)
                registration.profile = .init(device, alias: "Local", enabled: false)
                registration.profile?.verifiedHost = true
                if prove { registration.localProof = try service.host.createDesktopProof(workspace: workspace, device: device) }
                _ = try await service.deviceCall(registration, device: device)
            }
            try await register(first.deviceID, prove: false)
            await #expect(throws: Abort.self) { try await chat.start(deviceID: first.deviceID, replace: false) }
            try await register(first.deviceID, prove: true)
            let url = try await chat.start(deviceID: first.deviceID, replace: false)
            let state = try query(url, "state")
            try await register(second.deviceID, prove: true)
            await #expect(throws: Abort.self) { try await chat.start(deviceID: first.deviceID, replace: false) }
            await #expect(throws: Abort.self) {
                try await chat.finish(state: state, code: "success", issuedClient: "client", denied: false)
            }
            #expect(await oauth.exchanges == 0)
            let flow = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            #expect(try await chat.status(flow.id, deviceID: first.deviceID) == .pending)
        }
    }

    @Test func separateAttemptsAreOwnedSingleUseAndBoundToOneConnectionGeneration() async throws {
        try await fixture { service, oauth, first, second in
            let chat = service.chatGPT
            for port in [0, 443, 65536] {
                await #expect(throws: Abort.self) { try await chat.begin(deviceID: first.deviceID, port: port, replace: false) }
            }
            await #expect(throws: Abort.self) { try await chat.begin(deviceID: UUID(), port: 52001, replace: false) }
            let firstFlow = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            let secondFlow = try await chat.begin(deviceID: second.deviceID, port: 52002, replace: false)
            let abandoned = try await chat.begin(deviceID: first.deviceID, port: 52003, replace: false)
            #expect(try await chat.status(abandoned.id, deviceID: first.deviceID, cancel: true) == .cancelled)
            #expect(try await chat.status(firstFlow.id, deviceID: first.deviceID) == .pending)
            #expect(try await chat.status(secondFlow.id, deviceID: second.deviceID) == .pending)
            let reply = try response(firstFlow)
            await #expect(throws: Abort.self) {
                try await chat.finish(state: reply.state, code: reply.code, issuedClient: reply.clientID, denied: false)
            }
            await #expect(throws: Abort.self) {
                try await chat.finish(secondFlow.id, deviceID: second.deviceID, response: reply)
            }
            let saved = try await chat.finish(firstFlow.id, deviceID: first.deviceID, response: reply)
            let connection = try #require(saved.cloudConnections?.first)
            await #expect(throws: Abort.self) {
                try await chat.finish(secondFlow.id, deviceID: second.deviceID, response: response(secondFlow))
            }
            #expect(await oauth.exchanges == 1)
            let replace = try await chat.begin(deviceID: second.deviceID, port: 52004, replace: true)
            await #expect(throws: ModelExecutionError.unauthorized) {
                try await chat.finish(replace.id, deviceID: second.deviceID, response: response(replace, "other"))
            }
            #expect(try await chat.accessToken(for: connection.id) == "access-success")
            #expect(await oauth.revoked == ["refresh-other"])
            let retry = try await chat.begin(deviceID: second.deviceID, port: 52005, replace: true)
            let updated = try await chat.finish(retry.id, deviceID: second.deviceID, response: response(retry, "offline"))
            #expect(updated.cloudConnections?.first?.id == connection.id)
            #expect(updated.cloudConnections?.first?.credentialRevision == 2)
            let result = try await chat.disconnect(deviceID: first.deviceID)
            #expect(!result.revoked)
            #expect(result.state.cloudConnections?.isEmpty == true)
            await #expect(throws: (any Error).self) { try await chat.accessToken(for: connection.id) }
        }
    }

    @Test func revocationDuringExchangePreventsPublicationAndRevokesTheStagedToken() async throws {
        try await fixture { service, oauth, first, second in
            let chat = service.chatGPT
            let flow = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            let other = try await chat.begin(deviceID: second.deviceID, port: 52002, replace: false)
            let reply = try response(flow, "wait")
            let exchange = Task { try await chat.finish(flow.id, deviceID: first.deviceID, response: reply) }
            try await oauth.waitUntilBusy()
            #expect(try await chat.status(flow.id, deviceID: first.deviceID) == .exchanging)
            await #expect(throws: Abort.self) { try await chat.finish(flow.id, deviceID: first.deviceID, response: reply) }
            try await service.store.update { state in
                state.app.devices.removeAll { $0.id == first.deviceID }
                state.tokenOwners = state.tokenOwners.filter { $0.value != first.deviceID }
            }
            await chat.cancelSignIns(deviceID: first.deviceID)
            await oauth.release()
            await #expect(throws: Abort.self) { try await exchange.value }
            #expect(await oauth.exchanges == 1)
            #expect(await oauth.revoked == ["refresh-wait"])
            #expect(await service.store.snapshot().app.cloudConnections?.isEmpty == true)
            #expect(try await chat.status(other.id, deviceID: second.deviceID) == .pending)
        }
    }

    @Test func anotherWorkspaceCannotInheritThePendingAttempt() async throws {
        try await fixture { service, oauth, first, _ in
            let chat = service.chatGPT
            let flow = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            try await service.store.update { state in state.workspaceID = UUID() }
            #expect(try await chat.status(flow.id, deviceID: first.deviceID) == .cancelled)
            await #expect(throws: Abort.self) {
                try await chat.finish(flow.id, deviceID: first.deviceID, response: response(flow))
            }
            #expect(await oauth.exchanges == 0)
        }
    }

    @Test func expiryAndRestartDiscardUnfinishedAttempts() async throws {
        try await fixture { service, oauth, first, _ in
            let chat = ChatGPTConnection(host: service.host, store: service.store, provider: oauth.provider, lifetime: 0.02)
            let flow = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            await #expect(throws: Abort.self) { try await service.chatGPT.status(flow.id, deviceID: first.deviceID) }
            try await Task.sleep(for: .milliseconds(40))
            #expect(try await chat.status(flow.id, deviceID: first.deviceID) == .expired)
            await #expect(throws: Abort.self) {
                try await chat.finish(flow.id, deviceID: first.deviceID, response: response(flow))
            }
            #expect(await oauth.exchanges == 0)
        }
    }

    @Test(arguments: [false, true]) func coalescedRefreshCannotReviveADisconnectedProfile(disconnect: Bool) async throws {
        try await fixture { service, oauth, first, second in
            let chat = service.chatGPT
            let flow = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            let state = try await chat.finish(flow.id, deviceID: first.deviceID, response: response(flow, "short"))
            let connection = try #require(state.cloudConnections?.first)
            await oauth.pauseRefresh()
            let a = Task { try await chat.accessToken(for: connection.id) }
            let b = Task { try await chat.accessToken(for: connection.id) }
            try await oauth.waitUntilBusy()
            if disconnect {
                _ = try await chat.disconnect(deviceID: second.deviceID)
                await oauth.release()
                await #expect(throws: (any Error).self) { try await a.value }
                await #expect(throws: (any Error).self) { try await b.value }
                #expect(await oauth.revoked.contains("refresh-rotated"))
                let restarted = ChatGPTConnection(host: service.host, store: service.store, provider: oauth.provider)
                await #expect(throws: (any Error).self) { try await restarted.accessToken(for: connection.id) }
            } else {
                await oauth.release()
                #expect(try await a.value == "access-rotated")
                #expect(try await b.value == "access-rotated")
            }
            #expect(await oauth.rotations == 1)
        }
    }

    @Test func interruptionKeepsCommittedRevisionAndDiscardsUncommittedTokens() async throws {
        try await fixture { service, oauth, first, _ in
            let chat = service.chatGPT
            let initial = try await chat.begin(deviceID: first.deviceID, port: 52001, replace: false)
            let saved = try await chat.finish(initial.id, deviceID: first.deviceID, response: response(initial))
            let connection = try #require(saved.cloudConnections?.first)
            let folder = service.host.directory.appending(path: "chatgpt")
            let current = folder.appending(path: "profile.json")
            let staged = folder.appending(path: "pending-profile.json")
            let original = try Data(contentsOf: current)
            var interrupted = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
            interrupted["revision"] = 2
            try JSONSerialization.data(withJSONObject: interrupted).write(to: staged)
            #expect(try await chat.accessToken(for: connection.id) == "access-success")
            #expect(!FileManager.default.fileExists(atPath: staged.path))
            let retry = try await chat.begin(deviceID: first.deviceID, port: 52002, replace: true)
            let newer = try await chat.finish(retry.id, deviceID: first.deviceID, response: response(retry, "newer"))
            #expect(newer.cloudConnections?.first?.credentialRevision == 2)
            try FileManager.default.moveItem(at: current, to: staged)
            try original.write(to: current)
            let restarted = ChatGPTConnection(host: service.host, store: service.store, provider: oauth.provider)
            #expect(try await restarted.accessToken(for: connection.id) == "access-newer")
            #expect(!FileManager.default.fileExists(atPath: staged.path))

            let failed = try await restarted.begin(deviceID: first.deviceID, port: 52003, replace: true)
            try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
            await #expect(throws: (any Error).self) {
                try await restarted.finish(failed.id, deviceID: first.deviceID, response: response(failed, "discard"))
            }
            #expect(await oauth.revoked == ["refresh-discard"])
            try FileManager.default.removeItem(at: staged)
            #expect(try await restarted.accessToken(for: connection.id) == "access-newer")
            #expect(await service.store.snapshot().app.cloudConnections?.first?.credentialRevision == 2)
        }
    }
}
