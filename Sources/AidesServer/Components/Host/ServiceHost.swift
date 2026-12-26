import AidesCore
import Foundation

/// Trusted protocol implementations only. Neither the manifest nor a response
/// can register a provider, allocate credentials or define a request template.
protocol ServiceAdapter: Sendable {
    static var routes: [ServiceRoute] { get }
    static func execute(_ session: ServiceSession) async throws -> CJ
}

struct ServiceRoute: Sendable {
    enum Endpoint: Sendable {
        case official(String), bound
        case publicAPI(StaticString) // Fixed credential-free GETs only.
        case specialized // Separate driver (e.g. IMAP), no HTTP dispatcher.
        case anonymous   // User-selected resources without an account.
    }

    let profile: String
    let operation: String
    let action: String
    let origin: String
    let endpoint: Endpoint
    let methods: Set<String>
    var scopes: Set<String>
    let callers: Set<String>
    let inputs: Set<String>
    var requiresResource = true
    var optionalScopes: Set<String> = []
    var uses: Set<DataPurpose> = []

    func authorize(_ request: HostRequest, transport: ServiceTransport) async throws -> ServiceSession {
        let denied = ComponentAdapterError.denied
        guard request.capability == (action == "refresh" ? "sync" : "service"),
              request.action == action, callers.contains(request.caller),
              HostContract.permits(request.operation, request.caller),
              let fields = request.input.objectValue, inputs.isSuperset(of: fields.keys),
              !requiresResource || request.selector != nil else { throw denied }
        if case .anonymous = endpoint {
            guard origin.isEmpty, scopes.isEmpty, methods.isEmpty, request.operation["connection"] == nil,
                  request.selector != nil, ["read", "refresh"].contains(action) else { throw denied }
            return ServiceSession(request, route: self, transport: transport, account: nil, endpoint: nil)
        }
        if case .publicAPI = endpoint {
            return ServiceSession(request, route: self, transport: transport, account: nil,
                                  endpoint: try publicEndpoint(for: request.operation))
        }
        let account = try await request.account()
        guard account.origin == origin, !account.expired, methods.contains(account.method),
              !scopes.isEmpty, scopes.isSubset(of: account.scopes) else { throw denied }
        if ComponentServiceSource.source(profile) != nil || ComponentServiceSource.source(account.declaration) != nil {
            guard profile == account.declaration, profile == account.entry else { throw denied }
        }
        try ContentUse.authorize(request, account: account)
        let target: ServiceEndpoint?
        switch endpoint {
        case .official(let base):
            guard account.endpoint == nil, !account.privateNetwork,
                  base == origin || base.hasPrefix(origin + "/") else { throw denied }
            target = try ServiceEndpoint(official: base)
        case .bound:
            if ComponentServiceSource.source(profile) != nil {
                target = try ServiceEndpoint.selfHosted(account)
            } else {
                guard let base = account.endpoint else { throw denied }
                target = try ServiceEndpoint(bound: base, privateNetwork: account.privateNetwork)
            }
        case .specialized: target = nil
        case .anonymous, .publicAPI: throw denied
        }
        if let target, target.scheme != "https" { throw denied }
        var authorized = self
        authorized.scopes.formUnion(optionalScopes.intersection(account.scopes))
        return ServiceSession(request, route: authorized, transport: transport, account: account, endpoint: target)
    }
}

enum ServiceHost {
    static let adapters: [any ServiceAdapter.Type] = [
        GoogleDriveAgentService.self,
        NotionService.self, CloudflareService.self, FastmailService.self,
        FastmailComposeService.self, MailAttachmentService.self, OutlookService.self,
        IMAPService.self, MailComposeService.self, GmailAgentService.self,
        GoogleDriveService.self,
        MailStatisticsService.self, OneDriveService.self, WebDAVService.self, RSSService.self
    ] + (GmailOAuth.installed == nil ? [] : [GmailService.self, GmailAttachmentService.self])
      + [VercelService.self] // Its dynamic routes require a reviewed registration.
      + EcosystemAdapters.all
      + GroupAdapters.all

    static func execute(_ request: HostRequest, adapters: [any ServiceAdapter.Type] = adapters,
                        transport: ServiceTransport = .init()) async throws -> CJ {
        try await request.check()
        guard let profile = request.profile, let operation = request.operation["id"]?.stringValue else {
            throw ComponentAdapterError.denied
        }
        if profile.hasPrefix("oauth.") {
            return try await OAuthServiceRead.execute(request, transport: transport)
        }
        let matches = adapters.flatMap { adapter in
            adapter.routes.filter { $0.profile == profile && $0.operation == operation }.map { (adapter, $0) }
        }
        guard matches.count == 1, let (adapter, route) = matches.first else {
            throw ComponentAdapterError.unavailable
        }
        let session = try await route.authorize(request, transport: transport)
        do {
            let result: CJ
            if let index = await WorkspaceMailIndex.target(request) {
                result = try await WorkspaceMailIndex.$current.withValue(index) {
                    try await adapter.execute(session)
                }
            } else {
                result = try await adapter.execute(session)
            }
            try await session.check()
            try session.checkProjection(result)
            return result
        } catch {
            if session.possibleMutation { throw ComponentAdapterError.unknown }
            throw error
        }
    }
}
