import AidesCore
import Foundation

/// The signed installation and authenticated host must agree. An arbitrary
/// connector pointing at api.github.com must not acquire a device flow.
struct GitHubSignIn {
    static let origin = "https://api.github.com"
    static let verification = URL(string:"https://github.com/login/device")!
    static let permissions = ["pulls.read", "checks.read", "pulls.write"]
    let profile: ComponentJSON

    static func matches(_ item: ComponentJSON, entry: String) -> Bool {
        guard entry == "repository", item["manifest"]?.fieldID == "github",
              let choices = item["connectors"]?[entry]?.items("connections"),
              choices.count == 1, choices[0].fieldID == "account",
              choices[0].text("origin") == origin else { return false }
        return true
    }

    init?(item: ComponentJSON, access: ComponentAccountAccess?) {
        guard Self.matches(item,entry:"repository"), item.isOfficial,
              let access, access.pairedCallbacks, access.availability == "available",
              let profile = access.profiles.first(where:{ $0.fieldID == "githubapp" }),
              access.profiles.filter({ $0.fieldID == "githubapp" || $0.text("origin") == Self.origin }).count == 1,
              profile.text("declaration") == "account",
              profile.text("origin") == Self.origin, profile.flag("deviceFlow"),
              profile.flag("verifiesIdentity"), !profile.flag("standard"),
              profile.text("authorizationURL") == Self.verification.absoluteString,
              profile.text("semanticDigest").wholeMatch(of: /[0-9a-f]{64}/) != nil,
              (profile["appID"]?.intValue ?? 0) > 0,
              profile.text("appOwner").wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9-]{0,38}/) != nil,
              profile.text("appSlug").wholeMatch(of: /[a-z0-9][a-z0-9-]{0,99}/) != nil,
              profile.text("appName").wholeMatch(of: /[A-Za-z0-9][A-Za-z0-9 ._-]{0,99}/) != nil,
              !profile.strings("scopes").isEmpty,
              Set(profile.strings("scopes")).isSubset(of:Self.permissions),
              Set(profile.strings("scopes")).count == profile.items("scopes").count else { return nil }
        self.profile = profile
    }

    var installationURL: URL { URL(string:"https://github.com/apps/" + profile.text("appSlug"))! }

    struct Request {
        let service: GitHubSignIn
        let fields: [String:ComponentJSON]
        fileprivate init(service: GitHubSignIn, fields: [String:ComponentJSON]) {
            self.service = service
            self.fields = fields
        }
    }

    func request(name: String, scopes: Set<String>, identity: ComponentSignInIdentity.Target,
                 recovery: UUID?, installation: String, workspace: ComponentJSON) -> Request? {
        guard UUID(uuidString:installation) != nil, UUID(uuidString:workspace.stringValue ?? "") != nil,
              !name.trimmed.isEmpty, !scopes.isEmpty, scopes.isSubset(of:profile.strings("scopes")),
              recovery == nil ? identity.permits(ComponentSignInIdentity.choices(profile)) : identity == .undecided
        else { return nil }
        var fields: [String:ComponentJSON] = [
            "workspaceID":workspace, "installation":.string(installation), "entry":.string("repository"),
            "declaration":.string("account"), "method":.string("oauth"), "subject":.string("oauth"),
            "origin":.string(Self.origin), "name":.string(name.trimmed), "deviceFlow":.bool(true),
            "scopes":.array(scopes.sorted().map(ComponentJSON.string)), "semanticDigest":.string(profile.text("semanticDigest"))
        ]
        if let identity = identity.id { fields["identity"] = .string(identity.uuidString) }
        if let recovery { fields["reauthorizeConnection"] = .string(recovery.uuidString) }
        return Request(service:self,fields:fields)
    }

    /// No endpoint, method, subject or scope overrides on the legacy HTTP path.
    static func tokenRequest(name: String, token: String, item: ComponentJSON, workspace: ComponentJSON) -> [String:ComponentJSON]? {
        guard matches(item,entry:"repository"), UUID(uuidString:workspace.stringValue ?? "") != nil,
              !name.trimmed.isEmpty, ComponentAccountReview.validHTTPToken(token) else { return nil }
        return ["workspaceID":workspace, "installation":.string(item.fieldID), "entry":.string("repository"),
                "name":.string(name.trimmed), "origin":.string(origin), "secret":.string(token)]
    }

    enum Failure: String, Error {
        case denied, expired, unavailable, disabled, rateLimited, invalid
        var message: String {
            switch self {
            case .denied: L10n.text("Authorization denied.")
            case .expired: L10n.text("The GitHub code expired. Start a new sign-in.")
            case .unavailable: L10n.text("GitHub is unavailable. Check the network and try again.")
            case .disabled: L10n.text("The GitHub App is not enabled for device sign-in.")
            case .rateLimited: L10n.text("GitHub limited requests. Wait and try again.")
            case .invalid: L10n.text("Aides could not verify this GitHub request. Reload and try again.")
            }
        }
    }

    /// Kept only in the originating sheet, never in a catalog, URL or receipt.
    @MainActor struct Challenge: CustomReflectable, CustomStringConvertible {
        nonisolated var customMirror: Mirror { Mirror(self,children:[:]) }
        nonisolated var description: String { "GitHub sign-in (redacted)" }

        private let code: String
        let deadline: ContinuousClock.Instant
        let current: () -> Bool
        var visibleCode: String? { current() && .now < deadline ? code : nil }

        init(reply: ComponentJSON, service: GitHubSignIn, started: ContinuousClock.Instant,
             current: @escaping () -> Bool) throws {
            let keys = ["appID","appName","appSlug","appOwner","deviceFlow","origin","declaration","semanticDigest","authorizationURL"]
            guard keys.allSatisfy({ reply[$0] == service.profile[$0] }),
                  reply["authorization"] == nil, reply["deviceCode"] == nil, reply["device_code"] == nil,
                  reply.text("userCode").wholeMatch(of: /[A-Z0-9]{4}-[A-Z0-9]{4}/) != nil,
                  let seconds = reply["expiresIn"]?.intValue, (1...900).contains(seconds) else { throw Failure.invalid }
            deadline = started + .seconds(seconds)
            guard .now < deadline else { throw Failure.expired }
            self.current = current
            code = reply.text("userCode")
        }
    }

    @discardableResult
    @MainActor static func authorize(_ request: Request, client: ComponentClient, session: ComponentOAuthSession,
                                     revision: Int, present: (Challenge?) -> Void,
                                     interval: Duration = .seconds(2)) async throws -> UUID {
        let epoch = client.epoch
        guard let workspace = request.fields["workspaceID"], workspace == client.catalog?["workspaceID"],
              client.revision == revision, client.installations.contains(where: {
                  $0["id"] == request.fields["installation"] && $0.isOfficial && matches($0,entry:"repository")
              }) else { throw Failure.invalid }
        let current = { session.current() && client.epoch == epoch && client.revision == revision }
        let started = ContinuousClock.now
        try Task.checkCancellation()
        // Even if the initiating view closes during begin, retrieve the flow
        // handle and cancel on the captured host before discarding the reply.
        let reply = try await Task {
            try session.check()
            var fields = request.fields
            fields["revision"] = .number(Double(revision))
            return try await session.begin(fields)
        }.value
        guard let flow = reply["flow"], UUID(uuidString:flow.stringValue ?? "") != nil else {
            throw Failure(rawValue:reply.text("failure")) ?? .invalid
        }
        do {
            try Task.checkCancellation()
            guard current() else { throw CancellationError() }
            if reply["failure"] != nil { throw Failure(rawValue:reply.text("failure")) ?? .invalid }
            let challenge = try Challenge(reply:reply,service:request.service,started:started,current:current)
            present(challenge)
            defer { present(nil) }
            while true {
                try await Task.sleep(until:min(challenge.deadline,.now + interval),clock:.continuous)
                guard current() else { throw CancellationError() }
                guard .now < challenge.deadline else { throw Failure.expired }
                let status: ComponentJSON
                do {
                    status = try await client.request("oauthPoll",["workspaceID":workspace,"flow":flow])
                } catch is CancellationError { throw CancellationError() }
                catch { throw ComponentAccountAccess.Failure.unknownResult }
                try Task.checkCancellation()
                guard current() else { throw CancellationError() }
                guard .now < challenge.deadline else { throw Failure.expired }
                if status.flag("identityMismatch") { throw ComponentSignInIdentity.Mismatch() }
                if status.flag("denied") { throw Failure.denied }
                if status["failure"] != nil { throw Failure(rawValue:status.text("failure")) ?? .invalid }
                if let connection = status["connection"] {
                    guard !status.flag("pending"), let id = UUID(uuidString:connection.stringValue ?? ""),
                          request.fields["reauthorizeConnection"].map({ $0 == connection }) ?? true
                    else { throw Failure.invalid }
                    return id
                }
                guard status.flag("pending") else { throw Failure.invalid }
            }
        } catch {
            await Task { await session.cancel(flow) }.value
            throw error
        }
    }
}
