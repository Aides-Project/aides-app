import AidesCore
import AppKit
import Foundation

/// A single browser round trip. The initiating Mac never receives the PKCE
/// verifier, the token response, or access to another device's pending flow.
struct ChatGPTBrowserSignIn: Sendable {
    struct Start: Encodable, Sendable {
        let port: Int
        let replace: Bool
        let expectedID: UUID?
        let expectedRevision: Int?

        init(port: Int, replacing: CloudConnection?) {
            self.port = port
            let target = replacing.map(CloudCredentialTarget.init)
            replace = target != nil
            expectedID = target?.id
            expectedRevision = target?.revision
        }
    }

    struct Flow: Decodable, Sendable {
        let id: UUID
        let url: URL
        let expiresAt: Date
    }

    struct Finish: Encodable, Sendable {
        let state: String
        let code: String?
        let clientID: String?
        let issuer: String?
        let denied: Bool
        let callbackTarget: String
    }

    struct Status: Decodable, Sendable {
        enum Phase: String, Decodable, Sendable {
            case pending, exchanging, connected, failed, cancelled, expired
        }
        let status: Phase
    }

    enum Failure: String, LocalizedError {
        case unsupported = "Update the workspace host to sign in to ChatGPT from this Mac."
        case denied = "ChatGPT sign-in was declined."
        case expired = "ChatGPT sign-in expired. Start sign-in again."
        case cancelled = "ChatGPT sign-in was cancelled."
        case changed = "The connection changed. Refresh the list and try again."
        case browser = "Could not open the browser on this Mac."
        case listener = "Could not receive sign-in on this Mac. Close other sign-in windows and try again."
        case offline = "Could not reach the workspace host. Check the connection and reload."
        case failed = "ChatGPT could not connect. Start sign-in again."
        case uncertain = "Could not confirm ChatGPT sign-in. Check the connection list before trying again."
        var errorDescription: String? { rawValue }
    }

    let start: @MainActor @Sendable (Start) async throws -> Flow
    let finish: @MainActor @Sendable (UUID, Finish) async throws -> AppState
    let status: @MainActor @Sendable (UUID) async throws -> Status
    let cancel: @MainActor @Sendable (UUID) async -> Void
    let reload: @MainActor @Sendable () async throws -> AppState

    static func server(_ client: ServerClient) -> Self {
        let route = ["models", "chatgpt", "flows"]
        return Self(
            start: { try await client.post(route, body: $0) },
            finish: { try await client.post(route + [$0.uuidString, "finish"], body: $1) },
            status: { try await client.get(route + [$0.uuidString]) },
            cancel: { id in
                // A workspace switch invalidates the old session lease. Cleanup
                // must only DELETE this flow on that original paired endpoint.
                let cleanup = ServerClient(endpoint: client.endpoint, credential: client.credential)
                let _: Status? = try? await cleanup.delete(route + [id.uuidString])
            },
            reload: { try await client.get(["state"]) }
        )
    }

    @MainActor
    func signIn(replacing connection: CloudConnection?,
                open: @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws -> AppState {
        let listener: OAuthLoopbackReceiver
        do {
            listener = try await OAuthLoopbackReceiver(.chatGPT)
        } catch {
            try Task.checkCancellation()
            throw Failure.listener
        }
        defer { listener.close() }
        try Task.checkCancellation()
        let flow: Flow
        do {
            flow = try await start(Start(port: listener.port, replacing: connection))
        } catch ServerError.response(404, _) {
            throw Failure.unsupported
        } catch ServerError.response(409, _) {
            throw Failure.changed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw error is URLError ? Failure.offline : Failure.failed
        }

        do {
            try Task.checkCancellation()
            guard flow.expiresAt > .now else { throw Failure.expired }
            try Self.validate(flow.url)
            try listener.arm(authorizationURL: flow.url)
            guard open(flow.url) else { throw Failure.browser }
            let reply = try await receive(listener, flow: flow)
            listener.close()
            try Task.checkCancellation()
            guard !reply.denied else { throw Failure.denied }
            guard flow.expiresAt > .now else { throw Failure.expired }
            let form = Finish(state: reply.state, code: reply.code, clientID: reply.issuedClient,
                              issuer: reply.issuer, denied: reply.denied, callbackTarget: reply.rawTarget)
            do {
                return try await finish(flow.id, form)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // The host may have committed before the response was lost.
                // Never resend a code. Query this exact flow, not another
                // device's possibly concurrent subscription revision.
                return try await recover(flow.id)
            }
        } catch {
            listener.close()
            Task { await cancel(flow.id) }
            switch error {
            case is CancellationError: throw CancellationError()
            case let problem as Failure: throw problem
            case OAuthLoopbackReceiver.Failure.timedOut: throw Failure.expired
            case is URLError: throw Failure.offline
            default: throw Failure.failed
            }
        }
    }

    /// The shared receiver enforces the callback, endpoint, state and PKCE.
    /// Keep the model-only audience and grant pinned separately.
    static func validate(_ url: URL) throws {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              items.first(where: { $0.name == "resource" })?.value == "https://api.openai.com/v1",
              items.first(where: { $0.name == "scope" })?.value ==
                "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct",
              items.first(where: { $0.name == "nonce" })?.value?.isEmpty == false,
              items.first(where: { $0.name == "client_id" })?.value?.isEmpty == false,
              items.allSatisfy({ ["client_id", "response_type", "redirect_uri", "scope", "ext_agent_host_id",
                                  "resource", "state", "nonce", "code_challenge_method", "code_challenge",
                                  "agent_name_hint"].contains($0.name) }) else { throw Failure.failed }
    }

    private func receive(_ listener: OAuthLoopbackReceiver, flow: Flow) async throws -> OAuthLoopbackReceiver.Response {
        try await withThrowingTaskGroup(of: OAuthLoopbackReceiver.Response.self) { group in
            group.addTask { try await listener.receive() }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(5))
                    guard flow.expiresAt > .now else { throw Failure.expired }
                    let result: Status
                    do { result = try await status(flow.id) }
                    catch ServerError.response(404, _) { throw Failure.cancelled }
                    switch result.status {
                    case .pending: continue
                    case .expired: throw Failure.expired
                    case .cancelled: throw Failure.cancelled
                    default: throw Failure.failed
                    }
                }
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    @MainActor private func recover(_ id: UUID) async throws -> AppState {
        do {
            for _ in 0..<12 {
                try Task.checkCancellation()
                switch try await status(id).status {
                case .connected: return try await reload()
                case .exchanging: try await Task.sleep(for: .seconds(1))
                case .expired: throw Failure.expired
                case .cancelled: throw Failure.cancelled
                case .failed: throw Failure.failed
                case .pending: throw Failure.uncertain
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure.uncertain
        }
        throw Failure.uncertain
    }
}
