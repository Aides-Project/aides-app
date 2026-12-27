import AidesCore
import Foundation

/// Resolve the credential-bearing portion of one installed connector. Never
/// infer a scope from the package, the service label or another installation.
struct ServiceSourceGrant {
    let source: ComponentServiceSource
    private let routes: [String:ServiceRoute]

    init(source: ComponentServiceSource, component: String, definition: CJ,
         catalog: [ServiceRoute] = ServiceHost.adapters.flatMap { $0.routes }) throws {
        let denied = ComponentAdapterError.denied
        guard source.component == component,
              definition["connections"]?.list.filter({ $0["id"] == .string(source.id) })
                .map({ $0["origin"] }) == [.string(source.origin)],
              let operations = definition["operations"]?.arrayValue else { throw denied }
        let plans = Dictionary(grouping:catalog.filter { $0.profile == source.id }, by: \.operation)
        var approved: [String:ServiceRoute] = [:]
        for operation in operations where operation["connection"] == .string(source.id) {
            guard let execution = operation["execution"], execution["adapter"] == .string("host")
            else { throw denied }
            if execution["capability"] == .string("account"), execution["action"] == .string("status") { continue }
            guard let name = operation["id"]?.stringValue, approved[name] == nil,
                  let candidates = plans[name], candidates.count == 1, let route = candidates.first,
                  route.origin == source.origin, route.methods.contains(source.method), !route.scopes.isEmpty,
                  execution["profile"]?["id"] == .string(source.id),
                  execution["action"] == .string(route.action),
                  execution["capability"] == .string(route.action == "refresh" ? "sync" : "service"),
                  let callers = operation["availability"]?.strings, !callers.isEmpty,
                  route.callers.isSuperset(of:callers) else { throw denied }
            if source.id == "homehistory" {
                guard route.action == "read", route.scopes == ["history.read"], route.optionalScopes.isEmpty,
                      route.callers == ["view"] else { throw denied }
            }
            if source.isBot {
                // The Telegram token is part of its request path. Never give
                // a generic HTTP command the ability to construct that URL.
                guard case .specialized = route.endpoint, route.methods == ["token"],
                      route.optionalScopes.isEmpty else { throw denied }
                if name == "status" {
                    // Only the local counter projection is available on a Widget.
                    guard route.action == "read", route.callers == ["widget"], callers == ["widget"],
                          route.scopes == ["bot.receive"], route.uses == [.display],
                          route.requiresResource, route.inputs == ["resource"] else { throw denied }
                } else {
                    guard route.callers == ["view"],
                          route.scopes == ["bot.receive"] || route.scopes == ["bot.receive","bot.send"]
                    else { throw denied }
                }
            } else {
                switch route.endpoint {
                case .bound: guard source.bound else { throw denied }
                case .official(let base):
                    guard !source.bound, base == source.origin || base.hasPrefix(source.origin + "/") else { throw denied }
                default: throw denied
                }
            }
            approved[name] = route
        }
        guard !approved.isEmpty else { throw denied }
        self.source = source
        routes = approved
    }

    var scopes: Set<String> {
        routes.values.reduce(into: Set<String>()) {
            $0.formUnion($1.scopes)
            $0.formUnion($1.optionalScopes)
        }
    }

    func validate(_ account: HostAccount, operation: CJ? = nil) throws {
        guard account.entry == source.id, account.declaration == source.id, account.method == source.method,
              account.origin == source.origin, source.validSubject(account.subject),
              account.scopes.isSubset(of:scopes), source.missingTokenScopes(account.scopes).isEmpty,
              routes.values.contains(where: { $0.scopes.isSubset(of:account.scopes) })
        else { throw ComponentAdapterError.denied }
        if source.bound {
            if source.id == "mastodon" { try account.validateMastodonGrant() }
            _ = try ServiceEndpoint.selfHosted(account)
        } else if account.endpoint != nil || account.privateNetwork { throw ComponentAdapterError.denied }
        guard let operation, operation["execution"]?["capability"] != .string("account") else { return }
        guard let name = operation["id"]?.stringValue, let route = routes[name],
              operation["connection"] == .string(account.declaration),
              operation["execution"]?["profile"]?["id"] == .string(route.profile),
              operation["execution"]?["action"] == .string(route.action),
              route.scopes.isSubset(of:account.scopes)
        else { throw ComponentAdapterError.denied }
    }
}

extension ServerState {
    /// Only the paired management form receives this scope list. It is a
    /// suggestion, never accepted back without repeating route validation.
    func manualServiceScopes(_ query: CJ) -> CJ? {
        manualServiceAccess(query)?.scopes
    }

    /// Report an approval barrier only for a recognized, validated service.
    /// Missing data or a different installation is not proof of a pending review.
    func manualServiceAccess(_ query: CJ) -> (scopes: CJ?, availability: String?)? {
        guard let id = query["installation"]?.uuid, let entry = query["entry"]?.stringValue,
              let source = ComponentServiceSource.source(entry), source.method != "oauth",
              !OAuthProvider.requiresStandard(entry:entry,declaration:entry,origin:source.origin,in:self),
              let package = installed?[id.uuidString], package.installation == id, package.generation != nil,
              let connector = package.manifest.connectors?.first(where: { $0.id == entry }),
              let body = package.definitions?[connector.entry],
              let grant = try? ServiceSourceGrant(source:source,component:package.manifest.id,definition:body)
        else { return nil }
        if entry == "youtubepublic", !YouTubeSearchApproval.permits(package, installation: id) {
            guard let origin = package.github, origin.official, origin.digest == package.digest,
                  origin.version == package.manifest.version,
                  (try? YouTubeSearchApproval.current()) == nil else { return (nil, "untrustedComponent") }
            return (nil, "missingReview")
        }
        return (.array(grant.scopes.sorted().map(CJ.string)), nil)
    }
}

extension HostAccount {
    /// Instance and scope diagnostics belong to the interactive browser flow.
    /// Never reveal them while evaluating an untrusted or restored grant.
    func validateMastodonGrant() throws {
        do { try GroupMastodonOAuth.validate(self) }
        catch is GroupMastodonOAuth.Failure { throw ComponentAdapterError.denied }
    }

    /// Keep ordinary HTTP secrets and alias connectors away from reviewed
    /// native routes, including before the first signed snapshot is received.
    static func reservedService(entry: String, declaration: String, origin: String, endpoint: String? = nil) -> Bool {
        EcosystemOAuthReview.requiresReview(entry.lowercased()) ||
        EcosystemOAuthReview.requiresReview(declaration.lowercased()) ||
        ComponentServiceSource.source(entry.lowercased()) != nil ||
        ComponentServiceSource.source(declaration.lowercased()) != nil ||
        HostCapability.isEcosystemProfile(entry.lowercased()) ||
        HostCapability.isEcosystemProfile(declaration.lowercased()) ||
        ComponentServiceSource.reserves(origin) || ComponentServiceSource.reserves(endpoint)
    }

    /// The Google Calendar and Graph product accounts have their own reviewed
    /// clients on authorities shared with existing integrations. This predicate
    /// alone never authorizes a grant, an installation or a service route.
    static func sharedOAuthOrigin(entry: String, declaration: String, origin: String) -> Bool {
        (entry == declaration && origin == "https://www.googleapis.com" &&
         EcosystemGoogleOAuth.Product.reviewed(entry)?.origin(agent:entry.hasSuffix("agent")) == origin) ||
            EcosystemOAuthReview.acceptsGraph(entry:entry,declaration:declaration,origin:origin)
    }

    func validateService(in package: InstalledComponent, body: CJ, operation: CJ?) throws {
        guard Self.reservedService(entry:entry,declaration:declaration,origin:origin,endpoint:endpoint) else { return }
        guard package.installation == installation, package.generation != nil, entry == declaration,
              !ComponentServiceSource.reserves(endpoint) else { throw ComponentAdapterError.denied }
        if EcosystemOAuthReview.requiresReview(entry) {
            guard method == "oauth", !privateNetwork,
                  let provider = OAuthCoordinator.current.profile(origin:origin,declaration:entry),
                  provider.id == entry, let review = provider.ecosystem, review.endpoint == endpoint,
                  review.permits(id:entry,origin:origin,declaration:declaration,scopes:provider.scopes),
                  review.trusts(provider,package:package,installation:installation)
            else { throw ComponentAdapterError.denied }
            _ = try review.requested(scopes)
            try validateOAuthRoute(operation)
        } else if let source = ComponentServiceSource.source(entry) {
            if entry == "youtubepublic", !YouTubeSearchApproval.permits(package, installation: installation) {
                throw ComponentAdapterError.unavailable
            }
            let grant = try ServiceSourceGrant(source:source,component:package.manifest.id,definition:body)
            try grant.validate(self,operation:operation)
        } else {
            // Other ecosystem services have a separate verified OAuth path.
            // Neither an unsigned native declaration nor a public route is
            // allowed to turn a user-supplied string into an access token.
            guard HostCapability.isEcosystemProfile(entry), method == "oauth",
                  endpoint == nil, !privateNetwork else { throw ComponentAdapterError.denied }
            if !Self.referencesStandard(body) { try validateOAuthRoute(operation) }
        }
    }

    private func validateOAuthRoute(_ operation: CJ?) throws {
        guard let operation, let execution = operation["execution"],
              execution["capability"] != .string("account") else { return }
        let candidates = ServiceHost.adapters.flatMap { $0.routes }.filter {
            $0.profile == entry && operation["id"] == .string($0.operation)
        }
        guard candidates.count == 1, let route = candidates.first, route.origin == origin,
              route.methods.contains("oauth"), !route.scopes.isEmpty, route.scopes.isSubset(of:scopes),
              execution["profile"]?["id"] == .string(entry), execution["action"] == .string(route.action),
              execution["capability"] == .string(route.action == "refresh" ? "sync" : "service")
        else { throw ComponentAdapterError.denied }
    }
}

extension ServiceSourceGrant {
    /// Resource IDs remain opaque to the host. The native adapter further
    /// validates their service-specific grammar and tenant at dispatch.
    static func validateSelection(_ settings: CJ, operation: CJ, entry: String) throws {
        guard let profile = operation["execution"]?["profile"]?["id"]?.stringValue,
              HostCapability.isEcosystemProfile(profile), operation["connection"] != nil else { return }
        guard operation["connection"] == .string(entry), settings["connection"]?.uuid != nil,
              profile == entry || profile == "oauth.v2." + entry,
              settings["apple"] == nil else { throw ComponentAdapterError.denied }
        let resources = settings["resources"]?.strings ?? []
        guard settings["resources"] == nil || settings["resources"] == .array(resources.map(CJ.string)),
              Set(resources).count == resources.count,
              resources.allSatisfy({ (try? HostAccount.validate($0,limit:512)) != nil }) else {
            throw ComponentAdapterError.invalid
        }
        if profile == "polar" || profile == "googlehealth" {
            guard let metric = HealthActivation.metric(operation, connector: entry), resources.contains(metric)
            else { throw ComponentAdapterError.denied }
        } else if profile.hasPrefix("oauth.v2.") {
            guard resources == [entry] else { throw ComponentAdapterError.denied }
        } else if operation["resources"]?.list.isEmpty == false && resources.isEmpty {
            throw ComponentAdapterError.denied
        }
    }
}

extension HostAccount {
    /// Advertise eligible operations only. The actual resource, installation,
    /// scope and account lease must still pass at save and invocation time.
    func catalogProjection(in state: ServerState) -> CJ {
        let row = projection
        guard let package = state.installed?[installation.uuidString],
              let connector = package.manifest.connectors?.first(where: { $0.id == entry }),
              let body = package.definitions?[connector.entry],
              let operations = body["operations"]?.arrayValue, var fields = row.objectValue,
              operations.contains(where: { HostCapability.isEcosystemProfile($0["execution"]?["profile"]?["id"]?.stringValue) })
        else { return row }
        fields["serviceOperations"] = .array([])
        guard let live = state.components.connections[id], live["generation"]?.uuid == generation,
              (try? state.requireActiveConnection(id)) != nil, (try? validateOwner(in:state)) != nil,
              (try? validateAuthorization(in:state)) != nil, !expired else { return .object(fields) }
        let manual = method == "oauth" && EcosystemOAuthReview.requiresReview(entry) ? nil :
            ComponentServiceSource.source(entry).flatMap {
            try? ServiceSourceGrant(source:$0,component:package.manifest.id,definition:body)
        }
        let standard = Self.referencesStandard(body) ? state.oauthIdentity(entry)?.profile : nil
        let permitted = operations.compactMap { operation -> String? in
            guard operation["connection"] == .string(declaration),
                  let name = operation["id"]?.stringValue,
                  operation["availability"]?.strings.contains(where:{ HostContract.permits(operation,$0) }) == true
            else { return nil }
            if let manual {
                guard (try? manual.validate(self,operation:operation)) != nil else { return nil }
            } else if let standard {
                guard standard.permits(scopes,for:operation) else { return nil }
            } else {
                guard (try? validateOAuthRoute(operation)) != nil else { return nil }
            }
            return name
        }
        fields["serviceOperations"] = .array(permitted.sorted().map(CJ.string))
        return .object(fields)
    }
}
