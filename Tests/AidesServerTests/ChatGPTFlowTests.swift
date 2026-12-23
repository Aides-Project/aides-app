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
}
