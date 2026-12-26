import AidesCore
import Foundation

/// Resolve policy from the installed operation, live binding and host-owned
/// routes. A package can narrow callers, never grant a use or provide a pin.
enum DataPurposePolicy {
    #if DEBUG
    // Private, task-scoped fixtures cannot replace a production route.
    @TaskLocal static var fixtureRoutes: [ServiceRoute] = []
    #endif

    private static func routes(for profile: String) -> [ServiceRoute] {
        #if DEBUG
        if profile.hasPrefix("fixture.") {
            return fixtureRoutes.filter { $0.profile == profile }
        }
        #endif
        return EcosystemAdapters.all.flatMap { $0.routes.filter { $0.profile == profile } }
    }

    static func managed(_ execution: CJ) -> Bool {
        guard execution["adapter"] == .string("host"),
              execution["capability"] == .string("service") || execution["capability"] == .string("sync"),
              let profile = execution["profile"]?["id"]?.stringValue else { return false }
        return profile.hasPrefix("oauth.v2.") || ServiceGroupPurpose.ceiling(for: profile) != nil ||
            OAuthServiceProfile.requiresNative(profile) ||
            ComponentServiceSource.source(profile) != nil ||
            !routes(for: profile).isEmpty
    }

    private static func route(for operation: CJ) -> ServiceRoute? {
        guard let execution = operation["execution"],
              let profile = execution["profile"]?["id"]?.stringValue,
              let name = operation["id"]?.stringValue, let action = execution["action"]?.stringValue,
              let callers = operation["availability"]?.strings, !callers.isEmpty else { return nil }
        let routes = Self.routes(for: profile).filter { $0.operation == name }
        guard routes.count == 1, let route = routes.first, route.action == action,
              route.callers.isSuperset(of: callers),
              !route.requiresResource || operation["resources"]?.arrayValue?.isEmpty == false,
              execution["capability"] == .string(action == "refresh" ? "sync" : "service")
        else { return nil }
        return route
    }

    /// Management metadata only. An absent or withdrawn profile keeps its
    /// managed marker but no available uses. No account or secret is required.
    static func catalog(_ definition: CJ, entry: String, package: InstalledComponent, state: ServerState) -> CJ? {
        var result = [String:CJ]()
        for op in definition["operations"]?.list ?? [] {
            if let uses = KnowledgeFavorites.catalog(op, entry: entry, package: package),
               let name = op["id"]?.stringValue {
                result[name] = .array(uses.map(\.rawValue).sorted().map(CJ.string))
                continue
            }
            if LocalDatasetUse.sensitive(package), definition["datasets"]?.list.isEmpty == false,
               let name = op["id"]?.stringValue {
                let uses = LocalDatasetUse.uses(op, in: definition)
                result[name] = .array(uses.map(\.rawValue).sorted().map(CJ.string))
                continue
            }
            guard let execution = op["execution"], managed(execution),
                  let profile = execution["profile"]?["id"]?.stringValue,
                  let name = op["id"]?.stringValue else { continue }
            result[name] = .array([])
            var uses = sensitivity(for: profile)
            let standard = profile.hasPrefix("oauth.v2.")
            if standard || OAuthServiceProfile.requiresNative(profile) {
                guard let identity = state.oauthIdentity(entry), identity.profile.isActive,
                      identity.profile.matches(package), let signed = identity.profile.action(for: op)
                else { continue }
                uses.formIntersection(signed.uses.compactMap(DataPurpose.init(rawValue:)))
            }
            if !standard {
                guard let route = route(for: op) else { continue }
                uses.formIntersection(route.uses)
            }
            result[name] = .array(uses.map(\.rawValue).sorted().map(CJ.string))
        }
        return result.isEmpty ? nil : .object(result)
    }

    /// Never substitute a configurable endpoint for the in-process model.
    /// A reviewed cloud call requires its own credential and authorization;
    /// an optional local reviewer is a second independent recipient.
    static func modelPurposes(_ basis: TaskBasis) throws -> Set<DataPurpose> {
        guard basis.agentVersion == 1 else { throw ComponentAdapterError.denied }
        if basis.target.provider.isLocal {
            guard ContentUse.localGoogleModel(basis) else { throw ComponentAdapterError.denied }
            return [.localModel, .display]
        }
        guard basis.approvedCloud, basis.method != nil, basis.target.connection != nil else {
            throw ComponentAdapterError.denied
        }
        if let reviewer = basis.reviewer {
            guard reviewer.provider.isLocal, reviewer.connection == nil, reviewer.endpoint.isEmpty else {
                throw ComponentAdapterError.denied
            }
            return [.localModel, .cloudModel, .display]
        }
        return [.cloudModel, .display]
    }

    static func sensitivity(for profile: String) -> Set<DataPurpose> {
        if let group = ServiceGroupPurpose.ceiling(for: profile) { return group }
        var ceiling = Set(DataPurpose.allCases)
        // These sources may contain private locations, health data or files.
        // A route declaration alone does not authorize cloud processing.
        let id = profile.hasPrefix("oauth.v2.") ? String(profile.dropFirst("oauth.v2.".count)) : profile
        if ["homeassistant", "homehistory", "immich", "paperless", "usda", "aeroapi", "dropbox"].contains(id) {
            ceiling.remove(.cloudModel)
        }
        return ceiling
    }

    static func grant(for operation: CJ, binding: ComponentBinding, state: ServerState,
                      resource: String? = nil) throws -> DataPurposeGrant? {
        let denied = ComponentAdapterError.denied
        guard let execution = operation["execution"] else { throw denied }
        if KnowledgeFavorites.handles(operation, binding: binding, state: state) {
            guard resource == nil else { throw denied }
            return try KnowledgeFavorites.grant(operation, binding: binding, state: state)
        }
        if LocalDatasetUse.applies(binding, in: state) {
            guard resource == nil else { throw denied }
            return try LocalDatasetUse.grant(operation, binding: binding, state: state)
        }
        guard managed(execution) else { return nil }
        guard let workspace = state.workspaceID, binding.kind == .connector,
              let package = state.installed?[binding.component],
              package.storageKey == binding.component, let generation = package.generation,
              let definition = package.definition(binding),
              definition["operations"]?.list.contains(operation) == true,
              let settings = state.components.settings[binding.id],
              let name = operation["id"]?.stringValue, settings["operations"]?.strings.contains(name) == true,
              let profile = execution["profile"]?["id"]?.stringValue,
              let callers = operation["availability"]?.strings, !callers.isEmpty,
              callers.allSatisfy({ HostContract.permits(operation, $0) }),
              state.connectionEnabled(for: binding.id) else { throw denied }
        let active = try state.activeBinding(binding.id)
        let bindingPin = try TaskBasis.fingerprint(binding)
        guard try TaskBasis.fingerprint(active) == bindingPin else { throw denied }
        let selected = AppleSourceGrant.ordinaryResources(settings)
        let scoped = operation["resources"]?.arrayValue?.isEmpty == false
        if let resource {
            guard scoped, selected.contains(where: { $0.utf8.elementsEqual(resource.utf8) }) else { throw denied }
        } else if scoped && selected.isEmpty { throw denied }
        let roots = resource.map { [$0] } ?? selected
        var pins = ["data-purpose-v1", workspace.uuidString, generation.uuidString, package.digest ?? "",
                    package.manifest.version, bindingPin, try TaskBasis.fingerprint(operation),
                    try state.agentGrant(binding, settings), try TaskBasis.fingerprint(roots.sorted())]
        var expiry = Date.now.addingTimeInterval(86400)
        if let seconds = settings["expires"]?.intValue {
            expiry = min(expiry, Date(timeIntervalSince1970: Double(seconds)))
        }

        let principal: HostAccount?
        if operation["connection"] != nil {
            guard let key = settings["connection"]?.uuid, let row = state.components.connections[key] else { throw denied }
            try state.checkConnection(row, id: key, operation: operation, definition: definition)
            let account = try HostAccount.decode(row)
            guard account.workspace == workspace, account.installation.uuidString == binding.component,
                  account.entry == binding.entry, !account.expired, !ContentUse.isolated(execution, account: row)
            else { throw denied }
            if let seconds = account.expiresAt {
                expiry = min(expiry, Date(timeIntervalSince1970: Double(seconds)))
            }
            principal = account
        } else {
            principal = nil
        }

        let standard = profile.hasPrefix("oauth.v2.")
        var platform = Set(DataPurpose.allCases)
        if standard || OAuthServiceProfile.requiresNative(profile) ||
            (principal?.method == "oauth" && state.oauthIdentity(binding.entry) != nil) {
            guard let principal, principal.method == "oauth", let identity = state.oauthIdentity(binding.entry),
                  identity.profile.isActive, identity.profile.matches(package),
                  identity.profile.permits(principal.scopes, for: operation),
                  let signed = identity.profile.action(for: operation),
                  !standard || selected == [identity.profile.id] else { throw denied }
            let signedUses = Set(signed.uses.compactMap(DataPurpose.init(rawValue:)))
            guard signedUses.count == signed.uses.count else { throw denied }
            platform.formIntersection(signedUses)
            pins += [identity.profile.semanticDigest, String(identity.epoch)]
        }
        if !standard {
            guard let route = route(for: operation) else { throw denied }
            if let principal {
                guard route.methods.contains(principal.method), principal.origin == route.origin,
                      !route.scopes.isEmpty, route.scopes.isSubset(of: principal.scopes) else { throw denied }
            } else {
                guard route.methods.isEmpty, route.scopes.isEmpty else { throw denied }
            }
            platform.formIntersection(route.uses)
        }
        guard !platform.isEmpty else { throw denied }
        let consent = try DataPurposeConsent(settings)
        let sensitivity = Self.sensitivity(for: profile)
        pins += [try TaskBasis.fingerprint(platform.map(\.rawValue).sorted()),
                 try TaskBasis.fingerprint(sensitivity.map(\.rawValue).sorted())]
        var user = consent.user
        // An older client can revoke cloud eligibility without knowing about
        // dataPurposes. Do not wait until dispatch to honor that revocation.
        if !binding.eligible { user.remove(.cloudModel) }
        return DataPurposeGrant(source: try TaskBasis.fingerprint(pins), expiresAt: expiry, platform: platform,
            user: user, resource: consent.ceiling(for: roots),
            selection: Set(DataPurpose.allCases), sensitivity: sensitivity)
    }
}

/// Only an explicit file-copy action may carry storage into a View service
/// request. CSV comparisons authorize their later Save gesture separately.
enum ManualServiceCopy {
    static func permitted(_ grant: DataPurposeGrant) -> Bool {
        grant.expiresAt > .now && grant.allowed.isSuperset(of: [.display, .storage])
    }

    static func pageGrant(_ live: DataPurposeGrant, operation: CJ, binding: ComponentBinding,
                          page: ComponentBinding, component: String?, definition: CJ?,
                          payload: CJ, selector: String?) throws -> DataPurposeGrant {
        let denied = ComponentAdapterError.denied
        guard live.expiresAt > .now, live.allowed.contains(.display),
              let name = operation["id"]?.stringValue else { throw denied }
        let execution = operation["execution"]
        let profile = execution?["profile"]?["id"]?.stringValue
        let expected: (component: String, slot: String)
        switch (profile, name) {
        case ("dropbox", "download"): expected = ("dropbox", "folder")
        case ("immich", "download"): expected = ("photos", "album")
        case ("canva", "export"): expected = ("canva", "service")
        case ("googledocs", "export"), ("googlesheets", "export"), ("googleslides", "export"):
            guard WorkspaceOffice.isExport(operation, binding: binding),
                  let product = GoogleOfficeFile(rawValue: binding.entry) else { throw denied }
            switch product {
            case .docs: expected = ("documents", "service")
            case .sheets: expected = ("spreadsheets", "service")
            case .slides: expected = ("presentations", "service")
            default: throw denied
            }
        default:
            return live.restricted(to: [.display, .index, .vector])
        }

        guard permitted(live), binding.kind == .connector, binding.entry == profile,
              page.kind == .view, page.component == binding.component, page.area == binding.area,
              component == expected.component, selector?.isEmpty == false,
              operation["connection"] == .string(binding.entry),
              operation["resources"] == .array([.string(expected.slot)]),
              operation["availability"] == .array([.string("view")]),
              execution?["adapter"] == .string("host"), execution?["capability"] == .string("service"),
              execution?["action"] == .string("create"), HostContract.permits(operation, "view"),
              payload["operation"] == .string(name), payload["readOnly"] == .bool(false),
              payload["chatGesture"] == nil, payload["selectionSource"] == nil, payload["selectionGrant"] == nil,
              let action = payload["source"]?.stringValue, !action.isEmpty,
              definition?["actions"]?.list.contains(where: {
                  $0["id"] == .string(action) && $0["operation"] == .string(name)
              }) == true else { throw denied }
        return live.restricted(to: [.display, .storage])
    }
}

extension ComponentInvocation {
    /// HostRequest pins this selection on approval, before each write and on
    /// delivery. A page cannot opt itself into automation or either model.
    func purposeGrant(_ operation: CJ, in state: ServerState, selector: String?) throws -> DataPurposeGrant? {
        guard let live = try DataPurposePolicy.grant(for: operation, binding: binding, state: state, resource: selector)
        else { return nil }
        guard HostContract.permits(operation, source.name) else { throw ComponentAdapterError.denied }
        let required: Set<DataPurpose>
        let selection: Set<DataPurpose>
        switch source {
        case .agent(let request):
            guard let basis = request.basis, basis.selectedConnectors?.contains(binding.id) == true,
                  basis.target.provider.isLocal || binding.eligible, Self.needsApproval(operation, payload: payload),
                  basis.operationGrants?[binding.id.uuidString] == (try state.agentGrant(binding, settings))
            else { throw ComponentAdapterError.denied }
            required = try DataPurposePolicy.modelPurposes(basis)
            selection = required
        case .page(let page):
            let package = state.installed?[binding.component]
            return try ManualServiceCopy.pageGrant(live, operation: operation, binding: binding, page: page,
                component: package?.manifest.id, definition: package?.definition(page), payload: payload, selector: selector)
        case .rule:
            required = [.automation, .storage]
            selection = [.display, .automation, .storage, .index, .vector]
        }
        guard required.isSubset(of: live.allowed), live.expiresAt > .now else { throw ComponentAdapterError.denied }
        return live.restricted(to: selection)
    }
}
