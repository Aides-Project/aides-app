import AidesCore
import Foundation
import Synchronization

/// Host-only, one-shot device grant for the registered GitHub App. The caller
/// pins the reviewed client and initiating session. Neither code is Codable.
/// A public client cannot authenticate GitHub's grant revocation endpoint.
/// Disconnect must invalidate the workspace connection and report remote
/// revocation as unsupported. The user can separately revoke the authorization
/// in GitHub Settings → Applications → Authorized GitHub Apps. Suspending an
/// installation changes its resource access, not that user's authorization.
final class GitHubDeviceFlow: Sendable, CustomReflectable {
    static let verificationURL = "https://github.com/login/device"
    private static let deviceURL = "https://github.com/login/device/code"
    private static let tokenURL = "https://github.com/login/oauth/access_token"

    enum Failure: Error, Equatable {
        case denied, expired, unavailable, disabled, rateLimited, invalid
    }

    struct Tokens: Sendable, CustomReflectable, CustomStringConvertible {
        let access: String
        let refresh: String
        let expiresAt: Int
        let refreshExpiresAt: Int

        var description: String { "GitHubDeviceFlow.Tokens(redacted)" }
        var customMirror: Mirror { Mirror(self, children: [:]) }
    }

    private struct Pending {
        let deviceCode: String
        let userCode: String
        var interval: Int
        var next: ContinuousClock.Instant
        var polling = false
    }

    private enum State {
        case waiting(Pending)
        case redeemed
        case closed
    }

    let expiry: ContinuousClock.Instant
    private let clientID: String
    private let transport: ServiceTransport
    private let state: Mutex<State>
    var customMirror: Mirror { Mirror(self, children: [:]) }

    var userCode: String {
        state.withLock {
            guard case .waiting(let pending) = $0, ContinuousClock.now < expiry else { return "" }
            return pending.userCode
        }
    }

    private init(clientID: String, transport: ServiceTransport, expiry: ContinuousClock.Instant, pending: Pending) {
        self.clientID = clientID
        self.transport = transport
        self.expiry = expiry
        self.state = Mutex(.waiting(pending))
    }

    static func begin(clientID: String, transport: ServiceTransport,
                      check: @escaping @Sendable () async throws -> Void) async throws -> GitHubDeviceFlow {
        try Task.checkCancellation()
        try await check()
        let start = ContinuousClock.now
        let body = try await post(deviceURL, clientID: clientID, fields: ["scope":"offline_access"],
                                  transport: transport, beforeWrite: check)
        try await check()
        try Task.checkCancellation()
        // RFC 8628 section 3.2 defaults the optional interval to five seconds.
        let interval = body["interval"] == nil ? 5 : body["interval"]?.intValue
        guard body["verification_uri"] == .string(verificationURL),
              let device = body["device_code"]?.stringValue, device.wholeMatch(of: /[A-Za-z0-9]{40}/) != nil,
              let user = body["user_code"]?.stringValue, user.wholeMatch(of: /[A-Z0-9]{4}-[A-Z0-9]{4}/) != nil,
              let life = body["expires_in"]?.intValue, (1...900).contains(life),
              let interval, (1...life).contains(interval),
              body["access_token"] == nil, body["refresh_token"] == nil
        else { throw Failure.invalid }
        let expiry = start + .seconds(life)
        guard ContinuousClock.now < expiry else { throw Failure.expired }
        let pending = Pending(deviceCode: device, userCode: user, interval: interval, next: .now + .seconds(interval))
        return GitHubDeviceFlow(clientID: clientID, transport: transport, expiry: expiry, pending: pending)
    }

    func close() {
        state.withLock { $0 = .closed }
    }

    func checkActive() throws {
        try Task.checkCancellation()
        try state.withLock {
            guard ContinuousClock.now < expiry else {
                $0 = .closed
                throw Failure.expired
            }
            if case .closed = $0 { throw Failure.denied }
        }
    }

    /// The paired client can ask frequently, but only the host decides when
    /// to contact GitHub. A second request cannot spend an in-flight grant.
    func poll(check: @escaping @Sendable () async throws -> Void) async throws -> Tokens? {
        try checkActive()
        let request: Pending? = try state.withLock { value in
            guard case .waiting(var pending) = value else { throw Failure.denied }
            guard !pending.polling, ContinuousClock.now >= pending.next else { return nil }
            pending.polling = true
            value = .waiting(pending)
            return pending
        }
        guard let request else { return nil }
        let validate: @Sendable () async throws -> Void = {
            try await check()
            try self.checkActive()
        }
        do {
            try await validate()
            let start = Int(Date.now.timeIntervalSince1970)
            let fields = ["grant_type":"urn:ietf:params:oauth:grant-type:device_code", "device_code":request.deviceCode]
            let body = try await Self.post(Self.tokenURL, clientID: clientID, fields: fields,
                                           transport: transport, polling: true, beforeWrite: validate)
            try await validate()
            if let error = body["error"] {
                var interval = request.interval
                if error == .string("slow_down") {
                    guard body["interval"] == nil || (1...900).contains(body["interval"]?.intValue ?? 0)
                    else { throw Failure.invalid }
                    interval = max(interval + 5, body["interval"]?.intValue ?? 0)
                }
                try state.withLock { value in
                    guard case .waiting(var pending) = value else { throw Failure.denied }
                    pending.polling = false
                    pending.interval = interval
                    pending.next = .now + .seconds(interval)
                    value = .waiting(pending)
                }
                return nil
            }
            let tokens = try Self.tokens(body, start: start)
            try state.withLock { value in
                guard case .waiting = value else { throw Failure.denied }
                value = .redeemed
            }
            return tokens
        } catch {
            close()
            throw error
        }
    }

    /// Only device grants qualify for refresh without a shared client secret.
    /// The vault must claim the old token in beforeWrite and atomically replace
    /// the pair after checking the new token's stable /user identity.
    static func refresh(clientID: String, previous: String, transport: ServiceTransport,
                        beforeWrite: @escaping @Sendable () async throws -> Void,
                        check: @escaping @Sendable () async throws -> Void) async throws -> Tokens {
        guard validToken(previous, prefix: "ghr_") else { throw Failure.invalid }
        try Task.checkCancellation()
        try await check()
        let start = Int(Date.now.timeIntervalSince1970)
        let fields = ["grant_type":"refresh_token", "refresh_token":previous]
        let body = try await post(tokenURL, clientID: clientID, fields: fields, transport: transport) {
            try await check()
            try await beforeWrite()
        }
        try await check()
        try Task.checkCancellation()
        let renewed = try tokens(body, start: start)
        guard renewed.refresh != previous else { throw Failure.denied }
        return renewed
    }

    private static func validToken(_ token: String, prefix: String) -> Bool {
        token.hasPrefix(prefix) && (5...32768).contains(token.utf8.count) &&
            token.utf8.allSatisfy { (33...126).contains($0) }
    }

    private static func tokens(_ body: CJ, start: Int) throws -> Tokens {
        // The empty scope is a protocol invariant, never a permission grant.
        guard body["scope"] == .string(""), body["token_type"]?.stringValue?.lowercased() == "bearer",
              let access = body["access_token"]?.stringValue, validToken(access, prefix: "ghu_"),
              let refresh = body["refresh_token"]?.stringValue, validToken(refresh, prefix: "ghr_"),
              let life = body["expires_in"]?.intValue, (1...28_800).contains(life),
              let durable = body["refresh_token_expires_in"]?.intValue,
              durable > life, durable <= 15_897_600,
              start + life > Int(Date.now.timeIntervalSince1970)
        else { throw Failure.invalid }
        return Tokens(access: access, refresh: refresh, expiresAt: start + life, refreshExpiresAt: start + durable)
    }

    private static func post(_ url: String, clientID: String, fields: [String:String],
                             transport: ServiceTransport, polling: Bool = false,
                             beforeWrite: @escaping @Sendable () async throws -> Void) async throws -> CJ {
        guard clientID.wholeMatch(of: /[a-zA-Z0-9.]{1,128}/) != nil else { throw Failure.disabled }
        var form = fields
        form["client_id"] = clientID
        let response: ServiceResponse
        do {
            let endpoint = try ServiceEndpoint(official: url)
            response = try await transport.send(endpoint, url: endpoint.url(), method: "POST",
                headers: ["Accept":"application/json", "Content-Type":"application/x-www-form-urlencoded"],
                body: OAuthProvider.formBody(form), limit: 131_072, timeout: 15, beforeWrite: beforeWrite)
        } catch is ServiceTransportError {
            throw Failure.unavailable
        }
        // Never propagate provider text, parser diagnostics, codes or tokens.
        if response.status == 429 || (response.status == 403 &&
            (response.retryAfter != nil || response.headers["x-ratelimit-remaining"] == "0")) {
            throw Failure.rateLimited
        }
        guard [200, 400, 401, 403].contains(response.status) else { throw Failure.unavailable }
        guard OAuthStandardService.isJSON(response),
              let body = try? ComponentJSONDocument.decode(response.body, path: "github", maxDepth: 8,
                                                           unsignedIntegersOnly: true)
        else { throw Failure.invalid }
        if let error = body["error"] {
            guard body["access_token"] == nil, body["refresh_token"] == nil else { throw Failure.invalid }
            switch error.stringValue {
            case "authorization_pending", "slow_down":
                guard polling, [200, 400].contains(response.status) else { throw Failure.invalid }
                return body
            case "access_denied", "incorrect_device_code", "bad_refresh_token", "invalid_grant":
                throw Failure.denied
            case "expired_token": throw Failure.expired
            case "incorrect_client_credentials", "device_flow_disabled": throw Failure.disabled
            case "temporarily_unavailable", "server_error": throw Failure.unavailable
            default: throw Failure.invalid
            }
        }
        guard response.status == 200 else { throw Failure.denied }
        return body
    }
}
