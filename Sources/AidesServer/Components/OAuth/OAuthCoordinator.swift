import AidesCore
import Foundation

actor OAuthCoordinator {
    #if DEBUG
    @TaskLocal static var current = OAuthCoordinator()
    #else
    static let current = OAuthCoordinator()
    #endif

    /// Pairing changes invalidate the browser attempt, never a published
    /// workspace account. A new pairing normally gets a new UUID as well.
    private struct Session: Sendable {
        let store: StateStore<ServerState>
        let workspace: UUID
        let initiator: UUID
        let owner: UUID
        let credentials: [String:UUID]

        init(_ account: HostAccount, device: UUID, state: ServerState, store: StateStore<ServerState>) {
            self.store = store
            workspace = account.workspace
            initiator = device
            owner = account.owner
            credentials = state.tokenOwners.filter { $0.value == device || $0.value == account.owner }
        }

        func check(_ state: ServerState) throws {
            try Task.checkCancellation()
            try state.requirePairedDevice(initiator)
            guard workspace == state.workspaceID, owner == (try HostAccount.custodian(in:state)),
                  credentials == state.tokenOwners.filter({ $0.value == initiator || $0.value == owner })
            else { throw ComponentAdapterError.denied }
        }

        func matches(_ service: AidesService, _ device: UUID, _ workspaceID: UUID) -> Bool {
            store === service.store && device == initiator && workspaceID == workspace
        }

        func revoked(_ device: UUID, in store: StateStore<ServerState>) -> Bool {
            self.store === store && (initiator == device || owner == device)
        }
    }

    private enum ReturnChannel: Sendable {
        case browser(OAuthCallback)
        case device(GitHubDeviceFlow)

        var onClient: Bool {
            switch self {
            case .browser(let callback): callback.onClient
            case .device: true
            }
        }

        func checkActive() throws {
            switch self {
            case .browser(let callback): try callback.checkActive()
            case .device(let flow): try flow.checkActive()
            }
        }

        func close() {
            switch self {
            case .browser(let callback): callback.close()
            case .device(let flow): flow.close()
            }
        }
    }

    // Only the legacy callback listener runs on this Mac. A stable vault
    // namespace cannot attest that the initiating browser is local.
    private static func permitsServerCallback(_ device: UUID, in state: ServerState) -> Bool {
        state.devices?.host == device &&
        state.devices?.profiles.contains { $0.id == device && $0.verifiedHost == true } == true
    }

    private struct Pending: Sendable {
        let session: Session
        let account: HostAccount
        let fields: CJ
        let generation: UUID
        let profile: OAuthProvider
        let registration: OAuthRegistration
        let login: OAuthIdentityChoice
        let recovery: AccountReauthorization?
        let callback: ReturnChannel
        var exchanging = false

        /// Changes to unrelated accounts, Areas or chats do not supersede
        /// this flow. Revocation or replacement of its chosen identity does.
        func check(_ state: ServerState) throws {
            try session.check(state)
            guard callback.onClient || OAuthCoordinator.permitsServerCallback(session.initiator,in:state)
            else { throw ComponentAdapterError.denied }
            try callback.checkActive()
            try login.check(state)
            try recovery?.check(state)
            guard let installed = state.installed?[account.installation.uuidString],
                  installed.generation == generation else { throw ComponentAdapterError.conflict }
            try profile.requireCurrent(for:account,in:state)
        }
    }

    private struct Receipt {
        let session: Session
        let connection: UUID
        let generation: UUID
        let expiry: ContinuousClock.Instant
    }

    private var pending: [UUID:Pending] = [:]
    private struct Starting {
        let session: Session
        let revision: Int
        let login: OAuthIdentityChoice
        let recovery: AccountReauthorization?
        var callback: OAuthCallback?
    }
    private var starting: [UUID:Starting] = [:]
    private var receipts: [UUID:Receipt] = [:]
    private let providers: [OAuthProvider]
    let transport: ServiceTransport

    init(providers: [OAuthProvider] = OAuthProvider.installed, transport: ServiceTransport = .init()) {
        self.providers = providers
        self.transport = transport
    }

    nonisolated func profile(origin: String, declaration: String) -> OAuthProvider? {
        let matches = providers.filter { $0.origin == origin && $0.declaration == declaration }
        guard matches.count == 1, let value = matches.first,
              providers.filter({ $0.id == value.id }).count == 1 else { return nil }
        return value
    }

    private func discard(_ id: UUID) {
        pending.removeValue(forKey:id)?.callback.close()
    }

    func invalidate(store: StateStore<ServerState>, device: UUID) async {
        for (id,flow) in pending where flow.session.revoked(device,in:store) { discard(id) }
        for (id,attempt) in starting where attempt.session.revoked(device,in:store) {
            starting.removeValue(forKey:id)?.callback?.close()
        }
        receipts = receipts.filter { !$0.value.session.revoked(device,in:store) }
        await GoogleDrivePickerFlows.shared.invalidate(in:store,device:device)
        await DriveAgentConsent.shared.invalidate(in:store,device:device)
    }

    /// Close the listener immediately after a pause. A delayed event from
    /// another task must not cancel a sign-in begun after a later resume.
    func invalidateSuspended(in state: ServerState, store: StateStore<ServerState>) {
        guard let revision = state.contextRevision else { return }
        for (id,flow) in pending where flow.session.store === store &&
            (flow.fields["revision"]?.intValue ?? Int.max) <= revision {
            do {
                try flow.login.check(state)
                try flow.recovery?.check(state)
            } catch { discard(id) }
        }
        for (id,attempt) in starting where attempt.session.store === store && attempt.revision <= revision {
            do {
                try attempt.login.check(state)
                try attempt.recovery?.check(state)
            } catch { starting.removeValue(forKey:id)?.callback?.close() }
        }
    }

    private func presentation(_ provider: OAuthProvider) -> [String:CJ] {
        var row: [String:CJ] = ["id":.string(provider.id),"callbackPath":.string(provider.callbackPath)]
        if provider.isMastodon { GroupMastodonOAuth.present(&row) }
        if provider.id == "trakt" || provider.id == "xero" { row["appLink"] = .bool(true) }
        if provider.id == "xero" { row["clientID"] = provider.registeredClientID.map(CJ.string) }
        if let github = provider.github {
            row["callbackPath"] = nil
            row.merge(github.presentation) { _,v in v }
        }
        row["issuer"] = provider.issuer.map(CJ.string)
        row["authorizationURL"] = .string(provider.authorizationURL)
        row["verifiesIdentity"] = .bool(provider.verifiesIdentity)
        if ["outlook","onedrive","gmail","gmailagent"].contains(provider.id),
           let service = TrustedOAuth.Service(rawValue:provider.id),
           let registration = TrustedOAuth.registration(service), provider.registeredClientID == registration.clientID {
            // The client can explain an unreviewed permission tier before
            // opening a browser. The host still checks each grant separately.
            row["externalScopes"] = .array(registration.scopes.sorted().map(CJ.string))
        }
        if let purpose = GoogleDrivePurpose(rawValue:provider.id) {
            row["drivePurpose"] = .string(purpose.rawValue)
            row["externalScopes"] = .array(GoogleDrivePurpose.providerScopes.map(CJ.string))
            let client = try? (purpose == .view ? GoogleDrivePicker.reviewedClient() : GoogleDrivePicker.reviewedAgentClient())
            row["pickerEnabled"] = .bool(client != nil)
            row["pickerClientID"] = client.map(CJ.string)
        }
        if provider.id == "cloudflare" {
            row["externalScopes"] = .array(CloudflareOAuth.externalScopes(provider.scopes).map(CJ.string))
        }
        if let review = provider.ecosystem {
            if GoogleOfficeFile(rawValue:provider.id) != nil, review.family == .google {
                row["pickerEnabled"] = .bool(provider.registeredClientID != nil)
                row["pickerClientID"] = provider.registeredClientID.map(CJ.string)
            }
            if review.family == .relay {
                row["clientID"] = provider.registeredClientID.map(CJ.string)
                row["endpoint"] = review.endpoint.map(CJ.string)
            }
            row["ecosystem"] = .string(review.family.rawValue)
            row["scopeMap"] = .object(review.scopeMap.mapValues(CJ.string))
            row["requiredScopes"] = .array(review.requiredScopes.sorted().map(CJ.string))
            let external = Set(review.scopeMap.values).union(review.requiredScopes)
            row["externalScopes"] = .array(external.sorted().map(CJ.string))
        }
        if let scopes = provider.standard?.scopes ?? provider.mcp?.scopes {
            // Discovery shows the ceiling. Begin shows only the selected
            // permissions translated through the trusted provider mapping.
            row["externalScopes"] = .array(Set(scopes.values).sorted().map(CJ.string))
            if provider.mcp != nil || provider.standard?.minimumCapability == 2 {
                row["scopeMap"] = .object(scopes.mapValues(CJ.string))
                if let profile = provider.standard {
                    row["minimumCapability"] = .int(profile.minimumCapability)
                    row["native"] = .bool(profile.native)
                    row["scopeSeparator"] = .string(profile.scopeSeparator)
                } else {
                    row["mcp"] = .bool(true)
                    row["resource"] = provider.mcp.map { .string($0.resource) }
                }
            }
        }
        return row
    }

    private func discover(_ p: CJ, state: ServerState) throws -> CJ {
        try p.fields("action workspaceID installation entry","oauthProfiles")
        var availability: String?
        var identitiesFor: (entry: String, origins: [CJ])?
        let fastmailReady = FastmailOAuth.allowsRegistration(transport)
        // A dedicated client and its identity hints are visible only on
        // the corresponding connector of its verified installation.
        var available = providers.filter {
            ComponentOAuthService(rawValue:$0.id) == nil && $0.id != "cloudflare" && $0.github == nil && $0.mcp == nil && $0.ecosystem == nil
                && profile(origin:$0.origin,declaration:$0.declaration) != nil
        }
        if p["installation"] != nil || p["entry"] != nil {
            let id = try p.identifier("installation")
            let entry = try p.field("entry")
            guard let package = state.installed?[id.uuidString],
                  package.manifest.connectors?.contains(where:{ $0.id == entry }) == true
            else { throw ComponentAdapterError.denied }
            if let connector = package.manifest.connectors?.first(where:{ $0.id == entry }),
               let definition = package.definitions?[connector.entry],
               definition["operations"]?.list.contains(where:{
                   $0["execution"]?["adapter"] == .string("host") && $0["connection"] == .string(entry)
               }) == true {
                let origins = definition["connections"]?.list.filter {
                    $0["id"] == .string(entry)
                }.compactMap { $0["origin"] } ?? []
                identitiesFor = (entry,origins)
            }
            availability = state.oauthAvailability(installation:id,entry:entry)
            if let service = ComponentOAuthService(rawValue:entry) {
                if !service.trusts(package,installation:id) {
                    availability = "untrustedComponent"
                } else if identitiesFor?.origins == [.string(service.origin)],
                          let provider = profile(origin:service.origin,declaration:entry), provider.id == entry,
                          service != .fastmail || fastmailReady,
                          service != .gmailagent || GmailAgentReview.available(),
                          service != .vercel || VercelService.installed?.sameAuthorization(as:provider) == true,
                          GoogleDrivePurpose(rawValue:entry).map({ provider.driveReviewValid($0) }) ?? true {
                    available.append(provider)
                    availability = "available"
                } else {
                    availability = "missingReview"
                }
            } else if entry == "mastodon" {
                if identitiesFor?.origins == [.string(GroupMastodonOAuth.origin)],
                   GroupMastodonOAuth.trusts(package,installation:id) {
                    available.append(try GroupMastodonOAuth.profile())
                    availability = "available"
                } else { availability = "untrustedComponent" }
            } else if entry == "cloudflare" {
                if !CloudflareOAuth.trusted(package, installation:id) {
                    availability = "untrustedComponent"
                } else if let provider = profile(origin:CloudflareService.origin, declaration:entry),
                          provider.id == entry, identitiesFor?.origins == [.string(provider.origin)] {
                    available.append(provider)
                    availability = "available"
                } else {
                    availability = "missingReview"
                }
            } else if let origin = identitiesFor?.origins.first?.stringValue,
                      identitiesFor?.origins.count == 1,
                      let provider = profile(origin:origin,declaration:entry), provider.mcp != nil || provider.ecosystem != nil {
                if provider.ecosystem?.current == false {
                    availability = "missingReview"
                } else if provider.mcp?.trusts(package,installation:id) == true ||
                   provider.ecosystem?.trusts(provider,package:package,installation:id) == true {
                    available.append(provider)
                    availability = "available"
                } else {
                    availability = "untrustedComponent"
                }
            } else if let standard = OAuthProvider.standardProfile(installation:id,entry:entry,in:state) {
                available.append(standard)
            } else if EcosystemOAuthReview.requiresReview(entry) || ComponentOAuthService.mcpOrigins[entry] != nil {
                availability = "missingReview"
            }
        }
        // A PAT and an App account intentionally use the same declaration.
        // Never advertise this client on unscoped or other connector pages.
        if let id = p["installation"]?.uuid, p["entry"] == .string(GitHubAppOAuth.entry),
           let package = state.installed?[id.uuidString], package.manifest.id == "github" {
            if !GitHubAppOAuth.trusted(package,installation:id) {
                availability = "untrustedComponent"
            } else if let provider = profile(origin:GitHubAppOAuth.origin,declaration:GitHubAppOAuth.declaration),
                      provider.github != nil {
                available.append(provider)
                availability = "available"
                identitiesFor = (provider.id,[.string(provider.origin)])
            } else {
                availability = "missingReview"
            }
        }
        let rows: [CJ] = available.compactMap { provider in
            var row = presentation(provider)
            if identitiesFor?.entry == provider.id, identitiesFor?.origins == [.string(provider.origin)],
               provider.identityNamespace != nil {
                row["identities"] = .array(OAuthIdentityChoice.options(provider,in:state))
            }
            if let standard = provider.standard {
                guard let epoch = provider.profileEpoch else { return nil }
                row["standard"] = .bool(true)
                row["name"] = .string(standard.name)
                row["nameZh"] = standard.nameZh.map(CJ.string)
                row["profileEpoch"] = .int(epoch)
                row["semanticDigest"] = .string(standard.semanticDigest)
            }
            row["origin"] = .string(provider.origin)
            row["declaration"] = .string(provider.declaration)
            row["scopes"] = .array(provider.offeredScopes.sorted().map(CJ.string))
            return .object(row)
        }
        var response: [String:CJ] = [
            "profiles":.array(rows),"clientCallback":.bool(true),
            "reservedIDs":.array(state.oauthReservedIDs.sorted().map(CJ.string)),
            "reservedOrigins":.array(state.oauthReservedOrigins.sorted().map(CJ.string)),
            "profileStatus":.string(state.oauthProfileStatus),"refreshStatus":.string(state.oauthRefreshStatus)
        ]
        let manual = state.manualServiceAccess(p)
        response["availability"] = (availability ?? manual?.availability).map(CJ.string)
        response["manualScopes"] = manual?.scopes
        return .object(response)
    }

    func manage(_ p: CJ, gateway: OperationGateway, device: UUID, service: AidesService) async throws -> CJ {
        let state = await service.store.snapshot()
        let principal = try gateway.policy.page(device,in:state)
        guard p["workspaceID"]?.uuid == principal.workspace else { throw ComponentAdapterError.denied }
        switch p["action"] {
        case .string("oauthProfiles"):
            return try discover(p,state:state)
        case .string("oauthBegin"):
            return try await begin(p,gateway:gateway,device:device,service:service,state:state)
        case .string("oauthPoll"), .string("oauthCancel"):
            let cancel = p["action"] == .string("oauthCancel")
            try p.fields(cancel ? "action workspaceID flow" : "action workspaceID flow response","oauthPoll")
            let id = try p.identifier("flow")
            if let done = receipts[id], done.session.matches(service,device,principal.workspace),
               !cancel, p["response"] == nil, ContinuousClock.now < done.expiry,
               state.components.connections[done.connection]?["generation"]?.uuid == done.generation,
               state.accountState(done.connection) == .active {
                try done.session.check(state)
                return .object(["connection":.id(done.connection)])
            }
            guard let flow = pending[id], flow.session.matches(service,device,principal.workspace)
            else { throw ComponentAdapterError.denied }
            if cancel { discard(id); return .object([:]) }
            do { try flow.check(state) }
            catch is CancellationError {
                // The client cancels its status poll when its listener wins.
                // This must not cancel the callback about to be submitted.
                throw CancellationError()
            } catch { discard(id); throw error }
            let waiting: CJ = .object(["pending":.bool(true)])
            if flow.exchanging {
                guard p["response"] == nil else { throw ComponentAdapterError.denied }
                return waiting
            }
            let callback: OAuthCallback
            switch flow.callback {
            case .device(let attempt):
                guard p["response"] == nil else { throw ComponentAdapterError.denied }
                return try await pollDevice(id,flow:flow,attempt:attempt,gateway:gateway,service:service)
            case .browser(let listener): callback = listener
            }
            let target = try p["response"].map { _ in try p.field("response") }
            guard let result = try callback.consume(target) else { return waiting }
            defer { discard(id) }
            if case .entra(let refusal) = result { return refusal.reply }
            guard case .code(let code) = result else { return .object(["denied":.bool(true)]) }
            pending[id]?.exchanging = true
            return try await finish(id,flow:flow,code:code,gateway:gateway,service:service)
        default: throw ComponentAdapterError.invalid
        }
    }

    /// Explicit opt-in from the initiating device. Neither local workspaces
    /// nor legacy paired clients may silently downgrade to a listener.
    static func usesAppLink(_ p: CJ) throws -> Bool {
        if p["entry"] == .string("xero") {
            guard XeroAppLink.isEnabled, p["appLink"] == .bool(true), p["port"] == nil,
                  p["deviceFlow"] == nil, p["declaration"] == .string("xero"),
                  p["origin"] == .string(XeroAppLink.origin) else { throw ComponentAdapterError.denied }
            return true
        }
        guard p["entry"] == .string("trakt") else {
            guard p["appLink"] == nil else { throw ComponentAdapterError.denied }
            return false
        }
        guard TraktAppLink.isEnabled, p["appLink"] == .bool(true),
              p["port"] == nil, p["deviceFlow"] == nil,
              p["declaration"] == .string("trakt"), p["origin"] == .string("https://api.trakt.tv")
        else { throw ComponentAdapterError.denied }
        return true
    }

    private func begin(_ p: CJ, gateway: OperationGateway, device: UUID, service: AidesService,
                       state: ServerState) async throws -> CJ {
        try p.fields("action revision workspaceID hostCapabilities installation entry name origin declaration method subject scopes endpoint privateNetwork port profileEpoch semanticDigest identity reauthorizeConnection drivePurpose deviceFlow appLink","oauthBegin")
        let appLink = try Self.usesAppLink(p)
        let owner = try HostAccount.custodian(in:state)
        guard let revision = p["revision"]?.intValue, revision == state.contextRevision,
              p["port"] == nil ? (appLink || Self.permitsServerCallback(device,in:state) || p["deviceFlow"] == .bool(true)) : p["port"]?.intValue != nil
        else { throw ComponentAdapterError.denied }
        var fields = p.objectValue ?? [:]
        fields["port"] = nil
        fields["appLink"] = nil
        fields["deviceFlow"] = nil
        fields["identity"] = nil
        fields["drivePurpose"] = nil
        fields["reauthorizeConnection"] = nil
        fields["profileEpoch"] = nil
        fields["semanticDigest"] = nil
        let registration = CJ.object(fields)
        let account = try HostAccount(registration:registration,id:UUID(),generation:UUID(),owner:owner,state:state,
                                      oauth:true,authorizedBy:device)
        guard let provider = profile(for:account,in:state), (provider.id == "trakt" || provider.id == "xero") == appLink,
              let package = state.installed?[account.installation.uuidString], let generation = package.generation
        else { throw ComponentAdapterError.denied }
        if provider.isMastodon {
            guard account.subject == "oauth", p["port"] != nil, account.endpoint != nil,
                  !account.privateNetwork else { throw ComponentAdapterError.denied }
            try provider.requireCurrent(for:account,in:state)
        }
        if provider.ecosystem != nil {
            guard account.subject == "oauth", p["port"] != nil || appLink else { throw ComponentAdapterError.denied }
            try provider.requireCurrent(for:account,in:state)
        }
        if let mcp = provider.mcp {
            guard account.subject == "oauth", p["port"] != nil, mcp.matches(account),
                  mcp.trusts(package,installation:account.installation) else { throw ComponentAdapterError.denied }
            try provider.requireCurrent(for:account,in:state)
        }
        if p["endpoint"] != nil || p["privateNetwork"] != nil {
            let assist = provider.mcp != nil && account.entry == "homeassistant"
            let shop = provider.ecosystem?.family == .relay && account.entry == "shopify" &&
                provider.ecosystem?.endpoint == account.endpoint && !account.privateNetwork
            guard assist || shop || provider.isMastodon else { throw ComponentAdapterError.denied }
        }
        if let purpose = GoogleDrivePurpose(rawValue:account.entry) {
            guard p["drivePurpose"] == .string(purpose.rawValue), p["port"] != nil,
                  account.subject == "oauth", provider.driveReviewValid(purpose)
            else { throw ComponentAdapterError.denied }
        } else if p["drivePurpose"] != nil { throw ComponentAdapterError.denied }
        if account.entry == "vercel" {
            guard account.subject == "oauth", provider.verifiesIdentity,
                  VercelService.installed?.sameAuthorization(as:provider) == true else { throw ComponentAdapterError.denied }
        }
        if let github = provider.github {
            guard p["deviceFlow"] == .bool(true), p["profileEpoch"] == nil, p["port"] == nil,
                  account.subject == "oauth", p["semanticDigest"] == .string(github.digest)
            else { throw ComponentAdapterError.denied }
        } else if p["deviceFlow"] != nil {
            throw ComponentAdapterError.denied
        } else if let standard = provider.standard {
            guard account.subject == "oauth", let epoch = provider.profileEpoch,
                  p["profileEpoch"]?.intValue == epoch,
                  p["semanticDigest"] == .string(standard.semanticDigest)
            else { throw ComponentAdapterError.conflict }
        } else if p["profileEpoch"] != nil || p["semanticDigest"] != nil {
            throw ComponentAdapterError.denied
        }
        let login = try OAuthIdentityChoice.begin(p,account:account,provider:provider,state:state)
        let recovery = try AccountReauthorization.begin(p,account:account,state:state)
        let session = Session(account,device:device,state:state,store:service.store)
        let sessions = starting.values.map { $0.session } + pending.values.map(\.session)
        guard sessions.filter({ $0.matches(service,device,account.workspace) }).count < 8,
              sessions.filter({ $0.store === service.store }).count < 64 else { throw ComponentAdapterError.conflict }
        try gateway.registry.verifyContents(package)
        let id = UUID()
        // A later sign-in for the same connection supersedes both an
        // in-flight dynamic registration and an already issued callback.
        if let prior = recovery?.prior.id {
            for (key,flow) in pending where flow.session.store === service.store && flow.recovery?.prior.id == prior {
                discard(key)
            }
            for (key,attempt) in starting where attempt.session.store === service.store && attempt.recovery?.prior.id == prior {
                starting.removeValue(forKey:key)?.callback?.close()
            }
        }
        starting[id] = Starting(session:session,revision:revision,login:login,recovery:recovery)
        defer { starting[id] = nil }
        if provider.github != nil {
            let grant = try provider.deviceRegistration(account)
            let attempt: GitHubDeviceFlow
            do {
                attempt = try await GitHubDeviceFlow.begin(clientID:grant.client,transport:transport) {
                    let latest = await service.store.snapshot()
                    try session.check(latest)
                    try login.check(latest)
                    try recovery?.check(latest)
                    try provider.requireCurrent(for:account,in:latest)
                    guard latest.installed?[account.installation.uuidString]?.generation == generation,
                          await self.isStarting(id) else { throw ComponentAdapterError.denied }
                }
            } catch let failure as GitHubDeviceFlow.Failure { return failure.payload }
            let flow = Pending(session:session,account:account,fields:registration,generation:generation,
                               profile:provider,registration:grant,login:login,recovery:recovery,callback:.device(attempt))
            do {
                try flow.check(await service.store.snapshot())
                guard starting[id] != nil else { throw ComponentAdapterError.denied }
                var result = presentation(provider)
                result["flow"] = .id(id)
                result["userCode"] = .string(attempt.userCode)
                result["expiresIn"] = .int(max(1,Int(ContinuousClock.now.duration(to:attempt.expiry).components.seconds)))
                pending[id] = flow
                let deadline = attempt.expiry
                Task { [weak self] in
                    try? await Task.sleep(until:deadline,clock:.continuous)
                    await self?.discard(id)
                }
                return .object(result)
            } catch {
                attempt.close()
                throw error
            }
        }
        let expiry = ContinuousClock.now + .seconds(300)
        let callback: OAuthCallback
        if appLink {
            callback = try OAuthCallback(provider:provider,appLink:true,expiry:expiry)
        } else if let port = p["port"]?.intValue {
            callback = try OAuthCallback(provider:provider,port:port,expiry:expiry)
        } else {
            callback = try await OAuthCallback(provider:provider,expiry:expiry)
        }
        do {
            // Dynamic registration can suspend before a flow ID is issued.
            // Revocation must close even that still-unadvertised listener.
            guard starting[id] != nil else { throw ComponentAdapterError.denied }
            starting[id]?.callback = callback
            let (url,client) = try await provider.begin(account,callback:callback,transport:transport) {
                let latest = await service.store.snapshot()
                try session.check(latest)
                try login.check(latest)
                try recovery?.check(latest)
                try provider.requireCurrent(for:account,in:latest)
                guard latest.installed?[account.installation.uuidString]?.generation == generation,
                      await self.isStarting(id) else { throw ComponentAdapterError.denied }
            }
            let flow = Pending(session:session,account:account,fields:registration,generation:generation,
                               profile:provider,registration:client,login:login,recovery:recovery,callback:.browser(callback))
            try flow.check(await service.store.snapshot())
            guard starting[id] != nil else { throw ComponentAdapterError.denied }
            pending[id] = flow
            Task { [weak self] in
                try? await Task.sleep(until:expiry,clock:.continuous)
                await self?.discard(id)
            }
            var result = presentation(provider)
            result["flow"] = .id(id)
            result["authorization"] = .string(url.absoluteString)
            if provider.isMastodon { GroupMastodonOAuth.present(&result,selected:account.scopes) }
            if let review = provider.ecosystem {
                result["externalScopes"] = .array(try review.requested(account.scopes).sorted().map(CJ.string))
            }
            if let scopes = provider.standard?.scopes ?? provider.mcp?.scopes {
                result["externalScopes"] = .array(Set(account.scopes.compactMap { scopes[$0] }).sorted().map(CJ.string))
            }
            return .object(result)
        } catch let failure as GroupMastodonOAuth.Failure {
            callback.close()
            return .object(["mastodonError":.string(failure.rawValue)])
        } catch {
            callback.close()
            throw ComponentAdapterError.unavailable
        }
    }

    private func isStarting(_ id: UUID) -> Bool { starting[id] != nil }

    private func pollDevice(_ id: UUID, flow: Pending, attempt: GitHubDeviceFlow, gateway: OperationGateway,
                            service: AidesService) async throws -> CJ {
        pending[id]?.exchanging = true
        defer { pending[id]?.exchanging = false }
        let check: @Sendable () async throws -> Void = { try flow.check(await service.store.snapshot()) }
        do {
            guard let pair = try await attempt.poll(check:check) else { return .object(["pending":.bool(true)]) }
            defer { discard(id) }
            try await check()
            let secret = try await GitHubAppOAuth.verify(pair,registration:flow.registration,account:flow.account,
                                                       transport:transport,check:check)
            return try await publish(id,flow:flow,secret:secret,gateway:gateway,service:service)
        } catch let failure as GitHubDeviceFlow.Failure {
            discard(id)
            return failure.payload
        } catch {
            discard(id)
            if case ComponentAdapterError.limit = error { return GitHubDeviceFlow.Failure.rateLimited.payload }
            if case ComponentAdapterError.denied = error { return GitHubDeviceFlow.Failure.denied.payload }
            throw error
        }
    }

    private func finish(_ id: UUID, flow: Pending, code: String, gateway: OperationGateway,
                        service: AidesService) async throws -> CJ {
        let secret: HostAccountSecret
        do {
            let state = await service.store.snapshot()
            try flow.check(state)
            guard let package = state.installed?[flow.account.installation.uuidString]
            else { throw ComponentAdapterError.denied }
            try gateway.registry.verifyContents(package)
            guard case .browser(let callback) = flow.callback else { throw ComponentAdapterError.denied }
            secret = try await flow.profile.exchange(.code(code,callback),account:flow.account,
                                                     registration:flow.registration,transport:transport) {
                try flow.check(await service.store.snapshot())
            }
        } catch is EcosystemGoogleIdentity.HealthNotLinked {
            try flow.check(await service.store.snapshot())
            return .object(["denied":.bool(true),"healthNotLinked":.bool(true)])
        } catch let refusal as EntraRefusal {
            try flow.check(await service.store.snapshot())
            return refusal.reply
        } catch { throw ComponentAdapterError.unavailable }
        return try await publish(id,flow:flow,secret:secret,gateway:gateway,service:service)
    }

    private func publish(_ id: UUID, flow: Pending, secret: HostAccountSecret, gateway: OperationGateway,
                         service: AidesService) async throws -> CJ {
        let result: CJ
        do {
            try flow.check(await service.store.snapshot())
            var fields = flow.fields
            if flow.profile.verifiesIdentity, flow.account.subject == "oauth" {
                guard let subject = secret.oauth?.verifiedSubject, var values = fields.objectValue
                else { throw ComponentAdapterError.denied }
                values["subject"] = .string(subject)
                fields = .object(values)
            }
            result = try await gateway.registerHostAccount(fields,device:flow.session.initiator,
                service:service,login:flow.login,oauth:secret,oauthGeneration:flow.account.generation,
                recovery:flow.recovery,oauthCommit:{ try flow.check($0) })
        } catch {
            // Revoke against the pinned original provider, even if a new
            // configuration has been installed while the exchange ran.
            _ = await flow.profile.withdraw(secret,for:flow.account,transport:transport)
            if error is OAuthIdentityChoice.Mismatch {
                return .object(["denied":.bool(true),"identityMismatch":.bool(true)])
            }
            throw error
        }
        // From here the account belongs to the workspace, even if delivery
        // fails or the initiating pairing has been revoked in the meantime.
        if flow.callback.onClient, let connection = result["connection"]?.uuid {
            receipts[id] = Receipt(session:flow.session,connection:connection,generation:flow.account.generation,expiry:.now + .seconds(60))
            Task { [weak self] in
                try? await Task.sleep(for:.seconds(60))
                await self?.forget(id)
            }
        }
        try flow.session.check(await service.store.snapshot())
        return result
    }

    private func forget(_ id: UUID) { receipts[id] = nil }

    struct Key: Hashable {
        let store: ObjectIdentifier
        let generation: UUID
    }

    enum Rotation {
        case success(HostAccountSecret)
        case withdrawn(String)
        case failed
    }
    var refreshing: [Key:Task<Rotation,Never>] = [:]
}
