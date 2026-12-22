import AidesCore
import Foundation

enum IMAPError: Error, Equatable { case rejected }

/// The profile selects a trusted protocol, never an address supplied by a
/// script or a server redirect. Every transaction gets a fresh TLS session.
struct IMAPClient: Sendable {
    let session: ServiceSession
    private let endpoint: ServiceEndpoint
    let namespace: String

    init(_ session: ServiceSession) throws {
        let account = try session.principal()
        let route = session.route
        let request = session.request
        guard case .specialized = route.endpoint, account.method == "appPassword",
              route.action == request.action, request.operation["id"] == .string(route.operation),
              route.callers.contains(request.caller), request.selector == nil ||
                (route.operation == "attachmentsave" && route.requiresResource && request.caller == "view" && route.action == "create"),
              request.capability == (route.action == "refresh" ? "sync" : "service"),
              route.profile == account.declaration, account.entry == account.declaration,
              account.origin == route.origin, route.profile == session.request.profile,
              session.request.target == account.owner, !account.expired,
              route.scopes.isSubset(of: account.scopes), !route.scopes.isEmpty
        else { throw ComponentAdapterError.denied }
        endpoint = try Self.endpoint(account)
        self.session = session
        let binding = session.request.binding
        namespace = try TaskBasis.fingerprint([account.workspace, account.installation, account.id, account.generation,
                                               account.owner, binding.area, binding.id, binding.generation])
    }

    static func endpoint(_ account:HostAccount) throws -> ServiceEndpoint {
        guard account.method == "appPassword", account.entry == account.declaration else {
            throw ComponentAdapterError.denied
        }
        if account.subject.contains("@") { _ = try MailCompose.address(account.subject) }
        let domain = account.subject.split(separator: "@").last.map { String($0).lowercased() } ?? ""
        let apple = ["icloud.com","me.com","mac.com"]
        switch account.declaration {
        case "icloud":
            let preset = "imaps://imap.mail.me.com:993"
            guard account.origin == "https://imap.mail.me.com", !account.privateNetwork,
                  !account.subject.contains("@") || apple.contains(domain),
                  account.endpoint == nil || account.endpoint == preset else { throw ComponentAdapterError.denied }
            return try ServiceEndpoint(official: preset)
        case "imap":
            guard account.origin == "https://imap.invalid", let address = account.endpoint
            else { throw ComponentAdapterError.denied }
            let endpoint = try ServiceEndpoint(bound: address, privateNetwork: account.privateNetwork)
            let host = endpoint.host
            let blocked = apple + ["gmail.com","googlemail.com","google.com","googleapis.com","googleusercontent.com"]
            guard endpoint.scheme == "imaps", !blocked.contains(where: {
                host == $0 || host.hasSuffix("." + $0) || domain == $0 || domain.hasSuffix("." + $0)
            }) else { throw ComponentAdapterError.denied }
            return endpoint
        default: throw ComponentAdapterError.denied
        }
    }

    func require(_ scopes: String...) throws {
        guard scopes.contains(where: session.route.scopes.contains) else { throw ComponentAdapterError.denied }
    }

    func connected<Result: Sendable>(_ work: @Sendable @escaping (IMAPWire) async throws -> Result) async throws -> Result {
        let principal = try session.principal()
        let secret = try await session.request.accountSecret(principal, requiring: session.route.scopes)
        try await session.check()
        let result = try await session.transport.mail(endpoint) { stream in
            let wire = IMAPWire(stream, session: session)
            try await wire.authenticate(user: principal.subject, password: secret)
            return try await work(wire)
        }
        try await session.check()
        return result
    }

    func folders() async throws -> [IMAPFolder] {
        try require("mail.list", "mail.organize", "mail.trash", "mail.draft")
        return try await connected { try await $0.folders() }
    }
}
